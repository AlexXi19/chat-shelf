import datetime
import hashlib
import json
import os
import sqlite3
import re
import uuid
import sys
import time
from pathlib import Path
from urllib.parse import unquote, urlparse

def wait_status(status, reason):
    if status in ('waiting_for_permission', 'waiting_for_approval'):
        return 'Needs approval'
    if status in ('waiting_for_input', 'needs_input'):
        return 'Needs input'
    if status == 'waiting':
        return {'permission prompt':'Needs approval', 'sandbox request':'Needs approval',
                'input needed':'Needs input'}.get(reason)
    return None


def current_request(entry, status, since):
    """Read only a matching, unresolved foreground tool request from this session."""
    if not status or not since:
        return None
    try:
        sid = str(uuid.UUID(entry['sessionId']))
        folder = re.sub(r'[^A-Za-z0-9-]', '-', entry['cwd'])
        path = Path.home()/'.claude/projects'/folder/(sid+'.jsonl')
        with path.open('rb') as stream:
            size = stream.seek(0, os.SEEK_END)
            stream.seek(max(0, size - 131072))
            if size > 131072:
                stream.readline(131072)
            lines = stream.read(131072).splitlines()
        for line in reversed(lines):
            item = json.loads(line)
            if item.get('type') not in ('assistant','user') or item.get('isSidechain'):
                continue
            if item.get('sessionId') != sid or item['type'] != 'assistant':
                return None
            stamp = datetime.datetime.fromisoformat(item['timestamp'].replace('Z','+00:00')).timestamp()
            if abs(stamp - since) > 30:
                return None
            blocks = item['message']['content']
            calls = [b for b in blocks if isinstance(b, dict) and b.get('type')=='tool_use']
            if len(calls) != 1:
                return None
            call = calls[0]
            name = call.get('name')
            if status == 'Needs input' and name == 'AskUserQuestion':
                value = call['input']['questions'][0]['question']
            elif status == 'Needs approval' and name and name != 'AskUserQuestion':
                value = (call.get('input') or {}).get('description') if name == 'Bash' else None
                value = value or name
            else:
                return None
            return ' '.join(value.split())[:240] if isinstance(value, str) else None
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError):
        return None


def registrations():
    result = {}
    for path in (Path.home()/'.claude/sessions').glob('*.json'):
        try:
            entry = json.loads(path.read_bytes())
            pid = int(entry['pid'])
            if pid <= 0:
                continue
            os.kill(pid, 0)
            if entry.get('procStart') and Path('/proc/self/stat').exists():
                ticks = Path('/proc', str(pid), 'stat').read_text().rsplit(')', 1)[1].split()[19]
                if ticks != str(entry['procStart']):
                    continue
            stamp = entry.get('statusUpdatedAt')
            since = stamp/1000 if isinstance(stamp,(float,int)) and stamp>0 else None
            status = entry.get('status')
            attention = wait_status(status, entry.get('waitingFor'))
            record = {'status':status, 'since':since, 'attention':attention,
                      'request':current_request(entry, attention, since)}
            for key in ('sessionId', 'hostSessionId'):
                sid = entry.get(key)
                if sid and (sid not in result or (since or 0) >= (result[sid]['since'] or 0)):
                    result[sid] = record
        except (OSError, ValueError, KeyError, TypeError, IndexError):
            continue
    return result

def is_unread(directory, sid, changed):
    # The annotation is a small protobuf text file maintained by Antigravity.
    try:
        name = str(uuid.UUID(sid)) + '.pbtxt'
        annotation = (directory/'annotations'/name).read_text()
    except (OSError, ValueError):
        return False
    # Ignore quoted chat titles when looking for protobuf field names.
    fields = re.sub(r'"(?:\\.|[^"\\])*"', '""', annotation)
    if re.search(r'\bmarked_as_unread\s*:\s*true\b', fields):
        return True
    viewed = re.search(r'\blast_user_view_time\s*:\s*\{([^{}]*)\}', fields)
    if not viewed:
        return False
    seconds = re.search(r'\bseconds\s*:\s*(\d+)', viewed[1])
    nanos = re.search(r'\bnanos\s*:\s*(\d+)', viewed[1])
    return bool(seconds and changed > int(seconds[1]) + (int(nanos[1])*1e-9 if nanos else 0))

def chat_preview(directory, sid, title, native):
    if native and native.strip() != title.strip():
        return 'Conversation preview', ' '.join(native.split())[:220]
    try:
        log = directory/'brain'/str(uuid.UUID(sid))/'.system_generated/logs/transcript.jsonl'
        with log.open('rb') as stream:
            size = stream.seek(0, os.SEEK_END)
            stream.seek(max(0, size - 65536))
            if size > 65536:
                stream.readline(65536)
            lines = stream.read(65536).splitlines()
        for line in reversed(lines):
            try:
                item = json.loads(line)
            except ValueError:
                continue
            if item.get('type') != 'PLANNER_RESPONSE' or item.get('source') != 'MODEL':
                continue
            value = item.get('content')
            if isinstance(value, str) and value.strip():
                return 'Latest reply', value.strip()[:1800]
    except (OSError, ValueError):
        pass
    return 'Conversation preview', ''

def gravity_projects():
    # The native catalog also contains projects that have never had a chat.
    directory = Path.home()/'.gemini/config/projects'
    result = []
    for path in sorted(directory.glob('*.json')):
        try:
            info = json.loads(path.read_bytes())
            key = str(uuid.UUID(info['id']))
            name = info['name']
            if isinstance(name, str) and name.strip():
                result.append(dict(key=key, name=name.strip()))
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
    return result


def gravity():
    path = Path.home()/'.gemini/antigravity/conversation_summaries.db'
    if not path.exists():
        return []
    uri = path.as_uri()+'?mode=ro'
    # A cold WAL-mode database may have no shared-memory sidecar. SQLite can
    # read that checkpoint directly; active databases must include their WAL.
    if not Path(str(path)+'-wal').exists() and not Path(str(path)+'-shm').exists():
        uri += '&immutable=1'
    db = sqlite3.connect(uri, uri=True)
    try:
        sql = """select conversation_id,title,workspace_uris,project_id,last_modified_time,status,not_fully_idle,killed,preview
                 from conversation_summaries where coalesce(nesting_depth,0)=0 and coalesce(title,'')<>''"""
        result = []
        for sid,title,uris,project,modified,state,pending,killed,preview in db.execute(sql):
            try:
                folders = json.loads(uris or '[]')
                folder = unquote(urlparse(folders[0]).path) if folders else ''
                # Python 3.9 accepts three or six fractional digits. Some releases write nanoseconds.
                timestamp = re.sub(r'(?<=:\d{2})\.(\d+)', lambda m: '.' + m[1][:6].ljust(6, '0'), modified)
                stamp = datetime.datetime.fromisoformat(timestamp.replace('Z', '+00:00'))
                if stamp.tzinfo is None:
                    stamp = stamp.replace(tzinfo=datetime.timezone.utc)
                when = stamp.timestamp()
            except (TypeError, ValueError, AttributeError, IndexError, KeyError, OverflowError):
                continue
            labels = {'CASCADE_RUN_STATUS_IDLE':'Idle','CASCADE_RUN_STATUS_BUSY':'Working','CASCADE_RUN_STATUS_RUNNING':'Working','CASCADE_RUN_STATUS_CANCELING':'Stopping'}
            status = 'Stopped' if killed else ('Working' if pending else labels.get(state,'Unknown'))
            kind, detail = chat_preview(path.parent, sid, title, preview)
            result.append(dict(unread=is_unread(path.parent,sid,when),app='Antigravity', key=sid, title=title, project=folder or project or 'Antigravity', projectKey=project or folder, preview=detail, previewKind=kind, time=when, status=status))
        return result
    finally:
        db.close()

_opencode_cache = {}


def opencode_history():
    path = Path.home()/'.local/share/opencode/opencode.db'
    if not path.is_file():
        return [], []
    try:
        stamp = tuple((f.stat().st_ino, f.stat().st_mtime_ns, f.stat().st_size)
                      for f in (path, Path(str(path) + '-wal')) if f.exists())
        if _opencode_cache.get('stamp') == (path, stamp):
            return _opencode_cache['value']
        uri = path.as_uri() + '?mode=ro'
        if not Path(str(path) + '-wal').exists():
            uri += '&immutable=1'
        db = sqlite3.connect(uri, uri=True, timeout=.3)
        try:
            db.execute('begin')
            result = read_opencode_sessions(db)
        finally:
            db.close()
        _opencode_cache.update(stamp=(path, stamp), value=result)
        return result
    except (OSError, ValueError, TypeError, sqlite3.Error):
        return [], []


def opencode_question(db, sid, busy, normalized):
    message = db.execute("""select id,json_extract(data,'$.content') from session_message
        where session_id=? and type='assistant' and time_created>=? order by seq desc limit 1""", (sid, busy)).fetchone()
    if not message:
        return None
    mid, content = message
    parts = json.loads(content or '[]')
    if normalized:
        stored = [json.loads(row[0]) for row in db.execute(
            "select data from session_part where message_id=? and type='tool' order by ordinal desc", (mid,))]
        parts = stored or parts
    for part in parts or []:
        if not isinstance(part, dict) or part.get('type') != 'tool' or part.get('name') != 'question':
            continue
        state = part.get('state') or {}
        if state.get('status') != 'running' or not isinstance(state.get('input'), dict):
            continue
        questions = state['input'].get('questions')
        if isinstance(questions, list) and questions and isinstance(questions[0], dict):
            text = questions[0].get('question')
            if isinstance(text, str) and text.strip():
                return text.strip()[:240]
    return None


def read_opencode_sessions(db):
    rows, projects = {}, {}
    tables = {r[0] for r in db.execute("select name from sqlite_master where type='table'")}
    if 'project' in tables:
        cols = {c[1] for c in db.execute("pragma table_info(project)")}
        active = 'where time_archived is null' if 'time_archived' in cols else ''
        for folder, name in db.execute(f'select worktree,name from project {active}'):
            if folder and folder.startswith('/') and folder != '/':
                projects[folder] = dict(key=folder, path=folder, name=name or Path(folder).name, source='OpenCode')
    for table, messages in [('session', 'message'), ('session_v2', 'session_message')]:
        if table not in tables or messages not in tables:
            continue
        cols = {c[1] for c in db.execute(f'pragma table_info({table})')}
        fields = ['id', 'directory', 'title', 'time_updated', 'time_busy', 'time_idle', 'time_viewed', 'idle_outcome',
                  'time_archived', 'parent_id']
        columns = ','.join(f if f in cols else 'null' for f in fields)
        for sid, folder, title, updated, busy, idle, viewed, outcome, archived, parent in db.execute(f'select {columns} from {table}'):
            if not sid or not folder or parent:
                continue
            previous = rows.get(sid)
            if previous and previous[0] > (updated or 0):
                continue
            if archived:
                rows[sid] = (updated or 0, None)
                continue
            latest = db.execute(f'select max(time_created) from {messages} where session_id=?', (sid,)).fetchone()[0]
            when = max(latest or 0, busy or 0, idle or 0) or updated or 0
            preview = ''
            if table == 'session_v2':
                for mid, text, blocks in db.execute("""select id,substr(json_extract(data,'$.text'),1,220),
                        json_extract(data,'$.content') from session_message where session_id=?
                        and type in ('assistant','user') order by seq desc limit 8""", (sid,)):
                    if isinstance(text, str) and text.strip():
                        preview = text.strip()
                    elif 'session_part' in tables:
                        part = db.execute("""select substr(json_extract(data,'$.text'),1,220) from session_part
                              where message_id=? and type='text' order by ordinal desc limit 1""", (mid,)).fetchone()
                        preview = (part and part[0]) or ''
                    if not preview and blocks:
                        preview = next((b['text'][:220] for b in reversed(json.loads(blocks))
                                        if isinstance(b,dict) and b.get('type')=='text' and isinstance(b.get('text'),str)), '')
                    if preview:
                        break
            elif 'part' in tables:
                part = db.execute("""select substr(json_extract(data,'$.text'),1,220) from part where session_id=?
                    and json_extract(data,'$.type')='text' order by time_created desc limit 1""", (sid,)).fetchone()
                preview = (part and part[0]) or ''
            working = (busy or 0) > (idle or 0)
            state = 'Working' if working else ('Failed' if outcome == 'failed' else 'Idle')
            if working and time.time() - when/1000 > 86400:
                state = 'Last known working'
            question = opencode_question(db, sid, busy, 'session_part' in tables) if table == 'session_v2' and state == 'Working' else None
            if question:
                state = 'Needs input'
            row = dict(app='OpenCode', key=sid, title=title or 'Untitled chat', project=folder, projectKey=folder,
                       projectPath=folder, time=when/1000, status=state, workingSince=busy/1000 if working else None,
                       unread=bool(idle and idle > (viewed or 0)), preview=preview[:220], requestText=question)
            rows[sid] = (updated or 0, row)
    return [row for _, row in rows.values() if row], list(projects.values())


def activity_stamp(include_codex=False):
    home = Path.home()
    databases = [home/'.gemini/antigravity/conversation_summaries.db', home/'.local/share/opencode/opencode.db']
    if include_codex:
        databases.extend(home/'.codex'/name for name in ('state_5.sqlite', 'thread_history_1.sqlite'))
    paths = [Path(str(db) + suffix) for db in databases for suffix in ('', '-wal')]
    paths.extend(sorted((home/'.claude/sessions').glob('*.json')))
    stamp = []
    for path in paths:
        try:
            stat = path.stat()
            stamp.append((str(path), stat.st_ino, stat.st_size, stat.st_mtime_ns))
        except OSError:
            continue
    return tuple(stamp)


def snapshot_after(previous):
    # Capture the token before reading so a write during the snapshot wakes the next request.
    deadline = time.monotonic() + 6
    while True:
        token = hashlib.sha256(repr(activity_stamp()).encode()).hexdigest()
        if token != previous or time.monotonic() >= deadline:
            chats, projects = opencode_history()
            return dict(token=token, claude=registrations(), gravity=gravity(), opencode=chats, projects=gravity_projects() + projects)
        time.sleep(0.3)


if __name__ == '__main__':
    print(json.dumps(snapshot_after(sys.argv[1] if len(sys.argv) > 1 else None)))
