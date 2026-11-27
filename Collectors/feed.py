import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from codex_rollout import LiveTurn
from usage import read_usage
from tokens import TokenHistory
from remote import registrations, gravity, gravity_projects, activity_stamp, opencode_history

HOME = Path.home()
REMOTE = Path(__file__).with_name('remote.py')
metadata = {}
QUICK_CHECK = 0.3
FULL_REFRESH = 6

def excerpt(value):
    if not isinstance(value, str):
        return ''
    if '## My request:' in value:
        value = value.rsplit('## My request:', 1)[-1]
    lines = [line.strip() for line in value.splitlines() if line.strip()]
    if not lines or lines[0].startswith(('<', '```', '# Files mentioned', '{"')):
        return ''
    text = re.sub(r'!?(?:\[([^\]]+)\])\([^)]+\)', r'\1', lines[0])
    text = re.sub(r'(\*{1,2}|`)([^\n]+?)\1', r'\2', text)
    return ' '.join(text.strip('#* `').split())[:220]

def pending_codex_question(db, thread_id, turn_id):
    questions = {}
    first_ordinal = None
    for ordinal, call_id, entries in db.execute("""
            select rollout_ordinal, json_extract(item_json,'$.id'), json_extract(item_json,'$.questions')
            from hist.thread_items where thread_id=? and turn_id=? and item_type='agentMessage'
            and json_extract(item_json,'$.delivery')='async' and json_type(item_json,'$.questions')='array'
            order by rollout_ordinal""", (thread_id, turn_id)):
        if not isinstance(call_id, str):
            continue
        for index, entry in enumerate(json.loads(entries)):
            title = entry.get('title') if isinstance(entry, dict) else None
            if isinstance(title, str) and title.strip():
                key = json.dumps(['request_user_input_async', call_id, index], separators=(',', ':'), ensure_ascii=False)
                questions[key] = title.strip()[:240]
                if first_ordinal is None:
                    first_ordinal = ordinal
    if not questions:
        return None
    start, end = '<send_user_message_question_reply>', '</send_user_message_question_reply>'
    for (value,) in db.execute("""
            select json_extract(part.value,'$.text') from hist.thread_items i, json_each(i.item_json,'$.content') part
            where i.thread_id=? and i.turn_id=? and i.rollout_ordinal>? and i.item_type='userMessage'
            and json_extract(part.value,'$.type')='text'""", (thread_id, turn_id, first_ordinal)):
        if not isinstance(value, str):
            continue
        value = value.strip()
        if not (value.startswith(start) and value.endswith(end)):
            continue
        try:
            replies = json.loads(value[len(start):-len(end)])
        except ValueError:
            continue
        for reply in replies if isinstance(replies, list) else [replies]:
            if isinstance(reply, dict) and isinstance(reply.get('questionItemId'), str) and isinstance(reply.get('answer'), str):
                questions.pop(reply['questionItemId'], None)
    return next(iter(questions.values()), None)


def read_codex_rows(db, now, rollouts=None):
    thread_columns = {row[1] for row in db.execute('pragma table_info(threads)')}
    path_column = 't.rollout_path' if 'rollout_path' in thread_columns else 'null'
    recency_column = 't.recency_at' if 'recency_at' in thread_columns else '0'
    columns = {row[1] for row in db.execute("pragma hist.table_info(thread_items)")}
    stamps = ["i." + key for key in ("completed_at_ms", "started_at_ms", "created_at_ms") if key in columns]
    message_time = "coalesce(" + ", ".join(stamps + ["0"]) + ") / 1000.0" if stamps else "0"
    latest_activity = (f"""coalesce((select max({message_time}) from hist.thread_items i
                         where i.thread_id=h.thread_id and i.turn_id=h.turn_id), 0)""" if stamps else "0")
    rows = db.execute(f"""select t.id,coalesce(nullif(t.name,''),t.title),coalesce(p.name,t.cwd),
        max(coalesce(h.completed_at,0),coalesce(h.started_at,0),t.created_at,
            case when h.status='inProgress' then {latest_activity} else 0 end),
        h.status, nullif(r.first_unread_turn,'') is not null,
        t.project_id,t.cwd,h.started_at,h.turn_id,{path_column},{recency_column},
        (select case i.item_type
            when 'agentMessage' then substr(json_extract(i.item_json,'$.text'),1,1800)
            else substr((select json_extract(part.value,'$.text') from json_each(i.item_json,'$.content') part
                where json_extract(part.value,'$.type')='text' limit 1),1,1800) end
         from hist.thread_items i where i.thread_id=h.thread_id and i.turn_id=h.turn_id
         and i.item_type in ('agentMessage','userMessage') order by i.rollout_ordinal desc limit 1)
      from threads t left join projects p on p.id=t.project_id
      left join thread_read_receipts r on r.thread_id=t.id
      left join hist.thread_turns h on h.thread_id=t.id and h.turn_id=(
        select recent.turn_id from hist.thread_turns recent where recent.thread_id=t.id
        order by recent.rollout_ordinal desc limit 1)
      where t.archived=0 and coalesce(t.thread_source,'user')='user' and t.source in ('vscode','cli')""")
    labels = {'completed': 'Turn complete', 'failed': 'Failed', 'interrupted': 'Interrupted',
              'inProgress': 'Working'}
    projects_root = HOME/'Documents/Codex'
    result = []
    for sid, title, folder, when, status, unread, project_id, cwd, started, turn_id, path, recency, message in rows:
        if rollouts is not None and path and path.endswith('.jsonl'):
            # A continuation file can advance while SQLite still describes its predecessor.
            continued = Path(path).stem.startswith('rollout-') and '_' in Path(path).stem
            if continued or not turn_id or (recency or 0) > (when or 0):
                rollouts[sid] = (Path(path), turn_id)
        unfiled = folder and Path(folder).parent.parent == projects_root
        label = labels.get(status, 'Unknown')
        if status == 'inProgress' and now - (when or 0) > 86400:
            label = 'Last known working'
        result.append(dict(app='Codex', key=sid, title=title or 'Untitled chat',
                           project='Recents' if unfiled else folder or 'Codex',
                           projectKey=project_id or ('__unfiled' if unfiled else folder), projectPath=cwd,
                           workingSince=started if status == 'inProgress' else None,
                           requestText=pending_codex_question(db, sid, turn_id) if label == 'Working' else None,
                           preview=excerpt(message), time=when or 0, unread=bool(unread), status=label))
    return result


def rollout_row(row, indexed_turn, turn, now):
    if not turn:
        return row
    same = turn['id'] == indexed_turn
    if same:
        if row['status'] not in ('Working', 'Last known working') or turn['time'] < row['time']:
            return row
    elif turn['start'] < row['time']:
        return row
    working = turn['status'] == 'Working'
    status = 'Last known working' if working and now - turn['time'] > 86400 else turn['status']
    return dict(row, time=turn['time'], status=status, workingSince=turn['start'] if working else None,
                requestText=row['requestText'] if same and working else None,
                preview=excerpt(turn['preview']) or (row['preview'] if same else ''))


class CodexReader:
    def __init__(self):
        self.db = None
        self.identity = None
        self.versions = None
        self.rows = []
        self.rollouts = {}
        self.live = {}
        self.checked_at = 0
        self.expires = float('inf')

    def close(self):
        if self.db is not None:
            self.db.close()
        self.db = None
        self.identity = None
        self.versions = None
        self.rows = []
        self.rollouts.clear()
        self.live.clear()

    def rollout_stamp(self):
        stamps = {}
        for path, _ in self.rollouts.values():
            try:
                stat = path.stat()
                stamps[path] = (stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns)
            except OSError:
                stamps[path] = None
        return stamps

    def __call__(self):
        folder = HOME/'.codex'
        state = folder/'state_5.sqlite'
        history = folder/'thread_history_1.sqlite'
        try:
            if not state.exists():
                self.close()
                return []
            identity = []
            for path in (state, history):
                stat = path.stat()
                identity.append((path, stat.st_dev, stat.st_ino))
            if identity != self.identity:
                self.close()
                self.db = sqlite3.connect(state.as_uri() + '?mode=ro', uri=True)
                self.db.execute('attach database ? as hist', (history.as_uri() + '?mode=ro',))
                self.identity = identity

            # data_version detects commits (including WAL) across polls on this connection.
            # Sample before reading so a concurrent commit triggers another read next poll.
            versions = (self.db.execute('pragma main.data_version').fetchone()[0],
                        self.db.execute('pragma hist.data_version').fetchone()[0])
            now = time.time()
            if versions != self.versions or not self.checked_at <= now <= self.expires:
                rollouts = {}
                self.rows = read_codex_rows(self.db, now, rollouts)
                self.rollouts = rollouts
                self.live = {path: self.live[path] if path in self.live else LiveTurn()
                             for path, _ in rollouts.values()}
                self.expires = min((row['time'] + 86400 for row in self.rows
                                    if row['status'] == 'Working'), default=float('inf'))
                self.versions = versions
            self.checked_at = now
            if not self.rollouts:
                return self.rows
            stamps = self.rollout_stamp()
            result = []
            for row in self.rows:
                source = self.rollouts.get(row['key'])
                if source:
                    path, indexed_turn = source
                    turn = self.live[path].read(path, stamps[path])
                    row = rollout_row(row, indexed_turn, turn, now)
                result.append(row)
            return result
        except (OSError, sqlite3.Error):
            self.close()
            raise


codex = CodexReader()


class ClaudeReceipts:
    def __init__(self):
        self.signature = None
        self.ids = set()

    def __call__(self):
        directory = HOME/'Library/Application Support/Claude/Local Storage/leveldb'
        try:
            # Chromium appends to existing logs and rotates tables during compaction.
            files = []
            with os.scandir(directory) as entries:
                for entry in entries:
                    if (entry.name == 'CURRENT' or entry.name.startswith('MANIFEST-') or
                            entry.name.endswith(('.log', '.ldb', '.sst'))):
                        stat = entry.stat()
                        files.append((entry.name, stat.st_ino, stat.st_size, stat.st_mtime_ns,
                                      stat.st_ctime_ns))
            signature = (directory, sorted(files))
            if self.signature != signature:
                reader = Path(__file__).with_name('ClaudeReceipts')
                data = subprocess.check_output([str(reader)], timeout=3, stderr=subprocess.DEVNULL)
                self.ids = set(json.loads(data))
                self.signature = signature
            return self.ids
        except (OSError, ValueError, subprocess.SubprocessError):
            self.signature = None
            self.ids = set()
            return self.ids


claude_unread = ClaudeReceipts()


def claude(remote, online, ssh_host):
    root = HOME/'Library/Application Support/Claude/claude-code-sessions'
    if not root.is_dir():
        return []
    local = registrations()
    unread_ids = claude_unread()
    result = []
    for f in root.glob('**/local_*.json'):
        try:
            stamp = f.stat().st_mtime_ns
            if f not in metadata or metadata[f][0] != stamp:
                data = json.loads(f.read_bytes())
                keys = ['isArchived','sessionId','cliSessionId','title','cwd','createdAt','sshConfig','lastTurnEdgeAt','latestUserFrameAt','interruptedAwaitingPerson','completedTurns','postTurnSummary','forkedFromSessionId','forkedAtMessageUuid']
                metadata[f] = (stamp,{k:data.get(k) for k in keys})
            d = metadata[f][1]
            if d['isArchived'] or not d['sessionId']: continue
            host = (d['sshConfig'] or {}).get('sshHost')
            registry = remote if host and host == ssh_host and online else (local if not host else {})
            live = registry.get(d['cliSessionId']) or registry.get(d['sessionId'])
            live = live or {}
            status = live.get('attention') or {'idle':'Idle','busy':'Working','running':'Working','working':'Working'}.get(live.get('status'))
            if not status:
                if host and host == ssh_host and not online: status = 'Offline'
                elif d['interruptedAwaitingPerson']: status = 'Interrupted'
                elif d['completedTurns'] and d['lastTurnEdgeAt'] and d['latestUserFrameAt'] and d['lastTurnEdgeAt']>=d['latestUserFrameAt']: status = 'Last turn ended'
                else: status = 'Unknown'
            result.append(dict(app='Claude Code',key=d['sessionId'],title=d['title'] or 'Untitled session',project=d['cwd'] or 'Claude Code',time=max(d['createdAt'] or 0, d['latestUserFrameAt'] or 0, d['lastTurnEdgeAt'] or 0)/1000,
                               projectHost=host,projectPort=port_number((d['sshConfig'] or {}).get('sshPort')),isFork=bool(d['forkedFromSessionId'] or d['forkedAtMessageUuid']),
                               requestText=live.get('request') if live.get('attention') else None,workingSince=live.get('since') if status=='Working' else None,
                               preview=excerpt((d['postTurnSummary'] or {}).get('status_detail')) if isinstance(d['postTurnSummary'],dict) else '',
                               previewKind='Last turn summary', unread=d['sessionId'] in unread_ids,status=status))
        except (OSError, ValueError, TypeError, AttributeError):
            continue
    return result

def port_number(value):
    if value is not None and str(value).isascii() and str(value).isdigit() and len(str(value)) <= 5:
        port = int(value)
        if 1 <= port <= 65535:
            return port
    return None


def claude_metadata_stamp():
    # Registrations carry status; Desktop writes message timestamps to separate session files.
    root = HOME/'Library/Application Support/Claude/claude-code-sessions'
    paths = set(metadata)
    paths.add(root)
    for directory in {session.parent for session in metadata}:
        while directory not in paths and root in directory.parents:
            paths.add(directory)
            directory = directory.parent
    changes = []
    for path in paths:
        try:
            stat = path.stat()
            changes.append((path, stat.st_ino, stat.st_mtime_ns))
        except OSError:
            continue
    return frozenset(changes)


def configured_host():
    config = HOME/'Library/Application Support/Chat Shelf/config.json'
    try:
        settings = json.loads(config.read_bytes())
    except FileNotFoundError:
        return None
    if not isinstance(settings, dict):
        raise ValueError('Expected a configuration object')
    host = settings.get('ssh_host')
    if host is not None and (not isinstance(host, str) or
                             not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,252}', host)):
        raise ValueError('Invalid SSH host alias')
    return host


def remote_snapshot(host, token=None):
    command = ['/usr/bin/ssh', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
               '-o', 'ClearAllForwardings=yes', '-o', 'ForwardAgent=no', '-o', 'ConnectTimeout=4',
               '--', host, 'python3', '-']
    if token is not None:
        if not re.fullmatch('[0-9a-f]{64}', token):
            raise ValueError('Invalid remote activity token')
        command.append(token)
    response = subprocess.run(command, input=REMOTE.read_bytes(), capture_output=True,
                              check=True, timeout=15)
    snapshot = json.loads(response.stdout)
    if not isinstance(snapshot, dict) or not isinstance(snapshot.get('claude'), dict):
        raise ValueError('Invalid remote registration list')
    messages = snapshot.get('gravity')
    if not isinstance(messages, list) or not all(
            isinstance(row, dict) and all(isinstance(row.get(k), str) for k in ('key', 'title', 'project', 'status'))
            and isinstance(row.get('time'), (int, float)) for row in messages):
        raise ValueError('Invalid remote conversation list')
    sessions = snapshot.get('opencode', [])
    if not isinstance(sessions, list) or not all(isinstance(row, dict)
            and all(isinstance(row.get(k), str) for k in ('key', 'title', 'project', 'status'))
            and isinstance(row.get('time'), (int, float)) for row in sessions):
        raise ValueError('Invalid remote OpenCode list')
    projects = snapshot.get('projects', [])
    if not isinstance(projects, list) or not all(
            isinstance(project, dict) and all(isinstance(project.get(key), str) for key in ('key', 'name'))
            for project in projects):
        raise ValueError('Invalid remote project list')
    return snapshot


class RemoteFeed:
    def __init__(self):
        self.host = None
        self.data = {'claude': {}, 'gravity': []}
        self.online = False
        self.error = ''
        self.future = None
        self.request_host = None
        self.next_request = 0

    def update(self, host, pool):
        changed = False
        if self.host != host:
            self.host = host
            self.data = {'claude': {}, 'gravity': []}
            self.online = False
            self.error = ''
            self.next_request = 0
            changed = True
        if self.future is not None and self.future.done():
            if self.request_host == host and host:
                try:
                    self.data = self.future.result()
                    self.online = True
                    self.error = ''
                except (OSError, ValueError, subprocess.SubprocessError):
                    self.online = False
                    self.error = host + ' offline'
                    self.next_request = time.monotonic() + FULL_REFRESH
                changed = True
            self.future = None
        if host and self.future is None and time.monotonic() >= self.next_request:
            self.request_host = host
            self.future = pool.submit(remote_snapshot, host, self.data.get('token') if self.online else None)
        return changed


def codex_ssh_projects():
    # Desktop keeps saved SSH projects separately from its local thread database.
    state = HOME/'.codex/.codex-global-state.sqlite'
    try:
        if state.is_file():
            db = sqlite3.connect(state.as_uri() + '?mode=ro', uri=True, timeout=0.1)
            try:
                row = db.execute("select value from settings where scope='global' and key='remote-projects'").fetchone()
            finally:
                db.close()
            entries = json.loads(row[0]) if row else []
        else:
            entries = json.loads((HOME/'.codex/.codex-global-state.json').read_bytes()).get('remote-projects', [])
    except (OSError, sqlite3.Error, ValueError, TypeError, AttributeError):
        return []
    projects = []
    for item in entries if isinstance(entries, list) else []:
        if not isinstance(item, dict):
            continue
        connection, path, key = (item.get(name) for name in ('hostId', 'remotePath', 'id'))
        prefix = 'remote-ssh-discovered:'
        if not isinstance(connection, str) or not connection.startswith(prefix):
            continue
        alias = connection[len(prefix):]
        if not alias or not isinstance(path, str) or not path.startswith('/') or not isinstance(key, str) or not key:
            continue
        label = item.get('label')
        projects.append(dict(source='Codex', host=alias, path=path, key=key,
                             name=label if isinstance(label, str) and label else Path(path).name or path))
    return projects


def frame(remote=None, host=None, online=False, notice=''):
    errors = [notice] if notice else []
    remote = remote or {'claude': {}, 'gravity': []}
    rows = [dict(r, app='Antigravity', host=host, status=r['status'] if online else 'Offline')
            for r in remote['gravity']]
    readers = [('Antigravity', lambda: [dict(r, host='local') for r in gravity()]),
               ('Claude Code', lambda: claude(remote['claude'], online, host)), ('Codex', codex)]
    for name, reader in readers:
        try:
            rows.extend(reader())
        except (OSError, ValueError, TypeError, sqlite3.Error):
            errors.append(name + ' data unavailable')
    for row in rows:
        if row['app']=='Antigravity':
            row['preview']=excerpt(row.get('preview'))
    local_chats, local_projects = opencode_history()
    rows.extend(local_chats)
    if host:
        rows.extend(dict(row, host=host, projectHost=host, status=row['status'] if online else 'Offline')
                    for row in remote.get('opencode', []))
    projects = gravity_projects() + codex_ssh_projects() + local_projects
    if host:
        projects.extend(dict(project, host=host) for project in remote.get('projects', []))
    return {'rows':rows,'notice':' · '.join(errors), 'projects':projects}

def snapshots(once=False):
    previous = None
    last_stamp = None
    next_full = 0
    remote = RemoteFeed()
    usage = {}
    usage_job = None
    next_usage = 0
    history = TokenHistory()
    weekly = None
    weekly_job = None
    weekly_host = None
    next_weekly = 0
    with ThreadPoolExecutor(max_workers=3) as pool:
        while True:
            try:
                host = configured_host()
                config_error = ''
            except (OSError, ValueError):
                host = None
                config_error = 'Check Chat Shelf config.json'
            if once:
                if host:
                    try:
                        remote.data = remote_snapshot(host)
                        remote.online = True
                    except (OSError, ValueError, subprocess.SubprocessError):
                        remote.error = host + ' offline'
                current = frame(remote.data, host, remote.online, config_error or remote.error)
                current['weeklyTokens'] = history.read(HOME, host)
                usage = read_usage(HOME)
                if usage:
                    current['usage'] = usage
                yield json.dumps(current, separators=(',', ':'))
                return
            changed = remote.update(host, pool)
            if host != weekly_host:
                weekly_host, weekly, next_weekly = host, None, 0
                changed = True
            if weekly_job is not None and weekly_job.done():
                if job_host == weekly_host:
                    try:
                        weekly = weekly_job.result()
                    except (OSError, ValueError, TypeError):
                        next_weekly = time.monotonic() + 60
                    changed = True
                weekly_job = None
            if weekly_job is None and time.monotonic() >= next_weekly:
                job_host = host
                weekly_job = pool.submit(history.read, HOME, host)
                next_weekly = time.monotonic() + 600
            if usage_job is not None and usage_job.done():
                usage = usage_job.result()
                usage_job = None
                changed = True
            if usage_job is None and time.monotonic() >= next_usage:
                usage_job = pool.submit(read_usage, HOME)
                next_usage = time.monotonic() + 60
            stamp = (config_error, activity_stamp(include_codex=True), codex.rollout_stamp(), claude_metadata_stamp())
            if changed or stamp != last_stamp or time.monotonic() >= next_full:
                current = frame(remote.data, host, remote.online, config_error or remote.error)
                if usage:
                    current['usage'] = usage
                if weekly is not None:
                    current['weeklyTokens'] = weekly
                last_stamp = stamp
                next_full = time.monotonic() + FULL_REFRESH
                if current != previous:
                    previous = current
                    yield json.dumps(current, separators=(',', ':'))
            time.sleep(QUICK_CHECK)


if __name__ == '__main__':
    for snapshot in snapshots('--once' in sys.argv):
        print(snapshot, flush=True)
