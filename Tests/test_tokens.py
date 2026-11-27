import datetime
import json
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Collectors'))
import tokens


class TokenTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.end = 1_700_000_000
        self.tracker = tokens.TokenHistory()

    def write(self, root, events):
        path = self.home / root / 'session.jsonl'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(''.join(json.dumps(e) + '\n' for e in events))

    def at(self, when):
        return datetime.datetime.fromtimestamp(when, datetime.timezone.utc).isoformat()

    def test_window_rolls_even_when_files_stay_unchanged(self):
        start = self.end - tokens.WEEK
        usage = {'iterations': [{'input_tokens': 5, 'cache_read_input_tokens': 9, 'output_tokens': 3}]}
        entry = {'timestamp': self.at(start), 'type': 'assistant', 'message': {'id': 'm', 'usage': usage}}
        self.write('.claude/projects', [entry, entry])
        first = self.tracker.read(self.home, None, self.end)
        self.assertEqual(first['totals']['Claude Code'], 17)
        self.assertEqual(first['cached'], 9)
        with patch.object(tokens, 'transcript', side_effect=AssertionError('Unchanged file was reopened')):
            self.assertEqual(self.tracker.read(self.home, None, self.end + 1)['totals']['Claude Code'], 0)

    def test_fork_skips_inherited_usage_and_duplicate_counters(self):
        def snapshot(when, cumulative, last):
            info = {'last_token_usage': {'total_tokens': last},
                    'total_token_usage': {'total_tokens': cumulative}}
            return {'timestamp': self.at(when), 'payload': {'type': 'token_count', 'info': info}}
        self.write('.codex/sessions', [snapshot(self.end-4, 9000, 40), snapshot(self.end-3, 9000, 40),
                                      snapshot(self.end-2, 9045, 45)])
        self.assertEqual(self.tracker.read(self.home, None, self.end)['totals']['Codex'], 85)

    def test_remote_mirrors_and_disconnect(self):
        usage = {'input_tokens': 4, 'cache_read_input_tokens': 5}
        self.write('.claude/projects', [{'type': 'assistant', 'timestamp': self.at(self.end-2),
                     'message': {'id': 'same', 'usage': usage}}])
        remote = {'files': {'a': [1]}, 'partial': False, 'updates': {'a': ['Claude Code', {
            tokens.digest('same'): [self.end-2, 9, 5], tokens.digest('remote'): [self.end-1, 8, 1]}]}}
        with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, json.dumps(remote))):
            combined = self.tracker.read(self.home, 'test-host', self.end)
        self.assertEqual((combined['totals']['Claude Code'], combined['cached']), (17, 6))
        with patch.object(subprocess, 'run', side_effect=OSError()):
            offline = self.tracker.read(self.home, 'test-host', self.end + 30)
        self.assertEqual(offline['totals'], combined['totals'])
        self.assertEqual(offline['partial'], ['test-host'])
        self.assertEqual(self.tracker.read(self.home, None, self.end)['totals']['Claude Code'], 9)

    def test_gravity_counts_one_response_across_step_and_generation(self):
        def varint(value):
            result = bytearray()
            while value >= 128:
                result.append((value & 127) | 128)
                value >>= 7
            result.append(value)
            return bytes(result)

        def field(key, value):
            if isinstance(value, int):
                return varint(key << 3) + varint(value)
            return varint((key << 3) | 2) + varint(len(value)) + value

        path = self.home / '.gemini/antigravity/conversations/demo.db'
        path.parent.mkdir(parents=True)
        usage = field(2, 10) + field(4, 3) + field(5, 16) + field(9, 5) + field(10, 4) + field(11, b'same')
        stamp = field(1, self.end - 2)
        step = field(1, stamp) + field(9, usage)
        generation = field(1, field(4, usage) + field(9, field(4, stamp)))
        with sqlite3.connect(path) as db:
            db.execute('create table steps(idx integer, metadata blob)')
            db.execute('create table gen_metadata(idx integer, data blob)')
            db.execute('insert into steps values(0, ?)', (step,))
            db.execute('insert into gen_metadata values(3, ?)', (generation,))
        result = self.tracker.read(self.home, None, self.end)
        self.assertEqual(result['totals']['Antigravity'], 38)
        self.assertEqual(result['cached'], 16)
