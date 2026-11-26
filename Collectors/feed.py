import json
import re
import sqlite3
import subprocess
import sys
import time
from pathlib import Path
from remote import registrations, gravity

HOME = Path.home()
REMOTE = Path(__file__).with_name('remote.py')
metadata = {}
cached_host = None
cached_remote = None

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

def codex():
    folder = HOME/'.codex'
    if not (folder/'state_5.sqlite').exists():
        return []
    db = sqlite3.connect((folder/'state_5.sqlite').as_uri()+'?mode=ro', uri=True)
    try:
        db.execute('attach database ? as hist', ((folder/'thread_history_1.sqlite').as_uri()+'?mode=ro',))
        rows = db.execute("""select t.id,coalesce(nullif(t.name,''),t.title),coalesce(p.name,t.cwd),
            max(coalesce(h.completed_at,0),coalesce(h.started_at,0),t.created_at),
            h.status, nullif(r.first_unread_turn,'') is not null,
            t.project_id,h.started_at,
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
        labels = {'completed':'Turn complete','failed':'Failed','interrupted':'Interrupted','inProgress':'Working'}
        return [dict(app='Codex',key=sid,title=title or 'Untitled chat',project=('Recents' if folder and Path(folder).parent.parent == HOME/'Documents/Codex' else folder or 'Codex'),
                     projectKey=project_id or ('__unfiled' if folder and Path(folder).parent.parent == HOME/'Documents/Codex' else folder),
                     workingSince=started if status=='inProgress' else None,preview=excerpt(message),time=when or 0,unread=bool(unread),status=('Last known working' if status=='inProgress' and time.time()-(when or 0)>86400 else labels.get(status,'Unknown'))) for sid,title,folder,when,status,unread,project_id,started,message in rows]
    finally:
        db.close()

def claude(remote, online, ssh_host):
    root = HOME/'Library/Application Support/Claude/claude-code-sessions'
    if not root.is_dir():
        return []
    local = registrations()
    reader = Path(__file__).with_name('ClaudeReceipts')
    try:
        unread_ids = set(json.loads(subprocess.check_output([str(reader)], timeout=3, stderr=subprocess.DEVNULL)))
    except (ValueError, OSError, subprocess.SubprocessError):
        unread_ids = set()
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
                               projectHost=host,isFork=bool(d['forkedFromSessionId'] or d['forkedAtMessageUuid']),
                               requestText=live.get('request') if live.get('attention') else None,workingSince=live.get('since') if status=='Working' else None,
                               preview=excerpt((d['postTurnSummary'] or {}).get('status_detail')) if isinstance(d['postTurnSummary'],dict) else '',
                               previewKind='Last turn summary', unread=d['sessionId'] in unread_ids,status=status))
        except (OSError, ValueError, TypeError, AttributeError):
            continue
    return result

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


def remote_snapshot(host):
    command = ['/usr/bin/ssh', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
               '-o', 'ClearAllForwardings=yes', '-o', 'ForwardAgent=no', '-o', 'ConnectTimeout=4',
               '--', host, 'python3', '-']
    response = subprocess.run(command, input=REMOTE.read_bytes(), capture_output=True,
                              check=True, timeout=9)
    snapshot = json.loads(response.stdout)
    if not isinstance(snapshot, dict) or not isinstance(snapshot.get('claude'), dict):
        raise ValueError('Invalid remote registration list')
    messages = snapshot.get('gravity')
    if not isinstance(messages, list) or not all(
            isinstance(row, dict) and all(isinstance(row.get(k), str) for k in ('key', 'title', 'project', 'status'))
            and isinstance(row.get('time'), (int, float)) for row in messages):
        raise ValueError('Invalid remote conversation list')
    return snapshot


def frame():
    global cached_host, cached_remote
    errors = []
    try:
        host = configured_host()
    except (OSError, ValueError):
        errors.append('Check Chat Shelf config.json')
        host = None
    if cached_host != host:
        cached_host, cached_remote = host, None
    online = False
    if host:
        try:
            cached_remote = remote_snapshot(host)
            online = True
        except (OSError, ValueError, subprocess.SubprocessError):
            errors.append(host + ' offline')
    remote = cached_remote or {'claude': {}, 'gravity': []}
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
    return {'rows':rows,'notice':' · '.join(errors)}

if __name__=='__main__':
    while True:
        print(json.dumps(frame(),separators=(',',':')),flush=True)
        if '--once' in sys.argv:break
        time.sleep(6)
