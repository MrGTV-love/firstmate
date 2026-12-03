#!/usr/bin/env python3
"""Local-substitutable unit tests for bin/fm_slack_journal.py (real tmp dirs + FakeClock, zero patches on journal)."""
from __future__ import annotations

from contextlib import contextmanager
import fcntl
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin'))


@contextmanager
def temp_env(**updates: str):
    saved = {k: os.environ.get(k) for k in updates}
    os.environ.update(updates)
    try:
        yield
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v

from fm_slack import SecretCollision, SlackError, private_dir  # noqa: E402
from fm_slack_journal import (  # noqa: E402
    FakeClock,
    PlaneCustody,
    PostSpacingTracker,
    SecondBookkeeping,
    SecondBudgetSpent,
)
from fm_slack_protocol import (  # noqa: E402
    REQUEST_LABEL,
    SECOND_FILE,
    SECOND_ID_ALT,
    SECOND_ID_FILE,
    SECOND_POST_SPACING,
    SECOND_RECORD_FILE,
    classify_dm_message,
)


class DummyApi:
    def __init__(self, clock: FakeClock, call_cost: float = 0.0) -> None:
        self.clock = clock
        self.call_cost = call_cost
        self.calls: list[tuple[str, dict]] = []

    def call(self, method: str, **fields):
        self.clock.advance(self.call_cost)
        self.calls.append((method, fields))
        return {'ok': True, 'ts': '2000.000001'}


class JournalAndCustodyTest(unittest.TestCase):
    def test_custody_open_keeps_owner_and_second_isolated_and_rejects_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            clock = FakeClock(start=10.0, wall_start=1000.0)
            with PlaneCustody.open(state_root, home=home, clock=clock) as custody:
                custody.owner.state['user'] = 'U0TESTOWNER'
                custody.owner.say('check: slack 1.1 - hello')
                custody.owner.commit()
                self.assertFalse((state_root / SECOND_FILE).exists())
                self.assertFalse((state_root / SECOND_RECORD_FILE).exists())
                self.assertTrue((state_root / 'state.json').is_file())

            elsewhere = home / 'elsewhere'
            elsewhere.mkdir()
            sym_root = home / 'state' / 'sym-watch'
            sym_root.symlink_to(elsewhere)
            with self.assertRaisesRegex(SlackError, '^unsafe_state_path$'):
                with PlaneCustody.open(sym_root, home=home, clock=clock):
                    pass

    def test_lock_wait_timeout_with_fake_clock(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            state_root.mkdir(parents=True)
            lock_fd = open(state_root / 'lock', 'a')
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX)
                clock = FakeClock(start=0.0, wall_start=1000.0)
                with self.assertRaises(SecondBudgetSpent):
                    with PlaneCustody.open(state_root, home=home, clock=clock, lock_wait=0.25):
                        pass
                self.assertGreaterEqual(clock.monotonic(), 0.25)
            finally:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
                lock_fd.close()

    def test_secret_collision_rolls_back_in_memory_state_and_outbox(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            clock = FakeClock()
            with PlaneCustody.open(state_root, home=home, clock=clock) as custody:
                custody.owner.state['user'] = 'U0TESTOWNER'
                custody.owner.commit()
                custody.owner.state['user'] = 'secret-value-leak'
                custody.owner.say('check: slack secret-value-leak')
                with temp_env(SLACK_SIGNING_SECRET='secret-value-leak'):
                    with self.assertRaises(SecretCollision):
                        custody.owner.commit()
                self.assertEqual(custody.owner.state['user'], 'U0TESTOWNER')
                self.assertEqual(custody.owner.output, [])

    def test_half_line_jsonl_recovery_and_last_record_wins(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            clock = FakeClock()
            with PlaneCustody.open(state_root, home=home, clock=clock) as custody:
                rec_path = custody.owner.record_path
                rec_path.write_text('{"ts": "200.000100", "text": "broken')
                row = {'thread': '200.000100', 'text': 'full ok', 'shown': 'full ok', 'replaced': False, 'extra': 0}
                custody.owner.write_record(row)
                found = custody.owner.read_record('200.000100')
                self.assertIsNotNone(found)
                self.assertEqual(found['text'], 'full ok')
                self.assertIn(REQUEST_LABEL, custody.owner.fit_request_line('check: slack request 200.000100 from U0TESTOWNER: ' + REQUEST_LABEL + ' "full ok"', 480))

    def test_settle_request_scrubs_secret_across_journal_and_store(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            clock = FakeClock()
            with PlaneCustody.open(state_root, home=home, clock=clock) as custody:
                with temp_env(SLACK_SIGNING_SECRET='tok-12345'):
                    row = classify_dm_message(
                        {'ts': '200.000100', 'user': 'U0TESTOWNER', 'text': 'please check tok-12345 now'},
                        owner_id='U0TESTOWNER',
                        team='T1',
                        channel='D1',
                        second=False,
                        allowed_authors={'U0TESTOWNER'},
                    )
                    assert row is not None
                    custody.owner.settle_request(row, ack_channel='D1')
                    self.assertNotIn('tok-12345', row['text'])
                    self.assertTrue(row['replaced'])
                    custody.owner.write_record(row)
                    self.assertNotIn('tok-12345', custody.owner.record_path.read_text())

    def test_followup_rotation_and_budget_sharing(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            clock = FakeClock()
            with PlaneCustody.open(state_root, home=home, clock=clock) as custody:
                threads = ['100.1', '100.2', '100.3']
                picked1 = custody.owner.select_followup_threads(threads, 2)
                self.assertEqual(picked1, ['100.1', '100.2'])
                custody.owner.rotate_followup_turns(picked1, len(threads))
                picked2 = custody.owner.select_followup_threads(threads, 2)
                self.assertEqual(picked2, ['100.3', '100.1'])
                self.assertEqual(custody.owner.share_budget(1, 2, 2), (1, 0))
                self.assertEqual(custody.owner.share_budget(1, 2, 2), (0, 1))
                self.assertEqual(custody.owner.share_budget(4, 2, 3), (2, 2))

    def test_second_bookkeeping_prelock_fallback_refusal_queue_and_cap_handover(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            state_root.mkdir(parents=True)
            (state_root / SECOND_ID_FILE).mkdir()
            SecondBookkeeping.record_setting_id_prelock('U0SYNTHSEC1', state_root, wait=1.0)
            self.assertTrue((state_root / SECOND_ID_ALT).is_file())
            (state_root / SECOND_ID_FILE).rmdir()

            clock = FakeClock(start=5.0, wall_start=2000.0)
            with PlaneCustody.open(state_root, home=home, clock=clock) as custody:
                custody.owner.state.update(team='T1', channel='D1', user='U0TESTOWNER')
                custody.second.sync_owner_context(custody.owner.state)
                self.assertTrue(custody.bookkeeping.without_authority('U0SYNTHSEC1', dm_user='U0TESTOWNER', second_id=''))
                self.assertFalse(custody.bookkeeping.without_authority('U0TESTOWNER', dm_user='U0TESTOWNER', second_id='U0SYNTHSEC1'))

                record = {'ts': '900.1', 'key': 'task-1'}
                with temp_env(SLACK_SIGNING_SECRET='U0SYNTHSEC1'):
                    self.assertTrue(
                        custody.bookkeeping.refuse_second_attempt(
                            'decision_held_for_captain_reply',
                            record,
                            '900.2',
                            author='U0SYNTHSEC1',
                            second_id='U0SYNTHSEC1',
                        )
                    )
                self.assertTrue(custody.owner.state.get('author_collision_noticed'))
                self.assertIn('sha256-id:', (state_root / 'refusals.jsonl').read_text())

                custody.bookkeeping.start_cap_hand_over('sweep-1', clock.wall())
                custody.second.state['followup_pick'] = {'reads': 2, 'sweep': 'sweep-1'}
                custody.bookkeeping.leave_cap(3, sweep_id='sweep-1', wall_now=clock.wall(), clock_first=10.0, clock_last=12.0)
                wrong = custody.bookkeeping.consume_cap_hand_over('sweep-other', clock.wall(), 5)
                self.assertFalse(wrong.proven)
                self.assertEqual(wrong.left, 0)

                custody.bookkeeping.start_cap_hand_over('sweep-2', clock.wall())
                custody.second.state['followup_pick'] = {'reads': 2, 'sweep': 'sweep-2'}
                custody.bookkeeping.leave_cap(3, sweep_id='sweep-2', wall_now=clock.wall(), clock_first=10.0, clock_last=12.0)
                right = custody.bookkeeping.consume_cap_hand_over('sweep-2', clock.wall(), 5)
                self.assertTrue(right.proven)
                self.assertEqual((right.left, right.followup_reads, right.clock_first, right.clock_last), (3, 2, 10.0, 12.0))

    def test_spacing_and_rate_budget_use_fake_clock_with_zero_real_sleep(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            clock = FakeClock(start=0.0, wall_start=5000.0)
            tracker = PostSpacingTracker(state_root, clock)
            state_root.mkdir(parents=True)
            tracker.record_their_post()
            self.assertAlmostEqual(tracker.their_spacing()[1], SECOND_POST_SPACING, places=3)
            clock.advance(SECOND_POST_SPACING)
            self.assertEqual(tracker.their_spacing()[1], 0.0)

            with PlaneCustody.open(state_root, home=home, clock=clock) as custody:
                api = DummyApi(clock, call_cost=10.0)
                with custody.rate_budget.enforce(api, start=clock.monotonic(), second_channel_getter=lambda: 'D2'):
                    api.call('chat.postMessage', channel='D2', text='one')
                    api.call('chat.postMessage', channel='D2', text='two')
                    with self.assertRaises(SecondBudgetSpent) as ctx:
                        api.call('chat.postMessage', channel='D2', text='three')
                    self.assertFalse(ctx.exception.sent)

    def test_second_journal_load_is_deferred_on_owner_path_and_routed_through_second_io(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            state_root.mkdir(parents=True)
            (state_root / 'state.json').write_text(json.dumps({
                'schema': 'fm-slack-watch.v1',
                'threads': {},
                'seen': {},
                'pending': [{
                    'event': 'T1/D1/900.1/request',
                    'key': '900.1',
                    'thread': '900.1',
                    'author': 'U0TESTOWNER',
                    'text': 'hello',
                    'shown': 'hello',
                    'replaced': False,
                    'kind': 'request',
                    'stage': 'request',
                    'state': 'failed',
                }],
                'failure': '',
                'outbox': [],
            }))
            (state_root / SECOND_FILE).write_text('{malformed')
            clock = FakeClock()

            def stalled(step, in_their_pass):
                if in_their_pass:
                    return step()
                raise OSError('second_bookkeeping_stalled')

            with PlaneCustody.open(state_root, home=home, clock=clock, second_io_hook=stalled) as custody:
                self.assertIsNone(custody.bookkeeping.recorded)
                self.assertTrue(custody.bookkeeping.without_authority('U0SYNTHSEC1', dm_user='U0TESTOWNER', second_id=''))
                custody.owner.close_failed_request('900.1')
                self.assertEqual(custody.owner.failed_requests(), [])
                with self.assertRaises(OSError):
                    _ = custody.second.state

            with PlaneCustody.open(state_root, home=home, clock=clock) as custody:
                self.assertIsNone(custody.bookkeeping.recorded)
                with self.assertRaises(ValueError):
                    _ = custody.second.state

    def test_a_symlinked_second_journal_is_refused_on_its_own_access_and_never_blocks_the_owner(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            state_root.mkdir(parents=True)
            (state_root / 'state.json').write_text(json.dumps({
                'schema': 'fm-slack-watch.v1',
                'threads': {},
                'seen': {},
                'pending': [{'event': 'T1/D1/900.1/request', 'key': '900.1', 'thread': '900.1', 'kind': 'request', 'state': 'failed'}],
                'failure': '',
                'outbox': [],
            }))
            target = home / 'elsewhere.json'
            target.write_text('{}')
            (state_root / SECOND_FILE).symlink_to(target)
            with PlaneCustody.open(state_root, home=home, clock=FakeClock()) as custody:
                custody.bookkeeping.record_second_id('U0SYNTHSEC1')
                custody.owner.close_failed_request('900.1')
                self.assertEqual(custody.owner.failed_requests(), [])
                with self.assertRaisesRegex(SlackError, '^unsafe_state_path$'):
                    _ = custody.second.state
            self.assertEqual(json.loads((state_root / 'state.json').read_text())['pending'], [])
            self.assertEqual(target.read_text(), '{}')
            self.assertTrue((state_root / SECOND_FILE).is_symlink())

    def test_a_failed_contested_reservation_at_cap_one_still_passes_the_turn_back(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            with PlaneCustody.open(state_root, home=home, clock=FakeClock()) as custody:
                custody.second.state.update(backlog=True, turn='second')
                custody.second.commit()
                with temp_env(SLACK_SIGNING_SECRET='"turn": "owner"'):
                    reserved, contested = custody.bookkeeping.reserve_for_second(1, 'U0SYNTHSEC1', 'owner')
                self.assertEqual((reserved, contested), (0, True))
                custody.bookkeeping.pass_turn(reserved, contested, 0)
            self.assertEqual(json.loads((state_root / SECOND_FILE).read_text())['turn'], 'second')

    def test_the_record_write_fault_is_the_callers_setting_alone(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            row = {'event': 'T1/D1/900.1/request', 'key': '900.1', 'thread': '900.1', 'author': 'U0TESTOWNER', 'text': 'hello', 'kind': 'request'}
            with PlaneCustody.open(state_root, home=home, clock=FakeClock()) as custody:
                with temp_env(FM_SLACK_FAULT='record-write'):
                    custody.owner.write_record(row)
                self.assertTrue(row.get('recorded'))
                with self.assertRaisesRegex(SlackError, '^request_record_unwritable$'):
                    custody.owner.write_record(dict(row, recorded=False), fault_point='record-write')

    def test_a_timed_out_read_of_their_journal_leaves_authority_unknown_and_later_writes_open(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            state_root.mkdir(parents=True)
            os.mkfifo(state_root / SECOND_FILE)
            try:
                with PlaneCustody.open(state_root, home=home, clock=FakeClock(), second_io_wait=0.05) as custody:
                    self.assertIsNone(custody.bookkeeping.recorded)
                    with self.assertRaisesRegex(OSError, '^second_bookkeeping_stalled$'):
                        _ = custody.second.state
                    self.assertEqual(custody.second_io(lambda: 'written'), 'written')
            finally:
                while True:
                    try:
                        os.close(os.open(state_root / SECOND_FILE, os.O_WRONLY | os.O_NONBLOCK))
                    except OSError:
                        break

    def test_an_unfinished_write_of_their_bookkeeping_still_closes_every_later_write_of_the_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            state_root = home / 'state' / 'slack-watch'
            release = threading.Event()
            try:
                with PlaneCustody.open(state_root, home=home, clock=FakeClock(), second_io_wait=0.05) as custody:
                    with self.assertRaisesRegex(OSError, '^second_bookkeeping_stalled$'):
                        custody.second_io(release.wait)
                    with self.assertRaisesRegex(OSError, '^second_bookkeeping_stalled$'):
                        custody.second_io(lambda: 'written')
                    self.assertEqual(custody.second_read(lambda: 'read'), 'read')
            finally:
                release.set()

    def test_private_dir_restricts_only_the_directories_it_creates(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp) / 'parent'
            parent.mkdir()
            parent.chmod(0o755)
            private_dir(parent / 'new' / '..' / 'state')
            self.assertEqual(parent.stat().st_mode & 0o777, 0o755)
            self.assertEqual({name: (parent / name).stat().st_mode & 0o777 for name in ('new', 'state')}, {'new': 0o700, 'state': 0o700})
            (parent / 'file').write_text('')
            with self.assertRaises(FileExistsError):
                private_dir(parent / 'missing' / '..' / 'file')

    def test_a_per_thread_fake_clock_starts_every_new_thread_at_the_start(self):
        clock = FakeClock(start=5.0, per_thread=True)
        seen: list[float] = []

        def lane() -> None:
            seen.append(clock.monotonic())
            clock.advance(100.0)

        for _ in range(50):
            worker = threading.Thread(target=lane)
            worker.start()
            worker.join()
        self.assertEqual(seen, [5.0] * 50)

    def test_custody_files_are_private_under_an_open_umask_and_a_run_leaves_the_umask_alone(self):
        import fm_slack_watch

        earlier = os.umask(0)
        try:
            with tempfile.TemporaryDirectory() as tmp:
                home = Path(tmp)
                state_root = home / 'state' / 'slack-watch'
                row = {'event': 'T1/D1/900.1/request', 'key': '900.1', 'thread': '900.1', 'author': 'U0TESTOWNER', 'text': 'hello', 'kind': 'request'}
                SecondBookkeeping.record_setting_id_prelock('U0SYNTHSEC1', state_root, None)
                with PlaneCustody.open(state_root, home=home, clock=FakeClock()) as custody:
                    custody.owner.write_record(row)
                    custody.owner.commit()
                    custody.bookkeeping.log_refusal('decision_held_for_captain_reply', item='900.2')
                modes = {path.name: path.stat().st_mode & 0o777 for path in (state_root.parent, state_root, *state_root.iterdir())}
                self.assertGreaterEqual(set(modes), {'state', 'slack-watch', 'state.json', 'lock', SECOND_ID_FILE})
                self.assertEqual({name: mode & 0o077 for name, mode in modes.items()}, dict.fromkeys(modes, 0))
            self.assertEqual(fm_slack_watch.run_plane([], env={}, out=fm_slack_watch.Out(stdout=io.StringIO(), stderr=io.StringIO())), 2)
            self.assertEqual(os.umask(0), 0)
        finally:
            os.umask(earlier)


if __name__ == '__main__':
    unittest.main()
