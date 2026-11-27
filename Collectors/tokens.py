"""Rolling token usage. Only timestamps, hashed identities and counters cross hosts."""
import collections
import datetime
import hashlib
import json
import sqlite3
import subprocess
import time
from pathlib import Path

WEEK = 7 * 86400
APPS = ('Codex', 'Claude Code', 'Antigravity', 'OpenCode')
CLAUDE_COUNTS = ('input_tokens', 'cache_creation_input_tokens', 'cache_read_input_tokens', 'output_tokens')


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()[:40]


def timestamp(text):
    return datetime.datetime.fromisoformat(text.replace('Z', '+00:00')).timestamp()


def record(events, key, when, total, cached, since):
    if when >= since and total > 0:
        key = digest(key)
        # A streamed response can appear multiple times with progressively larger counters.
        old = events.get(key)
        if old is None or (total, cached) > (old[1], old[2]):
            events[key] = (when, total, cached)


def transcript(path, app, since):
    events = {}
    claude = app == 'Claude Code'
    marker = b'"usage"' if claude else b'"token_count"'
    previous = cache_before = 0
    with path.open('rb') as stream:
        for line in stream:
            if marker not in line:
                continue
            try:
                row = json.loads(line)
                when = timestamp(row['timestamp'])
                if claude:
                    if row.get('type') != 'assistant' or when < since:
                        continue
                    message = row['message']
                    if message.get('model') == '<synthetic>':
                        continue
                    usage = message['usage']
                    key = message.get('id') or row.get('requestId') or row['uuid']
                    total = sum(usage.get(k) or 0 for k in CLAUDE_COUNTS)
                    cached = usage.get('cache_read_input_tokens') or 0
                    iterations = usage.get('iterations') or []
                    inner = sum(i.get(k) or 0 for i in iterations for k in CLAUDE_COUNTS)
                    if inner > total:
                        total = inner
                        cached = sum(i.get('cache_read_input_tokens') or 0 for i in iterations)
                else:
                    payload = row['payload']
                    if payload.get('type') != 'token_count' or not payload.get('info'):
                        continue
                    usage = payload['info']
                    current = usage['total_token_usage']['total_tokens']
                    current_cache = usage['total_token_usage'].get('cached_input_tokens') or 0
                    last = usage['last_token_usage']
                    if current == previous:
                        continue
                    # A fork's opening cumulative counter includes its parent's history.
                    if previous == 0 or current < previous:
                        total, cached = last['total_tokens'], last.get('cached_input_tokens') or 0
                    else:
                        total, cached = current - previous, max(0, current_cache - cache_before)
                    previous, cache_before = current, current_cache
                    key = f"{row['timestamp']}|{current}|{last['total_tokens']}"
                record(events, key, when, total, cached, since)
            except (ValueError, KeyError, TypeError, AttributeError, OverflowError):
                continue
    return events


def proto(blob):
    """Decode the wire types used in Antigravity's step and generation metadata."""
    result = collections.defaultdict(list)
    pos = 0

    def varint():
        nonlocal pos
        value = 0
        for shift in range(0, 70, 7):
            byte = blob[pos]
            pos += 1
            value |= (byte & 127) << shift
            if byte < 128:
                return value
        raise ValueError('invalid varint')

    while pos < len(blob):
        tag = varint()
        wire = tag & 7
        if wire == 0:
            value = varint()
        else:
            length = varint() if wire == 2 else {1: 8, 5: 4}[wire]
            if length > len(blob) - pos:
                raise ValueError('incomplete protobuf field')
            value = blob[pos:pos + length]
            pos += length
        result[tag >> 3].append(value)
    return result


def child(fields, tag):
    return proto(fields.get(tag, [b''])[-1])


def number(fields, tag):
    return fields.get(tag, [0])[-1]


def proto_time(fields):
    return number(fields, 1) + number(fields, 2) / 1e9


def gravity_tokens(path, since):
    aliases, groups = {}, {}

    def capture(usage, when, rank, fallback):
        amounts = [number(usage, k) for k in (2, 4, 5)]
        amounts.append(max(number(usage, 3), number(usage, 9) + number(usage, 10)))
        if not any(amounts):
            return
        # Step, retry and generation entries can describe the same response with
        # different subsets of its response ID, provider ID and message ID.
        ids = {str(k) + ':' + usage[k][-1].hex() for k in (11, 12, 7) if usage.get(k)}
        if not ids:
            ids = {fallback}
        existing = {aliases[k] for k in ids if k in aliases}
        for key in existing:
            other_ids, other_amounts, other_time, other_rank = groups.pop(key)
            ids.update(other_ids)
            amounts = list(map(max, amounts, other_amounts))
            if other_time and (not when or other_rank > rank):
                when, rank = other_time, other_rank
        key = min(ids)
        groups[key] = ids, amounts, when, rank
        for identity in ids:
            aliases[identity] = key

    uri = path.as_uri() + '?mode=ro'
    if not Path(str(path) + '-wal').exists():
        uri += '&immutable=1'
    db = sqlite3.connect(uri, uri=True, timeout=.3)
    try:
        db.execute('begin')
        for table, column, primary, retries, rank in [('steps', 'metadata', 9, 28, 1),
                                                       ('gen_metadata', 'data', 4, 17, 2)]:
            for idx, blob in db.execute(f'select idx,{column} from {table} where {column} is not null'):
                fields = proto(blob)
                if table == 'steps':
                    when = proto_time(child(fields, 8)) or proto_time(child(fields, 1))
                else:
                    fields = child(fields, 1)
                    when = proto_time(child(child(fields, 9), 4))
                label = f'{table}:{idx}'
                capture(child(fields, primary), when, rank, label)
                for i, retry in enumerate(fields.get(retries, [])):
                    capture(child(proto(retry), 2), when, rank, f'{label}:{i}')
    finally:
        db.close()
    events = {}
    for ids, amounts, when, _ in groups.values():
        key = min(ids, key=lambda k: (not k.startswith('11:'), not k.startswith('12:'), k))
        record(events, path.stem + '|' + key, when, sum(amounts), amounts[2], since)
    return events


def opencode_tokens(path, since):
    uri = path.as_uri() + '?mode=ro'
    if not Path(str(path) + '-wal').exists():
        uri += '&immutable=1'
    db = sqlite3.connect(uri, uri=True, timeout=.3)
    events = {}
    try:
        db.execute('begin')
        tables = {r[0] for r in db.execute("select name from sqlite_master where type='table'")}
        for table in ('message', 'session_message'):
            if table not in tables:
                continue
            role = "type" if table == 'session_message' else "json_extract(data,'$.role')"
            for mid, created, raw in db.execute(f"""select id,time_created,json_extract(data,'$.tokens')
                    from {table} where time_created>=? and {role}='assistant'
                    and json_type(data,'$.tokens')='object'""", (int(since * 1000),)):
                usage = json.loads(raw)
                cache = usage.get('cache') or {}
                cached = cache.get('read') or 0
                parts = [usage.get(k) or 0 for k in ('input', 'output', 'reasoning')] + [cached, cache.get('write') or 0]
                if all(type(n) == int and n >= 0 for n in parts):
                    record(events, mid, created / 1000, sum(parts), cached, since)
    finally:
        db.close()
    return events


def scan(home, end, known):
    files, updates = {}, {}
    partial = False
    sources = [('OpenCode', '.local/share/opencode', 'opencode.db'), ('Codex', '.codex/sessions', '*.jsonl'), ('Codex', '.codex/archived_sessions', '*.jsonl'),
               ('Claude Code', '.claude/projects', '*.jsonl'),
               ('Antigravity', '.gemini/antigravity/conversations', '*.db'),
               ('Antigravity', '.gemini/antigravity-ide/conversations', '*.db')]
    for app, folder, pattern in sources:
        for path in ((home / folder).glob(pattern) if app == 'OpenCode' else (home / folder).rglob(pattern)):
            key = digest(str(path.relative_to(home)))
            try:
                stat = path.stat()
                signature = [stat.st_ino, stat.st_size, stat.st_mtime_ns]
                modified = stat.st_mtime
                wal = Path(str(path) + '-wal')
                if app in ('Antigravity', 'OpenCode') and wal.exists():
                    stat = wal.stat()
                    modified = max(modified, stat.st_mtime)
                    signature.extend([stat.st_ino, stat.st_size, stat.st_mtime_ns])
                if modified < end - WEEK:
                    continue
                files[key] = signature
                if known.get(key) == signature:
                    continue
                if app == 'OpenCode':
                    rows = opencode_tokens(path, end - WEEK)
                elif app == 'Antigravity':
                    rows = gravity_tokens(path, end - WEEK)
                else:
                    rows = transcript(path, app, end - WEEK)
                updates[key] = [app, rows]
            except (OSError, sqlite3.Error, TypeError, ValueError, KeyError, IndexError, OverflowError):
                # Keep the previous contents and retry this file on the next refresh.
                files[key] = known.get(key)
                partial = True
    return dict(files=files, updates=updates, partial=partial)


class TokenHistory:
    def __init__(self):
        self.cache = {}

    def read(self, home, host, end=None):
        end = int(time.time()) if end is None else end
        sources = [None, host] if host else [None]
        self.cache = {key: data for key, data in self.cache.items() if key in sources}
        missing = []
        merged = {app: {} for app in APPS}
        for machine in sources:
            stamps, records = self.cache.get(machine, ({}, {}))
            try:
                if machine:
                    # Send only the read-only collector and opaque file signatures.
                    script = Path(__file__).read_text() + '\nprint(json.dumps(scan(Path.home(), ' + str(end) + ', json.loads(' + repr(json.dumps(stamps)) + ')), separators=(",", ":")))'
                    run = subprocess.run(['/usr/bin/ssh', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
                                          '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes', '-o', 'ConnectTimeout=4',
                                          '--', machine, 'python3', '-'], input=script, text=True,
                                         capture_output=True, timeout=120, check=True)
                    result = json.loads(run.stdout)
                else:
                    result = scan(home, end, stamps)
                stamps = result['files']
                records = {k: v for k, v in records.items() if k in stamps}
                records.update(result['updates'])
                self.cache[machine] = stamps, records
                if result['partial']:
                    missing.append(machine or 'This Mac')
            except (OSError, ValueError, KeyError, subprocess.SubprocessError):
                missing.append(machine or 'This Mac')
            for app, events in records.values():
                target = merged[app]
                for identity, (when, total, cached) in events.items():
                    if end - WEEK <= when < end and 0 <= cached <= total <= 2**63 - 1:
                        target[identity] = max(target.get(identity, (0, 0)), (total, cached))
        totals = {app: sum(v[0] for v in rows.values()) for app, rows in merged.items()}
        return dict(observed=end, totals=totals, cached=sum(v[1] for rows in merged.values() for v in rows.values()),
                    partial=missing)
