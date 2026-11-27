import datetime
import json
import os
import select
import subprocess
import sqlite3
import sys
import tempfile
import unittest
import uuid
from concurrent.futures import Future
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
                        patch.object(Path, 'home', return_value=self.home)):
            context.start()
            self.addCleanup(context.stop)
        self.config = self.home / 'Library/Application Support/Chat Shelf/config.json'
        self.config.parent.mkdir(parents=True)

    def once(self):
        return json.loads(next(feed.snapshots(once=True)))

    def test_empty_home_and_invalid_config_never_connect(self):
        with patch.object(feed.subprocess, 'run') as run:
            snapshot = self.once()
            self.assertEqual(sum(snapshot.pop('weeklyTokens')['totals'].values()), 0)
            self.assertEqual(snapshot, {'rows': [], 'notice': '', 'projects': []})
            self.config.write_text('{"ssh_host":"-invalid"}')
            self.assertIn('config.json', self.once()['notice'])
            run.assert_not_called()

    def test_projects_without_chats_are_scoped_to_their_machine(self):
        catalog = self.home/'.gemini/config/projects'
        catalog.mkdir(parents=True)
        project = dict(id=str(uuid.uuid4()), name="demo")
        (catalog/'demo.json').write_text(json.dumps(project))
        (catalog/'broken.json').write_text('{broken')
        entry = dict(key=project['id'], name='demo')
        snap = feed.frame(dict(gravity=[], claude={}, projects=[entry]), 'dev', True)
        self.assertEqual(snap['rows'], [])
        self.assertEqual(snap['projects'], [entry, dict(entry, host='dev')])

    def test_codex_ssh_catalog_is_independent_of_local_chat_history(self):
        directory = self.home/'.codex'
        directory.mkdir()
        db = sqlite3.connect(directory/'.codex-global-state.sqlite')
        db.execute("create table settings(scope, key, value)")
        entry = dict(id='one', label='demo', remotePath='/srv/demo', hostId='remote-ssh-discovered:build-box')
        db.execute("insert into settings values('global','remote-projects',?)", (json.dumps([entry, {}, None]),))
        db.commit()
        db.close()
        self.assertEqual(feed.frame()['projects'], [dict(key='one', name='demo', host='build-box', path='/srv/demo', source='Codex')])

    def test_remote_disconnect_and_host_change(self):
        row = dict(key='example', title='Example', project='Test', time=1, status='Working')
        payload = json.dumps({'gravity': [row], 'claude': {}}).encode()
        self.config.write_text('{"ssh_host":"example-host"}')
        with patch.object(feed.subprocess, 'run') as run:
            run.return_value.stdout = payload
            self.assertEqual(self.once()['rows'][0]['status'], 'Working')
            self.assertEqual(run.call_args.args[0][-3:], ['example-host', 'python3', '-'])
            run.side_effect = OSError()
            snap = self.once()
            self.assertIn('offline', snap['notice'])
            self.assertEqual(snap['rows'], [])
            self.config.write_text('{"ssh_host":"another-host"}')
            self.assertEqual(self.once()['rows'], [])
            self.config.unlink()
            snapshot = self.once()
            self.assertEqual(sum(snapshot.pop('weeklyTokens')['totals'].values()), 0)
            self.assertEqual(snapshot, {'rows': [], 'notice': '', 'projects': []})

    def test_slow_remote_does_not_block_local_or_publish_previous_host(self):
        from unittest.mock import Mock
        pool = Mock()
        first, second = Future(), Future()
        pool.submit.side_effect = [first, second]
        state = feed.RemoteFeed()
        self.assertTrue(state.update('host-a', pool))
        self.assertFalse(state.update('host-a', pool))
        self.assertTrue(state.update('host-b', pool))
        first.set_result({'claude': {}, 'gravity': [], 'token': 'a' * 64})
        state.update('host-b', pool)
        self.assertFalse(state.online)
        self.assertNotIn('token', state.data)
        pool.submit.return_value = Future()
        pool.submit.side_effect = None
        payload = {'claude': {}, 'gravity': [], 'token': 'b' * 64}
        second.set_result(payload)
        self.assertTrue(state.update('host-b', pool))
        pool.submit.assert_called_with(feed.remote_snapshot, 'host-b', 'b' * 64)
        self.assertTrue(state.online)
        state.future.set_exception(OSError())
        self.assertTrue(state.update('host-b', pool))
        self.assertFalse(state.online)
        self.assertEqual(state.data, payload)
        self.assertIn('offline', state.error)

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

    def test_fast_stream_detects_local_working_and_idle(self):
        root = self.home/'Library/Application Support/Claude/claude-code-sessions'
        root.mkdir(parents=True)
        (root/'local_example.json').write_text(json.dumps({'sessionId': 'example'}))
        registry = self.home/'.claude/sessions'
        registry.mkdir(parents=True)
        entry = registry/'example.json'
        def write_status(status):
            entry.write_text(json.dumps({'sessionId': 'example', 'pid': os.getpid(), 'status': status}))
        write_status('idle')
        process = subprocess.Popen([sys.executable, '-B', feed.__file__], stdout=subprocess.PIPE,
                                   env=dict(os.environ, HOME=str(self.home)))
        try:
            for original, expected in [('idle', 'Idle'), ('busy', 'Working'), ('idle', 'Idle')]:
                write_status(original)
                self.assertTrue(select.select([process.stdout], [], [], 3)[0], 'Status update timed out')
                snapshot = json.loads(process.stdout.readline())
                self.assertEqual(snapshot['rows'][0]['status'], expected)
            # Desktop can record a follow-up message without changing the registration.
            (root/'local_example.json').write_text(json.dumps({'sessionId': 'example', 'latestUserFrameAt': 4500}))
            self.assertTrue(select.select([process.stdout], [], [], 3)[0], 'Desktop message update timed out')
            self.assertEqual(json.loads(process.stdout.readline())['rows'][0]['time'], 4.5)
        finally:
            process.terminate()
            process.wait(timeout=3)
            process.stdout.close()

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

    def test_codex_pending_question_matches_native_answers_by_id(self):
        db = sqlite3.connect(':memory:')
        self.addCleanup(db.close)
        db.execute("attach ':memory:' as hist")
        db.execute('create table hist.thread_items(thread_id,turn_id,item_type,item_json,rollout_ordinal)')
        def add(kind, item, ordinal, thread='chat'):
            db.execute('insert into hist.thread_items values(?,?,?,?,?)',
                       (thread, 'turn', kind, json.dumps(item), ordinal))
        def pending():
            return feed.pending_codex_question(db, 'chat', 'turn')
        def answer(index):
            key = json.dumps(['request_user_input_async', 'call', index], separators=(',', ':'))
            body = json.dumps([{'questionItemId': key, 'question': 'Example', 'answer': 'Yes'}])
            return {'content': [{'type':'text','text':'<send_user_message_question_reply>\n' + body +
                                          '\n</send_user_message_question_reply>'}]}
        add('agentMessage', {'text': 'Is this a question?'}, 1)
        self.assertIsNone(pending())
        add('agentMessage', {'delivery':'async', 'id':'call', 'questions':[{'title':'Which file?'}, {'title':'Which branch?'}]}, 2)
        add('agentMessage', {'text':'Still working'}, 3)
        add('userMessage', answer(0), 4, 'different-chat')
        self.assertEqual(pending(), 'Which file?')
        add('userMessage', answer(0), 5)
        self.assertEqual(pending(), 'Which branch?')
        add('userMessage', answer(1), 6)
        self.assertIsNone(pending())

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
        self.assertEqual((row['projectKey'], row['project'], row['projectPath']), ('p', 'Workspace', '/example'))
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

        history.execute("alter table thread_items add column created_at_ms")
        activity = int((started + 10) * 1000)
        history.execute("insert into thread_items values('thread','turn','commandExecution','{}',2,?)", (activity,))
        history.commit()
        updated, = feed.codex()
        self.assertEqual(updated['time'], activity / 1000)
        self.assertEqual((updated['workingSince'], updated['preview']), (started, 'Example reply'))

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

    def test_resumed_transcript_advances_without_a_sqlite_commit(self):
        folder = self.home / '.codex'
        folder.mkdir()
        path = folder / 'rollout-example_resume.jsonl'
        state = sqlite3.connect(folder / 'state_5.sqlite')
        self.addCleanup(state.close)
        state.executescript("""
            create table threads(id, name, title, cwd, created_at, project_id, archived, thread_source, source, rollout_path);
            create table projects(id, name);
            create table thread_read_receipts(thread_id, first_unread_turn);
        """)
        state.execute("insert into threads values('chat','','Example','/tmp',100,null,0,'user','cli',?)", (str(path),))
        state.commit()
        history = sqlite3.connect(folder / 'thread_history_1.sqlite')
        self.addCleanup(history.close)
        history.executescript("""
            create table thread_turns(thread_id,turn_id,completed_at,started_at,status,rollout_ordinal);
            create table thread_items(thread_id,turn_id,item_type,item_json,rollout_ordinal);
            insert into thread_turns values('chat','old',120,110,'interrupted',1);
        """)
        now = int(feed.time.time())
        def event(offset, kind, turn='new', **extra):
            when = datetime.datetime.fromtimestamp(now + offset, datetime.timezone.utc)
            return json.dumps(dict(timestamp=when.isoformat(), type='event_msg',
                                   payload=dict(type=kind, turn_id=turn, **extra))) + '\n'
        path.write_text(event(0, 'task_started') + event(1, 'item_completed',
                        item=dict(type='AgentMessage', content=[dict(type='Text', text='Checking the build')])))
        row, = feed.codex()
        self.assertEqual((row['status'], row['workingSince'], row['preview']), ('Working', now, 'Checking the build'))
        before = feed.codex.rollout_stamp()
        completion = event(3, 'task_complete', last_agent_message='Build passed')
        with path.open('a') as stream:
            stream.write(event(2, 'task_complete', turn='older') + completion[:-1])
        self.assertNotEqual(feed.codex.rollout_stamp(), before)
        self.assertEqual(feed.codex()[0]['status'], 'Working')
        with path.open('a') as stream:
            stream.write('\n')
        row, = feed.codex()
        self.assertEqual((row['status'], row['workingSince'], row['time'], row['preview']),
                         ('Turn complete', None, now + 3, 'Build passed'))
        history.execute("insert into thread_turns values('chat','later',?,?, 'completed',2)", (now+9, now+7))
        history.commit()
        self.assertEqual(feed.codex()[0]['time'], now+9)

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
                patch.object(feed, 'activity_stamp', side_effect=range(6)), patch.object(feed.time, 'sleep'), \
                patch.object(feed.TokenHistory, 'read', return_value=None):
            snapshots = feed.snapshots()
            self.assertEqual([json.loads(next(snapshots)) for _ in range(4)],
                             [empty, working, offline, empty])
