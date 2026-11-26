import datetime
import json
import os
import sqlite3
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Collectors'))
import feed
import remote


class FeedTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.addCleanup(feed.codex.close)
        for context in (patch.object(feed, 'HOME', self.home),
                        patch.object(Path, 'home', return_value=self.home),
                        patch.object(feed, 'cached_remote', None),
                        patch.object(feed, 'cached_host', None)):
            context.start()
            self.addCleanup(context.stop)
        self.config = self.home / 'Library/Application Support/Chat Shelf/config.json'
        self.config.parent.mkdir(parents=True)

    def test_empty_home_and_invalid_config_never_connect(self):
        with patch.object(feed.subprocess, 'run') as run:
            self.assertEqual(feed.frame(), {'rows': [], 'notice': ''})
            self.config.write_text('{"ssh_host":"-invalid"}')
            self.assertIn('config.json', feed.frame()['notice'])
            run.assert_not_called()

    def test_remote_disconnect_and_host_change(self):
        row = dict(key='example', title='Example', project='Test', time=1, status='Working')
        payload = json.dumps({'gravity': [row], 'claude': {}}).encode()
        self.config.write_text('{"ssh_host":"example-host"}')
        with patch.object(feed.subprocess, 'run') as run:
            run.return_value.stdout = payload
            self.assertEqual(feed.frame()['rows'][0]['status'], 'Working')
            self.assertEqual(run.call_args.args[0][-3:], ['example-host', 'python3', '-'])
            run.side_effect = OSError()
            snap = feed.frame()
            self.assertIn('offline', snap['notice'])
            self.assertEqual(snap['rows'][0]['status'], 'Offline')
            self.config.write_text('{"ssh_host":"another-host"}')
            self.assertEqual(feed.frame()['rows'], [])
            self.config.unlink()
            self.assertEqual(feed.frame(), {'rows': [], 'notice': ''})

    def test_claude_uses_message_time_and_unresolved_request(self):
        session = str(uuid.uuid4())
        root = self.home / 'Library/Application Support/Claude/claude-code-sessions'
        root.mkdir(parents=True)
        (root / 'local_bad.json').write_text('[]')
        (root / 'local_test.json').write_text(json.dumps({
            'sessionId': 'test', 'cliSessionId': session, 'title': 'Test',
            'createdAt': 1000, 'latestUserFrameAt': 2000, 'forkedFromSessionId': 'parent'}))
        registry = self.home / '.claude/sessions'
        registry.mkdir(parents=True)
        stamp = datetime.datetime.now(datetime.timezone.utc)
        registration = {'pid': os.getpid(), 'sessionId': session, 'cwd': '/example',
                        'status': 'waiting', 'waitingFor': 'input needed',
                        'statusUpdatedAt': stamp.timestamp() * 1000}
        (registry / 'active.json').write_text(json.dumps(registration))
        transcript = self.home / '.claude/projects/-example' / (session + '.jsonl')
        transcript.parent.mkdir(parents=True)
        transcript.write_text(json.dumps({
            'type': 'assistant', 'sessionId': session, 'timestamp': stamp.isoformat(),
            'message': {'content': [{'type': 'tool_use', 'name': 'AskUserQuestion',
                                     'input': {'questions': [{'question': 'Which file?'}]}}]}
        }) + '\n')
        (self.home / 'Library/Application Support/Claude/Local Storage/leveldb').mkdir(parents=True)
        with patch.object(feed.subprocess, 'check_output', return_value=b'["test"]'):
            row, = feed.frame()['rows']
        self.assertEqual((row['time'], row['requestText'], row['status']), (2, 'Which file?', 'Needs input'))
        self.assertTrue(row['isFork'] and row['unread'])
        with transcript.open('a') as stream:
            stream.write(json.dumps({'type': 'user', 'sessionId': session}) + '\n')
        self.assertIsNone(remote.registrations()[session]['request'])

    def test_antigravity_skips_bad_row_and_respects_timezone(self):
        folder = self.home / '.gemini/antigravity'
        folder.mkdir(parents=True)
        db = sqlite3.connect(folder / 'conversation_summaries.db')
        self.addCleanup(db.close)
        db.execute('create table conversation_summaries (conversation_id,title,workspace_uris,'
                   'project_id,last_modified_time,status,not_fully_idle,killed,preview,nesting_depth)')
        session = str(uuid.uuid4())
        values = (session, 'Example', '["file:///example"]', 'project')
        for stamp in ('invalid', '2025-01-02T03:04:05.123456789+02:00'):
            db.execute('insert into conversation_summaries values (?,?,?,?,?,?,?,?,?,?)',
                       values + (stamp, 'CASCADE_RUN_STATUS_IDLE', 0, 0, 'A preview', 0))
        db.commit()
        (folder / 'annotations').mkdir()
        (folder / 'annotations' / (session + '.pbtxt')).write_text('marked_as_unread: true')
        row, = feed.frame()['rows']
        self.assertEqual((row['preview'], row['host'], row['unread']), ('A preview', 'local', True))
        self.assertAlmostEqual(row['time'], datetime.datetime.fromisoformat(
            '2025-01-02T01:04:05.123456+00:00').timestamp())

    def test_codex_reads_latest_turn_and_native_unread(self):
        folder = self.home / '.codex'
        folder.mkdir()
        state = sqlite3.connect(folder / 'state_5.sqlite')
        self.addCleanup(state.close)
        state.executescript("""
            pragma journal_mode=wal;
            create table threads(id, name, title, cwd, created_at, project_id, archived, thread_source, source);
            create table projects(id, name);
            create table thread_read_receipts(thread_id, first_unread_turn);
            insert into threads values('thread','','Example','/example',100,'p',0,'user','cli');
            insert into projects values('p','Workspace');
            insert into thread_read_receipts values('thread','turn');
        """)
        history = sqlite3.connect(folder / 'thread_history_1.sqlite')
        self.addCleanup(history.close)
        history.executescript("""
            pragma journal_mode=wal;
            create table thread_turns(thread_id,turn_id,completed_at,started_at,status,rollout_ordinal);
            create table thread_items(thread_id,turn_id,item_type,item_json,rollout_ordinal);
            insert into thread_turns values('thread','turn',120,110,'completed',1);
            insert into thread_items values('thread','turn','agentMessage','{"text":"Example reply"}',1);
        """)
        row, = feed.frame()['rows']
        self.assertEqual((row['time'], row['status'], row['unread'], row['preview']),
                         (120, 'Turn complete', True, 'Example reply'))

        with patch.object(feed, 'read_codex_rows', wraps=feed.read_codex_rows) as query:
            self.assertEqual(feed.codex(), [row])
            query.assert_not_called()
            state.execute("update thread_read_receipts set first_unread_turn=''")
            state.commit()
            self.assertFalse(feed.codex()[0]['unread'])
            started = feed.time.time()
            history.execute("update thread_turns set status='inProgress', started_at=?, completed_at=null",
                            (started,))
            history.commit()
            self.assertEqual(feed.codex()[0]['status'], 'Working')
            with patch.object(feed.time, 'time', return_value=started + 86401):
                self.assertEqual(feed.codex()[0]['status'], 'Last known working')
            self.assertEqual(query.call_count, 3)

        # Replacing the database at the same path must drop the connection to the old inode.
        replacement = folder/'replacement.sqlite'
        with sqlite3.connect(replacement) as db:
            state.backup(db)
            db.execute("update threads set title='Replacement'")
        db.close()
        state.execute('pragma wal_checkpoint(truncate)').fetchall()
        state.close()
        replacement.replace(folder/'state_5.sqlite')
        self.assertEqual(feed.codex()[0]['title'], 'Replacement')

    def test_receipts_follow_log_writes_compaction_and_recovery(self):
        folder = self.home/'Library/Application Support/Claude/Local Storage/leveldb'
        folder.mkdir(parents=True)
        journal = folder/'000003.log'
        journal.write_bytes(b'a')
        read = feed.ClaudeReceipts()
        with patch.object(feed.subprocess, 'check_output',
                          side_effect=[b'["a"]', b'[]', OSError(), b'["b"]']) as helper:
            self.assertEqual(read(), {'a'})
            self.assertEqual(read(), {'a'})
            helper.assert_called_once()
            journal.write_bytes(b'ab')
            self.assertEqual(read(), set())
            journal.rename(folder/'000004.ldb')
            self.assertEqual(read(), set())
            self.assertEqual(read(), {'b'})
            self.assertEqual(helper.call_count, 4)

    def test_stream_skips_duplicates_and_delivers_empty_list_and_notices(self):
        empty = {'rows': [], 'notice': ''}
        working = {'rows': [{'status': 'Working'}], 'notice': ''}
        offline = {'rows': [], 'notice': 'offline'}
        with patch.object(feed, 'frame', side_effect=[empty, empty, working, working, offline, empty]), \
                patch.object(feed.time, 'sleep'):
            snapshots = feed.snapshots()
            self.assertEqual([json.loads(next(snapshots)) for _ in range(4)],
                             [empty, working, offline, empty])
