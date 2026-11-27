"""Read current turn events when the Codex desktop history index is behind."""
import datetime
import json
import os
import re


# Seek directly to the latest task start on first use, including in large resumed chats.
START = re.compile(rb'^(?:\{[^\n]{0,160}"event_msg"[^\n]{0,80}"task_started")', re.MULTILINE)


def latest_start(stream, size):
    stop = size
    overlap = b''
    while stop:
        start = max(0, stop - 65536)
        stream.seek(start)
        block = stream.read(stop - start)
        matches = list(START.finditer(block + overlap))
        for match in reversed(matches):
            if match.start() >= len(block):
                continue
            if start and match.start() == 0:
                stream.seek(start - 1)
                if stream.read(1) != b'\n':
                    continue
            return start + match.start()
        overlap = block[:256]
        stop = start
    return 0


class LiveTurn:
    def __init__(self):
        self.file = self.stamp = self.turn = None
        self.offset = 0

    def read(self, path, stamp):
        if stamp is None:
            self.__init__()
            return None
        if stamp == self.stamp:
            return self.turn
        try:
            with open(path, 'rb') as stream:
                stat = os.fstat(stream.fileno())
                identity = (stat.st_dev, stat.st_ino)
                if self.file != identity or stat.st_size < self.offset:
                    self.turn = None
                    self.offset = latest_start(stream, stat.st_size)
                self.file = identity
                stream.seek(self.offset)
                for line in stream:
                    if not line.endswith(b'\n'):
                        break
                    self.offset += len(line)
                    if b'"event_msg"' not in line[:180]:
                        continue
                    try:
                        event = json.loads(line)
                        if event.get('type') == 'event_msg':
                            self.apply(event['payload'], event['timestamp'])
                    except (ValueError, KeyError, TypeError, AttributeError, OverflowError):
                        continue
            self.stamp = stamp
            return self.turn
        except OSError:
            return None

    def apply(self, payload, timestamp):
        kind = payload.get('type')
        states = {'task_started': 'Working', 'task_complete': 'Turn complete',
                  'turn_aborted': 'Interrupted', 'task_failed': 'Failed'}
        if kind not in states and kind != 'item_completed':
            return
        when = datetime.datetime.fromisoformat(timestamp.replace('Z', '+00:00')).timestamp()
        tid = payload.get('turn_id')
        if kind == 'task_started' and tid:
            self.turn = dict(id=tid, start=when, time=when, status='Working', preview='')
        turn = self.turn
        if not turn or tid != turn['id'] or turn['status'] != 'Working':
            return
        turn['time'] = max(turn['time'], when)
        if kind in states:
            turn['status'] = states[kind]
            if isinstance(payload.get('last_agent_message'), str):
                turn['preview'] = payload['last_agent_message'][:1800]
        else:
            item = payload.get('item') or {}
            if item.get('type') in ('AgentMessage', 'UserMessage'):
                for part in item.get('content') or []:
                    if isinstance(part, dict) and isinstance(part.get('text'), str) and part['text'].strip():
                        turn['preview'] = part['text'][:1800]
                        break
