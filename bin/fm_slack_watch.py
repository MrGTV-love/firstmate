#!/usr/bin/env python3
"""Slack decision plane coordinator and thin CLI entry point.

Composes fm_slack_protocol (pure protocol/rendering), fm_slack_journal (custody,
dual ActorJournals, rate budget), fm_slack_intake (HoldIntake/CheckRegistrar),
and fm_slack/fm_slack_replay transport behind SlackPlane and run_plane().
"""
from __future__ import annotations

from collections.abc import Callable, Container, Iterator, Mapping, Sequence
import contextlib
import hashlib
import inspect
import json
import os
from pathlib import Path
import re
import shlex
import sys
import threading
from typing import Any, Literal
import uuid
import weakref

from fm_slack import (
    CALL,
    CUTOFF_JOIN,
    DeadlineSpent,
    PlaneThread,
    SecretCollision,
    Slack,
    SlackError,
    plane_env_scope,
    private_dir,
    private_open,
    refuse_outbound,
    value_hits,
)
from fm_slack_intake import (
    CaptainHoldIntake,
    CheckRegistrar,
    HoldIntake,
    SubprocessCheckRegistrar,
)
from fm_slack_journal import (
    AckLane,
    AckUnknown,
    Clock,
    LookupFailed,
    PlaneCustody,
    SecondBookkeeping,
    SecondBudgetSpent,
    SourceUnbound,
    SystemClock,
    ThreadReader,
    read_open_failed_requests,
)
from fm_slack_protocol import (
    ANSWER_LIMIT,
    ARM_CLOCK_PAUSE,
    ARM_CLOCK_TRIES,
    CHECK_ID,
    CHILD_END,
    COMMAND_FIXED_TEXT,
    DM_CHANNEL,
    ID_RECORD_WAIT,
    OWNER_PREFIXES,
    OWNER_WAKE_WAIT_BOUND as OWNER_WAKE_WAIT_BOUND,  # re-exported for tests/fm_slack_deadline_test.py
    REACTIONS,
    READ_USAGE,
    REPLY_REFUSAL,
    REPLY_USAGE,
    REQUEST_ACK,
    REQUEST_KEY,
    REQUEST_PAGE,
    REQUEST_TRIES,
    REQUEST_UNACKNOWLEDGED,
    REQUEST_UNKNOWN,
    SECOND_BUDGET,
    SECOND_CALL_BOUND,
    SECOND_CHECK_ID,
    SECOND_FIXED_TEXT,
    SECOND_SETTING,
    SECOND_WAKE,
    SHARE_READ_LAG,
    SLACK_TS,
    STATE_KEY,
    SURELY_ABSENT,
    THREAD_ERRORS,
    WAKE_FIXED_TEXT,
    WAKE_LIMIT,
    ANSWERED,
    Out,
    PlaneConfig,
    classify_dm_message,
    classify_thread_reply,
    definite_refusal,
    extract_card_replies,
    extract_card_signals,
    failed,
    flat,
    followup_wake_line,
    format_read_output,
    human,
    id_hash,
    is_second_line,
    just_before,
    list_failed_requests,
    newest,
    parse_plane_config,
    permitted_full_text,
    plan_wake_emission,
    post_fields,
    redact_sink,
    redacted_error,
    refuse_a_value_that_the_marker_holds,
    render_card,
    resolve_card_signals,
    second_followup_label,
    second_label,
    second_labels_in,
    second_user,
    slack_escape,
    slack_ts,
    top_level,
    ts_key,
    whole_second_before,
)
from fm_slack_replay import Replay

ROOT = Path(__file__).resolve().parent


class NoNetwork:
    """Transport for runs that must not reach Slack: every call refuses before any socket exists."""

    scopes: set[str] = set()
    on_reply: Callable[[], None] | None = None
    on_date: Callable[[float], None] | None = None

    def call(self, method: str, **fields: Any) -> dict[str, Any]:
        raise SlackError('network_closed')

    def pages(self, method: str, field: str, **fields: Any) -> Any:
        raise SlackError('network_closed')


class EarlyProof:
    """Second-person DM proof made while waiting on the journal lock."""

    def __init__(
        self,
        api: Any,
        user: str,
        started: float,
        gate: Callable[[], contextlib.AbstractContextManager[bool]],
        clock: Clock,
    ) -> None:
        self.api = api
        self.user = user
        self.ends = started + SECOND_CALL_BOUND
        self.gate = gate
        self.clock = clock
        self.found: list[tuple[str, dict[str, Any]]] = []
        self.ended_at: float | None = None
        self.abandoned = False
        self.turn = threading.Lock()
        self.thread = PlaneThread(target=self.prove, name='fm-slack-early-proof', daemon=True)
        self.thread.start()

    def prove(self) -> None:
        earlier = self.api.__dict__.get('time_left')
        self.api.time_left = lambda: self.ends - self.clock.monotonic()
        try:
            with self.gate(self.ends) as bound:
                with self.turn:
                    if not bound or self.abandoned or self.clock.monotonic() >= self.ends:
                        return
                channel = self.api.call('conversations.open', users=self.user, return_im=True).get('channel', {})
            self.found.append((self.user, channel))
        except (SlackError, SecondBudgetSpent, DeadlineSpent, OSError, ValueError):
            pass
        finally:
            self.ended_at = self.clock.monotonic()
            if earlier is None:
                self.api.__dict__.pop('time_left', None)
            else:
                self.api.time_left = earlier

    def result(self) -> tuple[str, dict[str, Any]] | None:
        self.thread.join(max(0.0, self.ends - self.clock.monotonic()) + CUTOFF_JOIN)
        if self.ended_at is not None and not self.thread.is_alive():
            self.clock.after(self.ended_at)
        with self.turn:
            self.abandoned = True
        return self.found[0] if self.found and not self.thread.is_alive() else None


class SlackPlane:
    """Cohesive orchestrator over PlaneConfig, PlaneCustody, transport, and HoldIntake."""

    def __init__(
        self,
        config: PlaneConfig,
        custody: PlaneCustody,
        transport: Any,
        hold_intake: HoldIntake,
        clock: Clock,
        out: Out,
        *,
        env: Mapping[str, str] | None = None,
        skip_mirror: bool = False,
    ) -> None:
        self.config = config
        self.custody = custody
        self.api = transport
        self.hold_intake = hold_intake
        self.clock = clock
        self.out = out
        self.env = os.environ if env is None else env
        self.skip_mirror = skip_mirror

        self.owner = custody.owner
        self.second_journal = custody.second
        self.bookkeeping = custody.bookkeeping
        self.spacing = custody.spacing
        self.rate_budget = custody.rate_budget

        self.second = config.second_user
        self.second_reason = config.second_reason
        self.cap = config.answer_cap
        self.sweep_id = config.sweep_id or uuid.uuid4().hex
        self.authors = {a for a in config.allowed_authors if not self.without_authority(a)}
        self.unverified_authors = {
            a for a in config.allowed_authors if a not in self.authors and not self.bookkeeping.denial_known(a, second_id=self.second)
        } if self.bookkeeping.recorded is None else set()

        if isinstance(self.api, Slack) and not self.api.scopes and self.owner.state.get('scopes'):
            self.api.scopes = set(self.owner.state['scopes'])
        if hasattr(self.api, 'on_date'):
            ref = weakref.ref(self)
            self.api.on_date = lambda value: ref() is not None and ref().note_date(value)  # type: ignore[union-attr]

        self.clock_first: float | None = None
        self.clock_last: float | None = None
        self.started = clock.monotonic()
        self.dm_proven = False
        self.second_proven = False
        self.arming = False
        self.staging_only = False
        self.second_blocked = False
        self.ran_unbound = False
        self.detail = ''
        self.noticed_threads: set[str] = set()
        self.read_threads: set[str] = set()
        self.reaction_cache: dict[str, list[dict[str, Any]]] = {}
        self.advanced = 0
        self.notices_handled = 0
        self.spent_notices = 0
        self.notices_held = False
        self.window_reads = 0
        self.second_reads = 0
        self.part: str = 'both'
        self.owner_reads: int | None = None
        self.followup_reads = 0
        self.owner_deferred: BaseException | None = None
        self.before_second: Callable[[], None] | None = None
        self.early_printed: list[str] = []
        self.owner_printed = False
        self.read_mark: str | None = None
        self.reported: set[str] = set()
        self.posted_fresh = False
        self.request_plan: tuple[dict[str, Any] | None] | None = None
        self.apply_deadline: float | None = None
        self.hand_over_incomplete = False
        self.owner_held_slot = False
        self.ack_lane: AckLane | None = None
        self._hold_local = threading.local()

    def fault(self, point: str) -> None:
        if self.env.get('FM_SLACK_FAULT', '') == point:
            raise RuntimeError('FM_SLACK_FAULT=' + point)

    def without_authority(self, user: Any) -> bool:
        return self.bookkeeping.without_authority(user, dm_user=self.config.dm_user, second_id=self.second)

    def note_date(self, value: Any) -> None:
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            self.clock_first = value if self.clock_first is None else self.clock_first
            self.clock_last = value if self.clock_last is None else max(self.clock_last, value)

    def begin_clock(self) -> None:
        self.clock_first = self.clock_last = None

    def delivery_deadline(self) -> float | None:
        if self.apply_deadline is not None:
            return self.apply_deadline
        if self.rate_budget.deadline is not None:
            return self.rate_budget.deadline
        if self.custody.their_check and isinstance(self.custody.run_started, (int, float)):
            return self.custody.run_started + self.rate_budget.budget + CUTOFF_JOIN - CHILD_END
        return None

    def bound(self) -> str | None:
        return self.hold_intake.is_bound(self.delivery_deadline())

    @contextlib.contextmanager
    def delivering(self) -> Iterator[bool]:
        depth = getattr(self._hold_local, 'depth', 0)
        if depth:
            self._hold_local.depth = depth + 1
            try:
                yield bool(getattr(self._hold_local, 'bound', False))
            finally:
                self._hold_local.depth -= 1
            return
        with self.hold_intake.holding_binding(self.delivery_deadline()) as bound:
            self._hold_local.depth = 1
            self._hold_local.bound = bool(bound)
            try:
                yield bool(bound)
            finally:
                self._hold_local.depth = 0

    def hold(self, record: Mapping[str, Any]) -> str:
        probe = self.hold_intake.probe_hold(record['key'])
        if probe.rc == 1:
            return 'closed'
        if probe.rc == 0:
            return 'live' if probe.identity == record['identity'] else 'replaced'
        return 'unknown'

    def verify_target(self) -> None:
        if self.owner.state.get('user') and self.owner.state['user'] != self.config.dm_user:
            raise SlackError('dm_user_changed')

    def remember_safely(self) -> None:
        self.bookkeeping.record_second_id(self.second)

    def second_lines(self) -> list[str]:
        try:
            return list(self.second_journal.output)
        except (SlackError, OSError, ValueError):
            return []

    def second_fixed_texts(self) -> tuple[str, ...]:
        labels = ((second_label(self.second), second_followup_label(self.second)) if self.second else ()) + tuple(
            label for line in self.owner.output + self.second_lines() for label in second_labels_in(line)
        )
        return SECOND_FIXED_TEXT + tuple(dict.fromkeys(labels)) if labels else ()

    def block_second_on_collision(self) -> None:
        try:
            refuse_a_value_that_the_marker_holds(self.second_fixed_texts())
        except SecretCollision:
            self.second_blocked = True

    def scrubbed(self, read: Callable[[], Any]) -> Any:
        if not hasattr(self.api, 'scrub_with'):
            return read()
        from fm_slack import SCRUB_MARK
        from fm_slack_protocol import SECRET_MARKER

        self.read_mark = self.read_mark or SCRUB_MARK + os.urandom(6).hex() + SCRUB_MARK
        if isinstance(self.api, Slack):
            CALL.scrub_with = self.read_mark + SECRET_MARKER
            try:
                return read()
            finally:
                CALL.scrub_with = None
        self.api.scrub_with = self.read_mark + SECRET_MARKER
        try:
            return read()
        finally:
            self.api.scrub_with = Slack.scrub_with

    def read_window(self, channel: str, second: bool = False, **fields: Any) -> dict[str, Any]:
        if second:
            self.second_reads += 1
        else:
            self.window_reads += 1
        return self.scrubbed(lambda: self.api.call('conversations.history', channel=channel, **fields))

    def owner_channel(self) -> str:
        channel = self.owner.state.get('channel')
        if not channel:
            raise SlackError('dm_not_prepared')
        if not DM_CHANNEL.fullmatch(channel) or self.owner.state.get('user') != self.config.dm_user:
            raise SlackError('target_is_not_a_DM')
        if not self.dm_proven:
            opened = self.api.call('conversations.open', users=self.config.dm_user, return_im=True).get('channel', {})
            if opened.get('id') != channel:
                raise SlackError('stored_channel_not_owner_dm')
            self.dm_proven = True
        return channel

    def leaving_dm(self) -> str:
        channel, user = self.owner.state.get('channel'), self.owner.state.get('user')
        if not channel:
            raise SlackError('dm_not_prepared')
        if not user or not DM_CHANNEL.fullmatch(channel):
            raise SlackError('target_is_not_a_DM')
        opened = self.api.call('conversations.open', users=user, return_im=True).get('channel', {})
        if opened.get('id') != channel:
            raise SlackError('stored_channel_not_owner_dm')
        return channel

    def proof_of_this_run(self) -> dict[str, Any]:
        early = self.custody.early_proof
        self.custody.early_proof = None
        if early and early[0] == self.second:
            return early[1]
        return self.api.call('conversations.open', users=self.second, return_im=True).get('channel', {})

    def second_channel(self) -> str:
        window = self.second_journal.second_window()
        channel = window.get('channel')
        if not self.second or not channel:
            raise SlackError('second_dm_not_prepared')
        if not DM_CHANNEL.fullmatch(channel) or window.get('user') != self.second or channel == self.owner.state.get('channel'):
            raise SlackError('target_is_not_a_DM')
        if not self.second_proven:
            opened = self.proof_of_this_run()
            if opened.get('id') != channel:
                raise SlackError('stored_channel_not_second_dm')
            self.second_proven = True
        return channel

    def row_channel(self, row: Mapping[str, Any] | None) -> str:
        return self.second_channel() if row and row.get('person') == 'second' else self.owner_channel()

    def messages(self, thread: str, channel: str | None = None) -> list[dict[str, Any]]:
        channel = channel or self.owner.state.get('channel')
        if not channel:
            raise SlackError('dm_not_prepared')
        return list(self.api.pages('conversations.replies', 'messages', channel=channel, ts=thread, include_all_metadata=True))

    def recent(self, thread: str | None, channel: str | None = None) -> list[dict[str, Any]]:
        if thread:
            return self.messages(thread, channel)
        channel = channel or self.owner.state.get('channel')
        if not channel:
            raise SlackError('dm_not_prepared')
        return self.api.call('conversations.history', channel=channel, limit=100, include_all_metadata=True).get('messages', [])

    def new_replies(self, thread: str, cursor: str, channel: str | None = None) -> list[dict[str, Any]]:
        channel = channel or self.owner.state.get('channel')
        if not channel:
            raise SlackError('dm_not_prepared')
        found = self.scrubbed(
            lambda: [
                m for m in self.api.pages('conversations.replies', 'messages', channel=channel, ts=thread, oldest=cursor, include_all_metadata=True)
                if isinstance(m, dict) and isinstance(m.get('ts'), str) and SLACK_TS.fullmatch(m['ts']) and ts_key(m['ts']) > ts_key(cursor) and m['ts'] != thread
            ]
        )
        return sorted(found, key=lambda m: ts_key(m['ts']))

    def look_up_ack(self, row: dict[str, Any], thread: str, channel: str, marker: str) -> str | None:
        cursor = ''
        oldest = row.get('looked_after')
        while True:
            fields: dict[str, Any] = dict(channel=channel, ts=thread, limit=100, include_all_metadata=True)
            if oldest:
                fields['oldest'] = oldest
            if cursor:
                fields['cursor'] = cursor
            data = self.api.call('conversations.replies', **fields)
            messages = [m for m in data.get('messages') or [] if isinstance(m, dict)]
            for message in messages:
                if message.get('metadata', {}).get('event_payload', {}).get('id') == marker:
                    return message['ts']
            newest_ts = max((m['ts'] for m in messages if isinstance(m.get('ts'), str) and SLACK_TS.fullmatch(m['ts'])), key=ts_key, default=None)
            cursor = (data.get('response_metadata') or {}).get('next_cursor') if data.get('has_more') else ''
            if data.get('has_more') and not cursor:
                raise SlackError('incomplete_lookup')
            if newest_ts and (not row.get('looked_after') or ts_key(newest_ts) > ts_key(row['looked_after'])):
                row['looked_after'] = newest_ts
                self.second_journal.commit()
            if not cursor:
                break
        row['ack_unknown'] = True
        self.second_journal.commit()
        return None

    def post(
        self,
        event: str,
        text: str,
        thread: str | None = None,
        row: dict[str, Any] | None = None,
        person: str | None = None,
    ) -> str:
        self.posted_fresh = False
        is_sec = person == 'second' or (row is not None and row.get('person') == 'second')
        journal = self.second_journal if is_sec else self.owner
        with self.delivering() as bound:
            if not bound:
                raise SourceUnbound()
            channel = self.second_channel() if person == 'second' else self.row_channel(row)
            marker = hashlib.sha256(event.encode()).hexdigest()
            try:
                if row is not None and row.get('person') == 'second' and row.get('ack_unknown'):
                    raise AckUnknown('ack_state_unknown')
                if row is not None and row.get('person') == 'second' and row.get('attempted'):
                    found = self.look_up_ack(row, thread or '', channel, marker)
                    if found:
                        return found
                    raise AckUnknown('ack_state_unknown')
                earlier = [] if row is not None and row.get('person') == 'second' else self.recent(thread, channel)
            except SlackError as error:
                if row is None or isinstance(error, AckUnknown):
                    raise
                if row.get('attempted'):
                    raise LookupFailed(str(error)) from None
                earlier = []
            for message in earlier:
                if message.get('metadata', {}).get('event_payload', {}).get('id') == marker:
                    return message['ts']
            reply_attempts = None
            if person == 'second':
                reply_attempts = journal.state.setdefault('reply_attempts', {})
                if not isinstance(reply_attempts, dict):
                    raise SlackError('invalid_reply_attempts')
                if marker in reply_attempts:
                    recorded = reply_attempts[marker]
                    if recorded is True:
                        raise SlackError('reply_outcome_unknown')
                    if isinstance(recorded, str) and SLACK_TS.fullmatch(recorded):
                        return recorded
                    raise SlackError('invalid_reply_attempts')
            args = post_fields(event, text, thread, channel)
            refuse_outbound(args, wire=True)
            if row is not None and not row.get('attempted'):
                deadline = self.rate_budget.deadline
                if deadline is not None and (self.clock.monotonic() >= deadline or self.clock.monotonic() + self.rate_budget.slowest_call > deadline):
                    raise SecondBudgetSpent()
                row['attempted'] = True
                row.pop('clear', None)
                row.pop('looked_after', None)
                row.pop('attempt_class', None)
                journal.commit()
            if person == 'second':
                try:
                    self.spacing.record_their_post()
                except OSError:
                    raise SlackError('their_post_unrecorded') from None
                reply_attempts[marker] = True  # type: ignore[index]
                journal.commit(synchronous=True)
                CALL.sending = self.spacing.record_their_post
            try:
                answer = self.api.call('chat.postMessage', **args)
                if not isinstance(answer, dict) or not isinstance(answer.get('ts'), str):
                    raise SlackError('slack_outcome_unknown')
                ts = answer['ts']
            except DeadlineSpent as cut:
                if reply_attempts is not None and not cut.sent:
                    del reply_attempts[marker]
                    journal.commit(synchronous=True)
                    raise SlackError('their_post_unrecorded') from None
                raise
            except SecondBudgetSpent as cut:
                if row is not None and row.get('person') == 'second':
                    if not cut.sent:
                        for key in ('attempted', 'clear', 'looked_after'):
                            row.pop(key, None)
                    else:
                        row['attempt_class'] = 'ambiguous'
                    journal.commit()
                raise
            except SlackError as error:
                if reply_attempts is not None and str(error) in SURELY_ABSENT:
                    del reply_attempts[marker]
                    journal.commit(synchronous=True)
                if row is not None and row.get('person') == 'second':
                    if str(error) in SURELY_ABSENT:
                        for key in ('attempted', 'clear', 'looked_after'):
                            row.pop(key, None)
                    else:
                        row['attempt_class'] = 'answered' if str(error) in ANSWERED else 'ambiguous'
                    journal.commit()
                raise
            finally:
                if person == 'second':
                    CALL.sending = None
            if reply_attempts is not None and SLACK_TS.fullmatch(ts):
                reply_attempts[marker] = ts
                journal.commit(synchronous=True)
            self.posted_fresh = True
            return ts

    def dm_boundary(self) -> dict[str, Any]:
        result = self.api.call('auth.test')
        channel = self.api.call('conversations.open', users=self.config.dm_user, return_im=True).get('channel', {})
        if not DM_CHANNEL.fullmatch(channel.get('id') or '') or not channel.get('is_im'):
            raise SlackError('target_is_not_a_DM')
        latest = self.read_window(channel['id'], limit=1)
        return dict(
            team=result.get('team_id'),
            user=self.config.dm_user,
            channel=channel['id'],
            scopes=sorted(getattr(self.api, 'scopes', set())),
            intake_cursor=newest(latest.get('messages')),
        )

    def prepare(self, arm_second: bool = False) -> None:
        if arm_second:
            self.started = self.clock.monotonic()
            self.begin_clock()
        if not self.bound():
            raise SlackError('source_not_bound')
        self.owner.state.update(self.dm_boundary())
        self.owner.state.pop('intake_bounds', None)
        self.owner.commit()
        self.second_journal.sync_owner_context(self.owner.state)
        self.dm_proven = True
        if not arm_second:
            return
        try:
            self.arm_second()
        except (SecretCollision, SlackError, OSError, ValueError, KeyError, TypeError):
            pass
        self.record_run_safely()

    def arm_second(self) -> None:
        win = self.second_journal.second_window()
        if win.get('user') and win.get('user') != self.second:
            self.second_journal.state.setdefault('windows', {})[id_hash(win['user'])] = dict(win)
            self.second_journal.state['second'] = {}
            win = self.second_journal.second_window()
        saved = self.second_journal.state.get('windows', {}).get(id_hash(self.second)) if self.second else None
        if not win and isinstance(saved, dict) and saved.get('user') == self.second and (saved.get('intake_cursor') is not None or self._held_window(saved)):
            self.second_journal.state['second'] = self.second_journal.state['windows'].pop(id_hash(self.second))
            self.second_journal.commit()
            return
        carried = self._unplaced_after(win)
        for key in ('intake_bounds', 'intake_cursor', 'hold', 'after', 'unplaced'):
            win.pop(key, None)
        if not self.second:
            if win:
                self.second_journal.commit()
            return
        self.remember_safely()
        if win.get('user') != self.second:
            carried = None
        self.arming = True
        failed_open = False
        try:
            with self.rate_budget.enforce(self.api, start=self.started, second_channel_getter=lambda: self.second_journal.second_window().get('channel')):
                try:
                    self.start_second()
                except SecretCollision:
                    raise
                except (SlackError, SecondBudgetSpent):
                    failed_open = True
                if failed_open:
                    self._arm_fallback(carried)
        except SecondBudgetSpent:
            pass
        finally:
            self.arming = False
        if not failed_open and carried is not None:
            cursor = self.second_journal.second_window().get('intake_cursor')
            if isinstance(cursor, str) and SLACK_TS.fullmatch(cursor):
                self.second_journal.second_window()['unplaced'] = {'after': slack_ts(carried), 'before': slack_ts(float(cursor) + 0.000001)}
                self.second_journal.second_window()['intake_cursor'] = just_before(slack_ts(carried))
        self.second_journal.commit()

    def _arm_fallback(self, carried: float | None) -> None:
        kept = self.second_journal.second_window()
        if kept.get('user') != self.second:
            kept = self.second_journal.state['second'] = {'user': self.second}
        found = [float(v) for v in (self.second_journal.state.get('last_run'), self.owner.state.get('intake_cursor')) if isinstance(v, str) and SLACK_TS.fullmatch(v)]
        lower = max(found) if found else 0.0
        if self.clock_first is None:
            kept['hold'] = 'boundary_unknown'
            kept['after'] = slack_ts(lower if carried is None else min(lower, carried))
        else:
            boundary = int(self.clock_first) + 1
            kept['intake_cursor'] = whole_second_before(boundary)
            if not self._clock_reaches(boundary):
                carried = lower if carried is None else min(lower, carried)
            if carried is not None:
                kept['intake_cursor'] = just_before(slack_ts(carried))
                kept['unplaced'] = {'after': slack_ts(carried), 'before': slack_ts(boundary)}

    @staticmethod
    def _held_window(win: Mapping[str, Any]) -> bool:
        return bool(win.get('hold')) and isinstance(win.get('after'), str) and bool(SLACK_TS.fullmatch(win['after']))

    @staticmethod
    def _unplaced_after(win: Mapping[str, Any]) -> float | None:
        for value in (win.get('after') if win.get('hold') else None, (win.get('unplaced') or {}).get('after') if isinstance(win.get('unplaced'), dict) else None):
            if isinstance(value, str) and SLACK_TS.fullmatch(value):
                return float(value)
        return None

    def _clock_reaches(self, boundary: int) -> bool:
        for _ in range(ARM_CLOCK_TRIES):
            if self.clock_last is not None and self.clock_last >= boundary:
                return True
            self.clock.sleep(ARM_CLOCK_PAUSE)
            try:
                self.api.call('auth.test')
            except (SlackError, SecondBudgetSpent):
                return False
        return self.clock_last is not None and self.clock_last >= boundary

    def scope_notice(self) -> None:
        missing = {'reactions:read', 'users:read'} - set(self.owner.state.get('scopes') or [])
        flag = '' if not missing else ', '.join(sorted(missing))
        if flag != self.owner.state.get('scope_notice', ''):
            if flag:
                self.owner.say('slack: missing reaction scope: ' + flag)
            self.owner.state['scope_notice'] = flag
            self.owner.commit()

    def mirror(self) -> None:
        if not self.bound():
            return
        snapshot = self.hold_intake.snapshot_candidates()
        candidates = [r for r in snapshot.rows if r.get('id') and r.get('hold_kind') == 'captain' and r.get('state') != 'done']
        for row in candidates:
            key = row['id']
            probe = self.hold_intake.probe_hold(key)
            if probe.rc == 1:
                continue
            identity = 'uncertain' if probe.rc == 2 else probe.identity
            occurrence = key + ':' + identity
            record = self.owner.state['threads'].get(occurrence)
            if record and (record.get('retired') or probe.rc != 0):
                continue
            if not self.owner.state.get('channel'):
                self.prepare()
            card = snapshot.board_cards.get(key, {})
            rendered = render_card(
                row,
                card,
                board_generated=snapshot.board_generated,
                identity=identity,
                scopes=self.owner.state.get('scopes') or [],
                reactions_allowed=record.get('reactions', False) if record else True,
            )
            self.scope_notice()
            if record and (record.get('options') != rendered.options or rendered.digest in (record.get('text_digest'), record.get('update_attempt_digest'))):
                continue
            with self.delivering() as bound:
                if not bound:
                    return
                again = self.hold_intake.probe_hold(key)
                if again.rc == 1 or (again.identity if again.rc == 0 else 'uncertain') != identity:
                    continue
                if record:
                    channel = self.owner_channel()
                    try:
                        self.api.call('chat.update', channel=channel, ts=record['ts'], text=rendered.text, unfurl_links=False, unfurl_media=False)
                    except SlackError as error:
                        if str(error) in ('request_budget_exhausted', 'unreachable'):
                            raise
                        record['update_attempt_digest'] = rendered.digest
                        self.owner.commit()
                        self.owner.say('check: slack %s - card update failed: %s' % (record['ts'], error))
                        continue
                    record['text_digest'] = rendered.digest
                    record.pop('update_attempt_digest', None)
                    self.owner.commit()
                    continue
                ts = self.post('card:' + occurrence, rendered.text)
                record = {
                    'key': key,
                    'identity': identity,
                    'ts': ts,
                    'options': rendered.options,
                    'mode': rendered.close_mode,
                    'reactions': rendered.usable_reactions,
                    'retired': False,
                    'text_digest': rendered.digest,
                }
                self.owner.state['threads'][occurrence] = record
                self.owner.commit()
                if rendered.usable_reactions and 'reactions:write' in getattr(self.api, 'scopes', set()) and rendered.options:
                    for name in REACTIONS[:len(rendered.options)]:
                        try:
                            self.api.call('reactions.add', channel=self.owner_channel(), timestamp=ts, name=name)
                        except SlackError:
                            break

    def tracked(self) -> list[tuple[str, dict[str, Any]]]:
        return [(occ, rec) for occ, rec in self.owner.state['threads'].items() if not rec.get('retired')]

    def reactions_for(self, ts: str) -> list[dict[str, Any]]:
        data = self.api.call('reactions.get', channel=self.owner.state['channel'], timestamp=ts)
        found = data.get('message', {}).get('reactions', [])
        self.reaction_cache[ts] = found
        return found

    def _is_human_reactor(self, user_id: str) -> bool:
        try:
            user = self.api.call('users.info', user=user_id).get('user', {})
        except SlackError:
            if self.staging_only:
                raise
            return False
        return not (user.get('is_bot') or user.get('is_app_user'))

    def notice(self, event: str, key: str, thread: str, text: str, line: str, contributing: Sequence[str] = ()) -> bool:
        self.noticed_threads.add(thread)
        row = {'event': event, 'key': key, 'thread': thread, 'text': text, 'line': line, 'kind': 'notice', 'stage': 'notice', 'contributing': list(contributing)}
        advanced, handled = self.advanced, self.notices_handled
        pending = self.owner.stage(row)
        try:
            self.publish(pending)
        except SlackError:
            if pending is row:
                self.spent_notices += 1
            raise
        posted = self.notices_handled > handled
        progress = (pending is row and posted) or self.advanced > advanced
        if progress:
            self.spent_notices += 1
            self.notices_handled = handled
        return progress

    def _awaits_authority(self, record: Mapping[str, Any], messages: Sequence[Mapping[str, Any]], reactions: Sequence[Mapping[str, Any]]) -> bool:
        if not self.unverified_authors:
            return False
        replies, taps, signature, _, _ = extract_card_signals(
            record,
            messages,
            reactions,
            seen=self.owner.state['seen'],
            team=self.owner.state.get('team', ''),
            channel=self.owner.state.get('channel', ''),
            allowed_authors=self.unverified_authors,
            is_human_reactor=self._is_human_reactor,
            without_authority=lambda _user: False,
        )
        return bool(replies or taps or (record.get('blocked') is not None and signature))

    def read_thread(self, occurrence: str, record: dict[str, Any], remaining: int) -> int:
        key = record['key']
        team = self.owner.state.get('team', '')
        channel = self.owner.state.get('channel', '')
        thread_msgs = self.messages(record['ts'])
        new_replies, reply_rejections = extract_card_replies(
            record,
            thread_msgs,
            seen=self.owner.state['seen'],
            team=team,
            channel=channel,
            allowed_authors=self.authors,
            without_authority=self.without_authority,
        )
        for rej in reply_rejections:
            try:
                self.bookkeeping.refuse_second_attempt(rej.reason, record, rej.item, author=rej.author, second_id=self.second)
            except (SecretCollision, SlackError, OSError, ValueError):
                pass
        reactions = self.reactions_for(record['ts']) if record.get('reactions') and record.get('options') else []
        if self._awaits_authority(record, thread_msgs, reactions):
            if self.staging_only:
                raise SlackError('dm_user_changed_with_unread_requests')
            return remaining
        self.read_threads.add(record['ts'])
        new_replies, taps, signature, clear_blocked, rejections = extract_card_signals(
            record,
            thread_msgs,
            reactions,
            seen=self.owner.state['seen'],
            team=team,
            channel=channel,
            allowed_authors=self.authors,
            is_human_reactor=self._is_human_reactor,
            without_authority=self.without_authority,
            preextracted_replies=(new_replies, reply_rejections),
        )
        if clear_blocked:
            record['blocked'] = None
            self.owner.commit()
        if not new_replies and not taps:
            return remaining
        standing = self.hold(record)
        if standing == 'unknown':
            if self.staging_only:
                raise SlackError('hold_state_unreadable')
            return remaining
        turn = resolve_card_signals(
            record,
            new_replies,
            taps,
            standing=standing,  # type: ignore[arg-type]
            team=team,
            channel=channel,
            signature=signature,
            clear_blocked=clear_blocked,
            second_rejections=rejections,
        )
        if turn.action == 'unmatched':
            for reply in turn.unmatched_replies:
                if remaining <= 0:
                    break
                if self.notice(reply['event'], key, record['ts'], 'No open decision matches this reply. Firstmate has been notified.', 'check: slack %s - unmatched reply %s' % (record['ts'], reply['ts'])):
                    remaining -= 1
            return remaining
        if turn.action == 'conflict':
            record['conflicts'] = record.get('conflicts', 0) + 1
            record['blocked'] = turn.signature
            if self.notice(turn.notice_event, key, record['ts'], turn.notice_text, turn.notice_line, turn.consumed_events):
                remaining -= 1
            return remaining
        if turn.action == 'answer' and turn.chosen is not None:
            chosen = turn.chosen
            for ev in turn.consumed_events:
                self.owner.mark_seen(ev, key)
            row = {
                'event': chosen['event'],
                'occurrence': occurrence,
                'identity': record['identity'],
                'thread': record['ts'],
                'key': key,
                'mode': record.get('mode', 'done'),
                'answer': chosen['answer'],
                'label': chosen['label'],
                'author': chosen['user'],
                'kind': 'answer',
                'stage': 'intake',
            }
            advanced = self.advanced
            pending = self.owner.stage(row)
            self.publish(pending)
            if pending is row or self.advanced > advanced:
                remaining -= 1
        return remaining

    def resolve(self) -> BaseException | None:
        deferred: BaseException | None = None
        for occurrence, record in self.tracked():
            if record['ts'] in self.noticed_threads or record['ts'] not in self.read_threads:
                continue
            standing = self.hold(record)
            if standing in ('live', 'unknown'):
                continue
            try:
                if standing == 'replaced':
                    self.post('superseded:' + occurrence, 'Superseded: ' + slack_escape(record['key']) + ' was held again. Answer in its newer thread.', record['ts'])
                else:
                    self.post('resolved:' + occurrence, 'Resolved: ' + slack_escape(record['key']) + '\nThe decision is no longer open. Full resolution remains in the local backlog.', record['ts'])
            except SlackError as error:
                if str(error) not in THREAD_ERRORS:
                    raise
                deferred = deferred or error
                continue
            record['retired'] = True
            self.owner.commit()
        return deferred

    def publish(self, pending: dict[str, Any]) -> None:
        is_sec = pending.get('person') == 'second'
        journal = self.second_journal if is_sec else self.owner
        if self.staging_only or failed(pending):
            return
        if pending.get('kind') == 'answer' and pending.get('author') not in self.authors:
            if pending.get('author') in self.unverified_authors:
                return
            journal.remove_pending(pending)
            journal.commit()
            return
        if pending.get('kind') == 'followup':
            dropped = (pending.get('author') != self.second) if is_sec else (pending.get('author') not in self.authors)
            if dropped:
                if not is_sec and pending.get('author') in self.unverified_authors:
                    return
                journal.remove_pending(pending)
                journal.commit()
                return
            self.fault('after-stage')
            with self.delivering() as bound:
                if not bound:
                    return
                journal.say(followup_wake_line(pending))
            extra = {field: pending.get(field) for field in ('author', 'reply', 'address', 'reason')} if is_sec else {}
            journal.mark_seen(pending['event'], pending['key'], **extra)
            journal.remove_pending(pending)
            self.advanced += 1
            journal.commit()
            self.fault('after-cursor')
            return
        if pending.get('kind') == 'request':
            held = (pending.get('author') != self.second) if is_sec else (pending.get('author') not in self.authors or pending.get('author') != self.config.dm_user)
            if held:
                return
            self.fault('after-stage')
            if pending['event'] not in journal.settled and not pending.get('recorded'):
                journal.settle_request(pending, ack_channel=self.owner.state.get('channel') or '')
            if not pending.get('posted'):
                refuse_outbound(post_fields('ack:' + pending['event'], REQUEST_ACK, pending['thread'], pending.get('channel') or self.owner.state.get('channel') or ''), wire=True)
            journal.write_record(pending, fault_point=self.env.get('FM_SLACK_FAULT', ''))
            with self.delivering() as bound:
                if not bound:
                    return
                self.row_channel(pending)
                note = ''
                try:
                    if not pending.get('posted'):
                        self.post('ack:' + pending['event'], REQUEST_ACK, pending['thread'], row=pending)
                        self.fault('after-post')
                        pending['posted'] = True
                        journal.commit()
                        if self.ack_lane is not None and self.ack_lane.index() is not None:
                            self.ack_lane.committed()
                except LookupFailed as unknown:
                    pending['lookups'] = pending.get('lookups', 0) + 1
                    if pending['lookups'] < REQUEST_TRIES and not isinstance(unknown, AckUnknown):
                        journal.commit()
                        raise
                    note = REQUEST_UNKNOWN
                except SlackError as error:
                    if not definite_refusal(error) or (is_sec and pending.get('attempted')):
                        raise
                    pending['tries'] = pending.get('tries', 0) + 1
                    if pending['tries'] < REQUEST_TRIES:
                        journal.commit()
                        raise
                    journal.say(journal.request_wake_line(pending, REQUEST_UNACKNOWLEDGED))
                    pending.update(state='failed', owner='Main')
                    self.advanced += 1
                    journal.commit()
                    return
            self.fault('after-ack')
            journal.say(journal.request_wake_line(pending, note))
            journal.mark_seen(pending['event'], pending['key'])
            journal.remove_pending(pending)
            self.advanced += 1
            journal.commit()
            self.fault('after-cursor')
            return
        if pending.get('kind') == 'notice':
            if self.notices_held or (self.owner.output and len('; '.join(self.owner.output + [flat(pending['line'])])) > WAKE_LIMIT - 16):
                self.notices_held = True
                return
            self.post('ack:' + pending['event'], pending['text'], pending['thread'])
            self.fault('after-notice-post')
            self.notices_handled += 1
            self.owner.say(pending['line'])
            self.owner.mark_seen(pending['event'], pending['key'])
            for ev in pending.get('contributing', []):
                self.owner.mark_seen(ev, pending['key'])
            self.owner.remove_pending(pending)
            self.owner.commit()
            return
        if pending['stage'] == 'intake':
            self.fault('after-stage')
            if not self.bound():
                return
            standing = self.hold(pending)
            if standing == 'unknown':
                return
            if standing == 'replaced':
                self.owner.say('check: slack %s - reply for a replaced hold: %s' % (pending['thread'], pending['key']))
                pending['accepted'] = False
            else:
                try:
                    outcome = self.hold_intake.submit_answer(pending['key'], pending['answer'], pending['label'], pending.get('mode', 'done'))
                except SlackError as error:
                    self.detail = getattr(error, 'detail', '')
                    raise
                for line in outcome.lines:
                    self.owner.say(line)
                if outcome.stderr_note:
                    self.owner.say('check: slack %s - intake note: %s' % (pending['thread'], outcome.stderr_note))
                pending['accepted'] = outcome.accepted
                if not pending['accepted'] and not any(line.startswith(('skipped: ', 'refused: ')) for line in outcome.lines):
                    self.owner.say('check: slack %s - answer not applied: %s' % (pending['thread'], pending['key']))
            self.fault('after-delivery')
            pending['stage'] = 'ack'
            self.advanced += 1
            self.owner.commit()
            self.fault('after-answer')
        if pending['stage'] == 'ack':
            text = (
                'Answer recorded.'
                if pending['accepted']
                else 'Answer not applied: no matching open held decision, changed call, or reserved value. Firstmate has been notified.'
            )
            self.post('ack:' + pending['event'], text, pending['thread'])
            self.fault('after-ack')
            pending['stage'] = 'cursor'
            self.owner.commit()
        if pending['stage'] == 'cursor':
            self.owner.mark_seen(pending['event'], pending['key'])
            self.owner.remove_pending(pending)
            self.owner.commit()
            self.fault('after-cursor')

    def resume(self, reserved: int = 0) -> tuple[int, BaseException | None]:
        assert self.cap is not None
        remaining, deferred = self.cap - reserved, None
        for pending in list(self.owner.state['pending']):
            if remaining <= 0:
                break
            if pending.get('person') == 'second':
                continue
            advanced, handled = self.advanced, self.notices_handled
            try:
                self.publish(pending)
            except SlackError as error:
                if str(error) not in THREAD_ERRORS:
                    raise
                deferred = deferred or error
            remaining -= (self.advanced - advanced) + (self.notices_handled - handled)
        return remaining, deferred

    def start_requests(self) -> None:
        channel = self.owner.state.get('channel')
        if not channel or self.owner.state.get('intake_cursor') is not None:
            return
        self.owner_channel()
        latest = self.read_window(channel, limit=1)
        self.owner.state['intake_cursor'] = newest(latest.get('messages'))
        self.owner.commit()

    def _split_reads(self, owner_can: bool) -> None:
        self.owner_reads = None
        if not self.second or self.cap is None:
            return
        try:
            theirs = len(self.second_journal.their_threads(self.second))
        except (SecretCollision, SlackError, OSError, ValueError):
            return
        if not theirs:
            return
        mine = len(self.owner.request_threads()) if owner_can and self.owner.state.get('channel') else 0
        state = self.second_journal.state
        turn = state.get('read_turn')
        if self.cap == 1:
            if mine and turn == 'second':
                own, other, turn = 0, 1, 'owner'
            elif mine:
                own, other, turn = 1, 0, 'second'
            else:
                own, other = 0, 1
        else:
            share = -(-self.cap // 2)
            own, other = min(mine, share), min(theirs, self.cap - share)
            spare = self.cap - own - other
            extra = min(mine - own, spare)
            own, other = own + extra, other + min(theirs - other, spare - extra)
        before = (json.dumps(state.get('followup_pick')), state.get('read_turn'))
        state['followup_pick'] = {'reads': other, 'sweep': self.sweep_id}
        if turn is not None:
            state['read_turn'] = turn
        try:
            self.second_journal.commit()
        except (SecretCollision, SlackError, OSError, ValueError):
            raw_pick, old_turn = before
            if raw_pick == 'null':
                state.pop('followup_pick', None)
            else:
                state['followup_pick'] = json.loads(raw_pick)
            if old_turn is None:
                state.pop('read_turn', None)
            else:
                state['read_turn'] = old_turn
            self.followup_reads = 0
            return
        self.followup_reads = other
        self.owner_reads = own

    def _classify_request(self, message: Mapping[str, Any], *, second: bool = False, allowlisted: bool = True, owner_override: str | None = None) -> dict[str, Any] | None:
        win = self.second_journal.second_window() if second else self.owner.state
        return classify_dm_message(
            message,
            owner_id=owner_override or (self.second if second else self.config.dm_user),
            team=self.owner.state.get('team', ''),
            channel=win.get('channel', ''),
            second=second,
            allowed_authors=self.authors,
            allowlisted=allowlisted,
            read_mark=self.read_mark,
        )

    def _classify_followup(
        self,
        thread: str,
        message: Mapping[str, Any],
        *,
        second: bool = False,
        allowlisted: bool = True,
        allowed_authors: Container[str] | None = None,
    ) -> dict[str, Any] | None:
        channel = self.second_journal.thread_channel() if second else self.owner.state.get('channel', '')
        return classify_thread_reply(
            thread,
            message,
            team=self.owner.state.get('team', ''),
            channel=channel,
            second=second,
            second_user=self.second,
            window_user=self.second_journal.second_window().get('user', '') if second else '',
            owner_user=self.owner.state.get('user', ''),
            allowed_authors=self.authors if allowed_authors is None else allowed_authors,
            allowlisted=allowlisted,
            read_mark=self.read_mark,
        )

    def read_requests(self, remaining: int, second: bool = False) -> dict[str, Any] | None:
        journal = self.second_journal if second else self.owner
        win = journal.second_window() if second else journal.state
        channel, cursor = win.get('channel'), win.get('intake_cursor')
        if remaining <= 0 or not channel or cursor is None or (self.second_reads if second else self.window_reads):
            return None
        if any(
            row.get('kind') == 'request' and not failed(row) and (row.get('person') == 'second') == second and (not second or row.get('author') == self.second)
            for row in journal.state['pending']
        ):
            return None
        if second:
            self.second_channel()
        else:
            self.owner_channel()
        bounds = win.get('intake_bounds')
        bounds = bounds if isinstance(bounds, list) else []
        bound = bounds[-1] if bounds else None
        fields: dict[str, Any] = {'oldest': cursor, 'limit': REQUEST_PAGE}
        if bound:
            fields['latest'] = bound
        data = self.read_window(channel, second=second, **fields)
        if not isinstance(data.get('messages'), list):
            raise SlackError('unreadable_dm_history')
        window = [
            m for m in data['messages']
            if isinstance(m, dict) and isinstance(m.get('ts'), str) and SLACK_TS.fullmatch(m['ts'])
            and ts_key(m['ts']) > ts_key(cursor) and (not bound or ts_key(m['ts']) < ts_key(bound))
        ]
        paging = data.get('response_metadata')
        if data.get('has_more') or (isinstance(paging, dict) and paging.get('next_cursor')):
            if not window:
                raise SlackError('unreadable_dm_history')
            win['intake_bounds'] = bounds + [min((m['ts'] for m in window), key=ts_key)]
            journal.commit()
            return None
        return {'bounds': bounds, 'page': [(m, self._classify_request(m, second=second)) for m in sorted(window, key=lambda m: ts_key(m['ts']))]}

    def _ready_requests(self, plan: Mapping[str, Any] | None, *, second: bool = False) -> int:
        seen = self.second_journal.state['seen'] if second else self.owner.state['seen']
        return sum(1 for _, row in plan['page'] if row and row['event'] not in seen) if plan else 0

    def _ready_followups(self, read: Sequence[tuple[str, Sequence[dict[str, Any]]]], *, second: bool = False) -> int:
        seen = self.second_journal.state['seen'] if second else self.owner.state['seen']
        candidates = None if second or not self.unverified_authors else (self.authors | self.unverified_authors)
        journal = self.second_journal if second else self.owner
        total = 0
        for thread, msgs in read:
            if any(row.get('thread') == thread and row.get('kind') == 'followup' for row in journal.state['pending']):
                continue
            for msg in msgs:
                row = self._classify_followup(thread, msg, second=second, allowed_authors=candidates)
                if row and row['event'] not in seen:
                    if not second and row['author'] in self.unverified_authors:
                        break
                    total += 1
        return total

    def _read_followups(self, budget: int) -> tuple[list[tuple[str, list[dict[str, Any]]]], BaseException | None]:
        if budget <= 0 or not self.owner.state.get('channel'):
            return [], None
        threads = self.owner.request_threads()
        limit = self.cap if self.owner_reads is None else self.owner_reads
        assert limit is not None
        if not threads or limit <= 0:
            return [], None
        self.owner_channel()
        order = self.owner.select_followup_threads(threads, limit)
        read: list[tuple[str, list[dict[str, Any]]]] = []
        deferred: BaseException | None = None
        for thread in order:
            try:
                read.append((thread, self.new_replies(thread, self.owner.followup_cursor(thread), self.owner.thread_channel())))
            except SlackError as error:
                if str(error) not in THREAD_ERRORS:
                    raise
                deferred = deferred or error
        self.owner.rotate_followup_turns(order, len(threads))
        return read, deferred

    def _take_followups(self, read: Sequence[tuple[str, Sequence[dict[str, Any]]]], limit: int, *, second: bool = False) -> None:
        journal = self.second_journal if second else self.owner
        candidates = None if second or not self.unverified_authors else (self.authors | self.unverified_authors)
        for thread, msgs in read:
            moved, held = False, any(row.get('thread') == thread and row.get('kind') == 'followup' for row in journal.state['pending'])
            for msg in msgs:
                row = None if held else self._classify_followup(thread, msg, second=second, allowed_authors=candidates)
                if row and row['event'] not in journal.state['seen']:
                    if not second and row['author'] in self.unverified_authors:
                        break
                    if limit <= 0:
                        break
                    journal.set_followup_cursor(thread, msg['ts'])
                    pending = journal.stage(row)
                    moved = False
                    self.publish(pending)
                    limit -= 1
                    if any(kept is pending for kept in journal.state['pending']):
                        break
                elif not held:
                    journal.set_followup_cursor(thread, msg['ts'])
                    moved = True
            if moved:
                journal.commit()
            if limit <= 0:
                break

    def _take_in_requests(self, plan: Mapping[str, Any], remaining: int, *, second: bool = False, allow: Callable[[int], bool] | None = None) -> int:
        if second and self.rate_budget.deadline is not None:
            return self._take_in_requests_lane(plan, remaining, allow)
        journal = self.second_journal if second else self.owner
        win = journal.second_window() if second else journal.state
        bounds = plan['bounds']
        moved, finished = False, True
        for msg, row in plan['page']:
            if row and row['event'] not in journal.state['seen']:
                if remaining <= 0:
                    finished = False
                    break
                journal.settle_request(row, ack_channel=self.owner.state.get('channel') or '')
                win['intake_cursor'] = msg['ts']
                pending = journal.stage(row)
                moved = False
                self.publish(pending)
                remaining -= 1
                if any(held is pending for held in journal.state['pending']):
                    finished = False
                    break
            else:
                win['intake_cursor'] = msg['ts']
                moved = True
        if finished and bounds:
            if bounds[:-1]:
                win['intake_bounds'] = bounds[:-1]
            else:
                win.pop('intake_bounds')
            moved = True
        if moved:
            journal.commit()
        return remaining

    def _take_in_requests_lane(self, plan: Mapping[str, Any], remaining: int, allow: Callable[[int], bool] | None = None) -> int:
        journal = self.second_journal
        win, bounds = journal.second_window(), plan['bounds']
        lane, threads, gap = AckLane(self.clock), [], []
        finished, taken = True, 0
        self.ack_lane = lane
        self.rate_budget.ack_lane = lane
        try:
            for msg, row in plan['page']:
                if not (row and row['event'] not in journal.state['seen']):
                    gap.append(msg)
                    continue
                if remaining <= 0 or (allow is not None and not allow(taken)):
                    finished = False
                    break
                k = lane.add()
                if k >= 1:
                    lane.wait(lane.begun, lane.begun_at, k - 1)
                    if any(item['event'] == row['event'] for item in journal.state['pending']):
                        lane.wait(lane.done, lane.done_at, k - 1)
                if k >= 3:
                    lane.wait(lane.done, lane.done_at, k - 3)
                if lane.stop_at is not None:
                    finished = False
                    break
                skipped, gap = gap, []
                thread = PlaneThread(
                    target=lane.run,
                    args=(k, lambda skipped=skipped, msg=msg, row=row: self._lane_take_in(win, skipped, msg, row), self.clock.monotonic()),
                    name='fm-slack-ack-%d' % k,
                    daemon=True,
                )
                thread.start()
                threads.append(thread)
                remaining -= 1
                taken += 1
            for thread in threads:
                thread.join()
            for moment in lane.done_at:
                if moment is not None:
                    self.clock.after(moment)
        finally:
            self.ack_lane = None
            self.rate_budget.ack_lane = None
        if lane.errors:
            raise min(lane.errors, key=lambda pair: pair[0])[1]
        if lane.stop_at is not None:
            return remaining
        moved = False
        if finished:
            for msg in gap:
                win['intake_cursor'] = msg['ts']
                moved = True
        if finished and bounds:
            if bounds[:-1]:
                win['intake_bounds'] = bounds[:-1]
            else:
                win.pop('intake_bounds')
            moved = True
        if moved:
            journal.commit()
        return remaining

    def _lane_take_in(self, win: dict[str, Any], skipped: Sequence[Mapping[str, Any]], msg: Mapping[str, Any], row: dict[str, Any]) -> None:
        for earlier in skipped:
            win['intake_cursor'] = earlier['ts']
        self.second_journal.settle_request(row, ack_channel=self.owner.state.get('channel') or '')
        win['intake_cursor'] = msg['ts']
        pending = self.second_journal.stage(row)
        self.publish(pending)
        if any(held is pending for held in self.second_journal.state['pending']) and not pending.get('posted'):
            idx = self.ack_lane.index()  # type: ignore[union-attr]
            assert idx is not None
            self.ack_lane.stop(idx)  # type: ignore[union-attr]

    def take_requests(self, remaining: int, *, plan: Mapping[str, Any] | None = None) -> int:
        if plan is None:
            plan = self.read_requests(remaining)
        return self._take_in_requests(plan, remaining) if plan else remaining

    def take_in(self, budget: int) -> tuple[BaseException | None, int]:
        self._split_reads(budget > 0)
        if budget <= 0:
            return None, 0
        read, deferred = self._read_followups(budget)
        try:
            plan = self.read_requests(budget)
        except SlackError as error:
            if str(error) not in THREAD_ERRORS:
                raise
            plan, deferred = None, deferred or error
        followups, requests = self.owner.share_budget(budget, self._ready_followups(read), self._ready_requests(plan))
        left = budget - followups - requests
        self._take_followups(read, followups)
        self.request_plan = (plan,)
        try:
            p, self.request_plan = self.request_plan[0], None
            left += self.take_requests(requests, plan=p) if p else requests
        except SlackError as error:
            if str(error) not in THREAD_ERRORS:
                raise
            deferred = deferred or error
        finally:
            self.request_plan = None
        return deferred, left

    def _observe_second_cards(self, cached_only: bool = False) -> bool:
        if not self.bookkeeping.has_second_history(self.second) or 'reactions:read' not in set(self.owner.state.get('scopes') or []):
            return True
        cards = self.second_journal.state.setdefault('cards', {})
        everything = True
        channel = self.owner.state.get('channel', '')
        for _, record in list(self.owner.state.get('threads', {}).items()):
            if not isinstance(record, dict) or not isinstance(record.get('ts'), str):
                continue
            card_key = '%s/%s' % (channel, record['ts'])
            entry = cards.get(card_key, {})
            if record.get('retired') and entry.get('final'):
                continue
            reactions = self.reaction_cache.get(record['ts'])
            if reactions is None and cached_only:
                continue
            if reactions is None:
                try:
                    reactions = self.reactions_for(record['ts'])
                except SlackError as error:
                    if str(error) not in THREAD_ERRORS:
                        raise
                    if str(error) == 'slack_outcome_unknown':
                        everything = False
                    elif record.get('retired'):
                        cards.setdefault(card_key, {})['final'] = True
                        self.second_journal.commit()
                    continue
            members = sorted(
                {u for r in reactions if isinstance(r, dict) for u in r.get('users', []) if self.without_authority(u)}
                | set(entry.get('taps', {}))
                | self.bookkeeping.logged_reaction_members(record['ts'], channel)
            )
            recorded = [self._observe_second_taps(record, reactions, member) for member in members]
            everything = everything and all(recorded)
            if record.get('retired') and all(recorded) and not cached_only:
                cards.setdefault(card_key, {})['final'] = True
                self.second_journal.commit()
        return everything

    def _observe_second_taps(self, record: Mapping[str, Any], reactions: Sequence[Mapping[str, Any]], member: str) -> bool:
        if not member:
            return True
        from fm_slack_protocol import safe_item

        channel = self.owner.state.get('channel', '')
        card_key = '%s/%s' % (channel, record['ts'])
        entry = self.second_journal.state.setdefault('cards', {}).setdefault(card_key, {})
        taps = entry.setdefault('taps', {})
        attempts = entry.setdefault('attempts', {})
        now = {safe_item(r.get('name')) for r in reactions if isinstance(r, dict) and member in r.get('users', []) and isinstance(r.get('name'), str)}
        before = {e for e in taps.get(member, []) if isinstance(e, str)}
        counts = {e: n for e, n in (attempts.get(member) or {}).items() if isinstance(n, int) and not isinstance(n, bool)}
        kept = before & now
        for emoji, logged in self.bookkeeping.logged_reaction_attempts(record['ts'], member, channel).items():
            if logged > counts.get(emoji, 0):
                counts[emoji] = logged
                if emoji in now:
                    kept.add(emoji)
        complete = True
        for emoji in sorted(now - kept):
            attempt = counts.get(emoji, 0) + 1
            if not self.bookkeeping.refuse_second_attempt('decision_held_for_captain_reaction', record, emoji, attempt, author=member, second_id=self.second):
                complete = False
                break
            counts[emoji] = attempt
            kept.add(emoji)
        if sorted(kept) != sorted(before) or counts != (attempts.get(member) or {}):
            taps[member] = sorted(kept)
            attempts[member] = counts
            try:
                self.second_journal.commit()
            except SecretCollision:
                pass
        return complete

    def start_second(self) -> None:
        if not self.second or not self.owner.state.get('channel'):
            return
        win = self.second_journal.second_window()
        if win.get('user') and win.get('user') != self.second:
            kept = self.second_journal.state.setdefault('windows', {})
            kept[id_hash(win['user'])] = win
            back = kept.pop(id_hash(self.second), None)
            self.second_journal.state['second'] = back if isinstance(back, dict) and back.get('user') == self.second else {}
            self.second_journal.commit()
            win = self.second_journal.second_window()
        if win.get('hold') and win.get('user') == self.second:
            return
        same = win.get('user') == self.second
        if same and win.get('channel') and win.get('intake_cursor') is not None:
            return
        mark = self._enable_start() if not same and not self.arming else None
        if mark is not None:
            self.second_journal.state['second'] = {'user': self.second, 'intake_cursor': just_before(mark)}
            self.second_journal.commit()
            win, same = self.second_journal.second_window(), True
        opened = self.proof_of_this_run()
        if not DM_CHANNEL.fullmatch(opened.get('id') or '') or not opened.get('is_im'):
            raise SlackError('target_is_not_a_DM')
        if opened['id'] == self.owner.state.get('channel'):
            raise SlackError('second_dm_is_owner_dm')
        if same and win.get('intake_cursor') is not None:
            cursor = win['intake_cursor']
        else:
            cursor = newest(self.read_window(opened['id'], second=True, limit=1).get('messages'))
        self.second_journal.state['second'] = {'user': self.second, 'channel': opened['id'], 'intake_cursor': cursor}
        if same and isinstance(win.get('unplaced'), dict):
            self.second_journal.state['second']['unplaced'] = win['unplaced']
        self.second_journal.commit()
        self.second_proven = True

    def _enable_start(self) -> str | None:
        mark = self.second_journal.state.get('last_run')
        if not (isinstance(mark, str) and SLACK_TS.fullmatch(mark)):
            return None
        found = [] if self.clock_first is not None and self.second_journal.state.get('last_run_host') else [float(mark)]
        if self.clock_first is not None:
            found.append(max(0.0, float(self.clock_first) - self.config.poll_interval))
        return slack_ts(max(found)) if found else None

    def _second_episode(self, name: str) -> None:
        if self.second_journal.state.get('second_failure') == name:
            return
        try:
            if self.bookkeeping.second_log('second_window_failed', error=name):
                self.second_journal.say('slack: second person window failure: ' + name)
                self.second_journal.state['second_failure'] = name
                self.second_journal.commit()
        except SecretCollision:
            self.second_journal.restore()

    def _second_config(self) -> None:
        note = 'second_user_' + self.second_reason if self.second_reason not in ('', 'unset') else ''
        if note == self.second_journal.state.get('second_note', ''):
            return
        if note:
            if not self.bookkeeping.second_log(note, setting=SECOND_SETTING):
                return
            self.second_journal.state['second_note'] = note
        else:
            self.second_journal.state.pop('second_note', None)
        self.second_journal.commit()

    def _current_second_followup(self, line: str) -> dict[str, Any] | None:
        from fm_slack_protocol import FOLLOWUP_PREFIX, SECOND_FOLLOWUP_LABEL, USER_ID

        match = re.match(FOLLOWUP_PREFIX + '(' + SLACK_TS.pattern + r') to request (' + SLACK_TS.pattern + r')@(' + USER_ID.pattern + r') from \3: ' + SECOND_FOLLOWUP_LABEL.pattern, line)
        if not match:
            return None
        reply, thread, author, label_author = match.groups()
        if not self.second or author != self.second or label_author != author or self.second_journal.second_window().get('user') != author:
            return None
        ev = '/'.join([self.owner.state.get('team', ''), self.second_journal.thread_channel(), thread, reply, 'followup'])
        row = self.second_journal.state['seen'].get(ev)
        if isinstance(row, dict) and row.get('author') == author and row.get('reply') == reply and row.get('address') == '%s@%s' % (thread, author):
            return row
        return None

    def _can_emit_second_line(self, line: str) -> bool:
        from fm_slack_protocol import FOLLOWUP_PREFIX

        return not line.startswith(FOLLOWUP_PREFIX) or self._current_second_followup(line) is not None

    def _drop_stale_followups(self) -> None:
        kept = [row for row in self.second_journal.state['pending'] if not (row.get('kind') == 'followup' and row.get('person') == 'second' and row.get('author') != self.second)]
        lines = [line for line in self.second_journal.output if self._can_emit_second_line(line)]
        if len(kept) != len(self.second_journal.state['pending']) or lines != self.second_journal.output:
            self.second_journal.state['pending'] = kept
            self.second_journal.output = lines
            self.second_journal.state['outbox'] = lines
            self.second_journal.commit()

    def _resolve_hold(self) -> None:
        win = self.second_journal.second_window()
        if not win.get('hold') or win.get('user') != self.second or self.clock_first is None:
            return
        boundary = int(self.clock_first) + 1
        after = win.get('after') if isinstance(win.get('after'), str) and SLACK_TS.fullmatch(win['after']) else slack_ts(0)
        win.pop('hold')
        win.pop('after', None)
        win['intake_cursor'] = just_before(after)
        win['unplaced'] = {'after': after, 'before': slack_ts(boundary)}
        self.second_journal.commit()

    def _finish_unplaced_report(self) -> None:
        win = self.second_journal.second_window()
        report = win.get('unplaced_report')
        if not isinstance(report, dict):
            return
        event = report.get('event')
        if not isinstance(event, str):
            win.pop('unplaced_report')
            self.second_journal.commit()
            return
        if not self.bookkeeping.refusal_logged(event) and not self.bookkeeping.second_log(
            'second_intake_unplaced', count=report.get('count'), after=report.get('after'), before=report.get('before'), taken_in=True, event=event
        ):
            return
        win.pop('unplaced_report')
        self.second_journal.commit()

    def _report_unplaced(self) -> None:
        win = self.second_journal.second_window()
        self._finish_unplaced_report()
        span = win.get('unplaced')
        if not isinstance(span, dict) or not win.get('channel'):
            return
        after, before = span.get('after'), span.get('before')
        count = 0
        if isinstance(after, str) and isinstance(before, str) and SLACK_TS.fullmatch(after) and SLACK_TS.fullmatch(before):
            channel = self.second_channel()
            count = span.get('counted') if isinstance(span.get('counted'), int) and not isinstance(span.get('counted'), bool) else 0
            while True:
                walk = span.get('walk') if isinstance(span.get('walk'), str) and SLACK_TS.fullmatch(span.get('walk')) else before
                data = self.read_window(channel, second=True, oldest=just_before(after), latest=walk, limit=200)
                messages = data.get('messages')
                if not isinstance(messages, list):
                    raise SlackError('unreadable_dm_history')
                page = [m for m in messages if isinstance(m, dict) and isinstance(m.get('ts'), str) and SLACK_TS.fullmatch(m['ts']) and ts_key(after) <= ts_key(m['ts']) < ts_key(walk)]
                count += sum(1 for m in page if m.get('user') == self.second and human(m) and top_level(m))
                if not data.get('has_more'):
                    break
                if not page:
                    if not span.get('incomplete') and self.bookkeeping.second_log('second_intake_unplaced', complete=False, after=after, before=before):
                        span['incomplete'] = True
                        self.second_journal.commit()
                    return
                span['walk'] = min((m['ts'] for m in page), key=ts_key)
                span['counted'] = count
                self.second_journal.commit()
        if count:
            self.second_journal.say('slack: second person unplaced: %d message(s) typed between %s and %s were taken in; the plane cannot tell whether they came before or after the arm' % (count, after, before))
            win['unplaced_report'] = {'event': 'unplaced:%s:%s:%s' % (id_hash(win.get('user') or self.second), after, before), 'count': count, 'after': after, 'before': before}
        win.pop('unplaced')
        self.second_journal.commit()
        self._finish_unplaced_report()

    def _take_in_second(self, remaining: int, handed: int) -> BaseException | None:
        reads = self.second_reads
        from fm_slack import SCRUB_MARK

        self.read_mark = self.read_mark or SCRUB_MARK + os.urandom(6).hex() + SCRUB_MARK
        threads = self.second_journal.their_threads(self.second)
        reader = ThreadReader(
            clock=self.clock,
            threads=threads,
            entries=self.second_journal.state.setdefault('followups', {}) if threads and self.followup_reads > 0 else {},
            count=self.followup_reads,
            channel_getter=self.second_channel,
            cursor_getter=self.second_journal.followup_cursor,
            read_fn=self.new_replies,
        )
        reader.start()
        plan, taken, failure = None, 0, None
        try:
            plan = self.read_requests(max(remaining, 1), True)
            ready = self._ready_requests(plan, second=True)
            if remaining > 0 and plan:
                def allow(k: int) -> bool:
                    before = max(0, k - SHARE_READ_LAG)
                    reader.wait_for(before)
                    return k < self.second_journal.share_budget(remaining, self._ready_followups(reader.read_before(before), second=True), ready)[1]
                taken = remaining - self._take_in_requests(plan, remaining, second=True, allow=allow)
        except BaseException as error:
            failure = error
        reader.finish(self.rate_budget.deadline)
        read, deferred = self._apply_their_reads(reader)
        if failure is not None:
            raise failure
        waiting = self._ready_followups(read, second=True)
        ready = self._ready_requests(plan, second=True)
        if self.second_reads > reads:
            self.second_journal.state['backlog'] = plan is None or taken + ready + waiting > max(remaining, 0)
            if handed <= 0 and self.second_journal.state['backlog'] and (not self.hand_over_incomplete or self.owner_held_slot):
                self.second_journal.state['turn'] = 'second'
            self.second_journal.commit()
        if remaining <= 0:
            return deferred
        outer = self.apply_deadline
        if self.rate_budget.deadline is not None:
            self.apply_deadline = self.rate_budget.deadline + CUTOFF_JOIN - CHILD_END
        try:
            if max(0, remaining - taken) and any(msgs for _, msgs in read):
                with self.delivering():
                    self._take_followups(read, max(0, remaining - taken), second=True)
            else:
                self._take_followups(read, max(0, remaining - taken), second=True)
        finally:
            self.apply_deadline = outer
        return deferred

    def _apply_their_reads(self, reader: ThreadReader) -> tuple[list[tuple[str, list[dict[str, Any]]]], BaseException | None]:
        read: list[tuple[str, list[dict[str, Any]]]] = []
        deferred: BaseException | None = None
        done: list[str] = []
        starved = False
        fatal: BaseException | None = None
        for thread, outcome, value in reader.taken():
            if outcome == 'ok' and thread is not None:
                read.append((thread, value))
                done.append(thread)
            elif outcome == 'error' and thread is not None:
                deferred = deferred or value
                done.append(thread)
            elif outcome == 'stopped':
                starved = not done
                break
            else:
                fatal = value
                break
        if reader.picked and not done and fatal is None:
            starved = True
        if starved != bool(self.second_journal.state.get('threads_first')) and (starved or done):
            if starved:
                self.second_journal.state['threads_first'] = True
            else:
                self.second_journal.state.pop('threads_first', None)
            self.second_journal.commit()
        if reader.picked and len(done) < len(reader.threads):
            entries = self.second_journal.state.setdefault('followups', {})
            for turn, thread in enumerate([t for t in reader.order if t not in done] + done, start=1):
                entries.setdefault(thread, {'cursor': thread})['turn'] = turn
            self.second_journal.commit()
        if fatal is not None:
            raise fatal
        return read, deferred

    def second_poll(self, remaining: int, start: float | None = None) -> None:
        if (
            not self.bookkeeping.has_second_history(self.second)
            and not self.second_journal.state['pending']
            and not self.second_journal.state.get('second_failure')
            and not self.second_journal.state.get('second_note')
            and self.second_reason in ('', 'unset')
        ):
            return
        try:
            self._second_config()
            self.remember_safely()
        except SecretCollision:
            self.second_journal.restore()
            return
        try:
            self.bookkeeping.retry_unlogged()
        except (SecretCollision, OSError):
            pass
        try:
            self._drop_stale_followups()
        except (SecretCollision, OSError):
            self.second_journal.restore()
        if self.second_blocked:
            self._second_episode('secret_collides_with_their_label')
            return
        held, deferred = False, None
        try:
            with self.rate_budget.enforce(
                self.api,
                start=self.clock.monotonic() if start is None else start,
                second_channel_getter=lambda: self.second_journal.second_window().get('channel'),
            ):
                self.bookkeeping.retry_unlogged()
                if self.second:
                    if self.second_journal.second_window().get('hold') and self.second_journal.second_window().get('user') == self.second and self.clock_first is None:
                        self.api.call('auth.test')
                    self._resolve_hold()
                    self.start_second()
                    handed = remaining
                    for pending in list(self.second_journal.state['pending']):
                        if remaining <= 0:
                            break
                        if pending.get('person') != 'second':
                            continue
                        advanced = self.advanced
                        self.publish(pending)
                        remaining -= self.advanced - advanced
                    if self.second_journal.second_window().get('hold') and self.second_journal.second_window().get('user') == self.second:
                        held = True
                        self._second_episode('boundary_unknown')
                    else:
                        self._report_unplaced()
                        deferred = self._take_in_second(remaining, handed)
                self._observe_second_cards()
                if deferred:
                    raise deferred
        except SecretCollision:
            self.second_journal.restore()
            self._second_episode('secret_collides_with_marker')
        except SecondBudgetSpent:
            return
        except SlackError as error:
            self._second_episode(redact_sink(str(error)))
        else:
            if self.second_journal.state.get('second_failure') and not held:
                self.second_journal.state.pop('second_failure')
                self.second_journal.commit()

    def record_run_safely(self) -> None:
        if self.hand_over_incomplete and self.clock_last is None:
            return
        try:
            self.bookkeeping.record_completed_run(self.clock_last, self.owner.state.get('intake_cursor'))
        except (SecretCollision, SlackError, OSError, ValueError):
            pass

    def poll(self, part: Literal['both', 'owner', 'second'] = 'both') -> None:
        self.part = part
        self.started = self.custody.run_started if part == 'second' else self.clock.monotonic()
        self.begin_clock()
        self.reaction_cache = {}
        self.window_reads = 0
        self.second_reads = 0
        self.notices_handled = 0
        self.spent_notices = 0
        if not self.bound():
            self.ran_unbound = True
            return
        self.verify_target()
        self.owner_deferred = None
        if part == 'second':
            hand = self.bookkeeping.consume_cap_hand_over(self.config.sweep_id, self.custody.run_wall, self.cap)
            if hand.proven:
                self.note_date(hand.clock_first)
                self.note_date(hand.clock_last)
            self.hand_over_incomplete = not hand.proven
            self.owner_held_slot = hand.owner_held_slot
            self.followup_reads = hand.followup_reads
            try:
                self.custody.in_their_pass = True
                self.second_poll(hand.left, start=self.started)
            except (SlackError, OSError, ValueError, KeyError, TypeError):
                pass
            finally:
                self.custody.in_their_pass = False
            if hand.proven:
                self.record_run_safely()
            return
        try:
            if part == 'owner':
                if self.second:
                    self.bookkeeping.start_cap_hand_over(self.sweep_id, self.custody.run_wall)
            reserved, contested = self.bookkeeping.reserve_for_second(self.cap, self.second, part)
            try:
                owner_left = self._poll_work(reserved)
            except (SlackError, OSError, ValueError, KeyError, TypeError):
                self.bookkeeping.pass_turn(reserved, contested, 0)
                raise
            self.bookkeeping.pass_turn(reserved, contested, owner_left)
            left = owner_left + reserved
            if part == 'owner':
                if self.reaction_cache:
                    try:
                        self._observe_second_cards(cached_only=True)
                    except (SecretCollision, SlackError, OSError, ValueError):
                        pass
                if self.second:
                    self.bookkeeping.leave_cap(left, sweep_id=self.sweep_id, wall_now=self.custody.run_wall, clock_first=self.clock_first, clock_last=self.clock_last)
                if self.owner_deferred:
                    raise self.owner_deferred
                return
        except SourceUnbound:
            self.ran_unbound = True
            return
        if self.before_second is not None:
            self.before_second()
        self.custody.pace_between_passes(
            flush_early=lambda: self._flush_early_printed(),
            second_enabled=bool(self.second),
        )
        self.custody.in_their_pass = True
        try:
            self.second_poll(max(0, left))
        except (SlackError, OSError, ValueError, KeyError, TypeError):
            pass
        finally:
            self.custody.in_their_pass = False
        self.record_run_safely()
        if self.owner_deferred:
            raise self.owner_deferred

    def _flush_early_printed(self) -> None:
        if self.early_printed:
            self._clear_printed(self.early_printed)
            self.early_printed = []

    def _poll_work(self, reserved: int) -> int:
        start_error: BaseException | None = None
        try:
            self.start_requests()
        except SlackError as error:
            start_error = error
        remaining, deferred = self.resume(reserved)
        self.notices_handled = 0
        deferred = deferred or start_error
        if remaining <= 0:
            self._split_reads(False)
            self.owner_deferred = deferred
            return 0
        if self.owner.state['threads'] and not self.owner.state.get('channel'):
            self.prepare()
        if not self.skip_mirror:
            try:
                self.mirror()
            except SlackError as error:
                deferred = deferred or error
        if self.owner.state['threads']:
            self.scope_notice()
        for occurrence, record in self.tracked():
            if remaining <= 0:
                break
            advanced, spent = self.advanced, self.spent_notices
            try:
                remaining = self.read_thread(occurrence, record, remaining)
            except SlackError as error:
                if str(error) not in THREAD_ERRORS:
                    raise
                self.read_threads.discard(record['ts'])
                remaining -= (self.advanced - advanced) + (self.spent_notices - spent)
                deferred = deferred or error
        deferred = self.resolve() or deferred
        error, left = self.take_in(max(0, remaining - self.notices_handled))
        self.owner_deferred = deferred or error
        return left

    def retarget(self) -> bool:
        if not self.owner.state.get('user') or self.owner.state['user'] == self.config.dm_user:
            return False
        if [row for row in self.owner.state['pending'] if row.get('person') != 'second']:
            raise SlackError('dm_user_changed_with_pending_work')
        self.staging_only = True
        try:
            for occurrence, record in self.tracked():
                self.read_thread(occurrence, record, 10 ** 6)
        finally:
            self.staging_only = False
        try:
            recorded = self._observe_second_cards()
        except (SecretCollision, SlackError, OSError, ValueError):
            recorded = False
        if recorded is False:
            raise SlackError('refusal_not_recorded')
        if [row for row in self.owner.state['pending'] if row.get('person') != 'second']:
            raise SlackError('dm_user_changed_with_pending_work')
        if self._unread_requests() or self._unread_followups():
            raise SlackError('dm_user_changed_with_unread_requests')
        updates = self.dm_boundary()
        self.owner.state.update(updates)
        self.owner.state['threads'] = {}
        self.owner.state.pop('intake_bounds', None)
        self.owner.state.pop('followups', None)
        self.owner.state.pop('fair_last', None)
        self.owner.commit()
        self.second_journal.sync_owner_context(self.owner.state)
        self.dm_proven = True
        return True

    def _newer_messages(self, channel: str, cursor: str) -> Any:
        for message in self.api.pages('conversations.history', 'messages', channel=channel, oldest=cursor):
            if isinstance(message, dict) and isinstance(message.get('ts'), str) and SLACK_TS.fullmatch(message['ts']) and ts_key(message['ts']) > ts_key(cursor):
                yield message

    def _unread_requests(self) -> bool:
        channel, cursor = self.owner.state.get('channel'), self.owner.state.get('intake_cursor')
        if not channel or cursor is None:
            return False
        self.leaving_dm()
        for message in self._newer_messages(channel, cursor):
            row = self._classify_request(message, allowlisted=False, owner_override=self.owner.state.get('user'))
            if row and row['event'] not in self.owner.state['seen']:
                return True
        return False

    def _unread_followups(self) -> bool:
        threads = self.owner.request_threads()
        if not threads:
            return False
        self.leaving_dm()
        candidates = self.authors | self.unverified_authors
        for thread in threads:
            for message in self.new_replies(thread, self.owner.followup_cursor(thread)):
                row = self._classify_followup(thread, message, allowlisted=False, allowed_authors=candidates)
                if row and row['event'] not in self.owner.state['seen']:
                    return True
        return False

    def request_target(self, key: str) -> tuple[str, str, str | None]:
        ts, at, author = key.partition('@')
        if not at:
            if ts not in self.owner.request_threads():
                raise SlackError('unknown_request_thread')
            return ts, self.owner.state['channel'], None
        channel = self.second_journal.second_window().get('channel')
        if (
            not self.second
            or author != self.second
            or self.second_journal.second_window().get('user') != author
            or not channel
            or '/'.join([self.owner.state.get('team', ''), channel, ts, 'request']) not in self.second_journal.admitted_events()
        ):
            raise SlackError('unknown_request_thread')
        return ts, channel, 'second'

    def reply_to(self, thread: str, to: str, part: int, text: str) -> tuple[str, bool]:
        if not self.bound():
            raise SlackError('source_not_bound')
        if not self.owner.state.get('channel'):
            raise SlackError('dm_not_prepared')
        if not REQUEST_KEY.fullmatch(thread) or not (to == thread or (SLACK_TS.fullmatch(to) and to != thread.partition('@')[0])):
            raise SlackError('invalid_message_ts')
        root, channel, person = self.request_target(thread)
        if to != thread:
            if person == 'second':
                event = '/'.join([self.owner.state.get('team', ''), channel, root, to, 'followup'])
                row = self.second_journal.state['seen'].get(event)
                if not (isinstance(row, dict) and row.get('wake_emitted') is True and row.get('author') == self.second and row.get('address') == thread and row.get('reply') == to):
                    raise SlackError('unknown_reply_target')
            else:
                event = '/'.join([self.owner.state.get('team', ''), self.owner.state.get('channel', ''), root, to, 'followup'])
                if event not in self.owner.state['seen']:
                    raise SlackError('unknown_reply_target')
        answer = slack_escape(text.strip())
        if not answer:
            raise SlackError('empty_answer')
        if value_hits(text) or value_hits(answer):
            raise SecretCollision('secret_collides_with_marker')
        if len(answer) > ANSWER_LIMIT:
            raise SlackError('answer_too_long')
        event = 'reply:' + '/'.join([self.owner.state.get('team', ''), channel, root, root if to == thread else to, str(part)])
        try:
            ts = self.post(event, answer, root, person=person)
        except SourceUnbound:
            raise SlackError('source_not_bound') from None
        return ts, self.posted_fresh

    def read_message_formatted(self, thread: str, ts: str, *, include_context: bool = True) -> str:
        if not self.bound():
            raise SlackError('source_not_bound')
        if not self.owner.state.get('channel'):
            raise SlackError('dm_not_prepared')
        if not REQUEST_KEY.fullmatch(thread) or not (ts == thread or (SLACK_TS.fullmatch(ts) and ts != thread.partition('@')[0])):
            raise SlackError('invalid_message_ts')
        root, channel, person = self.request_target(thread)
        target_ts = root if ts == thread else ts
        self.row_channel({'person': person})
        read = self.scrubbed(lambda: self.messages(root, channel))
        message = next((m for m in read if isinstance(m, dict) and m.get('ts') == target_ts), None)
        if message is None:
            raise SlackError('message_not_found')
        valid = self._classify_request(message, second=bool(person)) if target_ts == root else self._classify_followup(root, message, second=bool(person))
        if not valid:
            raise SlackError('not_an_owner_message')
        body = permitted_full_text(message['text'], self.read_mark)
        return format_read_output(
            thread,
            ts,
            valid['kind'],
            message['user'],
            body,
            read,
            team=self.owner.state.get('team', ''),
            channel=channel,
            second=bool(person),
            second_user=self.second,
            owner_user=self.config.dm_user,
            window_user=self.second_journal.second_window().get('user', '') if person else '',
            allowed_authors=self.authors,
            read_mark=self.read_mark,
            include_context=include_context,
        )

    def _deliverable(self, bound: bool) -> list[str]:
        theirs: list[str] = []
        if self.part != 'owner':
            for line in self.second_lines():
                if (not self.second_blocked or not SECOND_WAKE.match(line)) and self._can_emit_second_line(line):
                    theirs.append(line)
        own = [] if self.part == 'second' else self.owner.output
        lines = own + theirs
        if not bound:
            lines = [line for line in lines if not line.startswith(OWNER_PREFIXES)]
        return [line for line in lines if not is_second_line(line)] + [line for line in lines if is_second_line(line)]

    def _has_request_line(self) -> bool:
        return any(line.startswith(OWNER_PREFIXES) for line in self.owner.output + self.second_lines())

    def _clear_printed(self, lines: Sequence[str]) -> None:
        remaining = list(lines)
        if self.second_lines():
            theirs = [line for line in remaining if line in self.second_journal.output]
            for line in theirs:
                remaining.remove(line)
            try:
                self.second_journal.printed(theirs, authorize_second_followup=self._current_second_followup)
            except (SecretCollision, SlackError, OSError):
                pass
        self.owner.printed(remaining)

    def _fit_line(self, line: str, room: int) -> str:
        if len(line) <= room or not line.startswith('check: slack request '):
            return line
        from fm_slack_protocol import REQUEST_SEGMENT

        match = REQUEST_SEGMENT.match(line)
        if match and line.startswith(match.group(0) + second_label(match.group(2)) + ' '):
            return self.second_journal.fit_request_line(line, room)
        return self.owner.fit_request_line(line, room)

    def _emit_plan(self, command: str, bound: bool, *, select: Callable[[str], bool] | None = None, queue: bool = True) -> tuple[list[str], list[str], bool]:
        lines = [line for line in self._deliverable(bound) if select is None or select(line)]
        queued = sum(1 for pending in self.owner.state['pending'] if pending.get('kind') == 'notice') if queue else 0
        return plan_wake_emission(
            lines,
            command=command,
            event_output=self.config.event_output,
            queued_notices=queued,
            sent_out=self.out.sent['out'],
            fit_line=self._fit_line,
            places_for_second=lambda is_sec: (self.second_journal if is_sec else self.owner).record_places(),
        )

    def _emit_write(self, plan: tuple[list[str], list[str], bool], *, clear: bool = True, already: Sequence[str] = ()) -> list[str]:
        texts, owed = plan[0], plan[1]
        sent = 0
        for text in texts:
            if not self.out.line('out', text):
                break
            sent += 1
        if len(texts) == len(owed):
            owed = owed[:sent]
        elif sent < len(texts):
            owed = []
        if clear and (owed or already):
            self._clear_printed(list(already) + list(owed))
        return list(owed)

    def emit_owner_first(self, command: str) -> None:
        self.fault('before-emit')

        def is_owner(line: str) -> bool:
            return not is_second_line(line)

        plan: tuple[list[str], list[str], bool] = ([], [], False)
        for attempt in range(2):
            if self._has_request_line():
                with self.delivering() as bound:
                    plan = self._emit_plan(command, bound, select=is_owner)
            else:
                plan = self._emit_plan(command, True, select=is_owner)
            if not plan[2] or attempt or not self.note_collision():
                break
        self.early_printed = self._emit_write(plan, clear=False)
        self.owner_printed = bool(self.early_printed)

    def emit(self, command: str) -> None:
        if not self.owner_printed:
            self.fault('before-emit')
        early = list(self.early_printed)
        rest = (lambda line: line not in early) if early else None
        plan: tuple[list[str], list[str], bool] = ([], [], False)
        for attempt in range(2):
            if self._has_request_line():
                with self.delivering() as bound:
                    plan = self._emit_plan(command, bound, select=rest, queue=not self.owner_printed)
            else:
                plan = self._emit_plan(command, True, select=rest, queue=not self.owner_printed)
            if not plan[2] or attempt or not self.note_collision():
                break
        self._emit_write(plan, already=early)
        self.early_printed = []
        self.owner_printed = False
        failed_keys = self.owner.failed_requests()
        try:
            failed_keys += self.second_journal.failed_requests()
        except (SlackError, OSError, ValueError):
            pass
        list_failed_requests(command, failed_keys, self.out)

    def report_failure(self, error: BaseException) -> int:
        name = redact_sink(str(error) if isinstance(error, SlackError) else 'local_state_or_response_error')
        if self.owner.state.get('failure') == name or name in self.reported:
            return 1
        line = redact_sink('slack: transport failure: ' + name + (': ' + self.detail if self.detail else ''))
        self.owner.say(line)
        self.owner.state['failure'] = name
        self.reported.add(name)
        try:
            self.owner.commit()
        except SecretCollision:
            self.out.diagnostic('out', line)
        return 1

    def note_collision(self) -> bool:
        name = 'secret_collides_with_marker'
        if self.owner.state.get('failure') == name or name in self.reported:
            return False
        self.report_failure(SecretCollision(name))
        return True

    def clear_failure(self) -> None:
        if self.owner.state.get('failure'):
            self.owner.state['failure'] = ''
            self.owner.commit()


def _home_dir(env: Mapping[str, str]) -> Path:
    return Path(env.get('FM_HOME') or ROOT.parent)


def _state_home(env: Mapping[str, str]) -> Path:
    return Path(env.get('FM_STATE_OVERRIDE') or (_home_dir(env) / 'state'))


def _state_root(env: Mapping[str, str], home: Path) -> Path:
    return Path(env.get('FM_STATE_OVERRIDE') or (home / 'state')) / STATE_KEY


class _HelpShown(Exception):
    """The usage text was asked for and has been printed; the run ends with status 0."""


def _parse_command(argv: Sequence[str], *, positional: bool = False, out: Out | None = None) -> tuple[str | None, str | None, str | None]:
    if not argv:
        return None, None, None
    command = argv[0]
    replay = None
    rest: list[str] = []
    index = 1
    while index < len(argv):
        if argv[index] == '--replay':
            if index + 1 >= len(argv):
                raise SlackError('missing_replay_path')
            replay = argv[index + 1]
            index += 2
            continue
        if argv[index] in ('-h', '--help'):
            help_body = {
                'mirror': 'Usage: fm-slack-mirror.sh [--replay transcript.json]\nMirror open captain calls into owner DM threads.',
                'poll': 'Usage: fm-slack-poll.sh [--replay transcript.json]\nDeliver authorized Slack signals through the keyed-answer intake, and take in new owner DM messages as acknowledged, woken requests.',
                'check': 'Usage: fm-slack-check.sh [arm|check|disarm|retarget] [--replay transcript.json]\n       fm-slack-check.sh resolve <request-ts>[@<member id>]',
            }.get(command, 'Usage: fm-slack-{mirror,poll,check}.sh [--replay transcript.json]')
            (out or Out()).diagnostic('out', help_body)
            raise _HelpShown
        rest.append(argv[index])
        index += 1
    if not positional:
        if rest:
            raise SlackError('unexpected_arguments')
        return command, replay, None
    if len(rest) != 1 or not REQUEST_KEY.fullmatch(rest[0]):
        raise SlackError('resolve_needs_one_request_ts')
    return command, replay, rest[0]


def _parse_flags(argv: Sequence[str], names: Mapping[str, str], usage: str, out: Out, switches: Mapping[str, str] | None = None) -> dict[str, Any]:
    options: dict[str, Any] = {}
    index = 0
    while index < len(argv):
        if argv[index] in ('-h', '--help'):
            out.diagnostic('out', usage)
            raise _HelpShown
        if argv[index] in (switches or {}):
            options[switches[argv[index]]] = True
            index += 1
            continue
        if argv[index] not in names or index + 1 >= len(argv) or names[argv[index]] in options:
            raise SlackError('invalid_arguments')
        options[names[argv[index]]] = argv[index + 1]
        index += 2
    return options


def _arm(state_dir: Path, home: Path, registrar: CheckRegistrar, out: Out) -> int:
    private_dir(state_dir)
    if state_dir.is_symlink():
        out.diagnostic('err', 'slack: refused: unsafe_state_path')
        return 1
    checks = [(CHECK_ID, 'check'), (SECOND_CHECK_ID, 'check-second')]
    shims = [(state_dir / (cid + '.check.sh'), state_dir / (cid + '.check-trust'), cid, action) for cid, action in checks]
    for shim, trust, _, _ in shims:
        if shim.is_symlink() or trust.is_symlink():
            out.diagnostic('err', 'slack: refused: unsafe_state_path')
            return 1
        if shim.exists() and not shim.is_file():
            out.diagnostic('err', 'slack: refused: unsafe_check_shim')
            return 1
    contents = [
        (
            '#!/usr/bin/env bash\n'
            'export FM_HOME=%s\n'
            'export FM_STATE_OVERRIDE=%s\n'
            'exec bash %s %s\n'
        ) % (shlex.quote(str(home)), shlex.quote(str(state_dir)), shlex.quote(str(ROOT / 'fm-slack-check.sh')), action)
        for _, _, _, action in shims
    ]
    if any(value_hits(content) for content in contents):
        raise SecretCollision('secret_collides_with_marker')
    for (shim, trust, cid, _), content in zip(shims, contents):
        with private_open(shim, 'w') as script:
            script.write(content)
        shim.chmod(0o700)
        if registrar.register(cid):
            for other, other_trust, other_id, _ in shims:
                if other_id != cid and other_trust.exists():
                    registrar.unregister(other_id)
                other.unlink(missing_ok=True)
                other_trust.unlink(missing_ok=True)
            out.diagnostic('err', 'slack: refused: check_registration_failed')
            return 1
    out.diagnostic('out', 'armed: state/%s.check.sh' % CHECK_ID)
    return 0


def _disarm(registrar: CheckRegistrar, out: Out) -> int:
    failed_ids = [cid for cid in (SECOND_CHECK_ID, CHECK_ID) if registrar.unregister(cid)]
    if failed_ids:
        out.diagnostic('out', 'slack: refused: check_unregistration_failed')
        return 1
    out.diagnostic('out', 'disarmed: state/%s.check.sh' % CHECK_ID)
    return 0


def _build_transport(config: PlaneConfig, replay_path: str | None, state_root: Path, env: Mapping[str, str], transport_factory: Callable[..., Any] | None) -> Any:
    if transport_factory is not None:
        params = inspect.signature(transport_factory).parameters
        return transport_factory() if not params else transport_factory(config, replay_path, state_root)
    if replay_path:
        return Replay(replay_path, state_root, token_present=bool(config.token))
    return NoNetwork() if 'FM_SLACK_NO_NETWORK' in env else Slack(config.token)


def _note_progress(out: Out) -> None:
    with contextlib.suppress(OSError):
        out.diagnostic('err', 'slack: request finished')


def _resolve_request(
    key: str,
    *,
    second_id: str,
    state_root: Path,
    home: Path,
    clock: Clock,
    out: Out,
    custody_factory: Callable[..., Any] | None = None,
) -> int:
    try:
        SecondBookkeeping.record_setting_id_prelock(second_id, state_root, ID_RECORD_WAIT)
        open_custody = custody_factory or PlaneCustody.open
        with open_custody(state_root, home=home, clock=clock) as custody:
            custody.bookkeeping.record_second_id(second_id)
            if '@' in key:
                custody.second.close_failed_request(key)
            else:
                custody.owner.close_failed_request(key)
    except (SlackError, OSError, ValueError, KeyError, TypeError) as error:
        error = redacted_error(error)
        out.diagnostic('err', 'slack: refused: ' + (str(error) if isinstance(error, SlackError) else 'local_state_or_response_error'))
        return 1
    out.diagnostic('out', 'resolved: slack request ' + key)
    return 0


def _reply_or_read(
    name: Literal['reply', 'read'],
    argv: Sequence[str],
    *,
    config: PlaneConfig,
    env: Mapping[str, str],
    stdin: str | None,
    out: Out,
    transport_factory: Callable[..., Any] | None,
    intake_for: Callable[[Path], HoldIntake],
    clock: Clock,
    custody_factory: Callable[..., Any] | None = None,
    plane_factory: Callable[..., Any] | None = None,
) -> int:
    try:
        try:
            if name == 'reply':
                options = _parse_flags(argv, {'--thread': 'thread', '--to': 'to', '--part': 'part', '--replay': 'replay'}, REPLY_USAGE, out)
                part = options.get('part', '1')
                if not options.get('thread') or not options.get('to') or not re.fullmatch('[0-9]{1,9}', part) or int(part) < 1:
                    raise SlackError('invalid_arguments')
            else:
                options = _parse_flags(argv, {'--thread': 'thread', '--message': 'message', '--replay': 'replay'}, READ_USAGE, out, {'--no-context': 'no_context'})
                if not options.get('thread'):
                    raise SlackError('invalid_arguments')
        except _HelpShown:
            return 0
        except SlackError as error:
            out.diagnostic('err', REPLY_REFUSAL + str(redacted_error(error)))
            return 2
        body_input = (stdin if stdin is not None else sys.stdin.read()) if name == 'reply' else ''
        home = _home_dir(env).resolve()
        state_root = _state_root(env, home)
        SecondBookkeeping.record_setting_id_prelock(config.second_user, state_root, ID_RECORD_WAIT)
        refuse_a_value_that_the_marker_holds(COMMAND_FIXED_TEXT[name])
        if config.state != 'on':
            raise SlackError(config.reason)
        transport = _build_transport(config, options.get('replay'), state_root, env, transport_factory)
        seed = transport.transcript.get('seed_state') if isinstance(getattr(transport, 'transcript', None), dict) else None
        pace = name == 'reply' and '@' in options['thread'] and bool(config.second_user)
        open_custody = custody_factory or PlaneCustody.open
        make_plane = plane_factory or SlackPlane
        with open_custody(state_root, home=home, clock=clock, pace_on_entry=pace, replay_seed=seed) as custody:
            plane = make_plane(config, custody, transport, intake_for(home), clock, out, env=env)
            plane.remember_safely()
            if name == 'read' and '@' in options['thread']:
                refuse_a_value_that_the_marker_holds(plane.second_fixed_texts())
            plane.verify_target()
            if name == 'reply':
                ts, was_fresh = plane.reply_to(options['thread'], options['to'], int(options.get('part', '1')), body_input)
                out.diagnostic('out', '%s: thread %s to %s part %s message %s' % ('replied' if was_fresh else 'already replied, nothing posted', options['thread'], options['to'], int(options.get('part', '1')), ts))
            else:
                thread = options['thread']
                target_ts = options.get('message') or thread
                whole = plane.read_message_formatted(thread, target_ts, include_context=not options.get('no_context'))
                if value_hits(out.sent['out'] + whole):
                    raise SecretCollision('secret_collides_with_marker')
                out.write('out', whole)
            return 0
    except (SlackError, OSError, ValueError, KeyError, TypeError) as error:
        err = redacted_error(error)
        out.diagnostic('err', REPLY_REFUSAL + (str(err) if isinstance(err, SlackError) else 'local_state_or_response_error'))
        return 1
    except RuntimeError as error:
        if str(error).startswith('FM_SLACK_FAULT='):
            return 75
        out.diagnostic('err', REPLY_REFUSAL + 'local_runtime_error')
        return 1


def run_plane(
    argv: Sequence[str],
    *,
    env: Mapping[str, str] | None = None,
    stdin: str | None = None,
    out: Out | None = None,
    transport_factory: Callable[..., Any] | None = None,
    hold_intake: HoldIntake | None = None,
    registrar: CheckRegistrar | None = None,
    clock: Clock | None = None,
    second_budget: float | None = None,
    second_io_wait: float | None = None,
    second_io_hook: Callable[[Callable[[], Any], bool], Any] | None = None,
    custody_factory: Callable[..., Any] | None = None,
    plane_factory: Callable[..., Any] | None = None,
) -> int:
    """Testable in-process entry point composing SlackPlane, PlaneCustody, HoldIntake, and Clock."""
    out = out or Out()
    clk = clock or SystemClock()
    with plane_env_scope(os.environ if env is None else env) as eff_env:
        if not argv:
            out.diagnostic('out', 'error: missing command')
            return 2
        if argv == ['--print-help-text']:
            body = stdin if stdin is not None else sys.stdin.read()
            out.diagnostic('out', body.rstrip('\n'))
            return 0
        reg = registrar or SubprocessCheckRegistrar(script_dir=ROOT, env=eff_env)

        def intake_for(home: Path) -> HoldIntake:
            return hold_intake or CaptainHoldIntake(home=home, state_dir=_state_home(eff_env), script_dir=ROOT, clock=clk, env=eff_env)

        if argv[0] in ('reply', 'read'):
            config = parse_plane_config(eff_env)
            return _reply_or_read(
                argv[0],  # type: ignore[arg-type]
                argv[1:],
                config=config,
                env=eff_env,
                stdin=stdin,
                out=out,
                transport_factory=transport_factory,
                intake_for=intake_for,
                clock=clk,
                custody_factory=custody_factory,
                plane_factory=plane_factory,
            )
        action = eff_env.get('FM_SLACK_CHECK_ACTION', '') if argv and argv[0] == 'check' else ''
        refusals: Literal['out', 'err'] = 'err' if action in ('arm', 'retarget', 'resolve') else 'out'
        try:
            command, replay_path, request_ts = _parse_command(argv, positional=action == 'resolve', out=out)
        except _HelpShown:
            return 0
        except SlackError as error:
            out.diagnostic(refusals, 'error: slack ' + str(error))
            return 2
        if command not in ('mirror', 'poll', 'check'):
            out.diagnostic('out', 'error: unknown command; use --help')
            return 2
        if action in ('disarm', 'resolve'):
            refuse_a_value_that_the_marker_holds(COMMAND_FIXED_TEXT[action])
        if action == 'disarm':
            return _disarm(reg, out)
        home = _home_dir(eff_env).resolve()
        state_dir = _state_home(eff_env)
        state_root = _state_root(eff_env, home)
        if action == 'resolve':
            assert request_ts is not None
            return _resolve_request(
                request_ts,
                second_id=second_user(eff_env)[0],
                state_root=state_root,
                home=home,
                clock=clk,
                out=out,
                custody_factory=custody_factory,
            )
        config = parse_plane_config(eff_env)
        intake = intake_for(home)
        if config.state != 'on':
            if action in ('arm', 'retarget'):
                out.diagnostic('err', 'slack: refused: ' + config.reason)
                return 1
            if config.state == 'refused' and command != 'check':
                out.diagnostic('out', 'slack: refused: ' + config.reason)
            list_failed_requests(command, read_open_failed_requests(state_root), out)
            return 0
        with contextlib.ExitStack() as stack:
            plane: SlackPlane | None = None
            code = 0
            try:
                run_origin = clk.monotonic()
                SecondBookkeeping.record_setting_id_prelock(config.second_user, state_root, ID_RECORD_WAIT)
                transport = _build_transport(config, replay_path, state_root, eff_env, transport_factory)
                transcript = getattr(transport, 'transcript', None)
                seed = transcript.get('seed_state') if isinstance(transcript, dict) else None
                skip_mirror = bool(isinstance(transcript, dict) and transcript.get('skip_mirror'))
                lock_wait = (SECOND_BUDGET if second_budget is None else second_budget) if action == 'check-second' else None
                first_deadline = (
                    run_origin + lock_wait + CUTOFF_JOIN - CHILD_END
                    if lock_wait is not None and config.second_user
                    else None
                )
                early_starter = (
                    (lambda started: EarlyProof(transport, config.second_user, started, intake.holding_binding, clk))
                    if first_deadline is not None and intake.is_bound(first_deadline)
                    else None
                )
                open_custody = custody_factory or PlaneCustody.open
                make_plane = plane_factory or SlackPlane
                custody = stack.enter_context(open_custody(
                    state_root,
                    home=home,
                    clock=clk,
                    lock_wait=lock_wait,
                    run_origin=run_origin,
                    pace_on_entry=action == 'check-second' and bool(config.second_user),
                    replay_seed=seed,
                    early_proof_starter=early_starter,
                    second_budget=second_budget,
                    second_io_wait=second_io_wait,
                    second_io_hook=second_io_hook,
                ))
                plane = make_plane(config, custody, transport, intake, clk, out, env=eff_env, skip_mirror=skip_mirror)
                if action in ('check', 'check-second'):
                    transport.on_reply = lambda: _note_progress(out)
                refuse_a_value_that_the_marker_holds(COMMAND_FIXED_TEXT.get(action, WAKE_FIXED_TEXT))
                plane.block_second_on_collision()
                plane.remember_safely()
                if action == 'arm':
                    plane.verify_target()
                if command == 'mirror':
                    if not plane.bound():
                        return 0
                    plane.verify_target()
                    plane.remember_safely()
                    try:
                        plane.mirror()
                    except SourceUnbound:
                        return 0
                    plane.clear_failure()
                elif command == 'poll':
                    plane.before_second = lambda: plane.emit_owner_first(command)
                    plane.poll()
                    if not plane.ran_unbound:
                        plane.clear_failure()
                else:
                    if action == 'retarget':
                        if plane.retarget():
                            out.diagnostic('out', 'retargeted: the old DM is no longer tracked; the DM of FM_SLACK_DM_USER is open and its starting point is recorded; the next poll takes in the requests sent after it')
                        else:
                            out.diagnostic('out', 'unchanged: FM_SLACK_DM_USER matches the DM already in use; nothing to retarget')
                    elif action == 'arm':
                        try:
                            plane.prepare(arm_second=True)
                        except SlackError as error:
                            out.diagnostic('err', 'slack: refused: ' + str(redacted_error(error)))
                            return 1
                        code = _arm(state_dir, _home_dir(eff_env), reg, out)
                    else:
                        check_id = SECOND_CHECK_ID if action == 'check-second' else CHECK_ID
                        if (state_dir / (check_id + '.check.sh')).is_file() and (state_dir / (check_id + '.check-trust')).is_file():
                            try:
                                plane.poll('second' if action == 'check-second' else 'owner')
                                if not plane.ran_unbound and action != 'check-second':
                                    plane.clear_failure()
                            except SecondBudgetSpent:
                                pass
                            except SlackError as error:
                                plane.report_failure(error)
                                if str(error) == 'dm_user_changed':
                                    code = 1
                if action not in ('arm', 'retarget'):
                    plane.emit(command)
                return code
            except SecondBudgetSpent:
                return 0
            except (SlackError, OSError, ValueError, KeyError, TypeError) as error:
                error = redacted_error(error)
                name = str(error) if isinstance(error, SlackError) else 'local_state_or_response_error'
                if action in ('arm', 'retarget'):
                    out.diagnostic('err', 'slack: refused: ' + name)
                elif plane is not None:
                    plane.report_failure(error)
                    try:
                        plane.emit(command)
                    except (SecretCollision, SecondBudgetSpent):
                        pass
                else:
                    out.diagnostic('out', 'slack: transport failure: ' + name)
                return 1
            except RuntimeError as error:
                if str(error).startswith('FM_SLACK_FAULT='):
                    return 75
                out.diagnostic(refusals, 'slack: refused: local_runtime_error' if action == 'arm' else 'slack: local_runtime_error')
                return 1


def main(argv: Sequence[str], out: Out | None = None) -> int:
    """Thin CLI entrypoint delegating directly to run_plane()."""
    os.umask(0o077)
    return run_plane(argv, out=out)


if __name__ == '__main__':
    run_out = Out()
    try:
        raise SystemExit(main(sys.argv[1:], run_out))
    except SlackError as error:
        run_out.diagnostic('out', 'error: slack ' + str(error))
        raise SystemExit(1)
    except Exception:
        run_out.diagnostic('err', 'slack: local_runtime_error')
        raise SystemExit(1)
