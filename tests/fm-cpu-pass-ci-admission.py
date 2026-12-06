#!/usr/bin/env python3
"""CI-launch admission cases for fm-cpu-pass.test.sh: the launch gate never wedges a counted run's CI agent.

Called as SCRIPT REPO TMP PYTHON, like tests/fm-cpu-pass-gate.py; never fleet state or the live host.
Harm guarded: an admitted launch exhausting host memory. Each case pairs the launch that must now be admitted with
the nearest launch that must still be held, so a rule that admits everything fails as surely as one that admits nothing.
  A  history_units: an ungated agent's rows and a resumed session's repeated key leave a complete history uncharged.
  B  a counted run's CI launch is judged on its own increment against fresh available memory, ahead of fresh starts.
  C  the gate owns a fixed hold bound; at it the launch refuses with the park action, whatever agent_timeout says.
"""
import importlib.util
import json
import os
import sqlite3
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fm_cpu_pass_fixture import *  # noqa: E402,F401,F403
from fm_cpu_pass_fixture import cleanup  # noqa: E402

# The documented gate-owned hold bound (docs/cpu-pass-pool.md, launch gate step 5).
HOLD_BOUND_SECS = 30 * 60
results = {}


def named(name):
    def run(body):
        try:
            results[name] = body() or 'pass'
        except AssertionError as exc:
            results[name] = 'fail: %s' % str(exc)[:600]
        return body
    return run


def fresh_engine():
    """A private instance of the tree's engine, for its pure decision functions over a case's own facts."""
    spec = importlib.util.spec_from_file_location('fm_cpu_pass_ci_case', str(repo / 'bin' / 'fm-cpu-pass.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ---- A: history_units over a run database and attempt records -------------------------------------------------------

def history(label, rows, records, agent_rows=None):
    """history_units' charge for run r (created after activation) with these (session_key, agent) rows and these
    (session_key, state) attempt records."""
    module = fresh_engine()
    folder = root / ('history-' + label)
    (folder / 'pool').mkdir(parents=True)
    write_json(folder / 'pool' / 'gate-activation.json', dict(activated_at=1000, gate_sha256='0' * 64))
    db = folder / 'state.sqlite'
    with sqlite3.connect(db) as connection:
        connection.execute('CREATE TABLE runs (id TEXT PRIMARY KEY, created_at INTEGER)')
        connection.execute('CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, session_key TEXT, agent TEXT)')
        connection.execute("INSERT INTO runs VALUES ('r', 2000)")
        connection.executemany('INSERT INTO agent_invocations VALUES (?, ?, ?, ?)',
                               [('i%d' % i, 'r', key, agent) for i, (key, agent) in enumerate(rows)])
    module.HOST_STATE_DB = str(db)
    states = {}
    for i, (key, state) in enumerate(records):
        path = str(folder / 'pool' / ('attempt-%d.json' % i))
        states[path] = dict(path=path, state=state, record=dict(run='r', repo='repo', session_key=key, root=[1, 0]))
    module._unknown.clear()
    units, before = module.history_units(str(folder / 'pool'), states, {'r'})
    assert not module._unknown and not before, (label, module._unknown, before)
    return units['r']


@named('A resumed session and an ungated agent row leave a complete history uncharged')
def _():
    charge = history('resumed', [('K1', 'claude'), ('K1', 'claude'), ('', 'acp:omp')], [('K1', 'ended'), ('K1', 'ended')])
    assert charge == 0, ('a complete history is charged one R', charge)


@named('A controls: a lost record, an empty gated key, an unrecorded gated launch or an agentless row still charge')
def _():
    base_rows = [('K1', 'claude'), ('K1', 'claude'), ('', 'acp:omp')]
    for label, rows, records in (
            ('lost-record', base_rows, [('K1', 'ended')]),
            ('empty-gated-key', base_rows + [('', 'claude')], [('K1', 'ended'), ('K1', 'ended')]),
            ('unrecorded-launch', base_rows + [('K2', 'claude')], [('K1', 'ended'), ('K1', 'ended')]),
            ('ended-record-without-row', [('K1', 'claude')], [('K1', 'ended'), ('K3', 'ended')]),
            ('row-of-no-named-agent', [('K1', 'claude'), ('K9', None)], [('K1', 'ended')])):
        assert history(label, rows, records) == 1, (label, 'an unproven history is not charged')


@named('A a held record binds its returned row, as before')
def _():
    assert history('held-binds', [('K1', 'claude'), ('K1', 'claude')], [('K1', 'ended'), ('K1', 'held')]) == 0
    assert history('held-no-row', [], [('K1', 'held')]) == 0


# ---- B: the admission rule over one census's facts ------------------------------------------------------------------

G = GIB
R, S, A = int(6.1 * G), int(20.5 * G), int(5.69 * G)
OTHERS = ['run-%02d' % i for i in range(14)]


def census(available, self_counted=True, attempts=None, pending=0, reasons=(), self_step='ci'):
    """admission() for run x's launch beside 14 counted runs at review that the reading cannot see."""
    module = fresh_engine()
    running = {run: ('repo', True, False) for run in OTHERS}
    running['x'] = ('repo', self_counted, False)
    counted = {run: 'repo' for run, (_, is_counted, _) in running.items() if is_counted}
    steps = {run: ('review', 'running', None, 1) for run in OTHERS}
    steps['x'] = (self_step, 'running', None, 1)
    report = dict(available_bytes=int(available), runs={}, processes=[], errors=[])
    launches = attempts or {}
    measured = ((R, S, 10), (A, 5))
    history = {run: 0 for run in running}
    fit = module.project(report['available_bytes'], {}, counted, steps, launches, R, S, A, 'x', frozenset({'x'}),
                         pending=pending, history=history)
    admit, reason = module.admission(list(reasons), report, running, counted, steps, launches, 18, 'other', 'x',
                                     measured=measured, waiting=frozenset({'x'}), pending=pending, history=history)
    return admit, reason, fit


@named('B a counted run CI launch is admitted on its own increment while the population projection exceeds the budget')
def _():
    admit, reason, fit = census(33 * G)
    assert fit['projected'] > fit['budget'], ('precondition: the population projection must not fit', fit['projected'], fit['budget'])
    assert admit, ('held although available covers R + S', reason)


@named('B controls: too little available, an overload reason, unmaterialized admitted launches or pending starts hold')
def _():
    for label, kwargs in (
            ('available-below-increment', dict(available=20 * G)),
            ('memory-pressure', dict(available=33 * G, reasons=['memory: native pressure level 2'])),
            ('process-pile-up', dict(available=33 * G, reasons=['process pile-up: 7000 of 10666 user processes'])),
            ('two-unseen-ci-attempts', dict(available=33 * G, attempts={
                run: dict(repo='repo', attempts=[dict(seen=False, own=0, passive=False)]) for run in OTHERS[:2]})),
            ('two-pending-starts', dict(available=33 * G, pending=2))):
        admit, reason, _ = census(**kwargs)
        assert not admit, (label, 'admitted', reason)
    admit, reason, _ = census(33 * G, attempts={
        run: dict(repo='repo', attempts=[dict(seen=True, own=A, passive=False)]) for run in OTHERS[:2]})
    assert admit, ('grown attempts already show in available memory and add no further increment', reason)


@named('B scope: an uncounted run launch still meets the population rule')
def _():
    admit, reason, _ = census(33 * G, self_counted=False)
    assert not admit, ('an uncounted run was admitted by its increment', reason)


@named('B order: counted runs CI gates sort ahead of every fresh start, in arrival order among themselves')
def _():
    module = fresh_engine()
    pool = root / 'order'
    pool.mkdir()
    fds, paths = [], {}
    for name, priority, queued, run in (('fresh', 'merge-train', 100, None), ('uncounted', 'other', 150, 'u'),
                                        ('x', 'other', 200, 'x'), ('y', 'other', 300, 'y')):
        fd, paths[name] = module.publish_locked(str(pool), 'pipeline-waiter-', dict(priority=priority, queued_ns=queued, run=run, pid=os.getpid()))
        fds.append(fd)
    try:
        first, _ = module.first_pipeline_waiter(str(pool), frozenset({'x', 'y'}))
        assert first == paths['x'], ('the earliest counted CI gate is not first', first)
        first, _ = module.first_pipeline_waiter(str(pool), frozenset())
        assert first == paths['fresh'], ('with no counted gate, class order no longer decides', first)
    finally:
        for fd in fds:
            os.close(fd)


# ---- B and C at the real entry point --------------------------------------------------------------------------------

def bound_case(label, timeout):
    folder, db, env = gate_case('ci-bound-' + label, available=GIB, timeout=timeout,
                                runs=[('x', 'ci', 'running', None), ('y', 'review', 'running', None)])
    clock = folder / 'clock'
    drive(clock, 0)
    child, log = gate(folder, dict(env, CASE_CLOCK_FILE=str(clock)), 'x')
    wait_for(lambda: 'held for capacity' in wakes(folder), label + ': the first hold', log=log, child=child)
    drive(clock, HOLD_BOUND_SECS - 5)
    time.sleep(1.5)
    assert child.poll() is None and not (folder / 'x.agent').exists(), (label, 'ended before the bound',
                                                                        log.with_suffix('.stderr').read_text())
    drive(clock, HOLD_BOUND_SECS + 1)
    try:
        code = child.wait(timeout=180)
    except subprocess.TimeoutExpired:
        raise AssertionError('%s: still holding 180 s after the clock passed the %d s bound: %s' % (
            label, HOLD_BOUND_SECS, log.with_suffix('.stderr').read_text()[-600:]))
    text = log.with_suffix('.stderr').read_text()
    assert code == 75 and not (folder / 'x.agent').exists(), (label, code, text)
    assert 'launch-gate refused: hold bound reached: run x' in text and 'hold_bound=%ds' % HOLD_BOUND_SECS in text, (label, text)
    assert 'ask-user decision' in text and 'refused: hold bound reached' in wakes(folder), (label, text)
    no_retry_phrase(text)


@named('C a huge agent_timeout no longer stretches the hold: the gate refuses at its own bound with the park action')
def _():
    bound_case('huge-timeout', '1000h')


@named('C controls: a short agent_timeout or none at all gives the same gate-owned bound')
def _():
    bound_case('short-timeout', '3s')
    bound_case('no-timeout', None)


@named('B entry point: a counted run CI launch starts beside a full population and ahead of a queued fresh start')
def _():
    if skipped_without_kernel_facts('B entry point'):
        return 'skip'
    # Named apart from the fixture calibration's runs (repo/run-<i>), which a running run of the same ID would leave out of R.
    runs = [('x', 'ci', 'running', None)] + [('busy-%02d' % i, 'review', 'running', None) for i in range(14)]
    # Fixture R 3 GiB, S 8 GiB: 14 unseen counted runs project 14 x 3 + 8 = 50 GiB against 40 GiB available.
    folder, db, env = gate_case('ci-increment', available=40 * GIB, runs=runs)
    fresh = launch(cli + ['pipeline-start', '--priority', 'merge-train', '--', 'touch', str(folder / 'fresh')], env, folder / 'fresh')
    wait_for(lambda: held_decision(folder / 'fresh.stderr'), 'the fresh start held by the population rule', log=folder / 'fresh')
    child, log = gate(folder, env, 'x')
    wait_for(lambda: (folder / 'x.agent').exists(), 'the CI agent admitted on its increment', log=log, child=child)
    assert not (folder / 'fresh').exists(), 'the fresh start was admitted past the population rule'
    (folder / 'x.release').touch()
    finish(child)
    os.killpg(fresh.pid, 9)
    fresh.wait()
    # Control: available below the launch's own R + S (3 + 8 GiB) holds it.
    folder, db, env = gate_case('ci-increment-short', available=10 * GIB, runs=runs)
    child, log = gate(folder, env, 'x')
    wait_for(lambda: 'held for capacity' in wakes(folder), 'the short host holds the CI launch', log=log, child=child)
    assert not (folder / 'x.agent').exists()
    os.killpg(child.pid, 9)
    child.wait()


try:
    print(json.dumps(results, indent=1), flush=True)
    failed = {name: value for name, value in results.items() if value not in ('pass', 'skip')}
    if failed:
        sys.exit(1)
    print(json.dumps(dict(result='pass', artifacts=str(root), invocations=records)), flush=True)
finally:
    cleanup()
