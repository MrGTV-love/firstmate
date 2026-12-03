#!/usr/bin/env python3
"""Slack decision-plane WAL, custody, dual actor journals, and rate budget.

Owns flock custody, atomic fsynced state commits with SecretCollision memory rollback,
JSONL request record stores, second-person bookkeeping/refusal logs, cross-run post
spacing, and bounded second-person I/O scheduling over an injected Clock.
"""
from __future__ import annotations

from collections.abc import Callable, Iterator, Mapping, Sequence
import contextlib
import copy
from dataclasses import dataclass
from datetime import datetime, timezone
import fcntl
import json
import math
import os
from pathlib import Path
import tempfile
import threading
import time
from typing import Any, Literal, Protocol, TypeVar
import weakref

from fm_slack import CALL, CUTOFF_JOIN, DeadlineSpent, PlaneThread, SecretCollision, SlackError, outbound_texts, private_dir, private_open, value_hits
from fm_slack_protocol import (
    AUTHOR_COLLISION_NOTICE,
    AUTHOR_WITHHELD,
    HELD_FOR_CAPTAIN,
    ID_RECORD_WAIT,
    LOCK_POLL,
    RECORD_FILE,
    REFUSAL_FILE,
    REFUSAL_QUEUE_FILE,
    REQUEST_ACK,
    REQUEST_PREFIX,
    REQUEST_SEGMENT,
    REQUEST_UNACKNOWLEDGED,
    REQUEST_UNKNOWN,
    SECOND_BUDGET,
    SECOND_CALL_BOUND,
    SECOND_FILE,
    SECOND_ID_ALT,
    SECOND_ID_FILE,
    SECOND_ID_HASH,
    SECOND_IO_WAIT,
    SECOND_POST_FILE,
    SECOND_POST_SPACING,
    SECOND_RECORD_FILE,
    SECOND_SCHEMA,
    SLACK_TS,
    THREAD_ERRORS,
    collision_outcome,
    escape_place,
    failed,
    flat,
    id_hash,
    post_fields,
    request_key,
    request_line,
    request_line_parts,
    safe_author,
    safe_item,
    second_label,
    serialize_with_spans,
    settle_request_row,
    shown_text,
    slack_ts,
    ts_key,
    REQUEST_LABEL,
)

T = TypeVar('T')
SECOND_POST_TURN = threading.Lock()


class Clock(Protocol):
    """Time source for budget deadlines, spacing waits, and cross-lane handoff."""

    def monotonic(self) -> float: ...
    def wall(self) -> float: ...
    def sleep(self, seconds: float) -> None: ...
    def after(self, moment: float) -> None: ...


class SystemClock:
    """Production wall/monotonic clock with precision tail sleep avoiding macOS timer overshoot."""

    def monotonic(self) -> float:
        return time.monotonic()

    def wall(self) -> float:
        return time.time()

    def sleep(self, seconds: float) -> None:
        if seconds <= 0:
            return
        until = time.monotonic() + seconds
        if seconds > 0.2:
            time.sleep(seconds - 0.17)
        while time.monotonic() < until:
            time.sleep(0.001)

    def after(self, moment: float) -> None:
        return None


class FakeClock:
    """Deterministic virtual clock supporting both shared and per-thread lane timing."""

    def __init__(
        self,
        start: float = 0.0,
        wall_start: float | None = None,
        *,
        post_wall_start: float | None = None,
        per_thread: bool = False,
    ) -> None:
        self._start = start
        self._shared_mono = start
        self._wall_base = time.time() + SECOND_POST_SPACING - start if wall_start is None else wall_start - start
        self._post_wall_base = time.time() + SECOND_POST_SPACING - start if post_wall_start is None else post_wall_start - start
        self._per_thread = per_thread
        self._thread_times: weakref.WeakKeyDictionary[threading.Thread, float] = weakref.WeakKeyDictionary()
        self._lock = threading.Lock()

    def monotonic(self) -> float:
        with self._lock:
            if self._per_thread:
                return self._thread_times.get(threading.current_thread(), self._start)
            return self._shared_mono

    def wall(self) -> float:
        return self._wall_base + self.monotonic()

    def post_wall(self) -> float:
        return self._post_wall_base + self.monotonic()

    def sleep(self, seconds: float) -> None:
        if seconds > 0:
            self.advance(seconds)

    def advance(self, seconds: float) -> None:
        with self._lock:
            if self._per_thread:
                tid = threading.current_thread()
                cur = self._thread_times.get(tid, self._start) + seconds
                self._thread_times[tid] = cur
                self._shared_mono = max(self._shared_mono, cur)
            else:
                self._shared_mono += seconds

    def after(self, moment: float) -> None:
        with self._lock:
            if self._per_thread:
                tid = threading.current_thread()
                cur = max(self._thread_times.get(tid, self._start), moment)
                self._thread_times[tid] = cur
                self._shared_mono = max(self._shared_mono, cur)
            else:
                self._shared_mono = max(self._shared_mono, moment)

    def reset(self, start: float, wall_start: float | None = None) -> None:
        with self._lock:
            self._start = start
            self._shared_mono = start
            if wall_start is not None:
                self._wall_base = wall_start - start
            self._thread_times.clear()


class SecondBudgetSpent(Exception):
    """Second-person Slack I/O budget exhausted; remaining work defers cleanly to the next sweep."""

    def __init__(self, sent: bool = True) -> None:
        super().__init__()
        self.sent = sent


class LookupFailed(SlackError):
    """Deduplication lookup failed after an attempted acknowledgement post."""


class AckUnknown(LookupFailed):
    """Complete lookup after an ambiguous second-person attempt found nothing."""


class SourceUnbound(Exception):
    """The slack-dm source was unbound at delivery time; staged work remains journaled."""


@dataclass(frozen=True)
class CapHandOver:
    """Verified sweep hand-over consumed by the second-person standing check."""

    left: int
    proven: bool
    clock_first: float | None
    clock_last: float | None
    owner_held_slot: bool
    followup_reads: int


def save_json_atomic(path: Path, value: Any) -> None:
    if path.is_symlink():
        raise SlackError('unsafe_state_path')
    text = json.dumps(value, ensure_ascii=False)
    if value_hits(text):
        collision_outcome('state')
    fd, name = tempfile.mkstemp(prefix='.slack-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as out:
            out.write(text)
            out.flush()
            os.fsync(out.fileno())
        os.replace(name, path)
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def write_atomically(path: Path, text: str) -> None:
    if path.is_symlink():
        raise OSError('unsafe')
    if value_hits(text):
        raise OSError('collides')
    fd, name = tempfile.mkstemp(prefix='.slack-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as out:
            out.write(text)
            out.flush()
            os.fsync(out.fileno())
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def read_open_failed_requests(state_root: Path) -> list[str]:
    """Read open failed request keys without acquiring a lock when the plane is off or refused."""
    found: list[str] = []
    for name in ('state.json', SECOND_FILE):
        path = state_root / name
        try:
            if path.is_symlink() or not path.exists():
                continue
            rows = json.loads(path.read_text()).get('pending', [])
            found += [request_key(row) for row in rows if isinstance(row, dict) and row.get('kind') == 'request' and failed(row)]
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
    return found


class ActorJournal:
    """Isolated WAL journal and request record store for one actor ('owner' or 'second')."""

    def __init__(
        self,
        *,
        role: Literal['owner', 'second'],
        state_path: Path,
        record_path: Path,
        schema: str,
        home: Path,
        io_runner: Callable[[Callable[[], T]], T],
        read_runner: Callable[[Callable[[], T]], T] | None = None,
        replay_seed: Mapping[str, Any] | None = None,
    ) -> None:
        self.role = role
        self.state_path = state_path
        self.record_path = record_path
        self.schema = schema
        self.home = home
        self.io_runner = io_runner
        self.read_runner = read_runner or io_runner
        self.replay_seed = replay_seed if isinstance(replay_seed, dict) else None
        self.changed = False
        self.settled: set[str] = set()
        self._owner_context: Mapping[str, Any] = {}
        self._state: dict[str, Any] | None = None
        self._output: list[str] | None = None
        if self.role == 'owner':
            self.restore()

    @property
    def state(self) -> dict[str, Any]:
        if self._state is None:
            self.restore()
        assert self._state is not None
        return self._state

    @state.setter
    def state(self, value: dict[str, Any]) -> None:
        self._state = value

    @property
    def output(self) -> list[str]:
        if self._output is None:
            self.restore()
        assert self._output is not None
        return self._output

    @output.setter
    def output(self, value: list[str]) -> None:
        self._output = value

    def invalidate(self) -> None:
        if self.role == 'second':
            self._state = None
            self._output = None

    def exists_on_disk(self) -> bool:
        return self.state_path.exists()

    def reload(self) -> None:
        self._state = self._load()

    def _load(self) -> dict[str, Any]:
        if self.role == 'owner':
            if self.state_path.is_symlink():
                raise SlackError('unsafe_state_path')
            if self.state_path.exists():
                state = json.loads(self.state_path.read_text())
                if state.get('schema') != self.schema:
                    raise SlackError('invalid_state_schema')
                state.setdefault('outbox', [])
            else:
                state = {
                    'schema': self.schema,
                    'threads': {},
                    'seen': {},
                    'pending': [],
                    'failure': '',
                    'outbox': [],
                }
                if self.replay_seed:
                    state['threads'] = copy.deepcopy(self.replay_seed.get('threads', {}))
                    state['seen'] = copy.deepcopy(self.replay_seed.get('seen', {}))
                    state['pending'] = copy.deepcopy(self.replay_seed.get('pending', []))
                    if isinstance(state['seen'], list):
                        state['seen'] = {event: {} for event in state['seen']}
            if self.replay_seed:
                for occurrence, record in self.replay_seed.get('threads', {}).items():
                    state['threads'].setdefault(occurrence, copy.deepcopy(record))
                seeded_seen = self.replay_seed.get('seen', {})
                if isinstance(seeded_seen, list):
                    seeded_seen = {event: {} for event in seeded_seen}
                for event, seen in seeded_seen.items():
                    state['seen'].setdefault(event, copy.deepcopy(seen))
            return state

        path = self.state_path

        def _read_second() -> str | None:
            if path.is_symlink():
                raise SlackError('unsafe_state_path')
            return path.read_text() if path.exists() else None

        raw = self.read_runner(_read_second)
        if raw is not None:
            state = json.loads(raw)
            if not isinstance(state, dict) or state.get('schema') != self.schema:
                raise SlackError('invalid_second_state')
        else:
            state = {'schema': self.schema}
        for key, empty in (('pending', []), ('seen', {}), ('outbox', []), ('ids', []), ('cards', {})):
            if not isinstance(state.get(key), type(empty)):
                state[key] = type(empty)()
        state['threads'] = {}
        for key in ('team', 'channel', 'user', 'scopes'):
            if key in self._owner_context:
                state[key] = self._owner_context[key]
        return state

    def sync_owner_context(self, owner_state: Mapping[str, Any]) -> None:
        self._owner_context = owner_state
        if self.role == 'second' and self._state is not None:
            for key in ('team', 'channel', 'user', 'scopes'):
                if key in owner_state:
                    self._state[key] = owner_state[key]
                else:
                    self._state.pop(key, None)

    def restore(self) -> None:
        loaded = self._load()
        self._state = loaded
        self._output = list(loaded['outbox'])

    def commit(self, *, synchronous: bool = False) -> None:
        try:
            if self.role == 'second' and not synchronous:
                snapshot = copy.deepcopy(self.state)
                path = self.state_path
                self.io_runner(lambda: save_json_atomic(path, snapshot))
            else:
                save_json_atomic(self.state_path, self.state)
        except SecretCollision:
            self.restore()
            raise
        self.changed = True

    def stage(self, row: dict[str, Any]) -> dict[str, Any]:
        for item in self.state['pending']:
            if item['event'] == row['event']:
                return item
        self.state['pending'].append(row)
        self.commit()
        return row

    def remove_pending(self, row: dict[str, Any]) -> None:
        self.state['pending'] = [p for p in self.state['pending'] if p is not row]

    def mark_seen(self, event: str, key: str, **extra: Any) -> None:
        self.state['seen'][event] = {'key': key, **extra}

    def say(self, line: str) -> None:
        line = flat(line)
        if line and (not self.output or self.output[-1] != line):
            self.output.append(line)
            self.state['outbox'] = list(self.output)

    def printed(
        self,
        lines: Sequence[str],
        *,
        authorize_second_followup: Callable[[str], dict[str, Any] | None] | None = None,
    ) -> None:
        kept = list(self.output)
        for line in lines:
            if line in kept:
                if self.role == 'second' and authorize_second_followup is not None:
                    row = authorize_second_followup(line)
                    if row is not None:
                        row['wake_emitted'] = True
                kept.remove(line)
        self.output = kept
        if self.state['outbox'] != self.output:
            self.state['outbox'] = list(self.output)
            self.commit()

    def record_entry(self, pending: Mapping[str, Any]) -> dict[str, Any]:
        entry: dict[str, Any] = {
            'ts': pending['thread'],
            'text': pending['text'],
            'shown': shown_text(pending),
            'replaced': bool(pending.get('replaced')),
            'extra_removed': int(pending.get('extra') or 0),
        }
        if pending.get('person') == 'second':
            entry['author'] = pending['author']
            entry['key'] = '%s@%s' % (pending['thread'], pending['author'])
        return entry

    def store_after(self, entry_text: str) -> tuple[str, int]:
        try:
            existing = self.record_path.read_bytes().decode('utf-8', 'replace')
        except OSError:
            existing = ''
        lead = '' if not existing or existing.endswith('\n') else '\n'
        return existing + lead + entry_text + '\n', len(existing) + len(lead)

    def write_record(self, pending: dict[str, Any], *, fault_point: str = '') -> None:
        if pending.get('recorded'):
            return
        if self.record_path.is_symlink():
            raise SlackError('unsafe_state_path')
        entry = json.dumps(self.record_entry(pending), ensure_ascii=True)
        if fault_point == 'record-write':
            raise SlackError('request_record_unwritable')
        if value_hits(self.store_after(entry)[0]):
            collision_outcome('record')
        size = 0
        try:
            lead = ''
            if self.record_path.exists():
                size = self.record_path.stat().st_size
                if size:
                    with open(self.record_path, 'rb') as probe:
                        probe.seek(-1, os.SEEK_END)
                        lead = '' if probe.read(1) == b'\n' else '\n'
            with private_open(self.record_path, 'a') as out:
                out.write(lead + entry + '\n')
                out.flush()
                os.fsync(out.fileno())
        except OSError:
            try:
                os.truncate(self.record_path, size)
            except OSError:
                pass
            raise SlackError('request_record_unwritable') from None
        pending['recorded'] = True

    def read_record(self, ts: str, author: str | None = None) -> dict[str, Any] | None:
        found = None
        try:
            lines = self.record_path.read_text().split('\n')
        except OSError:
            return None
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if isinstance(row, dict) and row.get('ts') == ts and row.get('author') == author:
                found = row
        return found

    def record_places(self) -> list[str]:
        path = self.record_path.resolve()
        try:
            first = str(path.relative_to(self.home))
        except ValueError:
            first = str(path)
        forms = [first, os.path.relpath(path, self.home)]
        return [escape_place(value) for index, value in enumerate(forms) if value not in forms[:index]]

    def request_wake_parts(self, pending: Mapping[str, Any], note: str = '') -> tuple[str, int, int]:
        places = self.record_places()
        return request_line_parts(
            pending['thread'],
            pending['author'],
            shown_text(pending),
            note,
            bool(pending.get('replaced')),
            place=places[0],
            fallbacks=places[1:],
            label=second_label(pending['author']) if pending.get('person') == 'second' else REQUEST_LABEL,
        )

    def request_wake_line(self, pending: Mapping[str, Any], note: str = '') -> str:
        return self.request_wake_parts(pending, note)[0]

    def fit_request_line(self, line: str, room: int) -> str:
        if len(line) <= room or not line.startswith(REQUEST_PREFIX):
            return line
        match = REQUEST_SEGMENT.match(line)
        second = bool(match) and line.startswith(match.group(0) + second_label(match.group(2)) + ' ')
        row = self.read_record(match.group(1), match.group(2) if second else None) if match else None
        if not row:
            return line
        places = self.record_places()
        return request_line(
            match.group(1),
            match.group(2),
            shown_text(row),
            match.group(3) or '',
            bool(row.get('replaced')),
            room,
            places[0],
            places[1:],
            second_label(match.group(2)) if second else REQUEST_LABEL,
        )

    def request_artifacts(self, row: dict[str, Any], *, ack_channel: str) -> list[tuple[str, list[tuple[str, list[tuple[int, int]]]]]]:
        artifacts: list[tuple[str, list[tuple[str, list[tuple[int, int]]]]]] = []

        def lifted(runs: Sequence[tuple[str, list[tuple[int, int]]]], count: int, start: int, mine: Mapping[str, Any]) -> list[tuple[str, list[tuple[int, int]]]]:
            out: list[tuple[str, list[tuple[int, int]]]] = []
            for field, spans in runs:
                if field != 'line':
                    out.append((field, spans))
                    continue
                shown_spans: list[tuple[int, int]] = []
                pos = start
                for ch in shown_text(mine)[:count]:
                    size = len(json.dumps(ch, ensure_ascii=False)[1:-1])
                    shown_spans.append((spans[pos][0], spans[pos + size - 1][1]))
                    pos += size
                out.append(('shown', shown_spans))
            return out

        def add_state(shape: str, note: str | None = None, tail: Mapping[str, Any] | None = None) -> None:
            state = copy.deepcopy(self.state)
            mine = dict(row)
            line: str | None = None
            count = start = 0
            if row.get('person') == 'second':
                if not any(held.get('event') == row['event'] for held in state['pending']):
                    window = state.get('second') if isinstance(state.get('second'), dict) else {}
                    state['second'] = dict(window, intake_cursor=row['thread'])
            else:
                state['intake_cursor'] = row['thread']
            mine.update(tail or {})
            if note is not None:
                line, count, start = self.request_wake_parts(mine, note)
                line = flat(line)
            index = next((n for n, held in enumerate(state['pending']) if held.get('event') == row['event']), None)
            if index is not None:
                if shape in ('staged', 'failed'):
                    state['pending'][index] = mine
                else:
                    del state['pending'][index]
            elif shape in ('staged', 'failed'):
                state['pending'].append(mine)
            if shape in ('delivered', 'failed') and line and (not state['outbox'] or state['outbox'][-1] != line):
                state['outbox'] = state['outbox'] + [line]
            if shape == 'delivered':
                state['seen'][mine['event']] = {'key': mine['key']}
            if shape == 'failed':
                mine.update(state='failed', owner='Main')
            leaves: list[tuple[Any, Any, str]] = [(mine, 'text', 'text'), (mine, 'shown', 'shown')]
            if line is not None:
                leaves.append((state['outbox'], len(state['outbox']) - 1, 'line'))
            text, runs = serialize_with_spans(state, False, leaves)
            artifacts.append((text, lifted(runs, count, start, mine)))

        attempted = {'recorded': True, 'attempted': True}
        add_state('staged')
        add_state('staged', None, attempted)
        add_state('staged', None, {**attempted, 'posted': True})
        for count in (1, 2):
            add_state('staged', None, {**attempted, 'tries': count})
            add_state('staged', None, {**attempted, 'lookups': count})
        add_state('delivered', '', {**attempted, 'posted': True})
        add_state('delivered', REQUEST_UNKNOWN, {**attempted, 'lookups': 3})
        add_state('failed', REQUEST_UNACKNOWLEDGED, {**attempted, 'tries': 3})
        if row.get('person') == 'second':
            for count in (0, 1, 2):
                more = {'tries': count} if count else {}
                add_state('staged', None, {**attempted, **more, 'looked_after': row['thread']})
                add_state('staged', None, {**attempted, **more, 'looked_after': row['thread'], 'clear': True})
        entry = self.record_entry(row)
        text, runs = serialize_with_spans(entry, True, [(entry, 'text', 'text'), (entry, 'shown', 'shown')])
        whole, base = self.store_after(text)
        artifacts.append((whole, [(field, [(a + base, b + base) for a, b in spans]) for field, spans in runs]))
        for body in outbound_texts(post_fields('ack:' + row['event'], REQUEST_ACK, row['thread'], row.get('channel') or ack_channel), wire=True):
            artifacts.append((body, []))
        for note in ('', REQUEST_UNKNOWN, REQUEST_UNACKNOWLEDGED):
            line, count, start = self.request_wake_parts(row, note)
            spans: list[tuple[int, int]] = []
            pos = start
            for ch in shown_text(row)[:count]:
                size = len(json.dumps(ch, ensure_ascii=False)[1:-1])
                spans.append((pos, pos + size))
                pos += size
            artifacts.append((line, [('shown', spans)]))
        return artifacts

    def settle_request(self, row: dict[str, Any], *, ack_channel: str) -> dict[str, Any]:
        settled = settle_request_row(row, lambda current: self.request_artifacts(current, ack_channel=ack_channel))
        self.settled.add(settled['event'])
        return settled

    def followup_cursor(self, thread: str) -> str:
        return self.state.get('followups', {}).get(thread, {}).get('cursor', thread)

    def set_followup_cursor(self, thread: str, ts: str) -> None:
        self.state.setdefault('followups', {}).setdefault(thread, {'cursor': thread, 'turn': 0})['cursor'] = ts

    def select_followup_threads(self, threads: Sequence[str], limit: int) -> list[str]:
        entries = self.state.get('followups', {})
        if len(threads) > limit:
            entries = self.state.setdefault('followups', {})
            last = max((item.get('turn', 0) for item in entries.values()), default=0)
            for thread in threads:
                if thread not in entries:
                    last += 1
                    entries[thread] = {'cursor': thread, 'turn': last}
        return sorted(threads, key=lambda t: (entries.get(t, {}).get('turn', 0), ts_key(t)))[:limit]

    def rotate_followup_turns(self, visited: Sequence[str], total_count: int) -> None:
        if total_count > len(visited) and visited:
            entries = self.state.setdefault('followups', {})
            for thread in visited:
                entries[thread]['turn'] = max(item.get('turn', 0) for item in entries.values()) + 1
            self.commit()

    def share_budget(self, budget: int, followups: int, requests: int) -> tuple[int, int]:
        if not followups or not requests:
            return min(followups, budget), min(requests, budget)
        if budget >= 2:
            first = min(followups, budget - 1)
            second = min(requests, budget - first)
            return first + min(budget - first - second, followups - first), second
        turn = 'request' if self.state.get('fair_last') == 'followup' else 'followup'
        self.state['fair_last'] = turn
        return (1, 0) if turn == 'followup' else (0, 1)

    def failed_requests(self) -> list[str]:
        return [request_key(row) for row in self.state['pending'] if row.get('kind') == 'request' and failed(row)]

    def close_failed_request(self, key: str) -> None:
        ts, _, author = key.partition('@')
        rows = [
            row for row in self.state['pending']
            if row.get('kind') == 'request'
            and row.get('thread') == ts
            and ((row.get('person') == 'second' and row.get('author') == author) if author else row.get('person') != 'second')
        ]
        if not rows:
            raise SlackError('no_pending_request')
        if not failed(rows[0]):
            raise SlackError('request_not_failed')
        self.state['pending'] = [row for row in self.state['pending'] if row is not rows[0]]
        self.state['seen'][rows[0]['event']] = {'key': rows[0]['key'], 'resolved': True}
        self.commit()

    def second_window(self) -> dict[str, Any]:
        window = self.state.get('second')
        return window if isinstance(window, dict) else {}

    def thread_channel(self) -> str:
        return (self.second_window().get('channel') or '') if self.role == 'second' else self.state.get('channel', '')

    def request_threads(self) -> list[str]:
        team, channel = self.state.get('team', ''), self.state.get('channel', '')
        found: set[str] = set()
        for event in self.state['seen']:
            parts = event.split('/')
            if channel and len(parts) == 4 and parts[:2] == [team, channel] and parts[3] == 'request' and SLACK_TS.fullmatch(parts[2]):
                found.add(parts[2])
        return sorted(found, key=ts_key)

    def their_threads(self, second_id: str) -> list[str]:
        win = self.second_window()
        if not second_id or win.get('user') != second_id or not win.get('channel'):
            return []
        team, channel = self.state.get('team', ''), win['channel']
        found: set[str] = set()
        for event in self.state['seen']:
            parts = event.split('/')
            if len(parts) == 4 and parts[:2] == [team, channel] and parts[3] == 'request' and SLACK_TS.fullmatch(parts[2]):
                found.add(parts[2])
        return sorted(found, key=ts_key)

    def admitted_events(self) -> set[str]:
        woken = {
            row['event'] for row in self.state['pending']
            if row.get('person') == 'second' and row.get('kind') == 'request' and failed(row) and isinstance(row.get('event'), str)
        }
        return set(self.state['seen']) | woken


class PostSpacingTracker:
    """Enforces cross-run and intra-run SECOND_POST_SPACING (1.05s) via state/slack-watch/second-post-at."""

    def __init__(self, state_root: Path, clock: Clock) -> None:
        self.state_root = state_root
        self.clock = clock
        self._leaving_turn = threading.Lock()
        self.post_left_at: float | None = None

    def their_spacing(self) -> tuple[Any, float]:
        try:
            text = (self.state_root / SECOND_POST_FILE).read_text()
        except FileNotFoundError:
            return None, 0.0
        except OSError:
            return OSError, SECOND_POST_SPACING
        try:
            began = float(text)
        except ValueError:
            return text, SECOND_POST_SPACING
        now = getattr(self.clock, 'post_wall', self.clock.wall)()
        if not math.isfinite(began) or began > now:
            return text, SECOND_POST_SPACING
        return text, min(SECOND_POST_SPACING, max(0.0, began + SECOND_POST_SPACING - now))

    def record_their_post(self) -> None:
        with SECOND_POST_TURN:
            path = self.state_root / SECOND_POST_FILE
            if path.is_symlink():
                raise OSError('unsafe_state_path')
            fd, name = tempfile.mkstemp(prefix='.slack-', dir=self.state_root)
            try:
                with os.fdopen(fd, 'w') as out:
                    out.write(repr(getattr(self.clock, 'post_wall', self.clock.wall)()))
                os.replace(name, path)
            finally:
                if os.path.exists(name):
                    os.unlink(name)

    def post_leaving(self) -> None:
        with self._leaving_turn:
            if self.post_left_at is not None:
                wait = self.post_left_at + SECOND_POST_SPACING - self.clock.monotonic()
                if wait > 0:
                    self.clock.sleep(wait)
            self.record_their_post()
            self.post_left_at = self.clock.monotonic()


def _append_id(root: Path, path: Path, digest: str) -> bool:
    try:
        if root.is_symlink() or path.is_symlink():
            return False
        private_dir(root)
        existing = path.read_text() if path.exists() else ''
        if digest in existing.split('\n'):
            return True
        lead = '' if not existing or existing.endswith('\n') else '\n'
        if value_hits(existing + lead + digest + '\n'):
            return False
        with private_open(path, 'a') as out:
            out.write(lead + digest + '\n')
            out.flush()
            os.fsync(out.fileno())
        return True
    except OSError:
        return False


def _bounded_append(root: Path, path: Path, digest: str, wait: float | None) -> bool:
    if wait is None:
        return _append_id(root, path, digest)
    done: list[bool] = []
    worker = PlaneThread(target=lambda: done.append(_append_id(root, path, digest)), name='fm-slack-id-record', daemon=True)
    worker.start()
    worker.join(wait)
    return bool(done) and done[0] is True


class SecondBookkeeping:
    """Owns second-ids, refusals.jsonl, refusal-queue.jsonl, cap hand-overs, and completion watermarks."""

    def __init__(
        self,
        state_root: Path,
        owner: ActorJournal,
        second: ActorJournal,
        io_runner: Callable[[Callable[[], Any]], Any],
        read_runner: Callable[[Callable[[], Any]], Any],
        clock: Clock,
    ) -> None:
        self.root = state_root
        self.owner = owner
        self.second = second
        self.io_runner = io_runner
        self.read_runner = read_runner
        self.clock = clock
        self.known_denied: set[str] = set()
        self.recorded: set[str] | None = self.recorded_id_hashes()

    @staticmethod
    def record_setting_id_prelock(second_id: str, state_root: Path, wait: float | None = ID_RECORD_WAIT) -> None:
        if not second_id:
            return
        digest = id_hash(second_id)
        for name in (SECOND_ID_FILE, SECOND_ID_ALT):
            if _bounded_append(state_root, state_root / name, digest, wait):
                return
        raise SlackError('second_id_unrecorded')

    def recorded_id_hashes(self) -> set[str] | None:
        found: set[str] = set()
        self.known_denied = found
        try:
            for name in (SECOND_ID_FILE, SECOND_ID_ALT, SECOND_FILE):
                path = self.root / name
                if name in (SECOND_ID_FILE, SECOND_ID_ALT):
                    if path.is_symlink():
                        return None
                    if not path.exists():
                        continue
                    found |= {line for line in path.read_text().split('\n') if SECOND_ID_HASH.fullmatch(line)}
                else:
                    def _read_second_file(p: Path = path) -> str | None:
                        if p.is_symlink():
                            raise OSError('unsafe_state_path')
                        return p.read_text() if p.exists() else None

                    raw = self.read_runner(_read_second_file)
                    if raw is None:
                        continue
                    data = json.loads(raw)
                    if not isinstance(data, dict):
                        return None
                    found |= {h for h in data.get('id_hashes') or [] if isinstance(h, str) and SECOND_ID_HASH.fullmatch(h)}
                    found |= {id_hash(i) for i in data.get('ids') or [] if isinstance(i, str)}
        except (OSError, ValueError, AttributeError, TypeError):
            return None
        return found

    def refresh_recorded(self) -> None:
        self.recorded = self.recorded_id_hashes()

    def without_authority(self, user: Any, *, dm_user: str, second_id: str) -> bool:
        if not isinstance(user, str) or not user or user == dm_user:
            return False
        if user == second_id or self.recorded is None:
            return True
        return id_hash(user) in self.recorded

    def denial_known(self, user: Any, *, second_id: str) -> bool:
        return user == second_id or (isinstance(user, str) and bool(user) and id_hash(user) in self.known_denied)

    def has_second_history(self, second_id: str) -> bool:
        return bool(second_id) or self.recorded is None or bool(self.recorded)

    def record_second_id(self, second_id: str) -> None:
        if not second_id:
            return
        digest = id_hash(second_id)
        written = False
        path = self.root / SECOND_ID_FILE
        try:
            if path.is_symlink():
                raise OSError('unsafe')
            existing = path.read_text() if path.exists() else ''
            lead = '' if not existing or existing.endswith('\n') else '\n'
            if digest in existing.split('\n'):
                written = True
            elif not value_hits(existing + lead + digest + '\n'):
                def append() -> None:
                    with private_open(path, 'a') as out:
                        out.write(lead + digest + '\n')
                        out.flush()
                        os.fsync(out.fileno())
                self.io_runner(append)
                written = True
        except OSError:
            pass
        try:
            hashes = self.second.state.setdefault('id_hashes', [])
            if digest not in hashes:
                hashes.append(digest)
                self.second.commit()
            written = True
        except (SecretCollision, SlackError, OSError, ValueError):
            pass
        if not written:
            raise SlackError('second_id_unrecorded')
        self.recorded = (self.recorded if self.recorded is not None else set()) | {digest}

    def log_refusal(self, reason: str, **fields: Any) -> None:
        entry = {'at': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'), 'reason': reason, **fields}
        path = self.root / REFUSAL_FILE
        if path.is_symlink():
            raise SlackError('unsafe_state_path')
        line = json.dumps(entry, ensure_ascii=True) + '\n'
        try:
            existing = path.read_bytes().decode('utf-8', 'replace') if path.exists() else ''
            lead = '' if not existing or existing.endswith('\n') else '\n'
            if value_hits(existing + lead + line):
                collision_outcome('record')

            def append() -> None:
                with private_open(path, 'a') as out:
                    out.write(lead + line)
                    out.flush()
                    os.fsync(out.fileno())

            self.io_runner(append)
        except OSError:
            raise SlackError('refusal_log_unwritable') from None

    def second_log(self, reason: str, **fields: Any) -> bool:
        try:
            self.log_refusal(reason, **fields)
        except SecretCollision:
            raise
        except SlackError:
            return False
        return True

    def notice_author_collision(self) -> None:
        if self.owner.state.get('author_collision_noticed'):
            return
        self.owner.say(AUTHOR_COLLISION_NOTICE)
        self.owner.state['author_collision_noticed'] = True
        try:
            self.owner.commit()
        except (SecretCollision, OSError):
            pass

    @staticmethod
    def read_rows(text: str) -> list[Any]:
        rows: list[Any] = []
        for line in text.split('\n'):
            try:
                rows.append(json.loads(line))
            except ValueError:
                continue
        return rows

    def refusal_logged(self, event: str) -> bool:
        try:
            lines = (self.root / REFUSAL_FILE).read_text().split('\n')
        except FileNotFoundError:
            lines = []
        except OSError:
            return False
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if isinstance(row, dict) and row.get('event') == event:
                return True
        return False

    def queue_refusal(self, entry: Mapping[str, Any]) -> bool:
        path = self.root / REFUSAL_QUEUE_FILE
        try:
            if path.is_symlink():
                return False
            existing = path.read_text() if path.exists() else ''
            if any(isinstance(row, dict) and row.get('event') == entry['event'] for row in self.read_rows(existing)):
                return True
            line = json.dumps(entry, ensure_ascii=True) + '\n'
            lead = '' if not existing or existing.endswith('\n') else '\n'
            if value_hits(existing + lead + line):
                return False

            def append() -> None:
                with private_open(path, 'a') as out:
                    out.write(lead + line)
                    out.flush()
                    os.fsync(out.fileno())

            self.io_runner(append)
            return True
        except OSError:
            return False

    @staticmethod
    def withheld_fields(entry: Mapping[str, Any]) -> dict[str, str]:
        author = entry.get('author')
        if not (isinstance(author, str) and author.startswith('sha256-id:')):
            return {}
        return {'withheld': AUTHOR_WITHHELD}

    def retry_unlogged(self) -> None:
        path = self.root / REFUSAL_QUEUE_FILE
        try:
            queued = [row for row in self.read_rows(path.read_text()) if isinstance(row, dict) and row.get('event')] if path.exists() else []
        except OSError:
            queued = []
        kept = []
        for entry in queued:
            reason = {'reply': 'decision_held_for_captain_reply', 'reaction': 'decision_held_for_captain_reaction'}.get(entry.get('kind'))
            fields: dict[str, Any] = {k: entry[k] for k in ('attempt',) if entry.get(k) is not None}
            fields.update(self.withheld_fields(entry))
            try:
                logged = reason is not None and (
                    self.refusal_logged(entry['event'])
                    or self.second_log(
                        reason,
                        detail=HELD_FOR_CAPTAIN,
                        author=entry.get('author'),
                        channel=entry.get('channel'),
                        thread=entry.get('thread'),
                        item=entry.get('item'),
                        event=entry['event'],
                        **fields,
                    )
                )
            except SecretCollision:
                logged = False
            if not logged:
                kept.append(entry)
        if queued and len(kept) != len(queued):
            try:
                write_atomically(path, ''.join(json.dumps(e, ensure_ascii=True) + '\n' for e in kept))
            except OSError:
                pass
        for entry in list(self.second.state.get('second_unlogged') or []):
            reason = {'reply': 'decision_held_for_captain_reply', 'reaction': 'decision_held_for_captain_reaction'}.get(entry.get('kind'))
            if reason is None:
                continue
            fields = {k: entry[k] for k in ('attempt',) if entry.get(k) is not None}
            fields.update(self.withheld_fields(entry))
            try:
                logged = self.refusal_logged(entry['event']) or self.second_log(
                    reason,
                    detail=HELD_FOR_CAPTAIN,
                    author=entry.get('author'),
                    channel=entry.get('channel'),
                    thread=entry.get('thread'),
                    item=entry.get('item'),
                    event=entry['event'],
                    **fields,
                )
            except SecretCollision:
                continue
            if logged:
                self.second.state['second_unlogged'] = [
                    e for e in self.second.state.get('second_unlogged') or [] if e is not entry and e != entry
                ]
                if not self.second.state['second_unlogged']:
                    self.second.state.pop('second_unlogged')
                self.second.commit()

    def refuse_second_attempt(
        self,
        reason: str,
        record: Mapping[str, Any],
        item: str,
        attempt: int | None = None,
        author: str | None = None,
        *,
        second_id: str,
    ) -> bool:
        item = safe_item(item)
        author = author or second_id
        literal = author
        author = safe_author(author)
        withheld = {'withheld': AUTHOR_WITHHELD} if author != literal else {}
        if withheld:
            self.notice_author_collision()
        team = self.owner.state.get('team', '')
        channel = self.owner.state.get('channel', '')
        event = '/'.join([team, channel, record['ts'], item if attempt is None else '%s#%d' % (item, attempt), author, 'second-refused'])
        if event in self.second.state['seen']:
            return True
        extra = {} if attempt is None else {'attempt': attempt}
        try:
            logged = self.refusal_logged(event) or self.second_log(
                reason,
                detail=HELD_FOR_CAPTAIN,
                author=author,
                channel=channel,
                thread=record['ts'],
                item=item,
                event=event,
                **withheld,
                **extra,
            )
            if not logged:
                raise SecretCollision('refusal_row_not_written')
        except SecretCollision:
            kind = 'reaction' if attempt is not None else 'reply'
            entry = {
                'event': event,
                'kind': kind,
                'author': author,
                'channel': channel,
                'thread': record['ts'],
                'item': item,
                'attempt': attempt,
                **withheld,
            }
            logged = self.queue_refusal(entry)
            if not logged:
                return False
        if logged:
            self.second.mark_seen(event, record['key'])
            try:
                self.second.commit()
            except SecretCollision:
                pass
            return True
        return False

    def logged_reaction_attempts(self, thread: str, member: str, channel: str) -> dict[str, int]:
        found: dict[str, int] = {}
        try:
            lines = (self.root / REFUSAL_FILE).read_text().split('\n')
        except OSError:
            return found
        safe = safe_author(member)
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if (
                isinstance(row, dict)
                and row.get('reason') == 'decision_held_for_captain_reaction'
                and row.get('thread') == thread
                and row.get('author') == safe
                and row.get('channel') == channel
                and isinstance(row.get('item'), str)
                and isinstance(row.get('attempt'), int)
                and not isinstance(row.get('attempt'), bool)
            ):
                found[row['item']] = max(found.get(row['item'], 0), row['attempt'])
        return found

    def logged_reaction_members(self, thread: str, channel: str) -> set[str]:
        found: set[str] = set()
        try:
            lines = (self.root / REFUSAL_FILE).read_text().split('\n')
        except OSError:
            return found
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if (
                isinstance(row, dict)
                and row.get('reason') == 'decision_held_for_captain_reaction'
                and row.get('thread') == thread
                and row.get('channel') == channel
                and isinstance(row.get('author'), str)
            ):
                found.add(row['author'])
        return found

    def start_cap_hand_over(self, sweep_id: str, wall_now: float) -> None:
        try:
            self.second.state['cap_left'] = {'left': 0, 'fresh': True, 'at': wall_now, 'sweep': sweep_id}
            self.second.commit()
        except (SecretCollision, SlackError, OSError, ValueError):
            pass

    def reserve_for_second(self, cap: int | None, second_id: str, part: str) -> tuple[int, bool]:
        if not second_id or cap is None:
            return 0, False
        if cap >= 2:
            return 1, False
        contested = False
        try:
            state = self.second.state
            contested = bool(state.get('backlog')) or any(
                isinstance(row, dict) and row.get('person') == 'second' and row.get('author') == second_id and not failed(row)
                for row in state['pending']
            )
            if not (contested and state.get('turn') == 'second'):
                return 0, contested
            state['turn'] = 'owner'
            if part == 'owner' and isinstance(state.get('cap_left'), dict):
                state['cap_left'] = dict(state['cap_left'], given=True)
            self.second.commit()
            return 1, contested
        except (SecretCollision, SlackError, OSError, ValueError):
            return 0, contested

    def pass_turn(self, reserved: int, contested: bool, owner_left: int) -> None:
        if reserved or not contested or owner_left > 0:
            return
        try:
            self.second.state['turn'] = 'second'
            self.second.commit()
        except (SecretCollision, SlackError, OSError, ValueError):
            pass

    def leave_cap(self, left: int, *, sweep_id: str, wall_now: float, clock_first: float | None, clock_last: float | None) -> None:
        try:
            self.second.state['cap_left'] = {
                'left': max(0, left),
                'fresh': True,
                'clock_first': clock_first,
                'clock_last': clock_last,
                'complete': True,
                'at': wall_now,
                'sweep': sweep_id,
            }
            self.second.commit()
        except (SecretCollision, SlackError, OSError, ValueError):
            pass

    def consume_cap_hand_over(self, sweep_token: str, wall_now: float, cap: int | None) -> CapHandOver:
        ledger = self.second.state.get('cap_left') if isinstance(self.second.state.get('cap_left'), dict) else {}
        proven = bool(sweep_token) and bool(ledger.get('fresh')) and ledger.get('sweep') == sweep_token and ledger.get('complete') is True
        left = ledger.get('left') if proven and isinstance(ledger.get('left'), int) and not isinstance(ledger.get('left'), bool) else 0
        self.second.state['second_started'] = wall_now
        clock_first = ledger.get('clock_first') if proven else None
        clock_last = ledger.get('clock_last') if proven else None
        if ledger.get('fresh'):
            self.second.state['cap_left'] = dict(ledger, fresh=False)
            try:
                self.second.commit()
            except (SecretCollision, SlackError, OSError, ValueError):
                left, proven, clock_first, clock_last = 0, False, None, None
        owner_held_slot = (
            bool(sweep_token)
            and bool(ledger.get('fresh'))
            and ledger.get('sweep') == sweep_token
            and ledger.get('complete') is not True
            and ledger.get('given') is not True
        )
        pick = self.second.state.get('followup_pick') if isinstance(self.second.state.get('followup_pick'), dict) else {}
        reads = pick.get('reads')
        followup_reads = reads if proven and pick.get('sweep') == sweep_token and isinstance(reads, int) and not isinstance(reads, bool) and 0 <= reads <= (cap or 0) else 0
        return CapHandOver(
            left=max(0, left),
            proven=proven,
            clock_first=clock_first,
            clock_last=clock_last,
            owner_held_slot=owner_held_slot,
            followup_reads=followup_reads,
        )

    def record_completed_run(self, clock_last: float | None, owner_cursor: str | None) -> None:
        found = [clock_last] if clock_last is not None else []
        if isinstance(owner_cursor, str) and SLACK_TS.fullmatch(owner_cursor) and owner_cursor != '0':
            found.append(float(owner_cursor))
        last = self.second.state.get('last_run')
        from_host = bool(self.second.state.get('last_run_host'))
        if not found:
            if isinstance(last, str):
                return
            self.second.state['last_run'], self.second.state['last_run_host'] = slack_ts(self.clock.wall()), True
            self.second.commit()
            return
        value = slack_ts(max(found))
        if not from_host and isinstance(last, str) and SLACK_TS.fullmatch(last) and ts_key(last) >= ts_key(value):
            return
        self.second.state.pop('last_run_host', None)
        if self.second.state.get('last_run') != value or from_host:
            self.second.state['last_run'] = value
            self.second.commit()


class AckLane:
    """Concurrent acknowledgement lane ensuring strict request order and post-start spacing."""

    def __init__(self, clock: Clock) -> None:
        self.clock = clock
        self.baton = threading.Lock()
        self.local = threading.local()
        self.begun: list[threading.Event] = []
        self.released: list[threading.Event] = []
        self.done: list[threading.Event] = []
        self.begun_at: list[float | None] = []
        self.done_at: list[float | None] = []
        self.stop_at: int | None = None
        self.errors: list[tuple[int, BaseException]] = []

    def add(self) -> int:
        for events in (self.begun, self.released, self.done):
            events.append(threading.Event())
        self.begun_at.append(None)
        self.done_at.append(None)
        return len(self.done) - 1

    def wait(self, events: Sequence[threading.Event], moments: Sequence[float | None], k: int) -> None:
        events[k].wait()
        if moments[k] is not None:
            self.clock.after(moments[k])  # type: ignore[arg-type]

    def stop(self, k: int) -> None:
        self.stop_at = k if self.stop_at is None else min(self.stop_at, k)

    def stopped_before(self, k: int) -> bool:
        return self.stop_at is not None and self.stop_at < k

    def run(self, k: int, body: Callable[[], None], started: float) -> None:
        self.clock.after(started)
        with self.baton:
            self.local.k = k
            try:
                body()
            except BaseException as error:
                self.errors.append((k, error))
                self.stop(k)
            finally:
                now = self.clock.monotonic()
                if self.begun_at[k] is None:
                    self.begun_at[k] = now
                self.done_at[k] = now
                for events in (self.begun, self.released, self.done):
                    events[k].set()

    def index(self) -> int | None:
        return getattr(self.local, 'k', None)

    def before_exchange(self) -> bool:
        k = self.index()
        assert k is not None
        self.baton.release()
        self.released[k].set()
        if k:
            self.wait(self.begun, self.begun_at, k - 1)
        return not self.stopped_before(k)

    def began(self) -> None:
        k = self.index()
        assert k is not None
        self.begun_at[k] = self.clock.monotonic()
        self.begun[k].set()

    def after_exchange(self) -> None:
        k = self.index()
        assert k is not None
        if k:
            self.wait(self.done, self.done_at, k - 1)
        self.baton.acquire()

    def committed(self) -> None:
        k = self.index()
        assert k is not None
        if self.stopped_before(k):
            raise SecondBudgetSpent()


class ThreadReader:
    """Background lane reading the second person's follow-up threads under the shared budget."""

    def __init__(
        self,
        *,
        clock: Clock,
        threads: Sequence[str],
        entries: Mapping[str, Mapping[str, Any]],
        count: int,
        channel_getter: Callable[[], str],
        cursor_getter: Callable[[str], str],
        read_fn: Callable[[str, str, str], list[dict[str, Any]]],
    ) -> None:
        self.clock = clock
        self.channel_getter = channel_getter
        self.cursor_getter = cursor_getter
        self.read_fn = read_fn
        self.results: list[tuple[str | None, str, Any]] = []
        self.picked: list[str] = []
        self.order: list[str] = []
        self.threads: list[str] = []
        self.moments: list[float] = []
        self.ended_at: float | None = None
        self.lane: threading.Thread | None = None
        self.ended = threading.Condition()
        self.over = False
        if count <= 0 or not threads:
            self.over = True
            return
        self.threads = list(threads)
        self.order = sorted(threads, key=lambda t: (t not in entries, entries.get(t, {}).get('turn', 0), ts_key(t)))
        self.picked = self.order[:count]

    def start(self) -> None:
        if not self.picked:
            return
        channel = self.channel_getter()
        cursors = [(thread, self.cursor_getter(thread)) for thread in self.picked]
        self.lane = PlaneThread(
            target=self.run,
            args=(cursors, channel, self.clock.monotonic()),
            name='fm-slack-thread-reads',
            daemon=True,
        )
        self.lane.start()

    def add(self, result: tuple[str | None, str, Any]) -> None:
        with self.ended:
            self.results.append(result)
            self.moments.append(self.clock.monotonic())
            self.ended.notify_all()

    def run(self, cursors: Sequence[tuple[str, str]], channel: str, started: float) -> None:
        self.clock.after(started)
        try:
            for thread, cursor in cursors:
                try:
                    messages = self.read_fn(thread, cursor, channel)
                except SecondBudgetSpent:
                    self.add((thread, 'stopped', None))
                    return
                except SlackError as error:
                    if str(error) not in THREAD_ERRORS:
                        self.add((thread, 'fatal', error))
                        return
                    self.add((thread, 'error', error))
                    continue
                self.add((thread, 'ok', messages))
        except BaseException as error:
            self.add((None, 'fatal', error))
        finally:
            with self.ended:
                self.ended_at = self.clock.monotonic()
                self.over = True
                self.ended.notify_all()

    def wait_for(self, k: int) -> None:
        with self.ended:
            while len(self.results) < k and not self.over:
                self.ended.wait()
            moment = self.moments[k - 1] if 0 < k <= len(self.moments) else (self.ended_at if k > len(self.moments) else None)
        if moment is not None:
            self.clock.after(moment)

    def read_before(self, k: int) -> list[tuple[str, list[dict[str, Any]]]]:
        with self.ended:
            return [(thread, value) for thread, outcome, value in self.results[:k] if outcome == 'ok' and thread is not None]

    def finish(self, deadline: float | None) -> None:
        if self.lane is None:
            return
        self.lane.join(max(0.0, (deadline if deadline is not None else self.clock.monotonic()) - self.clock.monotonic()))
        self.lane.join(CUTOFF_JOIN)
        if self.ended_at is not None:
            self.clock.after(self.ended_at)

    def taken(self) -> list[tuple[str | None, str, Any]]:
        with self.ended:
            return list(self.results)


class SecondRateBudget:
    """Enforces SECOND_BUDGET, SECOND_CALL_BOUND, AckLane coordination, and SECOND_POST_SPACING."""

    def __init__(self, clock: Clock, spacing: PostSpacingTracker, *, budget: float | None = None) -> None:
        self.clock = clock
        self.spacing = spacing
        self.budget = SECOND_BUDGET if budget is None else budget
        self.deadline: float | None = None
        self.slowest_call: float = 0.0
        self.last_post_start: float | None = None
        self.ack_lane: AckLane | None = None

    @contextlib.contextmanager
    def enforce(
        self,
        api: Any,
        *,
        start: float,
        second_channel_getter: Callable[[], str | None],
    ) -> Iterator[float]:
        bound = api.call
        earlier = api.__dict__.get('call')
        earlier_left = api.__dict__.get('time_left')
        deadline = start + self.budget
        if self.deadline is not None:
            deadline = min(deadline, self.deadline)
        slow = threading.Lock()
        self.last_post_start = None
        self.spacing.post_left_at = None

        def guarded(method: str, **fields: Any) -> Any:
            paced = method == 'chat.postMessage' and fields.get('channel') == second_channel_getter()
            lane = self.ack_lane if paced else None
            if lane is not None and lane.index() is None:
                lane = None
            ready = lane.before_exchange() if lane is not None else True
            try:
                if not ready:
                    raise SecondBudgetSpent(sent=False)
                if paced and self.last_post_start is not None:
                    wait = self.last_post_start + SECOND_POST_SPACING - self.clock.monotonic()
                    if wait > 0:
                        self.clock.sleep(wait)
                begun = self.clock.monotonic()
                with slow:
                    slowest = self.slowest_call
                if begun >= deadline or begun + slowest > deadline:
                    raise SecondBudgetSpent(sent=False)
                if paced:
                    try:
                        self.spacing.record_their_post()
                    except OSError:
                        raise SecondBudgetSpent(sent=False) from None
                    self.last_post_start = begun
                    if lane is not None:
                        lane.began()
                ends = min(deadline, begun + SECOND_CALL_BOUND)
                CALL.time_left = lambda: ends - self.clock.monotonic()
                if paced:
                    CALL.sending = self.spacing.post_leaving
                try:
                    return bound(method, **fields)
                except DeadlineSpent as cut:
                    raise SecondBudgetSpent(sent=getattr(cut, 'sent', True)) from None
                finally:
                    CALL.time_left = None
                    CALL.sending = None
                    with slow:
                        self.slowest_call = max(self.slowest_call, self.clock.monotonic() - begun)
            finally:
                if lane is not None:
                    lane.after_exchange()

        api.call = guarded
        api.time_left = lambda: deadline - self.clock.monotonic()
        outer, self.deadline = self.deadline, deadline
        try:
            yield deadline
        finally:
            self.deadline = outer
            if earlier is None:
                del api.call
            else:
                api.call = earlier
            if earlier_left is None:
                del api.time_left
            else:
                api.time_left = earlier_left


class PlaneCustody:
    """Transactional custody over state/slack-watch: flock, dual journals, spacing, and bookkeeping."""

    def __init__(
        self,
        *,
        state_root: Path,
        home: Path,
        clock: Clock,
        lock_file: Any,
        run_started: float,
        run_wall: float,
        their_check: bool,
        replay_seed: Mapping[str, Any] | None,
        early_proof: Any = None,
        second_budget: float | None = None,
        second_io_wait: float | None = None,
        second_io_hook: Callable[[Callable[[], Any], bool], Any] | None = None,
    ) -> None:
        self.state_root = state_root
        self.home = home
        self.clock = clock
        self._lock_file = lock_file
        self.run_started = run_started
        self.run_wall = run_wall
        self.their_check = their_check
        self.in_their_pass = False
        self.second_io_stalled = False
        self.early_proof = early_proof
        self.second_io_wait = SECOND_IO_WAIT if second_io_wait is None else second_io_wait
        self.second_io_hook = second_io_hook
        self.spacing = PostSpacingTracker(state_root, clock)
        self.rate_budget = SecondRateBudget(clock, self.spacing, budget=second_budget)
        self.owner = ActorJournal(
            role='owner',
            state_path=state_root / 'state.json',
            record_path=state_root / RECORD_FILE,
            schema='fm-slack-watch.v1',
            home=home,
            io_runner=lambda fn: fn(),
            replay_seed=replay_seed,
        )
        self.second = ActorJournal(
            role='second',
            state_path=state_root / SECOND_FILE,
            record_path=state_root / SECOND_RECORD_FILE,
            schema=SECOND_SCHEMA,
            home=home,
            io_runner=self.second_io,
            read_runner=self.second_read,
        )
        self.second.sync_owner_context(self.owner.state)
        self.bookkeeping = SecondBookkeeping(state_root, self.owner, self.second, self.second_io, self.second_read, clock)

    def second_read(self, step: Callable[[], T]) -> T:
        return self.second_io(step, write=False)

    def second_io(self, step: Callable[[], T], *, write: bool = True) -> T:
        if self.second_io_hook is not None:
            return self.second_io_hook(step, bool(self.their_check or self.in_their_pass))
        if self.their_check or self.in_their_pass:
            return step()
        if write and self.second_io_stalled:
            raise OSError('second_bookkeeping_stalled')
        outcome: list[tuple[bool, Any]] = []

        def run() -> None:
            try:
                outcome.append((True, step()))
            except BaseException as error:
                outcome.append((False, error))

        worker = PlaneThread(target=run, name='fm-slack-second-io', daemon=True)
        worker.start()
        worker.join(self.second_io_wait)
        if not outcome:
            self.second_io_stalled = self.second_io_stalled or write
            raise OSError('second_bookkeeping_stalled')
        finished, value = outcome[0]
        if not finished:
            raise value
        return value

    @staticmethod
    def acquire_lock(
        lock_file: Any,
        *,
        clock: Clock,
        run_started: float,
        spacing: PostSpacingTracker,
        wait: float | None = None,
        pace: bool = False,
        held: bool = False,
    ) -> None:
        """Acquire the state/slack-watch flock cleanly, pacing on second-post-at when requested."""
        waited = None
        while True:
            if held:
                held = False
            elif wait is None:
                fcntl.flock(lock_file, fcntl.LOCK_EX)
            else:
                while True:
                    try:
                        fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if clock.monotonic() - run_started >= wait:
                            lock_file.close()
                            raise SecondBudgetSpent() from None
                        clock.sleep(LOCK_POLL)
            record, rest = spacing.their_spacing() if pace else (None, 0.0)
            if rest <= 0 or (waited is not None and record == waited):
                return
            fcntl.flock(lock_file, fcntl.LOCK_UN)
            if wait is not None and clock.monotonic() + rest - run_started >= wait:
                lock_file.close()
                raise SecondBudgetSpent()
            clock.sleep(rest)
            waited = record

    def take_lock(self, wait: float | None, *, pace: bool = False, held: bool = False) -> None:
        self.acquire_lock(
            self._lock_file,
            clock=self.clock,
            run_started=self.run_started,
            spacing=self.spacing,
            wait=wait,
            pace=pace,
            held=held,
        )

    def pace_between_passes(
        self,
        flush_early: Callable[[], None] | None = None,
        *,
        second_enabled: bool = True,
    ) -> None:
        if not second_enabled or self.spacing.their_spacing()[1] <= 0:
            return
        if flush_early is not None:
            flush_early()
        self.take_lock(None, pace=True, held=True)
        self.owner.restore()
        self.second.sync_owner_context(self.owner.state)
        self.second.invalidate()

    def close(self) -> None:
        with contextlib.suppress(OSError):
            self._lock_file.close()

    @classmethod
    @contextlib.contextmanager
    def open(
        cls,
        state_root: Path,
        *,
        home: Path,
        clock: Clock,
        lock_wait: float | None = None,
        run_origin: float | None = None,
        pace_on_entry: bool = False,
        replay_seed: Mapping[str, Any] | None = None,
        early_proof_starter: Callable[[float], Any] | None = None,
        second_budget: float | None = None,
        second_io_wait: float | None = None,
        second_io_hook: Callable[[Callable[[], Any], bool], Any] | None = None,
    ) -> Iterator[PlaneCustody]:
        if state_root.is_symlink():
            raise SlackError('unsafe_state_path')
        private_dir(state_root)
        state_file = state_root / 'state.json'
        lock_path = state_root / 'lock'
        if state_file.is_symlink() or lock_path.is_symlink():
            raise SlackError('unsafe_state_path')
        run_started = clock.monotonic() if run_origin is None else run_origin
        run_wall = clock.wall()
        lock_file = private_open(lock_path, 'a')
        early = early_proof_starter(run_started) if early_proof_starter is not None else None
        early_proof = None
        custody: PlaneCustody | None = None
        try:
            cls.acquire_lock(
                lock_file,
                clock=clock,
                run_started=run_started,
                spacing=PostSpacingTracker(state_root, clock),
                wait=lock_wait,
                pace=pace_on_entry,
            )
        except BaseException:
            if early is not None:
                with contextlib.suppress(BaseException):
                    early.result()
            with contextlib.suppress(OSError):
                lock_file.close()
            raise
        if early is not None:
            early_proof = early.result()
        try:
            custody = cls(
                state_root=state_root,
                home=home,
                clock=clock,
                lock_file=lock_file,
                run_started=run_started,
                run_wall=run_wall,
                their_check=lock_wait is not None,
                replay_seed=replay_seed,
                early_proof=early_proof,
                second_budget=second_budget,
                second_io_wait=second_io_wait,
                second_io_hook=second_io_hook,
            )
            yield custody
        finally:
            if custody is not None:
                custody.close()
            else:
                with contextlib.suppress(OSError):
                    lock_file.close()
