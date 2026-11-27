"""Read plan utilization from local apps. Each reader returns measured quota windows."""
import datetime
import http.client
import json
import math
import os
import sqlite3
import subprocess
import time
from pathlib import Path


def timestamp(value):
    if not isinstance(value, str):
        return None
    try:
        return datetime.datetime.fromisoformat(value.replace('Z', '+00:00')).timestamp()
    except (ValueError, OverflowError):
        return None


def window(name, percent, reset=None):
    if type(percent) not in (int, float) or not math.isfinite(percent) or not 0 <= percent <= 100:
        return None
    return dict(name=name, used=percent, reset=reset if reset is not None and math.isfinite(reset) else None)


def codex_usage(home):
    folder = home / '.codex'
    # The thread index covers active chats even if their rollouts began months ago.
    database = folder / 'state_5.sqlite'
    db = sqlite3.connect(database.as_uri() + '?mode=ro', uri=True, timeout=0.25)
    try:
        paths = list(db.execute("select rollout_path from threads where rollout_path != '' "
                                "order by updated_at desc limit 10"))
    finally:
        db.close()
    newest = None
    for (name,) in paths:
        path = Path(name)
        if not (path.is_absolute() and path.is_relative_to(folder) and path.suffix == '.jsonl'):
            continue
        try:
            with path.open('rb') as handle:
                start = max(0, path.stat().st_size - 768 * 1024)
                handle.seek(start)
                if start:
                    handle.readline(768 * 1024)
                lines = handle.read(768 * 1024).splitlines()
        except OSError:
            continue
        for line in reversed(lines):
            if b'"rate_limits"' not in line or b'"token_count"' not in line:
                continue
            try:
                event = json.loads(line)
            except (ValueError, UnicodeDecodeError):
                continue
            payload = event.get('payload') if isinstance(event, dict) else None
            if not isinstance(payload, dict) or payload.get('type') != 'token_count':
                continue
            limits = payload.get('rate_limits')
            if not isinstance(limits, dict) or limits.get('limit_id') not in (None, 'codex'):
                continue
            observed = timestamp(event.get('timestamp'))
            if not observed:
                continue
            if newest and newest['observed'] >= observed:
                break
            windows = []
            for key in ('primary', 'secondary'):
                entry = limits.get(key)
                if not isinstance(entry, dict):
                    continue
                minutes = entry.get('window_minutes')
                label = {300: '5 hours', 10080: 'Weekly'}.get(minutes) if isinstance(minutes, int) else None
                if not label:
                    label = f'{minutes} minutes' if isinstance(minutes, int) else key.capitalize()
                reset = entry.get('resets_at')
                item = window(label, entry.get('used_percent'), reset if type(reset) in (int, float) else None)
                if item:
                    windows.append(item)
            if windows:
                newest = dict(observed=observed, windows=windows)
                break
    return newest


def claude_usage(home):
    path = home / 'Library/Application Support/Claude/plan-usage-history.json'
    history = json.loads(path.read_bytes())
    samples = [row for row in history['samples'] if isinstance(row, dict)
               and type(row.get('t')) in (int, float) and 0 < row['t'] < 253402300800000
               and isinstance(row.get('u'), dict)]
    if not samples:
        return None
    sample = max(samples, key=lambda row: row['t'])
    labels = {'fh': '5 hours', 'sd': 'Weekly', 'so': 'Weekly · Opus', 'sn': 'Weekly · Sonnet',
              'oa': 'Weekly · OAuth apps', 'cw': 'Weekly · Cowork'}
    windows = [window(label, sample['u'].get(key)) for key, label in labels.items()]
    return dict(observed=sample['t'] / 1000, windows=[value for value in windows if value])


def gravity_windows(data):
    windows = []
    for group in data.get('response', {}).get('groups', []):
        for bucket in group.get('buckets', []):
            fraction = bucket.get('remainingFraction')
            if type(fraction) not in (int, float):
                continue
            period = bucket.get('window')
            label = {'5h': '5 hours', 'weekly': 'Weekly', '7d': 'Weekly'}.get(period, period or 'Limit')
            name = group.get('displayName') or 'Models'
            entry = window(name + ' · ' + label, (1 - fraction) * 100, timestamp(bucket.get('resetTime')))
            if entry:
                entry['period'] = period
                windows.append(entry)
    return windows


def gravity_usage(home):
    folder = home / '.gemini/antigravity/daemon'
    for registration in sorted(folder.glob('hub_*.json'), key=lambda f: f.stat().st_mtime, reverse=True):
        try:
            hub = json.loads(registration.read_bytes())
            pid, port, token = hub['pid'], hub['httpPort'], hub['csrfToken']
            if type(pid) != int or pid <= 0 or type(port) != int or not 1 <= port <= 65535 or not isinstance(token, str):
                continue
            owner = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'uid=', '-o', 'comm='],
                                   capture_output=True, text=True, timeout=1).stdout.strip().split(maxsplit=1)
            if len(owner) != 2 or owner[0] != str(os.getuid()) or not owner[1].endswith(
                    '/Antigravity.app/Contents/Resources/bin/language_server'):
                continue
            connection = http.client.HTTPConnection('127.0.0.1', port, timeout=2)
            try:
                connection.request('POST', '/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary',
                                   '{}', {'Content-Type': 'application/json', 'Connect-Protocol-Version': '1',
                                          'X-Codeium-Csrf-Token': token})
                response = connection.getresponse()
                if response.status == 200:
                    windows = gravity_windows(json.loads(response.read(256 * 1024)))
                    if windows:
                        return dict(observed=time.time(), windows=windows)
            finally:
                connection.close()
        except (KeyError, ValueError, OSError, TypeError, AttributeError, http.client.HTTPException, subprocess.SubprocessError):
            continue
    return None


def opencode_usage(home):
    cli = Path('/Applications/OpenCode.app/Contents/Resources/opencode-cli')
    if not (home / '.local/share/opencode/opencode.db').is_file() or not cli.is_file():
        return None
    try:
        result = subprocess.run([str(cli), 'api', 'GET', '/api/experimental/usage/limits'],
                                capture_output=True, timeout=8, check=True)
        data = json.loads(result.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    payload = data.get('data', data) if isinstance(data, dict) else None
    if not isinstance(payload, dict):
        return None
    windows = []
    for key, meter in (payload.get('go') or {}).items():
        if isinstance(meter, dict):
            stamp = meter.get('resetsAt')
            item = window({'rolling': 'Rolling', 'weekly': 'Weekly', 'monthly': 'Monthly'}.get(key,key),
                          meter.get('percent'), stamp / 1000 if type(stamp) in (float,int) else None)
            if item:
                windows.append(item)
    for budget in payload.get('budgets') or []:
        limit, spent = budget.get('limit'), budget.get('spent')
        if type(limit) in (int,float) and limit > 0 and type(spent) in (int,float) and spent >= 0:
            item = window('Monthly budget', min(100, 100 * spent / limit))
            if item:
                windows.append(item)
    return dict(observed=time.time(), windows=windows)


def read_usage(home):
    readings = {}
    for name, reader in [('Codex', codex_usage), ('Claude Code', claude_usage), ('Antigravity', gravity_usage), ('OpenCode', opencode_usage)]:
        try:
            sample = reader(home)
            if sample and sample['windows']:
                readings[name] = sample
        except (KeyError, ValueError, TypeError, AttributeError, OSError, sqlite3.Error):
            continue
    return readings
