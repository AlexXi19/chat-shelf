import json
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Collectors'))
import usage


class UsageTests(unittest.TestCase):
    def test_newest_codex_measurement_across_threads(self):
        with tempfile.TemporaryDirectory() as path:
            home = Path(path)
            folder = home / '.codex'
            folder.mkdir()
            with sqlite3.connect(folder / 'state_5.sqlite') as db:
                db.execute('create table threads (rollout_path text, updated_at int)')
                for index, percent in enumerate([32, 45]):
                    rollout = folder / f'thread-{index}.jsonl'
                    limits = {'limit_id': 'codex', 'primary': {'used_percent': percent, 'window_minutes': 10080}}
                    event = {'timestamp': f'2026-01-0{1 + index}T10:00:00Z',
                             'payload': {'type': 'token_count', 'rate_limits': limits}}
                    rollout.write_text(json.dumps(event) + '\n{partial')
                    db.execute('insert into threads values (?, ?)', (str(rollout), 2 - index))
            self.assertEqual(usage.read_usage(home)['Codex']['windows'], [usage.window('Weekly', 45)])

    def test_claude_uses_last_sample_without_mixing_accounts_or_spend(self):
        with tempfile.TemporaryDirectory() as path:
            home = Path(path)
            folder = home / 'Library/Application Support/Claude'
            folder.mkdir(parents=True)
            history = {'samples': [{'t': 2000, 'org': 'two', 'u': {'sd': 0, 'xu': 99}},
                                   {'t': 1000, 'org': 'one', 'u': {'fh': 90}}]}
            (folder / 'plan-usage-history.json').write_text(json.dumps(history))
            self.assertEqual(usage.read_usage(home), {'Claude Code': {
                'observed': 2, 'windows': [usage.window('Weekly', 0)]}})

    def test_gravity_converts_remaining_and_skips_unreported_buckets(self):
        buckets = [{'window': '5h', 'remainingFraction': 0},
                   {'window': 'weekly', 'remainingFraction': .75}, {'window': 'weekly'}]
        measured = usage.gravity_windows({'response': {'groups': [{'displayName': 'Gemini', 'buckets': buckets}]}})
        self.assertEqual(measured, [dict(usage.window('Gemini · 5 hours', 100), period='5h'),
                                    dict(usage.window('Gemini · Weekly', 25), period='weekly')])
