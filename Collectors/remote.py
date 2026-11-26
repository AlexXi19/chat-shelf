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

def activity_stamp(include_codex=False):
    home = Path.home()
    databases = [home/'.gemini/antigravity/conversation_summaries.db']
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
            return dict(token=token, claude=registrations(), gravity=gravity(), projects=gravity_projects())
        time.sleep(0.3)


if __name__ == '__main__':
    print(json.dumps(snapshot_after(sys.argv[1] if len(sys.argv) > 1 else None)))
