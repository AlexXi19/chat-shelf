import json
import sqlite3
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Collectors'))
import remote
import tokens
import usage


class OpenCodeTests(unittest.TestCase):
    def test_migrated_usage_once_and_visible_sessions(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            folder = home / '.local/share/opencode'
            folder.mkdir(parents=True)
            now = int(time.time() * 1000)
            base = 'id text,directory text,title text,time_updated integer,time_archived integer,parent_id text'
            usage_data = {'role': 'assistant', 'tokens': {'input': 4, 'output': 6, 'reasoning': 3, 'cache': {'read': 12, 'write': 2}}}
            with sqlite3.connect(folder / 'opencode.db') as db:
                db.execute(f'create table session ({base})')
                db.execute(f'create table session_v2 ({base}, time_busy integer,time_idle integer,time_viewed integer,idle_outcome text)')
                db.execute('create table message (id text,session_id text,time_created integer,data text)')
                db.execute('create table session_message (id text,session_id text,time_created integer,data text,type text,seq integer)')
                db.execute('create table session_part (message_id text,type text,ordinal integer,data text)')
                db.execute('insert into session values (?,?,?,?,?,?)', ('ses_one','/demo','Old',now-500,None,None))
                db.execute('insert into session_v2 values (?,?,?,?,?,?,?,?,?,?)', ('ses_one','/demo','Recent',now,None,None,now-1000,now,now-500,'succeeded'))
                db.execute('insert into session_v2 values (?,?,?,?,?,?,?,?,?,?)', ('ses_two','/demo','Active',now,None,None,now,None,None,None))
                for sid, parent, archived in [('ses_archived', None, now), ('ses_child', 'ses_one', None)]:
                    db.execute('insert into session_v2 values (?,?,?,?,?,?,?,?,?,?)',(sid,'/demo','Other',now,archived,parent,None,None,None,None))
                event = ('msg_1','ses_one',now-100,json.dumps(usage_data))
                db.execute('insert into message values (?,?,?,?)', event)
                db.execute('insert into session_message values (?,?,?,?,?,?)', (*event,'assistant',1))
                db.execute('insert into session_part values (?,?,?,?)', ('msg_1','text',1,'{"text":"Ready to review"}'))
                rows, _ = remote.read_opencode_sessions(db)
                self.assertEqual([(r['title'],r['status']) for r in rows], [('Recent','Idle'),('Active','Working')])
                self.assertTrue(rows[0]['unread'])
                self.assertEqual(rows[0]['preview'], 'Ready to review')
            result = tokens.TokenHistory().read(home, None, now//1000+1)
            self.assertEqual(result['totals']['OpenCode'], 27)
            self.assertEqual(result['cached'], 12)

    def test_quota_uses_reported_windows(self):
        response = type('Result', (), {'stdout': json.dumps({'data': {
            'go': {'weekly': {'percent': 17, 'resetsAt': 1234000}},
            'budgets': [{'limit': 100, 'spent': 30}]}})})()
        with patch.object(Path, 'is_file', return_value=True), patch.object(usage.subprocess, 'run', return_value=response):
            self.assertEqual(usage.opencode_usage(Path('/test'))['windows'], [
                usage.window('Weekly', 17, 1234), usage.window('Monthly budget', 30)])
