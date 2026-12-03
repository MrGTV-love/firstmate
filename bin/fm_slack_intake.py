#!/usr/bin/env python3
"""Hold intake and check-registrar ports with production subprocess and in-memory adapters.

Isolates all calls to bin/fm-captain-hold.sh, bin/fm-fleet-snapshot.sh,
bin/fm-check-register.sh, bin/fm-check-unregister.sh, .lavish/bearings-board.html,
and state/decision-bindings shared flock custody.
"""
from __future__ import annotations

from collections.abc import Callable, Iterator, Mapping
import contextlib
from dataclasses import dataclass, field
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import threading
from typing import Any, ContextManager, Protocol

from fm_slack import SlackError, refuse_outbound
from fm_slack_journal import Clock, SecondBudgetSpent, SystemClock
from fm_slack_protocol import CHILD_END, LOCK_POLL, SOURCE, flat


@dataclass(frozen=True)
class HoldProbe:
    """Result of probing whether a held captain call is open (0), closed (1), or unreadable (2)."""

    rc: int
    identity: str


@dataclass(frozen=True)
class HoldSnapshot:
    """Backlog candidate rows and latest bearings-board card metadata."""

    rows: list[dict[str, Any]]
    board_generated: str | None
    board_cards: dict[str, dict[str, Any]]


@dataclass(frozen=True)
class AnswerOutcome:
    """Outcome of submitting a Slack answer to the keyed-answer intake."""

    accepted: bool
    lines: list[str]
    stderr_note: str


class HoldIntake(Protocol):
    """Port governing source binding custody, hold inspection, and keyed answer intake."""

    def is_bound(self, deadline: float | None = None) -> str | None: ...
    def holding_binding(self, deadline: float | None = None) -> ContextManager[bool]: ...
    def snapshot_candidates(self) -> HoldSnapshot: ...
    def probe_hold(self, key: str) -> HoldProbe: ...
    def submit_answer(self, key: str, answer: str, label: str, mode: str = 'done') -> AnswerOutcome: ...


class CheckRegistrar(Protocol):
    """Port governing standing watcher check registration and unregistration."""

    def register(self, check_id: str) -> int: ...
    def unregister(self, check_id: str) -> int: ...


def _run_stripped_child(
    script_dir: Path,
    script: str,
    *args: str,
    text: str | None = None,
    deadline: float | None = None,
    clock: Clock | None = None,
    base_env: Mapping[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    """Execute a repository bash helper with SLACK_* stripped and refuse_outbound enforced."""
    handed: dict[str, Any] = {'child argument %d' % n: str(argument) for n, argument in enumerate(args)}
    if text is not None:
        handed['child input'] = text
    refuse_outbound(handed)
    src_env = os.environ if base_env is None else base_env
    env = {key: value for key, value in src_env.items() if not key.startswith('SLACK_')}
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    command = ['bash', str(script_dir / script), *args]
    if deadline is None:
        return subprocess.run(command, input=text, text=True, capture_output=True, check=False, env=env, umask=0o077)
    clk = clock or SystemClock()
    with subprocess.Popen(
        command,
        stdin=None if text is None else subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
        umask=0o077,
    ) as process:
        try:
            left = deadline - clk.monotonic()
            if left <= 0:
                raise subprocess.TimeoutExpired(command, 0)
            stdout, stderr = process.communicate(text, timeout=left)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
            raise
        except BaseException:
            process.kill()
            raise
    if clk.monotonic() > deadline:
        raise subprocess.TimeoutExpired(command, 0)
    return subprocess.CompletedProcess(command, process.returncode, stdout, stderr)


def read_board_snapshot(home: Path) -> tuple[str | None, dict[str, dict[str, Any]]]:
    path = home / '.lavish/bearings-board.html'
    if not path.is_file() or path.is_symlink():
        return None, {}
    match = re.search(r'<script id="bearings-data" type="application/json">\s*(.*?)\s*</script>', path.read_text(), re.S)
    if not match:
        return None, {}
    try:
        data = json.loads(match.group(1))
    except ValueError:
        return None, {}
    if not isinstance(data, dict):
        return None, {}
    cards = {
        card.get('key'): card
        for card in data.get('captains_call', [])
        if isinstance(card, dict) and card.get('key')
    }
    return data.get('generated'), cards


class CaptainHoldIntake:
    """Production HoldIntake backed by fm-captain-hold.sh, fm-fleet-snapshot.sh, and decision-bindings flock."""

    def __init__(
        self,
        *,
        home: Path,
        state_dir: Path,
        script_dir: Path,
        clock: Clock | None = None,
        env: Mapping[str, str] | None = None,
    ) -> None:
        self.home = home
        self.state_dir = state_dir
        self.script_dir = script_dir
        self.clock = clock or SystemClock()
        self.env = env
        self._local = threading.local()

    def is_bound(self, deadline: float | None = None) -> str | None:
        if deadline is None:
            result = _run_stripped_child(self.script_dir, 'fm-captain-hold.sh', 'binding', SOURCE, base_env=self.env)
        else:
            if self.clock.monotonic() >= deadline - CHILD_END:
                raise SecondBudgetSpent(sent=False)
            try:
                result = _run_stripped_child(
                    self.script_dir,
                    'fm-captain-hold.sh',
                    'binding',
                    SOURCE,
                    deadline=deadline - CHILD_END,
                    clock=self.clock,
                    base_env=self.env,
                )
            except subprocess.TimeoutExpired:
                raise SecondBudgetSpent(sent=False) from None
        if result.returncode:
            return None
        return result.stdout.strip()

    @contextlib.contextmanager
    def holding_binding(self, deadline: float | None = None) -> Iterator[bool]:
        depth = getattr(self._local, 'depth', 0)
        if depth:
            self._local.depth = depth + 1
            try:
                yield bool(getattr(self._local, 'bound', False))
            finally:
                self._local.depth -= 1
            return
        try:
            held = os.open(self.state_dir / 'decision-bindings', os.O_RDONLY)
        except FileNotFoundError:
            held = None
        except OSError:
            raise SlackError('binding_lock_unavailable') from None
        try:
            if held is not None:
                if deadline is None:
                    fcntl.flock(held, fcntl.LOCK_SH)
                else:
                    while True:
                        try:
                            fcntl.flock(held, fcntl.LOCK_SH | fcntl.LOCK_NB)
                            break
                        except BlockingIOError:
                            if self.clock.monotonic() >= deadline:
                                raise SecondBudgetSpent() from None
                            self.clock.sleep(max(0.0, min(LOCK_POLL, deadline - self.clock.monotonic())))
            bound = bool(self.is_bound(deadline))
            self._local.depth = 1
            self._local.bound = bound
            try:
                yield bound
            finally:
                self._local.depth = 0
        finally:
            if held is not None:
                os.close(held)

    def snapshot_candidates(self) -> HoldSnapshot:
        result = _run_stripped_child(self.script_dir, 'fm-fleet-snapshot.sh', '--contribution-input', base_env=self.env)
        if result.returncode:
            raise SlackError('backlog_unavailable')
        snapshot = json.loads(result.stdout)
        rows = snapshot['backlog'].get('records', []) if snapshot.get('backlog', {}).get('present') else []
        board_generated, board_cards = read_board_snapshot(self.home)
        return HoldSnapshot(rows=rows, board_generated=board_generated, board_cards=board_cards)

    def probe_hold(self, key: str) -> HoldProbe:
        result = _run_stripped_child(self.script_dir, 'fm-captain-hold.sh', 'open', key, '--identity', base_env=self.env)
        if result.returncode not in (0, 1, 2):
            raise SlackError('open_probe_failed')
        return HoldProbe(rc=result.returncode, identity=result.stdout.strip() or 'unknown')

    def submit_answer(self, key: str, answer: str, label: str, mode: str = 'done') -> AnswerOutcome:
        row = '\t'.join([key, flat(answer), flat(label), mode]) + '\n'
        result = _run_stripped_child(
            self.script_dir,
            'fm-captain-hold.sh',
            'answers',
            '--any-origin',
            '--source',
            SOURCE,
            text=row,
            base_env=self.env,
        )
        lines = result.stdout.splitlines()
        if not any(line.startswith('answers: ') for line in lines):
            error = SlackError('answer_intake_failed')
            error.detail = flat(result.stderr).strip()[:200]  # type: ignore[attr-defined]
            raise error
        return AnswerOutcome(
            accepted=any(line.startswith('closed: ') for line in lines),
            lines=[line for line in lines if not line.startswith('answers: ')],
            stderr_note=flat(result.stderr).strip()[:200],
        )


class SubprocessCheckRegistrar:
    """Production CheckRegistrar wrapping fm-check-register.sh and fm-check-unregister.sh."""

    def __init__(self, *, script_dir: Path, env: Mapping[str, str] | None = None) -> None:
        self.script_dir = script_dir
        self.env = env

    def register(self, check_id: str) -> int:
        return _run_stripped_child(self.script_dir, 'fm-check-register.sh', check_id, base_env=self.env).returncode

    def unregister(self, check_id: str) -> int:
        return _run_stripped_child(self.script_dir, 'fm-check-unregister.sh', check_id, base_env=self.env).returncode


@dataclass
class InMemoryHoldRecord:
    """One synthetic hold entry managed by InMemoryHoldIntake."""

    id: str
    title: str = ''
    hold_kind: str = 'captain'
    state: str = 'held'
    hold_reason: str = ''
    body_lines: list[str] = field(default_factory=list)
    identity: str = '2026-10-01T00:00:00Z#0'
    open: bool = True
    resolutions: list[dict[str, Any]] = field(default_factory=list)


class InMemoryHoldIntake:
    """Fast in-process HoldIntake adapter for behavioral tests without subprocesses."""

    def __init__(
        self,
        *,
        bound: str | None = 'any-origin',
        holds: list[dict[str, Any] | InMemoryHoldRecord] | None = None,
        board: tuple[str | None, dict[str, dict[str, Any]]] = (None, {}),
        bindings_dir: Path | None = None,
        clock: Clock | None = None,
    ) -> None:
        self.bound = bound
        self.holds: dict[str, InMemoryHoldRecord] = {}
        for item in holds or ():
            if isinstance(item, InMemoryHoldRecord):
                self.holds[item.id] = item
            else:
                self.holds[item['id']] = InMemoryHoldRecord(
                    id=item['id'],
                    title=item.get('title', item['id']),
                    hold_kind=item.get('hold_kind', 'captain'),
                    state=item.get('state', 'held'),
                    hold_reason=item.get('hold_reason', ''),
                    body_lines=list(item.get('body_lines', [])),
                    identity=item.get('identity', '2026-10-01T00:00:00Z#0'),
                    open=item.get('open', item.get('hold_kind', 'captain') == 'captain' and item.get('state', 'held') != 'done'),
                )
        self.board = board
        self.bindings_dir = bindings_dir
        self.clock = clock or SystemClock()
        self.probe_rc_overrides: dict[str, tuple[int, str]] = {}
        self.answer_failures: dict[str, str] = {}
        self.answer_notes: dict[str, str] = {}
        self.on_binding: Callable[[InMemoryHoldIntake, float | None], str | None] | None = None
        self.on_open: Callable[[InMemoryHoldIntake, str], HoldProbe | None] | None = None
        self.on_answers: Callable[[InMemoryHoldIntake, str, str, str, str], AnswerOutcome | None] | None = None
        self.on_backlog: Callable[[InMemoryHoldIntake], list[dict[str, Any]] | None] | None = None
        self.calls: list[tuple[Any, ...]] = []
        self._local = threading.local()

    def add_hold(
        self,
        key: str,
        *,
        title: str = '',
        hold_reason: str = '',
        body_lines: list[str] | None = None,
        identity: str = '2026-10-01T00:00:00Z#0',
        hold_kind: str = 'captain',
        state: str = 'held',
        open_flag: bool = True,
    ) -> InMemoryHoldRecord:
        rec = InMemoryHoldRecord(
            id=key,
            title=title or key,
            hold_kind=hold_kind,
            state=state,
            hold_reason=hold_reason,
            body_lines=list(body_lines or ()),
            identity=identity,
            open=open_flag,
        )
        self.holds[key] = rec
        return rec

    def close_hold(self, key: str, *, release: bool = False, answer: str = 'terminal fixture answer') -> None:
        rec = self.holds[key]
        rec.open = False
        rec.hold_kind = '' if release else rec.hold_kind
        rec.state = 'queued' if release else 'done'
        rec.resolutions.append({'answer': answer, 'label': answer, 'mode': 'release' if release else 'done'})

    def rehold(self, key: str, *, identity: str, reason: str = 'Second round') -> None:
        rec = self.holds[key]
        rec.open = True
        rec.hold_kind = 'captain'
        rec.state = 'held'
        rec.identity = identity
        rec.hold_reason = reason

    def is_bound(self, deadline: float | None = None) -> str | None:
        self.calls.append(('binding', SOURCE))
        if self.on_binding is not None:
            return self.on_binding(self, deadline)
        if deadline is not None and self.clock.monotonic() >= deadline - CHILD_END:
            raise SecondBudgetSpent(sent=False)
        return self.bound

    @contextlib.contextmanager
    def holding_binding(self, deadline: float | None = None) -> Iterator[bool]:
        depth = getattr(self._local, 'depth', 0)
        if depth:
            self._local.depth = depth + 1
            try:
                yield bool(getattr(self._local, 'bound', False))
            finally:
                self._local.depth -= 1
            return
        held = None
        if self.bindings_dir is not None and self.bindings_dir.exists():
            held = os.open(self.bindings_dir, os.O_RDONLY)
            if deadline is None:
                fcntl.flock(held, fcntl.LOCK_SH)
            else:
                while True:
                    try:
                        fcntl.flock(held, fcntl.LOCK_SH | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if self.clock.monotonic() >= deadline:
                            os.close(held)
                            raise SecondBudgetSpent() from None
                        self.clock.sleep(max(0.0, min(LOCK_POLL, deadline - self.clock.monotonic())))
        try:
            bound = bool(self.is_bound(deadline))
            self._local.depth = 1
            self._local.bound = bound
            try:
                yield bound
            finally:
                self._local.depth = 0
        finally:
            if held is not None:
                os.close(held)

    def snapshot_candidates(self) -> HoldSnapshot:
        self.calls.append(('snapshot',))
        if self.on_backlog is not None:
            custom = self.on_backlog(self)
            if custom is not None:
                return HoldSnapshot(rows=custom, board_generated=self.board[0], board_cards=self.board[1])
        rows = [
            {
                'id': rec.id,
                'title': rec.title,
                'hold_kind': rec.hold_kind,
                'state': rec.state,
                'hold_reason': rec.hold_reason,
                'body_lines': list(rec.body_lines),
            }
            for rec in self.holds.values()
        ]
        return HoldSnapshot(rows=rows, board_generated=self.board[0], board_cards=self.board[1])

    def probe_hold(self, key: str) -> HoldProbe:
        self.calls.append(('open', key, '--identity'))
        if self.on_open is not None:
            res = self.on_open(self, key)
            if res is not None:
                return res
        if key in self.probe_rc_overrides:
            rc, ident = self.probe_rc_overrides[key]
            return HoldProbe(rc=rc, identity=ident)
        rec = self.holds.get(key)
        if rec is None or not rec.open:
            return HoldProbe(rc=1, identity='unknown')
        return HoldProbe(rc=0, identity=rec.identity)

    def submit_answer(self, key: str, answer: str, label: str, mode: str = 'done') -> AnswerOutcome:
        self.calls.append(('answers', key, answer, label, mode))
        if self.on_answers is not None:
            res = self.on_answers(self, key, answer, label, mode)
            if res is not None:
                return res
        if key in self.answer_failures:
            error = SlackError('answer_intake_failed')
            error.detail = self.answer_failures[key]  # type: ignore[attr-defined]
            raise error
        note = self.answer_notes.get(key, '')
        norm_answer, norm_label = flat(answer), flat(label)
        if norm_answer == 'reconcile':
            return AnswerOutcome(accepted=False, lines=[f'refused: {key} (reconcile requests require a bound captured source)'], stderr_note=note)
        if not norm_answer:
            return AnswerOutcome(accepted=False, lines=[], stderr_note=note)
        if mode not in ('', 'done', 'release'):
            return AnswerOutcome(accepted=False, lines=[f'skipped: {key} (unknown close mode {mode})'], stderr_note=note)
        rec = self.holds.get(key)
        if rec is None:
            return AnswerOutcome(accepted=False, lines=[f'skipped: {key} not held'], stderr_note=note)
        if not rec.open and rec.resolutions:
            last = rec.resolutions[-1]
            exact = last.get('answer') == norm_answer and last.get('label') == norm_label
            compatible = (
                (mode in ('', 'done') and rec.state == 'done')
                or (rec.state != 'done' and rec.hold_kind != 'captain' and last.get('mode') == 'release')
            )
            if exact and compatible:
                return AnswerOutcome(accepted=True, lines=[f'closed: {key}'], stderr_note=note)
        if not rec.open or rec.hold_kind != 'captain':
            return AnswerOutcome(accepted=False, lines=[f'skipped: {key} not held'], stderr_note=note)
        rec.open = False
        release = mode == 'release' or rec.state == 'in_flight'
        if release:
            rec.state = 'in_flight' if rec.state == 'in_flight' else 'queued'
            rec.hold_kind = ''
        else:
            rec.state = 'done'
        rec.resolutions.append({'answer': norm_answer, 'label': norm_label, 'mode': 'release' if release else 'done'})
        return AnswerOutcome(accepted=True, lines=[f'closed: {key}'], stderr_note=note)


class InMemoryCheckRegistrar:
    """In-memory CheckRegistrar writing empty check/trust markers under state_dir when requested."""

    def __init__(self, state_dir: Path | None = None, *, fail_on: set[str] | None = None) -> None:
        self.state_dir = state_dir
        self.fail_on = set(fail_on or ())
        self.registered: set[str] = set()
        self.calls: list[tuple[str, str]] = []

    def register(self, check_id: str) -> int:
        self.calls.append(('register', check_id))
        if check_id in self.fail_on or 'register' in self.fail_on:
            return 1
        self.registered.add(check_id)
        if self.state_dir is not None:
            (self.state_dir / f'{check_id}.check-trust').write_text('')
        return 0

    def unregister(self, check_id: str) -> int:
        self.calls.append(('unregister', check_id))
        if check_id in self.fail_on or 'unregister' in self.fail_on:
            return 1
        self.registered.discard(check_id)
        if self.state_dir is not None:
            (self.state_dir / f'{check_id}.check.sh').unlink(missing_ok=True)
            (self.state_dir / f'{check_id}.check-trust').unlink(missing_ok=True)
        return 0
