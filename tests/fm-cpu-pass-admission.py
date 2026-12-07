#!/usr/bin/env python3
"""Executable fixtures for fm-cpu-pass.test.sh; never use fleet state, load or the live host."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time


sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fm_cpu_pass_fixture import *  # noqa: E402,F401,F403
from fm_cpu_pass_fixture import cleanup  # noqa: E402

def mem_guard_priority_cases():
    guard = ['bash', str(repo / 'bin/fm-mem-guard.sh'), 'run']
    classes = ('machinery', 'merge-train', 'vernant-build', 'other')
    fake_df = repo / 'tests/assets/fake-bin'
    tools = root / 'guard-priority-tools'
    tools.mkdir()
    recorder = tools / 'python3'
    recorder.write_text('#!' + python + '\n' + '''import json, os, pathlib, sys
args = sys.argv[1:]
if pathlib.Path(args[0]).name == 'fm-cpu-pass.py' and '--' in args:
    pathlib.Path(os.environ['GUARD_ENGINE_ARGV']).write_text(json.dumps(args[1:]))
    command = args[args.index('--') + 1:]
    os.execvp(command[0], command)
os.execv(sys.executable, [sys.executable] + args)
''')
    recorder.chmod(0o700)
    other_os = root / 'guard-priority-linux'
    other_os.mkdir()
    (other_os / 'uname').write_text('#!/bin/sh\nif [ "$1" = -s ]; then echo Linux; else exec /usr/bin/uname "$@"; fi\n')
    (other_os / 'uname').chmod(0o700)
    errors = []

    def observation(name, priority, mode='fixture', free=20, pressure=1, expected=0, malformed=None):
        folder, _, env = case('guard-priority-' + name)
        facts(folder, pressure=pressure)
        argv, disk, ran = (folder / key for key in ('argv.json', 'df.log', 'ran'))
        env.update(HOME=str(folder), FM_STATE_OVERRIDE=str(folder / 'fmhome/state'),
                   PATH=os.pathsep.join(map(str, (tools, fake_df, env['PATH']))),
                   FM_FAKE_DF_AVAIL_KB=str(free * 1048576), FM_FAKE_DF_LOG=str(disk), GUARD_ENGINE_ARGV=str(argv))
        if mode == 'off-macOS':
            env.pop('FM_MEMORY_FIXTURE_DIR')
            env['PATH'] = str(other_os) + os.pathsep + env['PATH']
        option = ['--pipeline-priority', priority] if priority is not None else []
        command = ['touch', str(ran)]
        tail = ['--'] + command if malformed is None else malformed
        result = run_to_exit(guard + option + tail, name, cwd=folder, env=env, capture_output=True, text=True)
        seen = json.loads(argv.read_text()) if argv.exists() else None
        reading = (folder / 'fmhome/state/memory-readings.jsonl').exists()
        print(json.dumps(dict(case=name, exit=result.returncode, argv=seen, disk_read=disk.exists(),
                              memory_read=reading, command_ran=ran.exists(), stderr=result.stderr.strip())), flush=True)
        wanted = ['pipeline-start', '--only-fresh'] + (['--priority', priority] if priority is not None else []) + ['--'] + command
        if (result.returncode, seen, ran.exists(), disk.exists(), reading) != (
                expected, wanted if expected == 0 else None, expected == 0, expected != 2,
                expected != 2 and mode == 'fixture' and free >= 20):
            errors.append(name)
        if priority == 'not-a-priority' and not all(item in result.stderr for item in classes + (priority,)):
            errors.append(name + ': diagnostic must name the invalid class and allowed classes')
        if malformed is not None and 'usage:' not in result.stderr.lower():
            errors.append(name + ': missing usage diagnostic')

    for mode in ('fixture', 'off-macOS'):
        for priority in (None,) + classes:
            observation(mode + '-' + (priority or 'default'), priority, mode=mode)
    for priority in classes:
        observation('disk-refusal-' + priority, priority, free=19, expected=75)
        observation('memory-refusal-' + priority, priority, pressure=2, expected=75)
    observation('unknown', 'not-a-priority', free=19, pressure=2, expected=2)
    observation('missing-separator', 'machinery', malformed=['true'], expected=2)
    observation('missing-command', 'machinery', malformed=['--'], expected=2)

    # Use the real engine (native facts and DB redirected by the suite's shim), not the recorder.
    fake_bin = root / 'guard-priority-client'
    fake_bin.mkdir()
    fake = fake_bin / 'no-mistakes'
    fake.write_text('#!' + python + '\n' + '''import os, pathlib, sqlite3, sys
folder = pathlib.Path(os.environ['CASE_FOLDER'])
name = sys.argv[-1]
if sys.argv[1:4] == ['axi', 'run', '--intent']:
    with sqlite3.connect(folder / 'state.sqlite') as db:
        db.execute("INSERT INTO runs (id, status) VALUES (?, 'running')", (name,))
(folder / 'order').open('a').write(name + '\\n')
''')
    fake.chmod(0o700)
    client = ['no-mistakes', 'axi', 'run', '--intent']
    measured = [str(proxy), str(repo / 'bin/fm-duration.py'), 'run', '--pipeline-priority', 'machinery', 'no-mistakes.priority', '--']

    def fixture(name):
        folder, db, env = case('guard-priority-' + name, cores=3, running=1)
        env.update(HOME=str(folder), FM_STATE_OVERRIDE=str(folder / 'fmhome/state'), FM_FAKE_DF_AVAIL_KB=str(20 * 1048576),
                   PATH=os.pathsep.join(map(str, (fake_bin, fake_df, env['PATH']))))
        return folder, db, env

    def waiter_priorities(folder, child, count, label):
        wait_for(lambda: live_entries(folder) == count, 'waiter registration for ' + label, log=folder / label, child=child)
        entries = [json.loads(path.read_text()) for path in (folder / 'pool').glob('pipeline-waiter-*.lock')]
        return [entry['priority'] for entry in sorted(entries, key=lambda entry: entry['queued_ns'])]

    def ordered(name, route, expected_priority, expected_first, inner_priority=None):
        folder, db, env = fixture(name)
        first = launch(guard + ['--'] + client + ['first'], env, folder / 'first', cwd=folder)
        arrivals = waiter_priorities(folder, first, 1, 'first')
        second = launch(route + client + ['second'], env, folder / 'second', cwd=folder)
        try:
            arrivals = waiter_priorities(folder, second, 2, 'second')
            # Released rows stand for earlier completed work, not an unattributed run created inside a new claim's
            # one-second SQLite timestamp overlap. Age those rows in the same transaction that releases the slot.
            change(db, "UPDATE runs SET status = 'completed', created_at = 1 WHERE id = 'baseline-0'")
            order = folder / 'order'
            wait_for(lambda: order.exists() and order.read_text().endswith('\n'), 'first fake client to run', log=folder / expected_first)
            winner = order.read_text().strip()
            if winner not in ('first', 'second'):
                raise AssertionError('more than one fake client ran in one slot: ' + winner)
            change(db, "UPDATE runs SET status = 'completed', created_at = 1 WHERE id = ?", (winner,))
            finish(first)
            finish(second)
            logs = {label: (folder / (label + '.stderr')).read_text() for label in ('first', 'second')}
            print(json.dumps(dict(case=name, waiter_priorities=arrivals, order=order.read_text().splitlines(), logs=logs)), flush=True)
            if (arrivals != ['other', expected_priority] or winner != expected_first or
                    len(order.read_text().splitlines()) != 2 or any(text.count('pipeline-start admitted:') != 1 for text in logs.values()) or
                    f'priority={expected_priority}' not in logs['second'] or
                    'admitted by its enclosing start' not in logs['second']):
                errors.append(name)
            notices = [line for line in logs['second'].splitlines() if 'requested_priority=' in line]
            if inner_priority:
                if len(notices) != 1 or not all(field in notices[0] for field in (
                        f'requested_priority={inner_priority}', f'admitted_priority={expected_priority}')):
                    errors.append(name + ': missing mismatch diagnostic with requested and admitted classes')
            elif notices:
                errors.append(name + ': unexpected mismatch diagnostic')
        except AssertionError as exc:
            print(json.dumps(dict(case=name, waiter_priorities=arrivals, error=str(exc),
                                  stderr=(folder / 'second.stderr').read_text())), flush=True)
            errors.append(name)
            for child in (first, second):
                if child.poll() is None:
                    os.killpg(child.pid, signal.SIGKILL)
                child.wait()

    ordered('chain-a-classless', guard + ['--'] + measured, 'other', 'first', inner_priority='machinery')
    ordered('chain-a-explicit', guard + ['--pipeline-priority', 'machinery', '--'] + measured, 'machinery', 'second')
    ordered('chain-b', measured + guard + ['--'], 'machinery', 'second')

    folder, _, env = fixture('non-start')
    result = run_to_exit(guard + ['--pipeline-priority', 'machinery', '--', 'printf', '%s', 'not a start'],
                         'non-start command under a stated class', cwd=folder, env=env, capture_output=True, text=True)
    print(json.dumps(dict(case='non-start', exit=result.returncode, stdout=result.stdout, stderr=result.stderr)), flush=True)
    if (result.returncode, result.stdout) != (0, 'not a start') or 'pipeline-start admitted:' in result.stderr:
        errors.append('non-start')
    assert not errors, errors


try:
    mem_guard_priority_cases()
    # Native core scaling: 18 cores admit six counted runs and 10 cores three.
    # One below the limit admits at once; at the limit the next start queues
    # without running until a counted run is released.
    for cores, limit in ((18, 6), (10, 3)):
        folder, db, env = case('scaling-' + str(cores), cores=cores, running=limit - 1)
        marker = folder / 'below.marker'
        finish(launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'below'))
        assert marker.exists()
        change(db, "INSERT INTO runs (id, status) VALUES ('at-limit', 'running')")
        marker = folder / 'at.marker'
        child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'at')
        pending(folder, 1)
        wait_for(lambda: 'waiting: ' in (folder / 'at.stderr').read_text(), str(cores) + '-core start queued at the limit')
        assert not marker.exists() and child.poll() is None
        change(db, "UPDATE runs SET status='completed' WHERE id='at-limit'")
        finish(child)
        assert marker.exists()

    # Load average is not an admission input. With too little recorded history the
    # start falls back to the counted-run limit, and a high load5 neither blocks a
    # start below it nor admits one at it.
    folder, db, env = case('fallback-ignores-load', running=5, load=500)
    marker, log = folder / 'high-load.marker', folder / 'high-load.stderr'
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'high-load'))
    assert marker.exists() and 'admitted: counted=5 limit=6 basis=fallback' in log.read_text(), log.read_text()
    folder, db, env = case('fallback-full-low-load', running=6, load=0)
    marker = folder / 'low-load.marker'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'low-load')
    pending(folder, 1)
    wait_for(lambda: 'waiting: counted=6 limit=6 basis=fallback' in (folder / 'low-load.stderr').read_text(), 'full fallback count')
    time.sleep(0.6)
    assert not marker.exists() and child.poll() is None
    change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
    finish(child)
    assert marker.exists()
    # One qualifying recorded run, a record for another host and unreadable text fall back (the base's three
    # triggers); none refuses and none reads as an empty host.
    for name, record in (('one-run', lambda f: calibrate(f, peaks=[3.0])), ('other-host', lambda f: calibrate(f, host='other-host')),
                         ('other-ram', lambda f: calibrate(f, total=64 * GIB)),
                         ('garbage', lambda f: (f / 'fmhome/state').mkdir(parents=True, exist_ok=True) or (f / 'fmhome/state/.memory-calibration.json').write_text('{'))):
        folder, db, env = case('fallback-' + name, running=6)
        record(folder)
        child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'm')], env, folder / 'f')
        pending(folder, 1)
        wait_for(lambda: 'waiting: counted=6 limit=6 basis=fallback' in (folder / 'f.stderr').read_text(), name + ' fallback count')
        assert child.poll() is None
        change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
        finish(child)
    # A root home walk that fails cannot tell an absent class reserve from a present one: the start waits naming it.
    folder, db, env = case('fallback-walk-fails', running=6)
    calibrate(folder)
    (folder / 'fmhome/.fm-secondmate-parent').write_text('garbage\n')
    child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'm')], env, folder / 'f')
    pending(folder, 1)
    wait_for(lambda: 'unknown: ' in (folder / 'f.stderr').read_text() and
             'class reserve config <root home>/config/pipeline-class-reserve unreadable: root home unresolved'
             in (folder / 'f.stderr').read_text(), 'walk-fails waits on the class reserve')
    change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
    time.sleep(1)
    assert child.poll() is None and not (folder / 'm').exists(), (folder / 'f.stderr').read_text()
    os.killpg(child.pid, signal.SIGTERM)
    finish(child, -signal.SIGTERM)
    # A secondmate home reads its parent's record (the root home owns the calibration).
    folder, db, env = case('root-home', running=6)
    calibrate(folder)
    (folder / 'fmhome').rename(folder / 'rootfm')
    (folder / 'childfm').mkdir()
    (folder / 'childfm/.fm-secondmate-parent').write_text('schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' % (folder / 'rootfm'))
    env['FM_HOME'] = str(folder / 'childfm')
    log = folder / 'root.stderr'
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'root.marker')], env, folder / 'root'))
    # Six registered runs the reading cannot see yet reserve R each: 6 x 3 + 8 = 26 GiB of 40.
    assert 'admitted: counted=6 projected=%d ' % (26 * GIB) in log.read_text() and \
        'reservation=%d active_term=%d slack=%d runs_measured=13 readings_measured=1 ' % (3 * GIB, GIB, 8 * GIB) in log.read_text(), log.read_text()

    # A worker has FM_DURATION_HOME and no FM_HOME; it still finds the root home's record.
    folder, db, env = case('worker-env', running=6, measured=True)
    env.pop('FM_HOME')
    env['FM_DURATION_HOME'] = str(folder / 'fmhome')
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'worker.marker')], env, folder / 'worker'))
    assert 'admitted: counted=6 projected=' in (folder / 'worker.stderr').read_text(), (folder / 'worker.stderr').read_text()

    # A running run's peak so far is not a per-run peak: six young runs at 0.2 GiB would pull
    # the 75th percentile down to 1 GiB, but R stays 3 GiB from the 13 finished runs.
    folder, db, env = case('live-runs', running=6, measured=True)
    calibrate(folder, live=['baseline-%d' % i for i in range(6)])
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'live.marker')], env, folder / 'live'))
    text = (folder / 'live.stderr').read_text()
    assert 'admitted: counted=6 projected=%d ' % (6 * 3 * GIB + 8 * GIB) in text and 'reservation=%d active_term=%d slack=%d runs_measured=13 ' % (3 * GIB, GIB, 8 * GIB) in text, text

    # S takes every qualifying peak: a CI-ready running run holds the largest (20 GiB), and
    # a peak so far can only be too low. R ranks that CI-ready run (14 peaks: 4 GiB) but
    # leaves out a parked run short of CI-ready (12 GiB), which would make the 12th rank 5.8 GiB.
    folder, db, env = case('ci-ready-peak', measured=True)
    calibrate(folder, extra={'ci-done': 20 * GIB, 'parked': 12 * GIB})
    change(db, "INSERT INTO runs (id, status, ci_ready_at) VALUES ('ci-done', 'running', 1)")
    change(db, "INSERT INTO runs (id, status, awaiting_agent_since) VALUES ('parked', 'running', 1)")
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'ci.marker')], env, folder / 'ci'))
    text = (folder / 'ci.stderr').read_text()
    # Nothing counted: the new run alone reserves S.
    assert 'admitted: counted=0 projected=%d ' % (20 * GIB) in text and 'reservation=%d active_term=%d slack=%d runs_measured=14 ' % (4 * GIB, GIB, 20 * GIB) in text, text

    # One-start minimum: with nothing counted, one start is admitted although S = 8 GiB
    # exceeds the 7 GiB budget, unless the backstop reports an overload.
    folder, db, env = case('floor', measured=True, available=7 * GIB)
    facts(folder, available=7 * GIB, pressure=2)
    marker = folder / 'floor.marker'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'floor')
    pending(folder, 1)
    wait_for(lambda: 'waiting: overload: memory: native memory pressure level 2' in (folder / 'floor.stderr').read_text(), 'floor still pauses on overload')
    time.sleep(0.6)
    assert not marker.exists() and child.poll() is None
    facts(folder, available=7 * GIB)
    finish(child)
    assert marker.exists() and 'admitted: counted=0 projected=%d budget=%d' % (8 * GIB, 7 * GIB) in (folder / 'floor.stderr').read_text()

    # Measured mode. R = 3 GiB (75th percentile of the 13 recorded peaks), S = 8 GiB
    # (the largest) and A = 1 GiB; the task:crewmate record is not a no-mistakes run and is ignored.
    # Each registered run the reading cannot see yet reserves R, the new run S; admit while
    # n x R + S <= available + held. 37 GiB admits n = 0..9 (9 x 3 + 8 = 35) and refuses n = 10 (38).
    folder, db, env = case('burst', cores=3, measured=True, available=37 * GIB)
    names = ['burst-%d' % i for i in range(11)]
    clients = {name: launch(cli + ['pipeline-start', '--'] + client_start(folder, db, env, name)[0], env, folder / name, cwd=folder / ('wt-%s' % name)) for name in names[:10]}
    for name in names[:10]:
        wait_for(lambda: (folder / (name + '.started')).exists(), name + ' grant')
    # All ten run together, none waited for capacity, and three cores' fallback of one never applied.
    assert all(c.poll() is None for c in clients.values())
    for name in names[:10]:
        text = (folder / (name + '.stderr')).read_text()
        # A ready start may queue behind the registration handshake of the starts
        # before it; it is never told to wait for capacity, overload or spacing.
        waits = [line for line in text.splitlines() if 'waiting' in line]
        assert all('projected=' not in line and 'overload' not in line and 'limit=' not in line for line in waits), text
        assert 'admitted: counted=' in text and 'basis=fallback' not in text, text
    assert any('projected=%d budget=%d' % (3 * GIB * 9 + 8 * GIB, 37 * GIB) in (folder / (name + '.stderr')).read_text() for name in names[:10])
    # No artificial wait: the grants follow each other by the registration handshake alone.
    burst_gaps = assert_no_spacing(folder, names[:10])
    # The eleventh projects 38 GiB of 37 and waits; releasing one run lets it start.
    clients[names[10]] = launch(cli + ['pipeline-start', '--'] + client_start(folder, db, env, names[10])[0], env, folder / names[10], cwd=folder / ('wt-%s' % names[10]))
    pending(folder, 1)
    wait_for(lambda: 'waiting: overload' not in (folder / (names[10] + '.stderr')).read_text() and
             'waiting: counted=10 projected=%d budget=%d' % (3 * GIB * 10 + 8 * GIB, 37 * GIB) in (folder / (names[10] + '.stderr')).read_text(),
             'eleventh start waits for reservations')
    assert not (folder / (names[10] + '.started')).exists()
    (folder / 'burst-0.release').touch()
    finish(clients['burst-0'])
    wait_for(lambda: (folder / (names[10] + '.started')).exists(), 'eleventh grant after a release')
    for name in names[1:]:
        (folder / (name + '.release')).touch()
        finish(clients[name])

    # A registration delay no longer spaces grants: the start lock covers only each decision and the publication of
    # its pending reservation, so four starts whose fake registers 2 s after its launch are admitted back to back,
    # each counted at its full R by the next decision (37 GiB: 3 x 3 + 8 fits).
    folder, db, env = case('spacing-registration-delay', cores=3, measured=True, available=37 * GIB)
    env['CASE_LAUNCH_DELAY'] = '2'
    names = ['slow-%d' % i for i in range(4)]
    clients = {name: launch(cli + ['pipeline-start', '--'] + client_start(folder, db, env, name)[0], env, folder / name, cwd=folder / ('wt-%s' % name)) for name in names}
    for name in names:
        wait_for(lambda: (folder / (name + '.started')).exists(), name + ' delayed grant')
    for name in names:
        text = (folder / (name + '.stderr')).read_text()
        waits = [line for line in text.splitlines() if 'waiting' in line]
        assert all('projected=' not in line and 'overload' not in line and 'limit=' not in line for line in waits), text
        assert 'admitted: counted=' in text and 'basis=fallback' not in text, text
    assert all(c.poll() is None for c in clients.values())
    injected_gaps = assert_no_spacing(folder, names)
    assert any(':pending:%d:unseen' % (3 * GIB) in (folder / (name + '.stderr')).read_text() for name in names), 'no pending start was counted'
    for name in names:
        (folder / (name + '.release')).touch()
        finish(clients[name])
    # The check still rejects spacing: grants 2 s apart fail it.
    folder = root / 'spacing-control'
    folder.mkdir()
    for index, name in enumerate(names):
        (folder / (name + '.started')).touch()
        os.utime(folder / (name + '.started'), ns=(10 ** 18 + index * 2 * 10 ** 9,) * 2)
    try:
        assert_no_spacing(folder, names)
    except AssertionError as rejected:
        injected_rejection = str(rejected)
    else:
        raise AssertionError('grants 2 s apart were not rejected: %r' % grant_gaps(folder, names))

    # Load5 alone decides nothing: the same full reservations with idle load admit nothing
    # extra, and fitting reservations under a load of 500 are admitted.
    folder, db, env = case('load-both-ways', cores=18, running=1, measured=True, available=10 * GIB, load=0)
    # one counted run the reading cannot see yet: projected = 3 + 8 = 11 GiB > 10 GiB
    marker = folder / 'idle-full.marker'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'idle-full')
    pending(folder, 1)
    wait_for(lambda: 'waiting: counted=1 projected=%d budget=%d' % (11 * GIB, 10 * GIB) in (folder / 'idle-full.stderr').read_text(), 'idle load, full reservations')
    time.sleep(0.6)
    assert not marker.exists() and child.poll() is None
    # Once visible, the counted run reserves its resident memory or A, whichever is larger,
    # and what it holds is part of the budget: 1 + 8 = 9 GiB of 10 + 1.
    facts(folder, available=10 * GIB, runs=[(None, 'baseline-0', GIB)])
    finish(child)
    assert marker.exists() and 'admitted: counted=1 projected=%d budget=%d' % (9 * GIB, 11 * GIB) in (folder / 'idle-full.stderr').read_text()
    # A counted run's memory is never capped at R or S: 7 GiB held counts 7 GiB in the projection
    # and 7 GiB in the budget, so it nets to nothing free. 7 GiB available: 15 > 14 waits; 8 GiB fits.
    folder, db, env = case('never-capped', cores=18, running=1, measured=True, available=7 * GIB)
    facts(folder, available=7 * GIB, runs=[(None, 'baseline-0', 7 * GIB)])
    marker = folder / 'over.marker'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'over')
    pending(folder, 1)
    wait_for(lambda: 'waiting: counted=1 projected=%d budget=%d' % (15 * GIB, 14 * GIB) in (folder / 'over.stderr').read_text(), 'resident memory above R is counted')
    time.sleep(0.6)
    assert not marker.exists() and child.poll() is None
    facts(folder, available=8 * GIB, runs=[(None, 'baseline-0', 7 * GIB)])
    finish(child)
    assert marker.exists() and 'admitted: counted=1 projected=%d budget=%d' % (15 * GIB, 15 * GIB) in (folder / 'over.stderr').read_text()
    # Above the largest recorded peak: a run at 10 GiB (above S = 8 GiB) counts 10 GiB, so 7.5 GiB available waits
    # (10 + 8 = 18 > 17.5); a rule capped at S would count 8 and admit (16 <= 17.5). 8 GiB available fits (18 <= 18).
    folder, db, env = case('above-peak', cores=18, running=1, measured=True, available=int(7.5 * GIB))
    facts(folder, available=int(7.5 * GIB), runs=[(None, 'baseline-0', 10 * GIB)])
    marker = folder / 'above.marker'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'above')
    pending(folder, 1)
    wait_for(lambda: 'waiting: counted=1 projected=%d budget=%d' % (18 * GIB, int(17.5 * GIB)) in (folder / 'above.stderr').read_text(), 'memory above S is counted')
    assert not marker.exists() and child.poll() is None
    facts(folder, available=8 * GIB, runs=[(None, 'baseline-0', 10 * GIB)])
    finish(child)
    assert marker.exists() and 'admitted: counted=1 projected=%d budget=%d' % (18 * GIB, 18 * GIB) in (folder / 'above.stderr').read_text()
    folder, db, env = case('busy-but-fits', cores=18, running=0, measured=True, available=40 * GIB, load=500)
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'busy.marker')], env, folder / 'busy'))
    assert (folder / 'busy.marker').exists()

    # The fleet's recorded healthy states are admitted at the first poll, and a fit that fails still waits.
    # Inputs: R 5.77 GiB and S 13.39 GiB (Main's live diagnosis), A = 1953340270 bytes (the largest
    # per-run concurrent demand of every run but the largest in the copied readings record).
    diag_peaks = [1.0, 2.0, 5.77, 13.39]
    diag_active = 1953340270

    def steps(db, rows):
        for run, name, status, pid in rows:
            change(db, 'INSERT INTO step_results (id, run_id, step_name, step_order, status, agent_pid) VALUES (?, ?, ?, ?, ?, ?)',
                   (run + '-' + name, run, name, 1, status, pid))

    def counted_case(name, available, active, waiting_ci=(), invisible=(), activated=True):
        """Counted runs: active is (id, rss) at an agent step; waiting_ci and invisible list runs the reading cannot see."""
        folder, db, env = case(name, measured=True, available=available, activated=activated)
        calibrate(folder, peaks=diag_peaks, active=diag_active)
        for run, _ in active:
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
        for run in list(waiting_ci) + list(invisible):
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
        steps(db, [(run, 'review', 'fixing', 4000 + i) for i, (run, _) in enumerate(active)] +
              [(run, 'ci', 'running', None) for run in waiting_ci])
        for run in waiting_ci:
            prove(folder, db, run)  # every earlier launch of each CI waiter shown ended by its own key (Main 1656, 1712)
        facts(folder, available=available, runs=[('repo', run, rss) for run, rss in active])
        return folder, db, env

    # (a) Main's live case: 11 counted, 4 waiting on remote CI with no agent and no memory.
    live = [('test-fixing', int(0.70 * GIB)), ('review-a', int(0.43 * GIB)), ('lint', int(2.22 * GIB)),
            ('review-b', int(0.13 * GIB)), ('pr', int(0.13 * GIB)), ('test', int(0.43 * GIB)), ('review-c', int(0.73 * GIB))]
    folder, db, env = counted_case('p1-live', 32.82 * GIB // 16384 * 16384, live, waiting_ci=['ci-361', 'ci-367', 'ci-369', 'ci-3609'])
    finish(launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'sh', '-c', 'exit 3'], env, folder / 'p1a'), 3)
    text = (folder / 'p1a.stderr').read_text()
    assert 'admitted: counted=11 ' in text and 'start waiting' not in text and 'ci-361:ci-waiting:0:unseen' in text \
        and 'lint:active:%d' % int(2.22 * GIB) in text and 'review-b:active:%d' % diag_active in text, text
    # The same world with no activation record: no history is shown complete, so each counted run is charged at least R
    # (R16-2: max(D, R)) and the start waits: the deployment's activation step is what lets (a) admit.
    folder, db, env = counted_case('p1-live-unactivated', 32.82 * GIB // 16384 * 16384, live,
                                   waiting_ci=['ci-361', 'ci-367', 'ci-369', 'ci-3609'], activated=False)
    child = launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'sh', '-c', 'exit 3'], env, folder / 'p1a-unactivated')
    pending(folder, 1)
    wait_for(lambda: 'waiting: counted=11 ' in (folder / 'p1a-unactivated.stderr').read_text(), 'no activation record waits')
    assert child.poll() is None and 'ci-361:ci-unproven' in (folder / 'p1a-unactivated.stderr').read_text()
    os.killpg(child.pid, signal.SIGTERM)
    finish(child, -signal.SIGTERM)
    # (b) the 2026-11-03 14:14Z record: 12 runs holding 20.1 GiB together, 25.27 GiB available.
    recorded = [21299200, 118226944, 491290624, 545144832, 574226432, 652591104, 673792000, 1083260928,
                1926561792, 3074097152, 5121441792, 7301611520]
    shape = [('run-%02d' % i, rss) for i, rss in enumerate(recorded)]
    folder, db, env = counted_case('p1-recorded', 27132805120, shape)
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'p1b')], env, folder / 'p1b'))
    text = (folder / 'p1b.stderr').read_text()
    assert 'admitted: counted=12 ' in text and 'start waiting' not in text, text
    projected = 9 * diag_active + 3074097152 + 5121441792 + 7301611520 + int(13.39 * GIB)
    threshold = projected - sum(recorded)
    assert 'projected=%d budget=%d' % (projected, 27132805120 + sum(recorded)) in text, (projected, text)
    # (c) control: the same state with available memory one page below the fit waits and names its inputs.
    folder, db, env = counted_case('p1-control', threshold // 16384 * 16384 - 16384, shape)
    child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'p1c')], env, folder / 'p1c')
    pending(folder, 1)
    wait_for(lambda: 'waiting: counted=12 projected=%d ' % projected in (folder / 'p1c.stderr').read_text(), 'fit fails at healthy pressure')
    assert not (folder / 'p1c').exists() and 'reserved=[run-00:active:' in (folder / 'p1c.stderr').read_text()
    os.killpg(child.pid, signal.SIGTERM)
    finish(child, -signal.SIGTERM)

    # Which counted runs reserve: with R = 3, S = 8 and 10 GiB available, a counted run that reserves
    # R makes 11 GiB and waits, while one that holds only its resident memory admits.
    for label, rows, visible, admitted in (
            ('ci-waiting', [('x', 'ci', 'running', None)], [], True),
            ('ci-waiting-raised', [('x', 'ci', 'running', None)], [('repo', 'x', 4 * GIB)], True),
            ('ci-agent-resumed', [('x', 'ci', 'fixing', 4321)], [], False),
            # A recorded agent pid that is alive keeps the reservation; a dead one with nothing visible releases (review-f1 cases).
            ('ci-agent-pid', [('x', 'ci', 'running', os.getpid())], [], False),
            ('just-registered', [], [], False),
            ('step-unreadable', None, [], False),
            ('other-step', [('x', 'review', 'running', None)], [], False)):
        folder, db, env = case('p2-' + label, measured=True, available=10 * GIB)
        change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('x', 'running', 'repo')")
        if rows is None:
            change(db, 'DROP TABLE step_results')
        else:
            steps(db, rows)
            if rows and rows[0][1] == 'ci':
                prove(folder, db, 'x')  # every earlier launch shown ended: only the agent and visibility facts decide
        facts(folder, available=10 * GIB, runs=visible)
        log = folder / 'p2.stderr'
        child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'p2')], env, folder / 'p2')
        if admitted:
            finish(child)
            held_now = visible[0][2] if visible else 0
            # Unseen, the CI waiter reserves nothing; a visible tree of it at 4 GiB (above A) with no recorded pid is
            # no proof that no agent lives (F1, Main 021), so it counts as active at what it holds, uncapped.
            entry = 'holding_only=[x:ci-waiting:0:unseen' if not visible else 'reserved=[x:active:%d]' % held_now
            assert 'admitted: counted=1 projected=%d ' % (held_now + 8 * GIB) in log.read_text() and \
                entry in log.read_text(), (label, log.read_text())
        elif rows is None:
            # An unreadable step table is an unknown fact: the start waits on it by name, with no projection.
            pending(folder, 1)
            wait_for(lambda: 'waiting: unknown: step table unreadable' in log.read_text(), label + ' waits on the unknown step')
            assert not (folder / 'p2').exists(), (label, log.read_text())
            os.killpg(child.pid, signal.SIGTERM)
            finish(child, -signal.SIGTERM)
        else:
            pending(folder, 1)
            wait_for(lambda: 'waiting: counted=1 projected=%d ' % (11 * GIB) in log.read_text(), label + ' keeps its reservation')
            assert not (folder / 'p2').exists() and 'reserved=[x:' in log.read_text(), (label, log.read_text())
            os.killpg(child.pid, signal.SIGTERM)
            finish(child, -signal.SIGTERM)

    # Pause-only backstop (M3). Fitting reservations never override it, it stops nothing
    # that runs, and an unreadable observation never reads as an empty host.
    folder, db, env = case('backstop', measured=True, available=100 * GIB)
    running = launch(cli + ['pipeline-start', '--'] + client_start(folder, db, env, 'already-running')[0], env, folder / 'already', cwd=folder / ('wt-%s' % 'already-running'))
    wait_for(lambda: (folder / 'already-running.started').exists(), 'a run already started')
    before_hash = hashlib.sha256(db.read_bytes()).hexdigest()
    for label, bad, good, expected in (
            ('pressure', lambda: facts(folder, available=100 * GIB, pressure=2, runs=[(None, 'already-running', GIB)]),
             lambda: facts(folder, available=100 * GIB, runs=[(None, 'already-running', GIB)]), 'memory: native memory pressure level 2'),
            ('pressure-3', lambda: facts(folder, available=100 * GIB, pressure=3, runs=[(None, 'already-running', GIB)]),
             lambda: facts(folder, available=100 * GIB, runs=[(None, 'already-running', GIB)]), 'memory: native memory pressure level 3'),
            ('pileup', lambda: procs(folder, count=6400), lambda: procs(folder, count=6399), 'process pile-up: 6400 of 10666'),
            ('memory-unreadable', lambda: facts(folder, broken=True), lambda: facts(folder, available=100 * GIB), 'memory: '),
            ('procs-unreadable', lambda: procs(folder, error=True), lambda: procs(folder), 'process count unreadable'),
            ('limit-unreadable', lambda: procs(folder, limit=None), lambda: procs(folder), 'process limit unreadable: case')):
        bad()
        marker = folder / (label + '.marker')
        child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / label)
        pending(folder, 1)
        wait_for(lambda: 'waiting: overload: ' + expected in (folder / (label + '.stderr')).read_text(), label + ' pauses the start')
        time.sleep(0.6)
        assert not marker.exists() and child.poll() is None and running.poll() is None
        assert hashlib.sha256(db.read_bytes()).hexdigest() == before_hash
        good()
        finish(child)
        assert marker.exists(), label
    (folder / 'already-running.release').touch()
    finish(running)

    # A platform with no native memory source and no fixture has no memory hold: the absent source
    # never holds a start, and the count fallback decides (3 cores: limit 1). Below the limit a start
    # is admitted; at the limit it waits and is admitted by itself when the counted run ends.
    folder, db, env = case('no-native-source', cores=3, measured=True)
    env.pop('FM_MEMORY_FIXTURE_DIR')
    env['CASE_PLATFORM'] = 'linux'
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'below')], env, folder / 'below'))
    assert 'admitted: counted=0 limit=1 basis=fallback' in (folder / 'below.stderr').read_text(), (folder / 'below.stderr').read_text()
    change(db, "INSERT INTO runs (id, status) VALUES ('held', 'running')")
    child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'at')], env, folder / 'at')
    pending(folder, 1)
    wait_for(lambda: 'waiting: counted=1 limit=1 basis=fallback' in (folder / 'at.stderr').read_text(), 'count limit without a memory source')
    assert 'memory' not in (folder / 'at.stderr').read_text() and not (folder / 'at').exists()
    change(db, "UPDATE runs SET status='completed' WHERE id='held'")
    finish(child)
    assert (folder / 'at').exists()

    # A reading that was healthy a moment ago cannot admit a start after the signal turns bad:
    # the grant takes a new reading. Each case first lets a waiter see healthy inputs (it waits
    # at the full counted limit), then changes the signal and frees the slot together, so the old
    # cached reading is the only thing that could grant. It must keep waiting, then start once clear.
    for label, bad, good in (
            ('pressure', lambda f: facts(f, pressure=2), lambda f: facts(f)),
            ('pileup', lambda f: procs(f, count=6400), lambda f: procs(f, count=100)),
            ('memory-unreadable', lambda f: facts(f, broken=True), lambda f: facts(f)),
            ('procs-unreadable', lambda f: procs(f, error=True), lambda f: procs(f))):
        folder, db, env = case('transition-' + label, cores=3, running=1)
        marker, log = folder / 'transition.marker', folder / 'transition.stderr'
        child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'transition')
        pending(folder, 1)
        wait_for(lambda: 'waiting: counted=1 limit=1 basis=fallback' in log.read_text(), label + ' healthy reading seen while full')
        bad(folder)
        change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
        time.sleep(1.2)  # several polls inside the old 2-second reuse window
        assert not marker.exists() and child.poll() is None and 'admitted' not in log.read_text(), (label, log.read_text())
        good(folder)
        finish(child)
        assert marker.exists() and 'admitted: counted=0 limit=1 basis=fallback' in log.read_text(), (label, log.read_text())

    # A host whose counted runs are not CI-ready yet, so their peak may still rise (little memory left), pauses new starts
    # although a lull in load would allow them. Their resident memory is part of the budget,
    # so the pause comes from what the host really has left.
    # Startup memory alone is not a run's reservation: four visible runs at 0.5 GiB each reserve A = 1 GiB.
    folder, db, env = case('test-peak', measured=True, running=4, available=int(9.5 * GIB), load=0)
    facts(folder, available=int(9.5 * GIB), runs=[(None, 'baseline-%d' % i, GIB // 2) for i in range(4)])
    # budget = 9.5 + 2 = 11.5 GiB; projected = 4 x 1 + 8 = 12 GiB. A fifth start waits; one run finishing frees 1 GiB.
    marker = folder / 'peak.marker'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'peak')
    pending(folder, 1)
    wait_for(lambda: 'waiting: counted=4 projected=%d budget=%d' % (12 * GIB, int(11.5 * GIB)) in (folder / 'peak.stderr').read_text(), 'test peak pauses')
    time.sleep(0.6)
    assert not marker.exists()
    change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
    facts(folder, available=int(9.5 * GIB), runs=[(None, 'baseline-%d' % i, GIB // 2) for i in range(1, 4)])
    finish(child)
    assert marker.exists()

    # Class order still decides who gets scarce capacity (exactly one start fits at a time).
    folder, db, env = case('measured-priority', cores=3, measured=True, running=1, available=10 * GIB)
    classes = ['other', 'vernant-build', 'machinery', 'merge-train']
    clients = {}
    for priority in classes:
        clients[priority] = launch(cli + ['pipeline-start', '--priority', priority, '--'] + client_start(folder, db, env, priority)[0],
            env, folder / priority, cwd=folder / ('wt-%s' % priority))
        pending(folder, len(clients))
    wait_for(lambda: (folder / 'order').exists() or all('pipeline-start waiting:' in (folder / (priority + '.stderr')).read_text()
                                                         for priority in classes),
             'every class-ordered start to print its waiting line')
    assert not (folder / 'order').exists()
    change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
    expected = list(reversed(classes))
    for index, priority in enumerate(expected):
        wait_for(lambda: (folder / (priority + '.started')).exists(), priority + ' grant')
        assert (folder / 'order').read_text().splitlines() == expected[:index + 1]
        (folder / (priority + '.release')).touch()
        finish(clients[priority])

    # Only status running rows with neither ci_ready_at nor awaiting_agent_since
    # count. Every excluded state is seeded; included rows alone fill the limit,
    # and each daemon-recorded exclusion releases a count when it is set.
    folder, db, env = case('count-definition', cores=3)
    limit = 1
    for row in (('ci-ready', 'running', 1, None), ('parked', 'running', None, 1), ('ci-ready-parked', 'running', 1, 1),
                ('pending', 'pending', None, None), ('completed', 'completed', None, None), ('failed', 'failed', None, None)):
        change(db, 'INSERT INTO runs (id, status, ci_ready_at, awaiting_agent_since) VALUES (?, ?, ?, ?)', row)
    for i in range(limit): change(db, "INSERT INTO runs (id, status) VALUES (?, 'running')", ('active-' + str(i),))
    for name, release in (('parked-start', "UPDATE runs SET awaiting_agent_since=1 WHERE id='active-0'"),
                          ('ci-ready-start', "UPDATE runs SET ci_ready_at=1 WHERE id='active-new'")):
        if name == 'ci-ready-start': change(db, "INSERT INTO runs (id, status) VALUES ('active-new', 'running')")
        marker, log = folder / (name + '.marker'), folder / (name + '.stderr')
        child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / name)
        pending(folder, 1)
        wait_for(lambda: 'waiting: counted=%d limit=%d ' % (limit, limit) in log.read_text(), name + ' full count')
        assert not marker.exists()
        change(db, release)
        finish(child)
        assert marker.exists() and 'admitted: counted=%d limit=%d ' % (limit - 1, limit) in log.read_text(), log.read_text()

    # Queue all classes while at capacity, then release one slot at a time.
    # The startup lock bridges registration even while earlier clients remain
    # alive. All requests initially observe the same full database.
    folder, db, env = case('priority-race', cores=3, running=1)
    limit = 1
    classes = ['other', 'vernant-build', 'machinery', 'merge-train']
    clients = {}
    for priority in classes:
        clients[priority] = launch(cli + ['pipeline-start', '--priority', priority, '--'] + client_start(folder, db, env, priority)[0],
            env, folder / priority, cwd=folder / ('wt-%s' % priority))
        pending(folder, len(clients))
    change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
    expected = list(reversed(classes))
    for index, priority in enumerate(expected):
        wait_for(lambda: (folder / (priority + '.started')).exists(), priority + ' grant')
        assert (folder / 'order').read_text().splitlines() == expected[:index + 1]
        with sqlite3.connect(db) as connection:
            assert connection.execute("SELECT count(*) FROM runs WHERE status='running'").fetchone()[0] == limit
        (folder / (priority + '.release')).touch()
        finish(clients[priority])
    assert (folder / 'order').read_text().splitlines() == expected

    # Unreadable/malformed sources never manufacture headroom or create a DB.
    folder, db, env = case('invalid')
    for bad in (folder / 'missing.sqlite', folder / 'garbage.sqlite'):
        if bad.name == 'garbage.sqlite': bad.write_text('not a database')
        child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'bad-start')], dict(env, CASE_DB=str(bad)), folder / bad.stem)
        finish(child, 125)
        assert not (folder / 'bad-start').exists()
    assert not (folder / 'missing.sqlite').exists()
    # The host database is in WAL mode. After its last writer stops cleanly it has
    # no side files, and mode=ro alone cannot read it. A fresh start still reads
    # the count, and a queued start keeps its place through the stop. The private
    # HOME holds the database at the fixed host path, where the -wal check looks.
    folder, db, env = case('wal', cores=3)
    host = folder / 'home/.no-mistakes/state.sqlite'
    host.parent.mkdir(parents=True)
    db.replace(host)
    db = host
    env.update(HOME=str(folder / 'home'), CASE_DB=str(db))
    writer = sqlite3.connect(db, isolation_level=None)
    writer.execute('PRAGMA journal_mode=WAL').fetchall()
    clean_stop(db, writer)
    before_hash = hashlib.sha256(db.read_bytes()).hexdigest()
    marker, log = folder / 'stopped.marker', folder / 'stopped.stderr'
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'stopped'))
    assert marker.exists() and 'admitted: counted=0 limit=1 ' in log.read_text(), log.read_text()
    assert hashlib.sha256(db.read_bytes()).hexdigest() == before_hash
    # The live writer's row is in the WAL file only, so this queue also proves a
    # live database is not read from its main file alone.
    writer = sqlite3.connect(db, isolation_level=None)
    writer.execute("INSERT INTO runs (id, status) VALUES ('wal-active', 'running')")
    marker, log = folder / 'queued.marker', folder / 'queued.stderr'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'queued')
    pending(folder, 1)
    wait_for(lambda: 'waiting: counted=1 limit=1 ' in log.read_text(), 'queued at full count on a live WAL database')
    clean_stop(db, writer)
    # The next notice reports a decision taken on the stopped state.
    seen = log.read_text().count('waiting: counted=1 limit=1 ')
    wait_for(lambda: log.read_text().count('waiting: counted=1 limit=1 ') > seen, 'a decision on the stopped WAL database',
             log=folder / 'queued', child=child)
    assert child.poll() is None and not marker.exists(), log.read_text()
    writer = sqlite3.connect(db, isolation_level=None)
    writer.execute("UPDATE runs SET status='completed'")
    clean_stop(db, writer)
    finish(child)
    assert marker.exists() and 'admitted: counted=0 limit=1 ' in log.read_text(), log.read_text()
    # A -wal file can hold rows that the main file does not. If it exists but
    # cannot be read, no start may proceed from the main file alone.
    writer = sqlite3.connect(db, isolation_level=None)
    writer.execute('PRAGMA wal_autocheckpoint=0').fetchall()
    writer.execute("INSERT INTO runs (id, status) VALUES ('wal-unread', 'running')")
    wal = Path(str(db) + '-wal')
    wal.chmod(0)
    marker, log = folder / 'unread.marker', folder / 'unread.stderr'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'unread')
    # A superuser can still read the file, so that start queues instead of refusing.
    wait_for(lambda: child.poll() is not None or 'waiting: counted=1 ' in log.read_text(), 'unread WAL outcome')
    assert not marker.exists() and child.poll() in (125, None), log.read_text()
    wal.chmod(0o600)
    writer.close()

    # Queue interruption cannot launch work, strand priority, or release another
    # request's CPU reservation. Failed commands preserve their actual status.
    folder, db, env = case('interrupt', cores=3, running=20)
    marker = folder / 'interrupted-start'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], env, folder / 'queued')
    pending(folder, 1)
    os.killpg(child.pid, signal.SIGTERM)
    finish(child, -signal.SIGTERM)
    assert not marker.exists()
    # Waiters cancelled by SIGINT remove their own records while another queued
    # start scans them; that scan must never refuse the surviving start.
    survivor = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'survivor')], env, folder / 'survivor')
    pending(folder, 1)
    for i in range(20):
        cancelled = launch(cli + ['pipeline-start', '--priority', 'merge-train', '--', 'touch', str(folder / 'cancelled')],
                           env, folder / ('cancelled-' + str(i)))
        pending(folder, 2)
        os.killpg(cancelled.pid, signal.SIGINT)
        finish(cancelled, 130)
        assert survivor.poll() is None, (folder / 'survivor.stderr').read_text()
    assert not (folder / 'cancelled').exists()
    # A SIGINT whose KeyboardInterrupt a callee swallows still ends the waiting start with 130, without its COMMAND.
    swallowed = launch(cli + ['pipeline-start', '--priority', 'merge-train', '--', 'touch', str(folder / 'swallowed')],
                       dict(env, CASE_SWALLOW_INTERRUPT='1'), folder / 'swallowed')
    pending(folder, 2)
    wait_for(lambda: 'pipeline-start waiting:' in (folder / 'swallowed.stderr').read_text(), 'the swallowing start inside its wait',
             log=folder / 'swallowed', child=swallowed)
    (folder / 'swallow-arm').touch()
    wait_for(lambda: (folder / 'swallow-armed').exists(), 'the swallowing start in its queue sleep', log=folder / 'swallowed', child=swallowed)
    os.killpg(swallowed.pid, signal.SIGINT)
    finish(swallowed, 130)
    assert (folder / 'interrupt-swallowed').exists(), 'the KeyboardInterrupt was not swallowed by the queue sleep'
    assert not (folder / 'swallowed').exists() and survivor.poll() is None
    change(db, "UPDATE runs SET status='completed'")
    finish(survivor)
    assert (folder / 'survivor').exists()
    child = launch(cli + ['pipeline-start', '--', 'sh', '-c', 'exit 7'], env, folder / 'failure')
    finish(child, 7)
    child = launch(cli + ['pipeline-start', '--', 'true'], env, folder / 'after-failure')
    finish(child)

    # Six real child processes retain their markers but must inherit no slot
    # descriptors. Parent/master completion frees six passes while all remain
    # alive; this catches the pre-fix leak, not just a copied numeric marker.
    folder, db, env = case('descriptors', cores=10)
    master = folder / 'master.py'
    master.write_text('''import json, os, pathlib, subprocess, sys, time
folder = pathlib.Path(sys.argv[1]); pool = pathlib.Path(os.environ['FM_CPU_POOL_DIR'])
if len(sys.argv) > 2:
    inodes = {p.stat().st_ino for p in pool.glob('slot-*.lock')}
    descriptors = []
    for fd in range(3, 256):
        try:
            if os.fstat(fd).st_ino in inodes: descriptors.append(fd)
        except OSError: pass
    # Publish whole: the parent may read the file the moment its name exists.
    (folder / (str(os.getpid()) + '.partial')).write_text(json.dumps(dict(pid=os.getpid(), fds=descriptors, marker=os.environ['FM_CPU_PASS_HELD'])))
    (folder / (str(os.getpid()) + '.partial')).rename(folder / (str(os.getpid()) + '.child'))
    while not (folder / 'release-children').exists(): time.sleep(0.025)
else:
    children = [subprocess.Popen([sys.executable, __file__, str(folder), 'child'], close_fds=False) for _ in range(6)]
    while not (folder / 'release-master').exists(): time.sleep(0.025)
''')
    child = launch(cli + ['run', '--passes', '6', '--', python, str(master), str(folder)], env, folder / 'master')
    wait_for(lambda: len(list(folder.glob('*.child'))) == 6, 'six children')
    observations = [json.loads(p.read_text()) for p in folder.glob('*.child')]
    assert held(env) == 6
    assert all(item['fds'] == [] and item['marker'] == '6' for item in observations), observations
    (folder / 'release-master').touch()
    finish(child)
    assert held(env) == 0
    for item in observations: os.kill(item['pid'], 0)
    (folder / 'release-children').touch()
    (folder / 'observations.json').write_text(json.dumps(observations, indent=2))

    # Actual measured CLI: fresh input goes through admission BEFORE its bound;
    # wait-only reattachment does not requeue. A fresh start launched by the
    # admitted client is a descendant and must queue like any other start. This
    # fake native start writes only the private DB, never the shared daemon.
    folder, db, env = case('duration', cores=3, running=20)
    fake_nm = shim / 'no-mistakes'
    fake_nm.write_text('#!' + python + '\n' + """import os, pathlib, sqlite3, subprocess, sys
folder = pathlib.Path(os.environ['CASE_FOLDER'])
name = sys.argv[sys.argv.index('--intent') + 1] if '--intent' in sys.argv else 'reattach'
if name != 'reattach':
    with sqlite3.connect(folder / 'state.sqlite') as db: db.execute("INSERT INTO runs (id, status) VALUES (?, 'running')", (name,))
if name == 'outer':
    out = open(folder / 'nested.stdout', 'w'); err = open(folder / 'nested.stderr', 'w')
    nested_env = {key: value for key, value in os.environ.items() if key != 'FM_TEST_MONOTONIC_FILE'}
    nested = subprocess.Popen(['python3', %r, 'run', 'no-mistakes.nested', '--', sys.argv[0], 'axi', 'run', '--intent', 'nested'],
                              stdout=out, stderr=err, start_new_session=True, env=nested_env)
    started = subprocess.run(['ps', '-o', 'lstart=', '-p', str(nested.pid)], capture_output=True, text=True).stdout.strip()
    (folder / 'nested.pid.part').write_text(str(nested.pid) + '\\n' + started + '\\n')
    os.rename(folder / 'nested.pid.part', folder / 'nested.pid')
if name == 'outer':
    clock = pathlib.Path(os.environ['FM_TEST_MONOTONIC_FILE'])
    staged = clock.with_name(clock.name + '.tmp')
    staged.write_text(repr(float(clock.read_text()) + 0.1))
    os.replace(staged, clock)
(folder / (name + '.started')).touch()
""" % str(repo / 'bin/fm-duration.py'))
    fake_nm.chmod(0o700)
    env['FM_DURATION_FILE'] = str(folder / 'durations.jsonl')
    env['FM_DURATION_ABSOLUTE_SECS'] = '3'
    duration = [str(proxy), str(repo / 'bin/fm-duration.py'), 'run', '--pipeline-priority', 'machinery', 'no-mistakes.run', '--', str(fake_nm)]
    clock_file = folder / 'monotonic.clock'
    publish_clock = lambda value: (clock_file.with_name(clock_file.name + '.tmp').write_text(value),
                                   os.replace(clock_file.with_name(clock_file.name + '.tmp'), clock_file))
    publish_clock('1000.0')
    env['FM_TEST_MONOTONIC_FILE'] = str(clock_file)
    t_launch = float(clock_file.read_text())
    child = launch(duration + ['axi', 'run', '--intent', 'outer'], env, folder / 'fresh')
    pending(folder, 1)
    wait_for(lambda: (folder / 'outer.started').exists() or held_by_count(folder / 'fresh.stderr'),
             'the measured fresh start to print its waiting line', log=folder / 'fresh', child=child)
    t_queued = float(clock_file.read_text())
    time.sleep(3.5)
    assert not (folder / 'outer.started').exists()
    publish_clock('1003.5')
    t_release = float(clock_file.read_text())
    change(db, "UPDATE runs SET status='completed'")
    finish(child)
    assert (folder / 'outer.started').exists()
    samples = lambda key='no-mistakes.run': [row for row in map(json.loads, Path(env['FM_DURATION_FILE']).read_text().splitlines())
                                             if row.get('key') == key and 'event' not in row]
    t_done = float(clock_file.read_text())
    queue_wait_ms = (t_release - t_queued) * 1000
    post_release_ms = (t_done - t_release) * 1000
    total_ms = (t_done - t_launch) * 1000
    assert queue_wait_ms >= 3400, (queue_wait_ms, total_ms)
    assert len(samples()) == 1 and samples()[0]['exit'] == 0 and not samples()[0]['timed_out'], samples()
    assert abs(samples()[0]['duration_ms'] - post_release_ms) <= 2 and abs(post_release_ms - 100) <= 2 \
        and samples()[0]['duration_ms'] + queue_wait_ms <= total_ms + 50, (
        samples()[0], dict(queue_wait_ms=round(queue_wait_ms, 1), post_release_ms=round(post_release_ms, 1), total_ms=round(total_ms, 1))
    )
    wait_for(lambda: (folder / 'nested.pid').exists(), 'nested start launched')
    pending(folder, 1)
    wait_for(lambda: (folder / 'nested.started').exists() or held_by_count(folder / 'nested.stderr'),
             'the nested start to print its waiting line', log=folder / 'nested')
    assert not (folder / 'nested.started').exists()
    change(db, "UPDATE runs SET status='completed' WHERE id='outer'")
    wait_for(lambda: len(samples('no-mistakes.nested')) == 1, 'nested start admitted and measured')
    assert (folder / 'nested.started').exists() and samples('no-mistakes.nested')[0]['exit'] == 0, samples('no-mistakes.nested')
    assert 'pipeline-start admitted' in (folder / 'nested.stderr').read_text()
    change(db, "UPDATE runs SET status='running'")
    child = launch(duration + ['axi', 'run'], env, folder / 'reattach')
    finish(child)
    assert (folder / 'reattach.started').exists()
    # Free-disk floor (bin/fm-disk-floor-lib.sh): a NEW start below the floor is
    # deferred with 75 before it queues, on the pool route and on the
    # fm-duration.py route; exactly the floor admits; a reattachment and an
    # unreadable meter are admitted. The fake df is tests/assets/fake-bin/df.
    folder, db, env = case('disk-floor', cores=3, running=0)
    kb = lambda gib, extra=0: str(gib * 1048576 + extra)
    floor_env = lambda free, **more: dict(env, FM_FAKE_DF_AVAIL_KB=free, FM_FAKE_DF_LOG=str(folder / 'df.log'), **more)
    marker = folder / 'floor-below.marker'
    child = launch(cli + ['pipeline-start', '--', 'touch', str(marker)], floor_env(kb(19, 1048575)), folder / 'floor-below')
    finish(child, 75)
    below = (folder / 'floor-below.stderr').read_text()
    assert 'deferred: disk free floor refused no-mistakes run start: 19 GiB free on the volume holding' in below, below
    assert 'below the floor of 20 GiB' in below and 'pipeline-start admitted' not in below, below
    assert not marker.exists() and not list((folder / 'pool').glob('pipeline-waiter-*')), 'a deferred start queued or ran'
    marker = folder / 'floor-exact.marker'
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(marker)], floor_env(kb(20)), folder / 'floor-exact'))
    assert marker.exists() and 'disk free floor' not in (folder / 'floor-exact.stderr').read_text()
    marker = folder / 'floor-unreadable.marker'
    finish(launch(cli + ['pipeline-start', '--', 'touch', str(marker)], floor_env(kb(1), FM_FAKE_DF_MODE='fail'), folder / 'floor-unreadable'))
    unreadable = (folder / 'floor-unreadable.stderr').read_text()
    assert marker.exists() and 'warning: disk free floor not enforced for no-mistakes run start' in unreadable, unreadable
    # The fm-duration.py route: a fresh run and a rerun are deferred before the
    # fake no-mistakes starts; a reattachment (no --intent) is recovery and runs.
    for tag, tail in (('fresh', ['axi', 'run', '--intent', 'floor-fresh']), ('rerun', ['rerun'])):
        child = launch(duration + tail, floor_env(kb(1)), folder / ('floor-duration-' + tag))
        finish(child, 75)
        text = (folder / ('floor-duration-' + tag + '.stderr')).read_text()
        assert 'deferred: disk free floor refused no-mistakes run start: 1 GiB free' in text, text
        assert not (folder / 'floor-fresh.started').exists() and not (folder / 'rerun.started').exists()
    assert not (folder / 'reattach.started').exists(), 'a deferred rerun started the fake no-mistakes'
    finish(launch(duration + ['axi', 'run'], floor_env(kb(1)), folder / 'floor-reattach'))
    assert (folder / 'reattach.started').exists()
    assert 'disk free floor' not in (folder / 'floor-reattach.stderr').read_text()
    # Every genuinely new run joins the one queue, whatever its command formatting; reattachment,
    # responses and status reads never queue. The fake client follows the real CLI's facts: a
    # rerun or an axi run with an intent input starts a run; axi run without one reattaches an
    # active run or exits 2 when none is active (internal/cli/axi_drive.go).
    nm_bin = root / 'nmbin'
    nm_bin.mkdir()
    fake = nm_bin / 'no-mistakes'
    fake.write_text('#!' + python + '\n' + """import os, pathlib, sqlite3, sys
folder = pathlib.Path(os.environ['CASE_FOLDER']); args = sys.argv[1:]
fresh = args[:1] == ['rerun'] or (args[:2] == ['axi', 'run'] and any(
    a in ('--intent', '--intent-file') or a.startswith(('--intent=', '--intent-file=')) for a in args[2:]))
with sqlite3.connect(folder / 'state.sqlite') as db:
    active = db.execute("SELECT count(*) FROM runs WHERE status = 'running'").fetchone()[0]
    if fresh:
        db.execute("INSERT INTO runs (id, status) VALUES (?, 'running')", (os.environ['CASE_NAME'],))
if args[:2] == ['axi', 'run'] and not fresh and not active:
    print('error: --intent or --intent-file is required to start a run'); sys.exit(2)
with (folder / 'order').open('a') as out: out.write(os.environ['CASE_NAME'] + '\\n')
""")
    fake.chmod(0o700)
    intent = root / 'intent.txt'
    intent.write_text('goal\n')
    measured_run = [str(proxy), str(repo / 'bin/fm-duration.py'), 'run', '--pipeline-priority', 'machinery', 'no-mistakes.p6', '--']
    mem_guard = ['bash', str(repo / 'bin/fm-mem-guard.sh'), 'run', '--']
    fresh_shapes = {
        'intent': ['no-mistakes', 'axi', 'run', '--intent', 'goal'],
        'intent-equals': ['no-mistakes', 'axi', 'run', '--intent=goal'],
        'intent-file': ['no-mistakes', 'axi', 'run', '--intent-file', str(intent)],
        'intent-file-equals': ['no-mistakes', 'axi', 'run', '--intent-file=' + str(intent)],
        'intent-stdin': ['no-mistakes', 'axi', 'run', '--intent', '-'],
        'reordered': ['no-mistakes', 'axi', 'run', '--verification-plan', str(intent), '--intent', 'goal'],
        'absolute': [str(fake), 'axi', 'run', '--intent', 'goal'],
        'env-wrapped': ['env', 'A=B', 'no-mistakes', 'axi', 'run', '--intent', 'goal'],
        'shell-string': ['sh', '-c', 'no-mistakes axi run --intent goal'],
        'shell-flags': ['bash', '-ec', 'no-mistakes axi run --intent goal'],
        'shell-options': ['bash', '--noprofile', '--norc', '-o', 'pipefail', '-e', '-c', 'no-mistakes axi run --intent goal'],
        'shell-operator': ['sh', '-c', 'cd .&&no-mistakes axi run --intent goal'],
        'shell-lines': ['sh', '-c', 'no-mistakes axi status\nno-mistakes axi run --intent "two\nlines"'],
        # A route nested in an admitted route's shell string is that one start: it never queues behind itself.
        'nested-mem-guard': ['sh', '-c', 'bash MEMGUARD_PLACEHOLDER run -- no-mistakes axi run --intent goal'],
        # The inner measured route runs under the test's python3 shim too, so it reads the same fixture run database.
        'nested-measured': ['sh', '-c', 'PYTHON_PLACEHOLDER DURATION_PLACEHOLDER run no-mistakes.inner -- no-mistakes axi run --intent goal'],
        # Redirections and comments are not the client's arguments, so the nested route still sees the one start.
        'nested-redirect': ['sh', '-c', 'bash MEMGUARD_PLACEHOLDER run -- no-mistakes axi run --intent goal 2>&1 | cat # note'],
        'nested-quoted-hash': ['sh', '-c', "bash MEMGUARD_PLACEHOLDER run -- no-mistakes axi run --intent '#1 goal' x#y 2>/dev/null"],
        'rerun': ['no-mistakes', 'rerun'],
        # PR 366's recorded fresh start (nm-r2-1.log): fm-duration around env around fm-mem-guard.sh run.
        'pr-366': ['env', 'FM_HOME=HOME_PLACEHOLDER'] + mem_guard[1:] + ['no-mistakes', 'axi', 'run', '--intent-file', str(intent),
                                                                     '--verification-plan', str(intent)],
    }
    not_starts = {
        'reattach': (['no-mistakes', 'axi', 'run'], 0, True),
        'reattach-wait': (['no-mistakes', 'axi', 'run', '--wait', '1m'], 0, True),
        'respond': (['no-mistakes', 'axi', 'respond', '--action', 'approve'], 0, True),
        'status': (['no-mistakes', 'axi', 'status'], 0, True),
        'no-intent-no-run': (['no-mistakes', 'axi', 'run'], 2, False),
        'other-command': (['true'], 0, True),
        # Data that mentions a start, such as a commit message, is not a start.
        'start-as-data': (['echo', 'no-mistakes axi run --intent goal'], 0, True),
        # A later simple command's words are not the reattachment's arguments.
        'shell-later-command': (['sh', '-c', 'no-mistakes axi run; echo --intent'], 0, True),
        'shell-later-line': (['sh', '-c', 'no-mistakes axi run\necho --intent'], 0, True),
        'shell-commented-start': (['sh', '-c', 'true # no-mistakes axi run --intent goal'], 0, True),
    }
    for route_name, route in (('measured', measured_run), ('mem-guard', mem_guard)):
        for name, shape in list(fresh_shapes.items()) + [(n, v[0]) for n, v in not_starts.items()]:
            folder, db, env = case('p6-%s-%s' % (route_name, name), cores=3)
            env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], CASE_NAME=name, FM_DURATION_FILE='off')
            shape = [part.replace('HOME_PLACEHOLDER', str(folder / 'fmhome')).replace('MEMGUARD_PLACEHOLDER', str(repo / 'bin/fm-mem-guard.sh'))
                     .replace('PYTHON_PLACEHOLDER', str(proxy)).replace('DURATION_PLACEHOLDER', str(repo / 'bin/fm-duration.py')) for part in shape]
            code, active = (0, False) if name in fresh_shapes else not_starts[name][1:]
            if active:
                change(db, "INSERT INTO runs (id, status) VALUES ('existing', 'running')")
                change(db, "UPDATE runs SET ci_ready_at = 1 WHERE id = 'existing'")  # active but not counted
            child = launch(route + shape, dict(env, CASE_STDIN='goal'), folder / 'p6')
            finish(child, code)
            text = (folder / 'p6.stderr').read_text() + (folder / 'p6.stdout').read_text()
            admitted = text.count('pipeline-start admitted')
            assert admitted == (1 if name in fresh_shapes else 0), (route_name, name, admitted, text)
            if name == 'no-intent-no-run':
                assert '--intent or --intent-file is required to start a run' in text, text
            with sqlite3.connect(db) as connection:
                new_rows = connection.execute("SELECT count(*) FROM runs WHERE id = ?", (name,)).fetchone()[0]
            assert new_rows == (1 if name in fresh_shapes else 0), (route_name, name)
            assert not list((folder / 'pool').glob('pipeline-waiter-*.lock')), (route_name, name)
    # One queue in class order across routes: a fresh start through fm-mem-guard.sh run (class other)
    # queued first still follows a machinery start through fm-duration.py run.
    folder, db, env = case('p6-order', cores=3, running=1)
    env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off')
    first = launch(mem_guard + fresh_shapes['intent'], dict(env, CASE_NAME='mem-guard-other'), folder / 'first')
    pending(folder, 1)
    second = launch(measured_run + fresh_shapes['intent'], dict(env, CASE_NAME='measured-machinery'), folder / 'second')
    pending(folder, 2)
    change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
    finish(second)
    assert (folder / 'order').read_text().splitlines() == ['measured-machinery'] and first.poll() is None
    change(db, "UPDATE runs SET status='completed' WHERE id='measured-machinery'")
    finish(first)
    assert (folder / 'order').read_text().splitlines() == ['measured-machinery', 'mem-guard-other']
    # Independent review of 5d51fa8be (F1-F7): each case fails on that head and passes on the fix.
    # Every case runs; the failures are collected and reported together.
    fixround = {}

    def fix_case(name, body):
        try:
            body()
            fixround[name] = 'pass'
        except Exception as exc:  # a hang or a refused assertion fails this case only
            fixround[name] = 'FAIL: %s: %s' % (type(exc).__name__, str(exc)[:600])

    stay_bin = root / 'staybin'
    stay_bin.mkdir()
    (stay_bin / 'no-mistakes').write_text('#!' + python + '\n' + """import os, pathlib, sqlite3, sys, time
folder = pathlib.Path(os.environ['CASE_FOLDER']); name = os.environ.get('CASE_RUN', 'run') + '-' + str(os.getpid())
with sqlite3.connect(folder / 'state.sqlite') as db:
    db.execute("INSERT INTO runs (id, status) VALUES (?, 'running')", (name,))
(folder / (name + '.started')).touch()
while not (folder / 'release').exists(): time.sleep(0.025)
with sqlite3.connect(folder / 'state.sqlite') as db:
    db.execute("UPDATE runs SET status = 'completed' WHERE id = ?", (name,))
""")
    (stay_bin / 'no-mistakes').chmod(0o700)
    guard_route = str(repo / 'bin/fm-mem-guard.sh')

    def started(folder):
        return sorted(p.name for p in folder.glob('*.started'))

    def nested_expanded():
        # F1: an outer measured start whose shell string runs the memory route with an expanded intent.
        folder, db, env = case('fix-f1', cores=3)
        env.update(PATH=str(stay_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off')
        child = launch(measured_run + ['bash', '-c', 'X=goal; %s run -- no-mistakes axi run --intent "$X"' % guard_route], env, folder / 'outer')
        wait_for(lambda: started(folder), 'the nested start to run', log=folder / 'outer', child=child)
        text = (folder / 'outer.stderr').read_text()
        assert started(folder), ('nested start never ran', text, live_entries(folder))
        assert text.count('pipeline-start admitted') == 1 and 'admitted by its enclosing start' in text, text
        # An unrelated later start is not held behind it for good: it waits only for capacity (limit 1).
        (folder / 'release').touch()
        finish(child)

    def identical_sibling():
        # F2 control: a second start with identical arguments from outside the first queues (also on 5d51fa8be).
        folder, db, env = case('fix-f2-sibling', cores=3)
        env.update(PATH=str(stay_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off')
        first = launch(measured_run + ['env', 'A=1', guard_route, 'run', '--'] + fresh_shapes['intent'], env, folder / 'first')
        wait_for(lambda: len(started(folder)) == 1, 'first start')
        second = launch(measured_run + ['env', 'A=1', guard_route, 'run', '--'] + fresh_shapes['intent'], env, folder / 'second')
        wait_for(lambda: len(started(folder)) > 1 or held_by_count(folder / 'second.stderr'),
                 'the second identical start to print its waiting line', log=folder / 'second', child=second)
        assert len(started(folder)) == 1 and second.poll() is None, ('second identical start was not held', started(folder))
        (folder / 'release').touch()
        finish(first); finish(second)

    def explicit_reuse():
        # F2: an explicit pipeline-start of the same arguments inside an admitted start queues too.
        folder, db, env = case('fix-f2-explicit', cores=3)
        env.update(PATH=str(stay_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off')
        both = 'no-mistakes axi run --intent goal & %s pipeline-start -- no-mistakes axi run --intent goal; wait' % (repo / 'bin/fm-cpu-pass.sh')
        outer = launch(cli + ['pipeline-start', '--', 'bash', '-c', both], env, folder / 'outer')
        wait_for(lambda: len(started(folder)) >= 1, 'first start')
        wait_for(lambda: len(started(folder)) > 1 or held_by_count(folder / 'outer.stderr'),
                 'the second start inside one admission to print its waiting line', log=folder / 'outer', child=outer)
        assert len(started(folder)) == 1, ('a second start inside one admission was not held', started(folder))
        (folder / 'release').touch()
        finish(outer)

    def second_descendant():
        # F2: two nested routes inside one admitted shell string: one consumes the grant, the other queues.
        folder, db, env = case('fix-f2-descendant', cores=3)
        env.update(PATH=str(stay_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off')
        # Identical arguments, so 5d51fa8be's inherited digest exempted both.
        two = '%s run -- no-mistakes axi run --intent goal & %s run -- no-mistakes axi run --intent goal; wait' % (guard_route, guard_route)
        outer = launch(measured_run + ['bash', '-c', two], env, folder / 'outer')
        wait_for(lambda: len(started(folder)) >= 1, 'first nested start')
        wait_for(lambda: len(started(folder)) > 1 or held_by_count(folder / 'outer.stderr'),
                 'the second nested start to print its waiting line', log=folder / 'outer', child=outer)
        assert len(started(folder)) == 1, ('the second nested start did not queue', started(folder))
        (folder / 'release').touch()
        finish(outer)

    def data_words():
        # F3: words of data that spell a start are not a start; the memory route runs the command unchanged.
        folder, db, env = case('fix-f3', cores=3, running=1)
        child = launch(mem_guard + ['printf', '%s ', 'no-mistakes', 'axi', 'run', '--intent', 'goal'], env, folder / 'data')
        code = wait_exit(child, 'printf of start words to exit (it must not wait at pipeline-start)', log=folder / 'data')
        assert code == 0 and (folder / 'data.stdout').read_text() == 'no-mistakes axi run --intent goal ', (code, (folder / 'data.stderr').read_text())

    def visible_agent():
        # F4: a visible process in a ci:running run with no recorded pid may be an agent the daemon has not
        # recorded yet, so it reserves A, not its startup memory; the unseen CI waiter still reserves nothing.
        for label, launched_by_daemon, admitted in (('agent', True, False), ('no-agent', False, True)):
            folder, db, env = case('fix-f4-' + label, measured=True, available=int(8.5 * GIB))
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('x', 'running', 'repo')")
            change(db, "INSERT INTO step_results (id, run_id, step_name, step_order, status, agent_pid) VALUES ('x-ci', 'x', 'ci', 1, 'running', NULL)")
            prove(folder, db, 'x')  # every earlier launch shown ended: only visibility decides here
            facts(folder, available=int(8.5 * GIB), runs=[('repo', 'x', GIB // 5, True)] if launched_by_daemon else [])
            child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'm')], env, folder / 'f4')
            if admitted:
                finish(child)
                assert 'x:ci-waiting:' in (folder / 'f4.stderr').read_text(), (folder / 'f4.stderr').read_text()
            else:
                line = 'waiting: counted=1 projected=%d ' % (9 * GIB)
                wait_for(lambda: line in (folder / 'f4.stderr').read_text(), 'the waiting line ' + line, log=folder / 'f4', child=child)
                running = child.poll() is None
                if running:
                    os.killpg(child.pid, signal.SIGTERM)
                child.wait()
                assert running and line in (folder / 'f4.stderr').read_text() and not (folder / 'm').exists(), (
                    'a live agent at ci:running was read as idle', (folder / 'f4.stderr').read_text())

    def handoff_kill():
        # F5: the gate dies at its pid handoff to the watcher; no agent may run on without it.
        folder, db, env = gate_case('fix-f5')
        child, log = gate(folder, dict(env, CASE_KILL_BEFORE_PID='1'), 'x')
        wait_exit(child, 'child to exit')
        time.sleep(1.5)
        if (folder / 'x.agent').exists():
            pid = agent_info(folder / 'x.agent')['pid']
            if alive(pid):
                os.kill(pid, signal.SIGKILL)
                raise AssertionError('agent %d kept running after the gate died at the handoff' % pid)
        wait_for(lambda: reserving_held(folder, ['x']) == 0, 'nothing reserved after a death at the handoff')

    def late_grant():
        # F6: a fit reached only after a wait past the hold bound (budget 3 s - p99 0.8 s = 2.2 s) refuses;
        # a fit after a short wait admits. The first queue sleep is held at a barrier while the lock is busy, and the
        # wait is the gate's driven clock, so the host's own speed never decides which side of the bound it falls.
        import fcntl
        for label, pause, admitted in (('late', 2.6, False), ('timely', 0.05, True)):
            folder, db, env = gate_case('fix-f6-' + label, timeout='3s', ci_ms=(800,), round_age=-FUTURE_ROUND_SECS)  # fixed-wait: product-timeout - the gate budget under test, read on the driven clock
            (folder / 'pool').mkdir(exist_ok=True)
            lock = os.open(str(folder / 'pool' / 'pipeline-start.lock'), os.O_RDWR | os.O_CREAT, 0o600)
            fcntl.flock(lock, fcntl.LOCK_EX)
            clock = folder / 'clock'
            drive(clock, 0)
            child, log = gate(folder, dict(env, CASE_SLEEP_BARRIER='1', CASE_CLOCK_FILE=str(clock)), 'x', mode='exit-0')
            wait_for(lambda: (folder / 'sleeping').exists(), 'gate reached its first queue sleep', log=log, child=child)
            drive(clock, pause)
            fcntl.flock(lock, fcntl.LOCK_UN); os.close(lock)
            (folder / 'release-sleep').touch()
            code = wait_exit(child, 'child to exit')
            text = log.with_suffix('.stderr').read_text()
            if admitted:
                assert code == 0 and (folder / 'x.agent').exists(), (label, code, text)
            else:
                assert code == 75 and 'hold bound reached' in text and not (folder / 'x.agent').exists(), (label, code, text)

    def lock_contention_record():
        # F7: a hold on start-lock contention and the admission after it are both durably recorded.
        import fcntl
        folder, db, env = gate_case('fix-f7')
        (folder / 'pool').mkdir(exist_ok=True)
        lock = os.open(str(folder / 'pool' / 'pipeline-start.lock'), os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(lock, fcntl.LOCK_EX)
        child, log = gate(folder, env, 'x', mode='exit-0')
        wait_for(lambda: 'launch-gate waiting: another start is registering' in log.with_suffix('.stderr').read_text(), 'contention notice')
        fcntl.flock(lock, fcntl.LOCK_UN); os.close(lock)
        assert wait_exit(child, 'child to exit') == 0
        queue = wakes(folder)
        assert 'held for capacity before its ci agent starts, waited ' in queue and 'another start is registering' in queue, queue
        assert 'run x (fm/x) admitted after ' in queue, queue

    for name, body in (('F1 nested expanded start', nested_expanded), ('F2 control: identical start from elsewhere', identical_sibling),
                       ('F2 explicit reuse inside one admission', explicit_reuse), ('F2 second nested descendant', second_descendant),
                       ('F3 start words as data', data_words), ('F4 visible process at ci:running with no recorded pid', visible_agent),
                       ('F5 gate killed at the pid handoff', handoff_kill), ('F6 grant after the hold bound', late_grant),
                       ('F7 start-lock contention record', lock_contention_record)):
        if name in ('F6 grant after the hold bound', 'F7 start-lock contention record') and skipped_without_kernel_facts(name):
            continue
        fix_case(name, body)
    (root / 'fixround.json').write_text(json.dumps(fixround, indent=2))
    print(json.dumps(dict(fixround=fixround)), flush=True)
    group_done(fixround)

    # Independent review of 5e36d93ab (R1-R4): each case fails on that head and passes on the fix.
    review = {}

    def review_case(name, body):
        try:
            body()
            review[name] = 'pass'
        except Exception as exc:  # a hang or a refused assertion fails this case only
            review[name] = 'FAIL: %s: %s' % (type(exc).__name__, str(exc)[:600])

    def idle_leftover():
        # A CI waiter is released to the bytes it holds only on positive proof that no agent lives: nothing of it is
        # visible, and its recorded agent pid is absent or dead (no time window). A visible tree keeps A whatever its
        # processes are named or parented and whatever its recorded pid; so does a live pid.
        held = GIB // 5
        ended = subprocess.Popen(['true'])
        ended.wait()
        old, recent = int(time.time()) - 3600, int(time.time())
        for label, comm, parent, pid, started, admitted in (
                ('no-pid-sleep-reparented', 'sleep', 1, None, old, False), ('no-pid-sleep-live-parent', 'sleep', 50, None, old, False),
                ('no-pid-node-agent', 'node', 50, None, old, False), ('no-pid-named-agent', '2.1.318', 50, None, old, False),
                ('no-pid-unknown-round', 'sleep', 1, None, None, False), ('live-pid', 'node', 50, os.getpid(), old, False),
                ('dead-pid-recent-visible', 'sleep', 1, ended.pid, recent, False),
                ('dead-pid-recent-invisible', None, None, ended.pid, recent, True),
                # A visible tree keeps A even when the recorded launcher pid is dead: a reparented agent can outlive it.
                ('dead-pid-visible-reparented-agent', 'node', 1, ended.pid, old, False), ('dead-pid-proof', None, None, ended.pid, old, True)):
            folder, db, env = case('review-f1-' + label, measured=True, available=int(8.5 * GIB))
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('x', 'running', 'repo')")
            change(db, "INSERT INTO step_results (id, run_id, step_name, step_order, status, agent_pid, round_started_at) "
                       "VALUES ('x-ci', 'x', 'ci', 1, 'running', ?, ?)", (pid, started))
            prove(folder, db, 'x')  # every earlier launch shown ended: only the agent and visibility facts decide
            facts(folder, available=int(8.5 * GIB), runs=[('repo', 'x', held)] if comm else [])
            if comm:
                rows = json.loads((folder / 'native' / 'processes.json').read_text())
                rows[-1].update(comm=comm, ppid=parent)
                (folder / 'native' / 'processes.json').write_text(json.dumps(rows))
            log = folder / 'r1.stderr'
            child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'm')], env, folder / 'r1')
            if admitted:
                finish(child)
                assert 'admitted: counted=1 projected=%d ' % (8 * GIB) in log.read_text() and \
                    'holding_only=[x:ci-waiting:0:unseen]' in log.read_text(), (label, log.read_text())
            else:
                line = 'waiting: counted=1 projected=%d ' % (9 * GIB)
                wait_for(lambda: line in log.read_text(), label + ': the waiting line ' + line, log=folder / 'r1', child=child)
                running = child.poll() is None
                if running:
                    os.killpg(child.pid, signal.SIGTERM)
                child.wait()
                assert running and line in log.read_text() and not (folder / 'm').exists(), (label, log.read_text())

    def gate_node_agent():
        # F1 at the launch gate: while run x shows a live node agent with no recorded pid, run y's fix agent
        # holds (x keeps A); the same with a named agent, and with x's launcher pid dead but its tree still visible;
        # with x proven agentless (nothing visible, a dead pid with an old round) y's agent starts.
        ended = subprocess.Popen(['true'])
        ended.wait()
        old = int(time.time()) - 3600
        for label, comm, pid, holds in (('node', 'node', None, True), ('named', '2.1.318', None, True),
                                        ('dead-pid-visible', 'node', ended.pid, True), ('proven', None, ended.pid, False)):
            folder, db, env = gate_case('review-f1-gate-' + label, available=int(8.5 * GIB),
                                        runs=[('x', 'ci', 'running', pid), ('y', 'ci', 'running', None)])
            change(db, "UPDATE step_results SET round_started_at = ?", (old,))
            facts(folder, available=int(8.5 * GIB), runs=[('repo', 'x', GIB // 5)] if comm else [])
            if comm:
                rows = json.loads((folder / 'native' / 'processes.json').read_text())
                rows[-1].update(comm=comm, ppid=50)
                (folder / 'native' / 'processes.json').write_text(json.dumps(rows))
            child, log = gate(folder, env, 'y')
            if holds:
                wait_for(lambda: 'x:active:%d' % GIB in (folder / 'gate-y.stderr').read_text(), label + ': x keeps A at the gate')
                time.sleep(0.5)
                assert not (folder / 'y.agent').exists() and child.poll() is None, (label, (folder / 'gate-y.stderr').read_text())
                os.killpg(child.pid, signal.SIGTERM)
                wait_exit(child, 'child to exit')
            else:
                wait_for(lambda: (folder / 'y.agent').exists(), label + ': y starts once x is proven agentless')
                assert 'x:ci-waiting:0:unseen' in (folder / 'gate-y.stderr').read_text(), (folder / 'gate-y.stderr').read_text()
                (folder / 'y.release').touch()
                finish(child)

    def intercept_unplaceable():
        # F4: when the exec interception cannot be placed (its directory exists but is 0777), a command the parser
        # finds no start in is held as a start through both routes instead of running unjudged; a plain reattachment
        # still passes. Control: the private 0700 directory, where the xargs start waits and runs once admitted.
        import hashlib
        target = os.path.realpath(str(repo / 'bin' / 'fm-cpu-pass.sh'))
        name = 'fm-exec-intercept-%d-%s' % (os.getuid(), hashlib.sha256(target.encode()).hexdigest()[:12])
        fed = lambda route: ['bash', '-c', 'printf "input\\n" | "$@"', 'feed'] + route + ['xargs', '-I', '{}', 'no-mistakes', 'axi', 'run', '--intent', 'goal']
        for mode in (0o777, 0o700):
            for route_name, route in (('mem-guard', mem_guard), ('measured', measured_run)):
                label = '%s-%o' % (route_name, mode)
                folder, db, env = case('review-f4-' + label, cores=3, running=1)
                (folder / 'tmp' / name).mkdir(parents=True)
                os.chmod(folder / 'tmp' / name, mode)
                env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off', TMPDIR=str(folder / 'tmp'), CASE_NAME='xargs-' + label)
                child = launch(fed(route), env, folder / 'x')
                pending(folder, 1)
                wait_for(lambda: (folder / 'order').exists() or held_by_count(folder / 'x.stderr'),
                         label + ': the start to print its waiting line', log=folder / 'x', child=child)
                assert child.poll() is None and not (folder / 'order').exists(), (label, (folder / 'x.stderr').read_text())
                if mode == 0o777:
                    assert 'exec interception is unavailable in this home' in (folder / 'x.stderr').read_text(), (folder / 'x.stderr').read_text()
                change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
                finish(child)
                assert (folder / 'order').read_text().splitlines() == ['xargs-' + label], label
                assert (folder / 'x.stderr').read_text().count('pipeline-start admitted') == 1, (label, (folder / 'x.stderr').read_text())
                if mode == 0o777:
                    # A plain reattachment still passes at once while the interception cannot be placed.
                    change(db, "UPDATE runs SET ci_ready_at = 1 WHERE id = ?", ('xargs-' + label,))
                    reattach = launch(route + ['no-mistakes', 'axi', 'run'], dict(env, CASE_NAME='reattach'), folder / 'r')
                    assert wait_exit(reattach, 'reattach to exit') == 0 and 'pipeline-start admitted' not in (folder / 'r.stderr').read_text(), (folder / 'r.stderr').read_text()

    def wrapper_shapes():
        # R2: every wrapper form the parser models joins the queue once through each route; reattachment,
        # data and command -v do not. A form this host's binaries refuse is skipped and listed.
        line = 'no-mistakes axi run --intent goal'

        def accepted(command):
            try:
                return subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
            except FileNotFoundError:  # a host without the binary (Linux has no /usr/bin/time by default) refuses the form
                return False

        fresh = {
            'env-S': ['env', '-S', line], 'env-S-attached': ['env', '-S' + line], 'env-u-S': ['env', '-u', 'UNSET_X', '-S', line],
            'env-S-quoted': ['env', '-S', "no-mistakes axi run --intent 'a goal'"],
            'env-S-nested-route': ['env', '-S', 'bash %s run -- %s' % (repo / 'bin/fm-mem-guard.sh', line)],
            'env-C': ['env', '-C', '/', 'no-mistakes', 'axi', 'run', '--intent', 'goal'],
            'exec-a': ['bash', '-c', 'exec -a nm ' + line], 'nice-n': ['nice', '-n', '5'] + line.split(),
        }
        if accepted(['env', '--split-string=true']):
            fresh['env-split-string'] = ['env', '--split-string=' + line]
        if accepted(['env', '-P', '/bin', 'true']):
            fresh['env-P'] = ['env', '-P', str(nm_bin), 'no-mistakes', 'axi', 'run', '--intent', 'goal']
        if accepted(['time', '-o', os.devnull, 'true']):
            fresh['time-o'] = ['time', '-o', os.devnull] + line.split()
        if accepted(['stdbuf', '-oL', 'true']):
            fresh['stdbuf-oL'] = ['stdbuf', '-oL'] + line.split()
        others = {'env-S-reattach': ['env', '-S', 'no-mistakes axi run'],
                  'env-S-data': ['env', '-S', 'echo no-mistakes axi run --intent x']}
        if accepted(['command', '-v', 'true']):
            others['command-v'] = ['command', '-v', 'no-mistakes']
        import shlex
        for route_name, wrap in (('measured', lambda shape: measured_run + shape), ('mem-guard', lambda shape: mem_guard + shape),
                                 ('shell', lambda shape: ['bash', '-c', shlex.join(mem_guard + shape)])):
            for name, shape in list(fresh.items()) + list(others.items()):
                folder, db, env = case('review-r2-%s-%s' % (route_name, name), cores=3)
                env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], CASE_NAME=name, FM_DURATION_FILE='off')
                change(db, "INSERT INTO runs (id, status) VALUES ('existing', 'running')")
                change(db, "UPDATE runs SET ci_ready_at = 1 WHERE id = 'existing'")  # active but not counted
                child = launch(wrap(shape), env, folder / 'r2')
                code = wait_exit(child, 'child to exit')
                text = (folder / 'r2.stderr').read_text() + (folder / 'r2.stdout').read_text()
                assert code == 0, (route_name, name, code, text)
                with sqlite3.connect(db) as connection:
                    new_rows = connection.execute("SELECT count(*) FROM runs WHERE id = ?", (name,)).fetchone()[0]
                expected = 1 if name in fresh else 0
                assert text.count('pipeline-start admitted') == expected and new_rows == expected, (route_name, name, text)

    def split_held_order():
        # R2 held path and class order: env -S starts through all three routes wait behind a full pool, and
        # when it frees the machinery start (measured route) goes first, then the class-other starts in queue order.
        import shlex
        folder, db, env = case('review-r2-held-order', cores=3, running=1)
        env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off')
        split = ['env', '-S', 'no-mistakes axi run --intent goal']
        first = launch(mem_guard + split, dict(env, CASE_NAME='split-mem-guard-other'), folder / 'first')
        pending(folder, 1)
        second = launch(['bash', '-c', shlex.join(mem_guard + split)], dict(env, CASE_NAME='split-shell-other'), folder / 'second')
        pending(folder, 2)
        third = launch(measured_run + split, dict(env, CASE_NAME='split-measured-machinery'), folder / 'third')
        pending(folder, 3)
        assert not (folder / 'order').exists() and None is first.poll() is second.poll() is third.poll(), 'a split start ran past a full pool'
        order = []
        for name, child in (('split-measured-machinery', third), ('split-mem-guard-other', first), ('split-shell-other', second)):
            change(db, "UPDATE runs SET status='completed' WHERE id=?", (order[-1] if order else 'baseline-0',))
            finish(child)
            order.append(name)
            assert (folder / 'order').read_text().splitlines() == order, ((folder / 'order').read_text(), order)

    def xargs_interception():
        # D2 (delta review of fadebacc4): a fresh start the parser cannot see (xargs) meets the exec interception
        # through every route: all three wait behind a full pool and are admitted once each in class order;
        # through xargs a reattachment, a data command and an ordinary command are not queued.
        import shlex
        fed = lambda route: ['bash', '-c', 'printf "input\\n" | "$@"', 'feed'] + route + ['xargs', '-I', '{}', 'no-mistakes', 'axi', 'run', '--intent', 'goal']
        folder, db, env = case('review-d2-xargs-held-order', cores=3, running=1)
        env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off')
        first = launch(fed(mem_guard), dict(env, CASE_NAME='xargs-mem-guard-other'), folder / 'first')
        pending(folder, 1)
        second = launch(['bash', '-c', 'printf "input\\n" | ' + shlex.join(mem_guard + ['xargs', '-I', '{}', 'no-mistakes', 'axi', 'run', '--intent', 'goal'])],
                        dict(env, CASE_NAME='xargs-shell-other'), folder / 'second')
        pending(folder, 2)
        third = launch(fed(measured_run), dict(env, CASE_NAME='xargs-measured-machinery'), folder / 'third')
        pending(folder, 3)
        assert not (folder / 'order').exists() and None is first.poll() is second.poll() is third.poll(), 'an xargs start ran past a full pool'
        order = []
        for name, child, log in (('xargs-measured-machinery', third, 'third'), ('xargs-mem-guard-other', first, 'first'),
                                 ('xargs-shell-other', second, 'second')):
            change(db, "UPDATE runs SET status='completed' WHERE id=?", (order[-1] if order else 'baseline-0',))
            finish(child)
            order.append(name)
            assert (folder / 'order').read_text().splitlines() == order, ((folder / 'order').read_text(), order)
            assert (folder / (log + '.stderr')).read_text().count('pipeline-start admitted') == 1, (name, (folder / (log + '.stderr')).read_text())
        for name, words in (('reattach', ['no-mistakes', 'axi', 'run']), ('data', ['echo', 'no-mistakes', 'axi', 'run', '--intent', 'x']),
                            ('ordinary', ['true'])):
            for route_name, route in (('mem-guard', mem_guard), ('measured', measured_run)):
                folder, db, env = case('review-d2-xargs-%s-%s' % (name, route_name), cores=3)
                env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off', CASE_NAME=name)
                change(db, "INSERT INTO runs (id, status) VALUES ('existing', 'running')")
                change(db, "UPDATE runs SET ci_ready_at = 1 WHERE id = 'existing'")  # active but not counted
                child = launch(['bash', '-c', 'printf "input\\n" | "$@"', 'feed'] + route + ['xargs', '-I', '{}'] + words, env, folder / 'x')
                code = wait_exit(child, 'child to exit')
                text = (folder / 'x.stderr').read_text() + (folder / 'x.stdout').read_text()
                with sqlite3.connect(db) as connection:
                    new_rows = connection.execute("SELECT count(*) FROM runs WHERE id = ?", (name,)).fetchone()[0]
                assert code == 0 and 'pipeline-start admitted' not in text and new_rows == 0, (name, route_name, code, text)
                assert not list((folder / 'pool').glob('pipeline-waiter-*.lock')), (name, route_name)

    def any_key_interception():
        # bin/fm-duration.py run routes a fresh start by the command's content, whatever the measurement key:
        # the reviewer's xargs shape under the key task.pipeline waits behind a full pool and is admitted once;
        # under that key a reattachment through xargs and an ordinary command are not queued.
        task_run = measured_run[:-2] + ['task.pipeline', '--']
        folder, db, env = case('review-any-key-held', cores=3, running=1)
        env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off', CASE_NAME='xargs-task-key')
        child = launch(task_run + ['sh', '-c', "printf 'x\\n' | xargs -n1 no-mistakes axi run --intent goal"], env, folder / 'x')
        pending(folder, 1)
        assert not (folder / 'order').exists() and child.poll() is None, 'a fresh start under a non-pipeline key ran past a full pool'
        change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
        finish(child)
        assert (folder / 'order').read_text().splitlines() == ['xargs-task-key'], (folder / 'order').read_text()
        assert (folder / 'x.stderr').read_text().count('pipeline-start admitted') == 1, (folder / 'x.stderr').read_text()
        for name, words in (('reattach', ['sh', '-c', "printf 'x\\n' | xargs -I {} no-mistakes axi run"]), ('ordinary', ['true'])):
            folder, db, env = case('review-any-key-%s' % name, cores=3)
            env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off', CASE_NAME=name)
            change(db, "INSERT INTO runs (id, status) VALUES ('existing', 'running')")
            change(db, "UPDATE runs SET ci_ready_at = 1 WHERE id = 'existing'")  # active but not counted
            child = launch(task_run + words, env, folder / 'x')
            code = wait_exit(child, 'child to exit')
            text = (folder / 'x.stderr').read_text() + (folder / 'x.stdout').read_text()
            assert code == 0 and 'pipeline-start admitted' not in text, (name, code, text)
            assert not list((folder / 'pool').glob('pipeline-waiter-*.lock')), name

    def nest_client(folder, env):
        # A fake no-mistakes client: it logs "<cwd name> :: <args>"; an intent beginning reg registers a running run on
        # repo/main, cancelling the one running there first as the daemon does (one active run per repository and
        # branch), one beginning hold waits for folder/release-<intent> and then exits without registering, any other
        # exits without registering.
        nest = folder / 'nestbin'
        nest.mkdir()
        (nest / 'no-mistakes').write_text('#!' + python + '\n' + """import os, pathlib, sqlite3, sys, time
folder = pathlib.Path(os.environ['CASE_FOLDER']); args = sys.argv[1:]
intent = args[args.index('--intent') + 1] if '--intent' in args else ''
with (folder / 'calls.log').open('a') as out: out.write('%s :: %s\\n' % (os.path.basename(os.getcwd()), intent))
(folder / ('pid-' + intent)).write_text(str(os.getpid()) + '\\n')
if intent.startswith('hold'):
    while not (folder / ('release-' + intent)).exists(): time.sleep(0.05)
if intent.startswith('reg'):
    with sqlite3.connect(folder / 'state.sqlite') as db:
        db.execute("UPDATE runs SET status = 'cancelled' WHERE status = 'running' AND repo_id = 'repo' AND branch = 'main'")
        db.execute("INSERT INTO runs (id, status, repo_id, branch, intent, created_at) VALUES (?, 'running', 'repo', 'main', ?, ?)",
                   ('run-%s-%d' % (intent, os.getpid()), intent, int(time.time())))
""")
        (nest / 'no-mistakes').chmod(0o700)
        env.update(PATH=str(nest) + os.pathsep + env['PATH'], FM_DURATION_FILE='off')
        return nest / 'no-mistakes'

    def calls(folder):
        log = folder / 'calls.log'
        return [line.split(' :: ')[1] for line in log.read_text().splitlines()] if log.exists() else []

    def ended(child, folder, what):
        try:
            return wait_exit(child, what)
        except AssertionError as hung:
            os.killpg(child.pid, signal.SIGKILL); child.wait()
            raise AssertionError('%s; calls %r' % (hung, calls(folder)))

    def nested_second_client():
        # A second fresh client inside an admitted command is admitted on its own, whether the first client went
        # through the interception or by its absolute path, registered a run or not; nothing hangs.
        # With 3 cores the count fallback admits one run: a first client called by its absolute path that ends
        # without a run leaves the command's reservation unused, so the second client makes progress on it (P5.lock:
        # one client, one reservation; no client waits on its own command's unused reservation): one admission, no
        # hang; a first that did create a run releases its pending start, so a second with the same arguments is
        # admitted on its own. A first client with the same arguments that created no run leaves its admission to the
        # second: one admission for the one start that ran.
        for label, cores, line, admissions in (
                ('path-unregistered', 18, 'no-mistakes axi run --intent a; no-mistakes axi run --intent b', 2),
                ('abs-first-unregistered', 18, '{abs} axi run --intent a; no-mistakes axi run --intent b', 1),
                ('tight-abs-first-unregistered', 3, '{abs} axi run --intent a; no-mistakes axi run --intent b', 1),
                # The first created a run: the second, same arguments, is decided as another start (the run covers no
                # other start, so it may be the first's, and the admission is never reused: Main 1712, Main 3852), also
                # when the caller passes its own --launch-nonce.
                ('abs-first-same-args-registered', 18, '{abs} axi run --intent reg-x; no-mistakes axi run --intent reg-x', 2),
                ('abs-first-same-args-registered-nonce', 18, '{abs} axi run --intent reg-x --launch-nonce n-x; no-mistakes axi run --intent reg-x --launch-nonce n-x', 2),
                ('abs-first-same-args-unregistered', 18, '{abs} axi run --intent x; no-mistakes axi run --intent x', 1),
                ('both-register', 18, 'no-mistakes axi run --intent reg-a; no-mistakes axi run --intent reg-b', 2),
                ('reviewer-two-repositories', 18, 'cd {r1} && no-mistakes axi run --intent first; cd {r2} && no-mistakes axi run --intent second', 2)):
            folder, db, env = case('nested-' + label, cores=cores)
            client = nest_client(folder, env)
            for repository in ('repo1', 'repo2'):
                (folder / repository).mkdir()
            # The command runs in a registered checkout, so a client's own run row is its start's own (P5.lock).
            child = launch(mem_guard + ['bash', '-c', line.format(abs=client, r1=folder / 'repo1', r2=folder / 'repo2')], env, folder / 'x',
                           cwd=registered_checkout(folder, db))
            code = ended(child, folder, label)
            text = (folder / 'x.stderr').read_text()
            assert code == 0 and len(calls(folder)) == 2, (label, code, calls(folder), text)
            harm('p6g-nested-' + label, text.count('pipeline-start admitted') == admissions, label, 'admissions', text)
            assert not list((folder / 'pool').glob('pending-*.lock')), label

    def killed_client():
        # A claiming client killed before its run appears ends its pending start (its client exited), so a start in that
        # gap is decided without it (the stated residual); once the daemon writes the run's row, it is counted.
        folder, db, env = case('nested-killed-client', cores=3)
        nest_client(folder, env)
        child = launch(mem_guard + ['bash', '-c', 'no-mistakes axi run --intent hold-k; sleep 60'], env, folder / 'x')
        os.kill(pid_line(folder / 'pid-hold-k', 'the client runs', log=folder / 'x', child=child), signal.SIGKILL)
        gap = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'gap')], env, folder / 'gap')
        finish(gap)
        assert (folder / 'gap').exists(), 'a start in the gap was not admitted'
        change(db, "INSERT INTO runs (id, status) VALUES ('late-run', 'running')")
        later = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'later')], env, folder / 'later')
        pending(folder, 1)
        wait_for(lambda: 'waiting: counted=1 ' in (folder / 'later.stderr').read_text(), 'the late run is counted')
        assert not (folder / 'later').exists(), (folder / 'later.stderr').read_text()
        change(db, "UPDATE runs SET status = 'completed' WHERE id = 'late-run'")
        finish(later)
        os.killpg(child.pid, signal.SIGKILL); child.wait()

    def duration_without_separator():
        # R23-8: fm-duration.py run KEY COMMAND with no -- is admitted as the same start as with it. Its admitted re-exec
        # names the command after --, so the admission's own reservation is this client's: with 3 cores (one run) the
        # client runs once admitted and never waits on its own start.
        folder, db, env = case('duration-no-separator', cores=3)
        nest_client(folder, env)
        child = launch([str(proxy), str(repo / 'bin/fm-duration.py'), 'run', 'no-mistakes.bare', 'no-mistakes', 'axi', 'run',
                        '--intent', 'bare'], env, folder / 'x', cwd=registered_checkout(folder, db))
        wait_for(lambda: (folder / 'pid-bare').exists() or held_decision(folder / 'x.stderr'),
                 'the client runs or waits', log=folder / 'x', child=child)
        text = (folder / 'x.stderr').read_text()
        harm('r23-8-client-waits-on-its-own-start', (folder / 'pid-bare').exists() and not held_decision(folder / 'x.stderr'), text)
        finish(child)
        text = (folder / 'x.stderr').read_text()
        assert text.count('pipeline-start admitted') == 1 and calls(folder) == ['bare'], (calls(folder), text)
        assert not list((folder / 'pool').glob('pending-*.lock')), text

    def interrupt_before_unlock():
        # R23-7: a SIGINT after a start published its pending reservation and before it released the start lock ends that
        # start (130, COMMAND not run, its reservation removed), and the next start still gets the lock. Control (keep):
        # a start that still holds its start-lock descriptor when it removes its reservation, as the order before R23-7
        # did, blocks on its own start lock, and the next start meets that lock.
        for mode in ('close', 'keep'):
            folder, db, env = case('interrupt-before-unlock-' + mode)
            first = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'first')],
                           dict(env, CASE_INTERRUPT_AT_UNLOCK=mode), folder / 'first')
            wait_for(lambda: (folder / 'interrupt-at-unlock').exists(), 'the interrupt at the unlock', log=folder / 'first', child=first)
            if mode == 'close':
                code = wait_exit(first, 'the interrupted start to exit', log=folder / 'first')
                assert code == 130 and not (folder / 'first').exists(), (code, (folder / 'first.stderr').read_text())
                assert not list((folder / 'pool').glob('pending-*.lock')), (folder / 'first.stderr').read_text()
                second = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'second')], env, folder / 'second')
                finish(second)
                harm('r23-7-start-lock-released', (folder / 'second').exists(), (folder / 'second.stderr').read_text())
            else:
                wait_for(lambda: (folder / 'start-lock-kept').exists(), 'the start keeps its start lock', log=folder / 'first', child=first)
                second = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'second')], env, folder / 'second')
                wait_for(lambda: 'pipeline-start waiting: another start is registering' in (folder / 'second.stderr').read_text(),
                         'the next start meets the kept start lock', log=folder / 'second', child=second)
                assert first.poll() is None and list((folder / 'pool').glob('pending-*.lock')) and not (folder / 'second').exists(), \
                    (folder / 'first.stderr').read_text()
                for child in (first, second):
                    os.killpg(child.pid, signal.SIGKILL); child.wait()

    def nested_enclosing_counted():
        # The enclosing start's unclaimed reservation keeps counting while a process in its command runs the
        # admitted client, and when the process table cannot be read: with 3 cores (one run) the second waits.
        for label, line, extra in (('client-running', '{abs} axi run --intent hold-a & until grep -q " :: hold-a$" "$CASE_FOLDER/calls.log" 2>/dev/null; do sleep 0.05; done; no-mistakes axi run --intent b; wait', {}),
                                   ('table-unreadable', '{abs} axi run --intent a; no-mistakes axi run --intent b', {'CASE_PROCESS_TABLE_UNREADABLE': '1'})):
            folder, db, env = case('nested-enclosing-' + label, cores=3)
            client = nest_client(folder, env)
            env.update(extra)
            child = launch(mem_guard + ['bash', '-c', line.format(abs=client)], env, folder / 'x')
            pending(folder, 1)
            # Wait for the second client's own decision (a waiting line after the enclosing admission) before hold-a is
            # released, so the enclosing start still counts when the second decides.
            wait_for(lambda: 'pipeline-start waiting' in (folder / 'x.stderr').read_text().partition('pipeline-start admitted')[2]
                     or 'b' in calls(folder), '%s: the second client decides' % label, log=folder / 'x', child=child)
            assert 'b' not in calls(folder) and child.poll() is None, (label, 'the second ran without the enclosing start counted', calls(folder))
            if label == 'client-running':
                (folder / 'release-hold-a').touch()
                assert ended(child, folder, label) == 0
                assert sorted(calls(folder)) == ['b', 'hold-a'], calls(folder)
                assert (folder / 'x.stderr').read_text().count('pipeline-start admitted') == 2, (folder / 'x.stderr').read_text()
            else:
                os.killpg(child.pid, signal.SIGKILL); child.wait()

    def nested_class_order():
        # A higher-class start queued elsewhere while a nested second client waits: no hang, and class order holds.
        # The first client registers its run, which covers no other start, so the second client is not given the
        # command's reservation and needs an admission of its own (P5.lock, Main 3852).
        import fcntl
        folder, db, env = case('nested-class-order', cores=18)
        client = nest_client(folder, env)
        go = folder / 'go'
        line = '{abs} axi run --intent reg-first; while [ ! -e {go} ]; do sleep 0.05; done; no-mistakes axi run --intent second'
        outer = launch(mem_guard + ['bash', '-c', line.format(abs=client, go=go)], env, folder / 'outer', cwd=registered_checkout(folder, db))
        wait_for(lambda: calls(folder) == ['reg-first'], 'the first client ran')
        lock = os.open(str(folder / 'pool' / 'pipeline-start.lock'), os.O_RDWR | os.O_CREAT, 0o600)
        def free():
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                return False
        wait_for(free, 'the admitted command released the start lock')
        fcntl.flock(lock, fcntl.LOCK_UN); os.close(lock)
        # A process pile-up holds every decision (not the start lock: a claim is made under that lock, Main 1812 A), so
        # the higher-class start queues first and the second client queues behind it; then the pile-up clears.
        procs(folder, count=10600)
        elsewhere = launch(cli + ['pipeline-start', '--priority', 'merge-train', '--', str(client), 'axi', 'run', '--intent', 'elsewhere'],
                           env, folder / 'elsewhere')
        pending(folder, 1)
        go.touch()
        pending(folder, 2)
        assert calls(folder) == ['reg-first'], calls(folder)
        procs(folder)
        assert ended(elsewhere, folder, 'the elsewhere start') == 0
        assert ended(outer, folder, 'the outer command') == 0
        assert calls(folder) == ['reg-first', 'elsewhere', 'second'], calls(folder)  # reg-first's run covers no other start, so second needed its own admission

    def nested_parallel_counted():
        # Two nested clients started together: the second is decided with the first, admitted and not registered,
        # counted at its full R. R = 3 GiB and S = 8 GiB: at 10 GiB available the second (3 + 8 = 11) waits until
        # the first client ends, at 12 GiB it is admitted while the first still runs.
        for available, admitted in ((10 * GIB, False), (12 * GIB, True)):
            folder, db, env = case('nested-parallel-%d' % (available // GIB), cores=3, measured=True, available=available)
            nest_client(folder, env)
            # The first client claims the command's reservation and runs; the second, started a moment later, is decided
            # as another start with the first counted (whichever reaches its route first claims it, P5.lock).
            line = 'no-mistakes axi run --intent hold-a & until grep -q " :: hold-a$" "$CASE_FOLDER/calls.log" 2>/dev/null; do sleep 0.05; done; no-mistakes axi run --intent b; wait'
            child = launch(mem_guard + ['bash', '-c', line], env, folder / 'x')
            wait_for(lambda: 'hold-a' in calls(folder), 'the first client runs')
            if admitted:
                wait_for(lambda: 'b' in calls(folder), 'the second client admitted with the first counted')
            else:
                # The second client running at all decides the case too: the assert below then names it.
                wait_for(lambda: 'start-1:pending:%d:unseen' % (3 * GIB) in (folder / 'x.stderr').read_text() or 'b' in calls(folder),
                         'the second waits with the first counted')
                time.sleep(1)
                assert 'b' not in calls(folder), ('the second ran without the first counted', calls(folder))
            (folder / 'release-hold-a').touch()
            assert ended(child, folder, 'the parallel pair') == 0
            assert sorted(calls(folder)) == ['b', 'hold-a'], calls(folder)
            assert (folder / 'x.stderr').read_text().count('pipeline-start admitted') == 2, (folder / 'x.stderr').read_text()

    def nested_unplaceable():
        # When the interception cannot be placed (a 0777 directory), a shell with two fresh clients is held as one
        # start with the printed reason: it waits behind a full pool and runs once admitted.
        folder, db, env = case('nested-unplaceable', cores=3, running=1)
        nest_client(folder, env)
        tmp = folder / 'tmp'
        tmp.mkdir()
        digest = hashlib.sha256(os.path.realpath(str(repo / 'bin' / 'fm-cpu-pass.sh')).encode()).hexdigest()[:12]
        unsafe = tmp / ('fm-exec-intercept-%d-%s' % (os.getuid(), digest))
        unsafe.mkdir(); unsafe.chmod(0o777)
        env.update(TMPDIR=str(tmp))
        child = launch(mem_guard + ['bash', '-c', 'no-mistakes axi run --intent a; no-mistakes axi run --intent b'], env, folder / 'x')
        pending(folder, 1)
        assert calls(folder) == [] and child.poll() is None, 'a shell ran past a full pool with no interception'
        assert 'exec interception is unavailable in this home' in (folder / 'x.stderr').read_text()
        change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
        assert ended(child, folder, 'the held shell') == 0
        assert calls(folder) == ['a', 'b'], calls(folder)

    def wake_holder(env, folder):
        held, release = folder / 'held', folder / 'release-queue'
        holder = subprocess.Popen(['bash', '-c', '. "$1" && fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" && touch "$2" && '
                                   'while [ ! -e "$3" ]; do sleep 0.05; done; fm_lock_release "$FM_WAKE_QUEUE_LOCK"',
                                   'bash', str(repo / 'bin/fm-wake-lib.sh'), str(held), str(release)],
                                  env=env, start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        children.append(holder)
        wait_for(lambda: held.exists(), 'wake-queue lock held')
        return holder, release

    def refuse(env, folder, extra=None):
        gate = run_to_exit(['bash', str(repo / 'bin/fm-cpu-pass.sh'), 'launch-gate', '--', '/bin/true'], 'the unmapped launch-gate to exit',
                           env=dict(env, **(extra or {})), cwd=str(folder), stdin=subprocess.DEVNULL, capture_output=True, text=True)
        assert gate.returncode == 75 and 'unmapped worktree' in gate.stderr, gate.stderr
        return gate

    def spills(folder):
        return [p.read_text() for p in sorted((folder / 'fmhome' / 'state').glob('.wake-spill.[0-9]*'))]

    def watcher_collision():
        # R3: the watcher's real fm_wake_pending_settle takes the gate's spill number first; both records survive.
        # The shim fires on whichever command publishes a spill (mv before the fix, ln after), so it tests the outcome.
        folder, db, env = case('review-r3-collision', measured=True)
        env['HOME'] = str(folder)
        shim = folder / 'race-bin'
        shim.mkdir()
        script = ('#!/bin/sh\nreal=/bin/$(basename "$0")\nfor last do :; done\ncase "$last" in\n  */.wake-spill.[0-9]*)\n'
                  '    if [ -z "${IN_WATCHER:-}" ] && mkdir "$CASE_FOLDER/first-publication" 2>/dev/null; then\n'
                  '      IN_WATCHER=1 bash -c \'. "$1" && FM_WAKE_PENDING_KIND=check FM_WAKE_PENDING_KEY=watcher-test '
                  'FM_WAKE_PENDING_PAYLOAD=watcher-test-event && fm_wake_pending_settle\' bash "$CASE_WAKE_LIB" || touch "$CASE_FOLDER/watcher-failed"\n'
                  '    fi;;\nesac\nexec "$real" "$@"\n')
        for name in ('mv', 'ln'):
            (shim / name).write_text(script)
            (shim / name).chmod(0o700)
        holder, release = wake_holder(env, folder)
        refuse(env, folder, dict(PATH=str(shim) + os.pathsep + env['PATH'], CASE_WAKE_LIB=str(repo / 'bin/fm-wake-lib.sh')))
        release.touch()
        wait_exit(holder, 'holder to exit')
        found = spills(folder)
        assert (folder / 'first-publication').exists() and not (folder / 'watcher-failed').exists(), 'the collision never happened'
        assert len(found) == 2 and sum('launch-gate-unmapped' in s for s in found) == 1 and sum('watcher-test-event' in s for s in found) == 1, found

    def collision_then_replay():
        # D3 (delta review of fadebacc4): the watcher takes the gate's spill number, the gate's link fails, and the
        # queue is freed and replayed (removing that spill) before the failed link returns; the gate row still survives.
        folder, db, env = case('review-d3-collision-replay', measured=True)
        env['HOME'] = str(folder)
        shim = folder / 'race-bin'
        shim.mkdir()
        (shim / 'ln').write_text(r"""#!/bin/bash
for last do :; done
case "$last" in
  */.wake-spill.[0-9]*)
    if [ -z "${IN_WATCHER:-}" ] && mkdir "$CASE_FOLDER/first-publication" 2>/dev/null; then
      IN_WATCHER=1 bash -c '. "$1" && FM_WAKE_PENDING_KIND=check FM_WAKE_PENDING_KEY=watcher-test FM_WAKE_PENDING_PAYLOAD=watcher-test-event && fm_wake_pending_settle' bash "$CASE_WAKE_LIB" || exit 91
      /bin/ln "$@"
      result=$?
      touch "$CASE_FOLDER/release-queue"
      bash -c '. "$1" && fm_wake_spill_replay' bash "$CASE_WAKE_LIB" || exit 92
      touch "$CASE_FOLDER/replayed"
      exit "$result"
    fi;;
esac
exec /bin/ln "$@"
""")
        (shim / 'ln').chmod(0o700)
        holder, release = wake_holder(env, folder)
        gate = refuse(env, folder, dict(PATH=str(shim) + os.pathsep + env['PATH'], CASE_WAKE_LIB=str(repo / 'bin/fm-wake-lib.sh')))
        wait_exit(holder, 'holder to exit')
        assert (folder / 'replayed').exists(), 'the collision and replay never happened'
        kept = wakes(folder) + ''.join(spills(folder))
        assert 'watcher-test-event' in kept and 'launch-gate-unmapped' in kept and 'durable line not recorded' not in gate.stderr, (kept, gate.stderr)

    def spill_controls():
        # R3 controls: a free queue lock appends at once; a busy one spills one file; the next append replays it first.
        folder, db, env = case('review-r3-free', measured=True)
        env['HOME'] = str(folder)
        refuse(env, folder)
        assert 'launch-gate-unmapped' in wakes(folder) and not spills(folder), (wakes(folder), spills(folder))
        folder, db, env = case('review-r3-spill', measured=True)
        env['HOME'] = str(folder)
        holder, release = wake_holder(env, folder)
        refuse(env, folder)
        found = spills(folder)
        assert len(found) == 1 and 'launch-gate-unmapped' in found[0] and 'launch-gate-unmapped' not in wakes(folder), found
        release.touch()
        wait_exit(holder, 'holder to exit')
        run_to_exit(['bash', '-c', '. "$1" && fm_wake_append check later-key later-event', 'bash', str(repo / 'bin/fm-wake-lib.sh')],
                    'the later wake append to exit', env=env, check=True)
        queue = wakes(folder)
        assert not spills(folder) and 0 <= queue.index('launch-gate-unmapped') < queue.index('later-event'), queue

    def short_hold_record():
        # R4: start-lock contention however short is a hold: the hold and the admission after it are recorded,
        # each with run, reason and waited time; an admission at the first decision records nothing.
        import fcntl
        import re
        for label, hold in (('short', 0.15), ('none', None)):
            folder, db, env = gate_case('review-r4-' + label)
            (folder / 'pool').mkdir(exist_ok=True)
            lock = None
            if hold is not None:
                lock = os.open(str(folder / 'pool' / 'pipeline-start.lock'), os.O_RDWR | os.O_CREAT, 0o600)
                fcntl.flock(lock, fcntl.LOCK_EX)
            child, log = gate(folder, env, 'x', mode='exit-0')
            if lock is not None:
                wait_for(lambda: list((folder / 'pool').glob('pipeline-waiter-*.lock')), 'the gate queued')
                time.sleep(hold)
                fcntl.flock(lock, fcntl.LOCK_UN); os.close(lock)
            assert wait_exit(child, 'child to exit') == 0, log.with_suffix('.stderr').read_text()
            queue = wakes(folder)
            if hold is None:
                assert 'launch-gate' not in queue, queue
            else:
                assert re.search(r'run x \(fm/x\) held for capacity before its ci agent starts, waited \d+\.\d\ds so far: '
                                 r'another start is registering', queue), queue
                assert re.search(r'run x \(fm/x\) admitted after \d+\.\d\ds held: ', queue), queue

    for name, body in (('F1 a CI waiter is released only on proof no agent lives', idle_leftover),
                       ('F1 a live agent with no recorded pid holds the launch gate', gate_node_agent),
                       ('F4 an unplaceable interception holds the start', intercept_unplaceable), ('R2 wrapper forms join the queue once', wrapper_shapes),
                       ('R2 env -S starts wait behind a full pool in class order', split_held_order),
                       ('D2 an xargs start meets the exec interception', xargs_interception),
                       ('a fresh start under any measurement key meets the interception', any_key_interception),
                       ('a second fresh client inside an admitted command is admitted on its own', nested_second_client),
                       ('an enclosing start counts while its client runs or the process table is unreadable', nested_enclosing_counted),
                       ('a killed client ends its pending start; its late run is counted once its row exists', killed_client),
                       ('R23-8 fm-duration run with no -- admits its client once', duration_without_separator),
                       ('R23-7 an interrupt before the start-lock unlock never holds the lock', interrupt_before_unlock),
                       ('a nested second client keeps class order behind a start queued elsewhere', nested_class_order),
                       ('two nested clients started together are each counted', nested_parallel_counted),
                       ('an unplaceable interception holds a shell of two starts as one start', nested_unplaceable),
                       ('R3 gate and watcher spills collide', watcher_collision),
                       ('D3 a collision replayed before the failed link returns', collision_then_replay), ('R3 controls: free lock, lone spill, replay', spill_controls),
                       ('R4 a short start-lock hold is recorded', short_hold_record)):
        if name in ('F1 a live agent with no recorded pid holds the launch gate', 'R4 a short start-lock hold is recorded') \
                and skipped_without_kernel_facts(name):
            continue
        review_case(name, body)
    (root / 'review-5e36d93a.json').write_text(json.dumps(review, indent=2))
    print(json.dumps(dict(review=review)), flush=True)
    group_done(review)


    # Contract revision 28 admission cases. Every case runs; failures are collected and reported together.
    r28 = {}

    def r28_case(name, body):
        try:
            body()
            r28[name] = 'pass'
        except Exception as exc:  # noqa: BLE001 - every case's failure is reported
            r28[name] = 'FAIL: %s: %s' % (type(exc).__name__, str(exc)[:1500])

    def no_term_counts_r():
        # No readings record of this host for A is not a fallback trigger (Main 4930 Q5): the fit runs with every
        # visible active run counted at R, as the base counted every run, so a visible 0.2 GiB run reserves 3 GiB.
        for name, record in (('no-readings', lambda f: calibrate(f, active=None)),
                             ('readings-other-host', lambda f: calibrate(f, active=None) or readings(f, host='other-host'))):
            folder, db, env = case('no-term-' + name, running=0)
            record(folder)
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('v', 'running', 'repo')")
            change(db, "INSERT INTO step_results (id, run_id, step_name, step_order, status) VALUES ('v-s', 'v', 'review', 1, 'fixing')")
            facts(folder, available=40 * GIB, runs=[('repo', 'v', GIB // 5)])
            finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'm')], env, folder / 'f'))
            text = (folder / 'f.stderr').read_text() if (folder / 'f.stderr').exists() else ''
            assert (folder / 'm').exists(), (name, text)
            folder, db, env = case('no-term-wait-' + name, running=0, available=11 * GIB)
            record(folder)
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('v', 'running', 'repo')")
            change(db, "INSERT INTO step_results (id, run_id, step_name, step_order, status) VALUES ('v-s', 'v', 'review', 1, 'fixing')")
            facts(folder, available=11 * GIB, runs=[('repo', 'v', GIB // 5)])
            # 3 + 8 = 11 GiB fits 11 + 0.2; with one page less available the start waits and names the R term.
            facts(folder, available=11 * GIB - 16384 - GIB // 5, runs=[('repo', 'v', GIB // 5)])
            child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'm')], env, folder / 'f')
            wait_for(lambda: 'v:active:%d' % (3 * GIB) in (folder / 'f.stderr').read_text(), name + ': visible run at R')
            text = (folder / 'f.stderr').read_text()
            assert 'basis=fallback' not in text and 'active_term=%d' % (3 * GIB) in text and child.poll() is None, (name, text)
            facts(folder, available=40 * GIB)
            finish(child)

    def cancel_before_command():
        # P5.preempt.cancel: a SIGINT or SIGTERM that lands after admission but before COMMAND begins (just before or just
        # after its child is forked) cancels the start: COMMAND never runs, the start exits 128+n, its pending
        # reservation ends, and a later fitting start is admitted and runs.
        for when, name, code in (('before', 'INT', 130), ('after', 'INT', 130), ('before', 'TERM', 143), ('after', 'TERM', 143)):
            folder, db, env = case('cancel-at-spawn-%s-%s' % (when, name.lower()), measured=True, available=10 * GIB)
            finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'cancelled')],
                          dict(env, CASE_SIGNAL_AT_SPAWN='%s:%s' % (when, name)), folder / 'cancelled'), code)
            assert not (folder / 'cancelled').exists() and not live_entries(folder, 'pending-*.lock'), (when, name)
            # 10 GiB holds one start (S = 8) beside nothing; a leftover pending reservation (3 + 8 = 11) would hold this one.
            finish(launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'later')], env, folder / 'later'))
            assert (folder / 'later').exists(), (when, name)

    def bound_repo(folder, db, env):
        """A registered git checkout on branch main, and a fake client that registers its own run from there.

        The fake client logs its pid as pid-<intent>; an intent beginning hold waits for release-<intent>, one beginning
        reg inserts a running row for its own run (repo, branch, intent) and then waits for release-<intent>. The intent
        is read as the real client reads it: --intent TEXT, --intent - (standard input), --intent-file PATH or their =
        forms; a rerun is reg-rerun. Like the daemon (no-mistakes fork internal/daemon/manager.go cancelActiveRuns), it
        cancels the running run on repo/main before it writes its own, so one run is active per repository and branch.
        """
        checkout = folder / 'checkout'
        subprocess.run(['git', 'init', '-q', '-b', 'main', str(checkout)], check=True, stdin=subprocess.DEVNULL)
        change(db, "INSERT INTO repos (id, working_path) VALUES ('repo', ?)", (str(checkout),))
        nest = folder / 'bindbin'
        nest.mkdir()
        (nest / 'no-mistakes').write_text('#!' + python + '\n' + """import os, pathlib, sqlite3, sys, time
folder = pathlib.Path(os.environ['CASE_FOLDER']); args = sys.argv[1:]
intent = 'reg-rerun' if args[:1] == ['rerun'] else ''
for index, word in enumerate(args):
    option, _, value = word.partition('=')
    if option in ('--intent', '--intent-file'):
        value = value if _ else (args[index + 1] if index + 1 < len(args) else '')
        if option == '--intent' and value != '-':
            intent = value
        else:
            intent = (sys.stdin.read() if value == '-' else open(value).read()).strip()
        break
(folder / ('pid-' + intent)).write_text(str(os.getpid()) + '\\n')
if intent.startswith('reg'):
    with sqlite3.connect(folder / 'state.sqlite') as db:
        db.execute("UPDATE runs SET status = 'cancelled' WHERE status = 'running' AND repo_id = 'repo' AND branch = 'main'")
        db.execute("INSERT INTO runs (id, status, repo_id, branch, intent, created_at) VALUES (?, 'running', 'repo', 'main', ?, ?)",
                   ('run-' + intent, intent, int(time.time())))
while not (folder / ('release-' + intent)).exists(): time.sleep(0.05)
""")
        (nest / 'no-mistakes').chmod(0o700)
        env.update(PATH=str(nest) + os.pathsep + env['PATH'], FM_DURATION_FILE='off')
        return checkout

    def row(db, run, intent, branch, repo_id='repo'):
        # A running row on BRANCH. The cases keep one running run per repository and branch, as the daemon does.
        change(db, "INSERT INTO runs (id, status, repo_id, branch, intent, created_at) VALUES (?, 'running', ?, ?, ?, ?)",
               (run, repo_id, branch, intent, int(time.time())))

    def launch_in(command, env, log, cwd):
        out, err = open(str(log) + '.stdout', 'w'), open(str(log) + '.stderr', 'w')
        child = subprocess.Popen(command, env=env, stdout=out, stderr=err, start_new_session=True, cwd=str(cwd))
        out.close(); err.close()
        children.append(child)
        records.append(dict(command=command, stdout=str(log) + '.stdout', stderr=str(log) + '.stderr'))
        return child

    def branch_coverage():
        # P5.lock as amended by Main 3852 (replaces "a reservation ends by its own row only"): with 6 cores (limit 2), a
        # live, unregistered start A on repo/main. (1) A counted run on repo/other covers nothing: a probe waits
        # (counted=1 pending=1). (2) A's branch gets a counted run (A's own, registered) and repo/other's ends: A is covered,
        # so a probe is admitted beside it (counted=1 pending=0). (3) That run turns CI-ready and repo/other gets a counted
        # run again: A counts again, and a probe waits (counted=1 pending=1).
        folder, db, env = case('bind-branch-coverage', cores=6)
        checkout = bound_repo(folder, db, env)
        a = launch_in(cli + ['pipeline-start', '--', 'no-mistakes', 'axi', 'run', '--intent', 'hold-a'], env, folder / 'a', checkout)
        wait_for(lambda: (folder / 'pid-hold-a').exists(), 'A runs')
        row(db, 'other', 'something else', 'other')
        uncovered = 'waiting: counted=1 limit=2 basis=fallback launched=0 pending=1'
        first = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'first')], env, folder / 'first')
        wait_for(lambda: uncovered in (folder / 'first.stderr').read_text(), 'a run on another branch covers nothing')
        harm('m3852-other-branch-covers', not (folder / 'first').exists(), (folder / 'first.stderr').read_text())
        os.killpg(first.pid, signal.SIGKILL); first.wait()
        change(db, "UPDATE runs SET status = 'completed' WHERE id = 'other'")
        row(db, 'own', 'hold-a', 'main')
        second = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'second')], env, folder / 'second')
        finish(second)
        text = (folder / 'second.stderr').read_text()
        harm('m3852-own-branch-double-charged', 'counted=1 limit=2 basis=fallback launched=0 pending=0' in text, text)
        change(db, "UPDATE runs SET ci_ready_at = ? WHERE id = 'own'", (int(time.time()),))
        row(db, 'other-2', 'something else', 'other')
        third = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'third')], env, folder / 'third')
        wait_for(lambda: uncovered in (folder / 'third.stderr').read_text(), 'a CI-ready run covers nothing')
        harm('m3852-lapsed-coverage-kept', not (folder / 'third').exists(), (folder / 'third.stderr').read_text())
        os.killpg(third.pid, signal.SIGKILL); third.wait()
        assert a.poll() is None, 'A is alive throughout'
        (folder / 'release-hold-a').touch()
        finish(a)

    def started_run_charged_once():
        # Main 2422 (R12-1): a start whose client registers its own run on its repository and branch is charged once,
        # by that run: with 6 cores (limit 2) a probe is admitted beside it while its client still runs (counted=1
        # pending=0). Control: before its row appears the same start is counted as pending, so a probe beside it and
        # another counted run (on repo/other) waits.
        folder, db, env = case('bind-charged-once', cores=6)
        checkout = bound_repo(folder, db, env)
        row(db, 'other-run', 'something else', 'other')
        a = launch_in(cli + ['pipeline-start', '--', 'no-mistakes', 'axi', 'run', '--intent', 'hold-a'], env, folder / 'a', checkout)
        wait_for(lambda: (folder / 'pid-hold-a').exists(), 'A runs')
        early = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'early')], env, folder / 'early')
        wait_for(lambda: 'waiting: counted=1 limit=2 basis=fallback launched=0 pending=1' in (folder / 'early.stderr').read_text(),
                 'the unregistered start is counted as pending')
        assert not (folder / 'early').exists()
        change(db, "UPDATE runs SET status = 'completed' WHERE id = 'other-run'")
        finish(early)
        row(db, 'run-hold-a', 'hold-a', 'main')
        probe = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'probe')], env, folder / 'probe')
        finish(probe)
        text = (folder / 'probe.stderr').read_text()
        harm('r12-1-charged-once', 'counted=1 limit=2 basis=fallback launched=0 pending=0' in text, 'the started run was charged twice', text)
        assert a.poll() is None, 'A is still alive: its run covers its reservation'
        (folder / 'release-hold-a').touch()
        finish(a)

    def every_route_charged_once():
        # Main 3843 L1 (Main 3852): every route is charged once once its run registers: a rerun, an intent read from
        # standard input and one read from a file, none of which a row could be matched to by intent or nonce. Each
        # start's fake client registers its run on repo/main; a probe beside it is admitted with counted=1 pending=0
        # (6 cores, limit 2). Before the row appears, each is counted as pending (counted=0 pending=1 on the probe's line).
        for label, words, stdin in (('rerun', ['no-mistakes', 'rerun'], None),
                                    ('stdin', ['no-mistakes', 'axi', 'run', '--intent', '-'], 'reg-stdin'),
                                    ('file', ['no-mistakes', 'axi', 'run', '--intent-file=intent.txt'], None)):
            folder, db, env = case('m3852-route-' + label, cores=6)
            checkout = bound_repo(folder, db, env)
            (checkout / 'intent.txt').write_text('reg-file\n')
            name = {'rerun': 'reg-rerun', 'stdin': 'reg-stdin', 'file': 'reg-file'}[label]
            source = None if stdin is None else open(str(folder / 'stdin.txt'), 'w+')
            if source is not None:
                source.write(stdin); source.flush(); source.seek(0)
            out, err = open(str(folder / 'a.stdout'), 'w'), open(str(folder / 'a.stderr'), 'w')
            a = subprocess.Popen(cli + ['pipeline-start', '--'] + words, env=env, stdin=source or subprocess.DEVNULL, stdout=out, stderr=err,
                                 start_new_session=True, cwd=str(checkout))
            out.close(); err.close()
            children.append(a)
            wait_for(lambda: (folder / ('pid-' + name)).exists(), label + ': the client runs')
            def registered(db=db, run='run-' + name):
                reader = sqlite3.connect('file:%s?mode=ro' % db, uri=True)
                try:
                    return reader.execute("SELECT 1 FROM runs WHERE id = ? AND status = 'running'", (run,)).fetchone() is not None
                finally:
                    reader.close()
            wait_for(registered, label + ': its run registered')
            probe = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'probe')], env, folder / 'probe')
            finish(probe)
            text = (folder / 'probe.stderr').read_text()
            harm('m3852-route-%s-double-charged' % label, 'counted=1 limit=2 basis=fallback launched=0 pending=0' in text, label, text)
            (folder / ('release-' + name)).touch()
            finish(a)
            if source is not None:
                source.close()

    def named_collision_branch():
        # P5.lock's named collision as amended by Main 3852 (R = 3 GiB, S = 8 GiB, budget 12 GiB): B claims through the
        # interception on repo/main and is killed after its push, so its reservation ends (K7); A is admitted on
        # repo/main and has not claimed; B's delayed row appears. On repo/main that run is the one A's client reattaches
        # to or replaces, so it covers A: 3 + 8 = 11 against 12, admitted. Paired: the same delayed row on repo/other
        # covers nothing: 3 + 3 + 8 = 14 against 12, and the probe waits.
        for branch in ('main', 'other'):
            folder, db, env = case('bind-named-collision-' + branch, measured=True, available=12 * GIB)
            checkout = bound_repo(folder, db, env)
            b = launch_in(mem_guard + ['bash', '-c', 'no-mistakes axi run --intent hold-b; sleep 60'], env, folder / 'b', checkout)
            os.kill(pid_line(folder / 'pid-hold-b', 'B claims and runs', log=folder / 'b', child=b), signal.SIGKILL)
            a = launch_in(cli + ['pipeline-start', '--', 'bash', '-c', 'sleep 30; no-mistakes axi run --intent hold-a'], env, folder / 'a', checkout)
            wait_for(lambda: 'pipeline-start admitted' in (folder / 'a.stderr').read_text(), 'A admitted, not claimed')
            row(db, 'run-hold-b', 'hold-b', branch)
            probe = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'probe')], env, folder / 'probe')
            if branch == 'main':
                finish(probe)
                text = (folder / 'probe.stderr').read_text()
                harm('m3852-collision-double-charged', 'projected=%d ' % (11 * GIB) in text, text)
            else:
                wait_for(lambda: 'projected=%d ' % (14 * GIB) in (folder / 'probe.stderr').read_text(), 'B row and A both counted')
                harm('m3852-collision-other-branch-covers', not (folder / 'probe').exists(), (folder / 'probe.stderr').read_text())
                os.killpg(probe.pid, signal.SIGKILL); probe.wait()
            for child in (a, b):
                os.killpg(child.pid, signal.SIGKILL); child.wait()

    def covered_probe(label, starts, recorded, held, wrappers=()):
        """(the probe's projected bytes, its line, the first start's line) beside STARTS admitted in a checkout on repo/main.

        Run x on repo/main is counted with RECORDED (head_sha, submitted_head_sha), HEAD meaning the checkout's own;
        HELD None makes x a CI waiter with nothing visible, else x is visible at review holding HELD. Each start is
        (words, shell): shell runs the words in a bash -c string. {other} names a second registered repository's
        checkout (repo2/main, no counted run), and NONCE holds a --launch-nonce. Each name in WRAPPERS that is not a
        program on PATH gets a stand-in that drops its leading options and runs the rest.
        """
        folder, db, env = case('r14-' + label, measured=True, available=12 * GIB)
        checkout = bound_repo(folder, db, env)
        for name in wrappers:
            if shutil.which(name, path=env['PATH']) is None:
                (folder / 'bindbin' / name).write_text(
                    '#!/bin/sh\nwhile [ $# -gt 0 ]; do case "$1" in -*) shift ;; *) break ;; esac; done\nexec "$@"\n')
                (folder / 'bindbin' / name).chmod(0o700)
        other = folder / 'other-checkout'
        subprocess.run(['git', 'init', '-q', '-b', 'main', str(other)], check=True, stdin=subprocess.DEVNULL)
        change(db, "INSERT INTO repos (id, working_path) VALUES ('repo2', ?)", (str(other),))
        env['NONCE'] = '--launch-nonce=n1'
        subprocess.run(['git', '-C', str(checkout), '-c', 'user.name=t', '-c', 'user.email=t@example.invalid',
                        '-c', 'commit.gpgsign=false', 'commit', '-q', '--allow-empty', '-m', 'base'],
                       check=True, stdin=subprocess.DEVNULL)
        head = subprocess.run(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], check=True, capture_output=True,
                              text=True, stdin=subprocess.DEVNULL).stdout.strip()
        change(db, "INSERT INTO runs (id, status, repo_id, branch, head_sha, submitted_head_sha) VALUES"
                   " ('x', 'running', 'repo', 'main', ?, ?)", tuple(head if value == 'HEAD' else value for value in recorded))
        steps(db, [('x', 'ci' if held is None else 'review', 'running', None)])
        prove(folder, db, 'x')
        if held is not None:
            facts(folder, available=12 * GIB, runs=[('repo', 'x', held)])
        admitted = []
        for index, (words, shell) in enumerate(starts):
            name = 'a%d' % index
            words = [word.replace('{other}', str(other)) for word in words]
            command = ['bash', '-c', 'sleep 3600; ' + ' '.join(words)] if shell else words
            admitted.append(launch_in(cli + ['pipeline-start', '--'] + command, env, folder / name, checkout))
            wait_for(lambda name=name: 'pipeline-start admitted' in (folder / (name + '.stderr')).read_text(),
                     label + ': ' + name + ' admitted')
        probe = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'probe')], env, folder / 'probe')
        wait_for(lambda: 'projected=' in (folder / 'probe.stderr').read_text(), label + ': the probe decides')
        text = (folder / 'probe.stderr').read_text()
        first = (folder / 'a0.stderr').read_text()
        for child in admitted + [probe]:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):  # macOS answers EPERM for a group whose one process exited unreaped
                pass
            child.wait()
        covering = 'x:ci-waiting:0:unseen' if held is None else 'x:active:%d' % max(held, GIB)
        assert covering in text, (label, text)
        return int(re.search(r'projected=(\d+)', text).group(1)), text, first

    def replacing_start_carries_r():
        # R14-1 (R = 3 GiB, S = 8 GiB, A = 1 GiB): run x on repo/main is counted. A start admitted in the checkout on
        # repo/main is covered by x. Only a proven reattach (axi run, no --launch-nonce, HEAD equal to x's head_sha or
        # submitted_head_sha) adds nothing; any other covered start may replace x, so the branch carries max(D, R), with
        # D x's own demand, once per branch. With x a CI waiter with no agent and nothing visible (D = 0): a proven
        # reattach makes a probe project 0 + 8; a rerun, an own nonce, a HEAD that differs or a word of a shell's command
        # string that the shell expands later (it may hide a nonce) projects 3 + 8, and two replacing starts 3 + 8, never
        # 3 + 3 + 8. A real argument vector is never refused for its characters (R15-1): an intent holding ? and $ passed
        # as argv is a proven reattach (0 + 8). With x visible at review (R15-2): D = max(0.5, A) = 1 projects
        # 1 + 2 + 8 = 11, never the double charge 1 + 3 + 8; D = 4 projects 4 + 8 = 12, never 4 + 3 + 8. R16-1: an env -S
        # string expands ${VAR} after the admission splits it, so ${NONCE} there may hide a nonce: 3 + 8. An env -C start
        # is bound to the directory it names: in a second repository with no counted run it is covered by nothing, 3 + 8.
        # R17-1: an env -S string whose only hiding is an escape (\_) is no proof either, 3 + 8.
        rerun = (['no-mistakes', 'rerun'], True)
        nonce = (['no-mistakes', 'axi', 'run', '--intent', 'hold-a', '--launch-nonce', 'n1'], True)
        plain = (['no-mistakes', 'axi', 'run', '--intent', 'hold-a'], True)
        hidden = (['no-mistakes', 'axi', 'run', '--intent', 'hold-a', '$NONCE'], True)
        literal = (['no-mistakes', 'axi', 'run', '--intent', 'hold? $x'], False)
        split = (['env', '-S', 'no-mistakes axi run --intent hold-a ${NONCE}'], False)
        elsewhere = (['env', '-C', '{other}', 'no-mistakes', 'axi', 'run', '--intent', 'hold-a'], False)
        escape = (['env', '-S', 'no-mistakes axi run --intent hold-a\\_--launch-nonce=n1'], False)
        for label, starts, recorded, held, expected, ident in (
                ('reattach-head', [plain], ('HEAD', None), None, 8, 'r14-proven-reattach-charged'),
                ('reattach-submitted', [plain], ('0' * 40, 'HEAD'), None, 8, 'r14-proven-reattach-submitted-charged'),
                ('rerun', [rerun], ('HEAD', None), None, 11, 'r14-rerun-covered-below-r'),
                ('own-nonce', [nonce], ('HEAD', None), None, 11, 'r14-own-nonce-covered-below-r'),
                ('head-differs', [plain], ('0' * 40, None), None, 11, 'r14-other-head-covered-below-r'),
                ('shell-hidden-nonce', [hidden], ('HEAD', None), None, 11, 'r15-shell-expansion-proven'),
                ('argv-characters', [literal], ('HEAD', None), None, 8, 'r15-argv-characters-refused'),
                ('env-split-nonce', [split], ('HEAD', None), None, 11, 'r16-env-split-proven'),
                ('env-chdir-elsewhere', [elsewhere], ('HEAD', None), None, 11, 'r16-env-chdir-bound-to-admitting'),
                ('env-split-escape', [escape], ('HEAD', None), None, 11, 'r17-env-split-escape-proven'),
                ('two-replacing', [rerun, nonce], ('HEAD', None), None, 11, 'r14-two-replacing-charged-twice'),
                ('visible-below-r', [rerun], ('HEAD', None), GIB // 2, 11, 'r15-below-r-double-charged'),
                ('visible-above-r', [rerun], ('HEAD', None), 4 * GIB, 12, 'r15-above-r-double-charged')):
            projected, text, first = covered_probe(label, starts, recorded, held)
            harm(ident, projected == expected * GIB, label, projected, text)
            if label == 'env-chdir-elsewhere':
                assert 'start_repo=repo2 start_branch=main' in first, first

    def every_wrapper_hides_no_nonce():
        # R17-1 (R = 3 GiB, S = 8 GiB), one row per transparent wrapper: from a checkout at the HEAD of counted run x, a
        # CI waiter charged 0, a start through each wrapper carries --launch-nonce behind it, so it may replace x and the
        # probe projects 3 + 8, never 0 + 8. A start through env -S is never a proven reattach, whatever its words hold:
        # env reads \_ as a word break, so an escape-only string hides a nonce in no expansion. A start through env -C or
        # --chdir is bound to the directory it names: repo2/main, which has no counted run, so 3 + 8. A wrapper added to
        # the engine's list with no row here fails this case. R18-1: each wrapper row has a twin with no nonce, a proven
        # reattach that projects 0 + 8, so a parser that does not follow the wrapper (no route, charged R) fails it.
        import importlib.util
        engine_spec = importlib.util.spec_from_file_location('fm_cpu_pass_wrappers', str(repo / 'bin/fm-cpu-pass.py'))
        engine = importlib.util.module_from_spec(engine_spec)
        engine_spec.loader.exec_module(engine)
        client = ['no-mistakes', 'axi', 'run', '--intent', 'hold-a']
        rows = {'env': ['env', 'FM_WRAPPED=1'], 'nice': ['nice', '-n', '5'], 'nohup': ['nohup'], 'command': ['command'],
                'exec': ['exec'], 'time': ['time', '-p'], 'stdbuf': ['stdbuf', '-oL']}
        assert set(rows) == set(engine.TRANSPARENT), ('a transparent wrapper has no row', sorted(set(engine.TRANSPARENT) ^ set(rows)))
        cases = [(name, words + client + ['--launch-nonce=n1'], None, 11, 'r17-wrapper-%s-proven' % name)
                 for name, words in sorted(rows.items())] + [
            (name + '-twin', words + client, None, 8, 'r18-wrapper-%s-not-followed' % name) for name, words in sorted(rows.items())] + [
            ('env-S-escape', ['env', '-S', ' '.join(client) + '\\_--launch-nonce=n1'], None, 11, 'r17-wrapper-env-S-escape-proven'),
            ('env-S-variable', ['env', '-S', ' '.join(client) + ' ${NONCE}'], None, 11, 'r17-wrapper-env-S-variable-proven'),
            ('env-C', ['env', '-C', '{other}'] + client, 'start_repo=repo2 start_branch=main', 11, 'r17-wrapper-env-C-proven')]
        # env --chdir is GNU env only (BSD env refuses it), so it is not run live: start_route itself gives the start its
        # directory, in both the =value and the next-word forms, exactly as env -C does.
        for chdir in (['--chdir=/other'], ['--chdir', '/other'], ['-C', '/other']):
            route = engine.start_route(['env'] + chdir + client)
            harm('r17-wrapper-env-chdir-proven', route is not None and route[0] == client[1:] and route[3] == '/other', chdir, route)
        for label, command, bound, expected, ident in cases:
            projected, text, first = covered_probe('wrap-' + label, [(command, False)], ('HEAD', None), None, wrappers=rows)
            harm(ident, projected == expected * GIB, label, projected, text)
            if bound is not None:
                harm('r17-wrapper-%s-bound-to-admitting' % label, bound in first, label, first)

    def base_rule_from_line(text):
        """The base rule's decision recomputed from one admission or waiting line alone (P1, LIVE(a)).

        Base 012b72f34: need = (counted + 1) x R + S against budget = available + the sum of min(R, resident
        memory) over the counted runs; admitted when need fits or nothing is counted.
        """
        line = [l for l in text.splitlines() if 'counted_runs=[' in l][-1]
        value = lambda key: int(re.search(r'\b%s=(\d+)' % key, line).group(1))  # noqa: E731
        runs = re.search(r'counted_runs=\[([^\]]*)\]', line).group(1)
        rss = [] if runs == 'none' else [int(item.rsplit(':', 1)[1]) for item in runs.split(',')]
        reservation, slack, available = value('reservation'), value('slack'), value('available')
        need = (len(rss) + 1) * reservation + slack
        budget = available + sum(min(reservation, size) for size in rss)
        return dict(counted=len(rss), need=need, budget=budget, admit=need <= budget or not rss)

    def p1_old_rule_recomputed():
        # P1: the line names each counted run and its resident memory, so the old rule's decision is recomputable from
        # it alone; on case (a) it waits (the base's own decision on that fixture), while the new rule admits.
        folder, db, env = counted_case('p1-recompute', 32.82 * GIB // 16384 * 16384, live,
                                       waiting_ci=['ci-361', 'ci-367', 'ci-369', 'ci-3609'])
        finish(launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'sh', '-c', 'exit 3'], env, folder / 'p1a'), 3)
        text = (folder / 'p1a.stderr').read_text()
        old = base_rule_from_line(text)
        assert 'admitted: counted=11 ' in text and old['counted'] == 11 and not old['admit'], (old, text)
        named = re.search(r'counted_runs=\[([^\]]*)\]', text).group(1).split(',')
        assert 'ci-361:0' in named and 'lint:%d' % int(2.22 * GIB) in named and len(named) == 11, text

    def pre_activation_not_stricter():
        # R16-2 (the captain, 2026-11-26): before activation each counted run is charged max(D, R), not D + R. On the
        # R16-2 live state (11 counted runs, 4 CI waiters at 0, 7 active runs holding 20 GiB together, R 5.77, S 13.39,
        # A 1.82; the split of the 20 GiB over the 7 runs is this case's own, none above 2 x R) the projection is
        # sum(max(D, R)) + S, not above the base rule's need (counted + 1) x R + S, and with 66 GiB available, where the
        # base rule admits, it admits too. D + R would project sum(D) + 11 R + S, above the base need, and wait.
        held = [7.0, 4.0, 3.0, 2.5, 1.5, 1.2, 0.8]
        active = [('active-%d' % i, int(size * GIB)) for i, size in enumerate(held)]
        folder, db, env = counted_case('r16-pre-activation', 66 * GIB, active, waiting_ci=['ci-1', 'ci-2', 'ci-3', 'ci-4'],
                                       activated=False)
        child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'pre')], env, folder / 'pre')
        wait_for(lambda: 'projected=' in (folder / 'pre.stderr').read_text(), 'the pre-activation start decides')
        text = (folder / 'pre.stderr').read_text()
        line = [l for l in text.splitlines() if 'projected=' in l][-1]
        value = lambda key: int(re.search(r'\b%s=(\d+)' % key, line).group(1))  # noqa: E731
        reservation, term, slack = value('reservation'), value('active_term'), value('slack')
        expected = sum(max(size, term, reservation) for _, size in active) + 4 * reservation + slack
        old = base_rule_from_line(text)
        harm('r16-2-pre-activation-stricter', value('projected') == expected and expected <= old['need'], expected, old, line)
        assert old['admit'] and old['counted'] == 11, (old, line)
        finish(child)
        assert (folder / 'pre').exists() and 'admitted: counted=11 ' in text, text

    def interim_base_cap():
        # R17-2 (the captain, 2026-11-26; R = 3 GiB, S = 8 GiB, A = 1 GiB): until activation exists and every run
        # created before it has left the census, a start the base rule admits is admitted too. Counted runs with no
        # open step row hold SIZE each and are charged R + SIZE (max(R + SIZE, R) before activation).
        # (a) two such runs at 4 GiB, before activation: the projection is 7 + 7 + 8 = 22 against AVAIL + 8, the base
        #     rule 3 x 3 + 8 = 17 against AVAIL + 3 + 3; at 12 GiB the base rule admits and so does the start (the cap
        #     binds), at 10 GiB both wait. The projection's 22 is asserted, so a changed per-run charge fails.
        # (b) one such run at 3 GiB: both needs are 14 against AVAIL + 3: at 11 GiB both admit, one page below both wait.
        # (c) two CI waiters at 0: the projection 3 + 3 + 8 = 14 is below the base rule's 17: at 14 GiB the start is
        #     admitted on the projection, which the base rule alone would hold.
        # (d) after activation, with no run created before it, (a)'s runs at 12 GiB wait: 22 against 20, the base rule
        #     no longer admits, and the line names base_need=none.
        def decide(name, available, sizes=(), ci=(), activated=False):
            folder, db, env = case('r17-2-' + name, measured=True, available=available, activated=activated)
            for run in [run for run, _ in sizes] + list(ci):
                change(db, "INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
            steps(db, [(run, 'ci', 'running', None) for run in ci])
            facts(folder, available=available, runs=[('repo', run, size) for run, size in sizes])
            child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'marker')], env, folder / 'start')
            wait_for(lambda: 'projected=' in (folder / 'start.stderr').read_text(), name + ': the start decides')
            if 'admitted:' in (folder / 'start.stderr').read_text():
                finish(child)
            else:
                time.sleep(1)
                os.killpg(child.pid, signal.SIGKILL); child.wait()
            text = (folder / 'start.stderr').read_text()
            line = [l for l in text.splitlines() if 'projected=' in l][0]
            return dict(admitted='admitted:' in line and (folder / 'marker').exists(), line=line, text=text,
                        projected=int(re.search(r'projected=(\d+)', line).group(1)),
                        base=re.search(r'base_need=(\S+) base_budget=(\S+)', line).groups(), old=base_rule_from_line(text))

        two = [('a', 4 * GIB), ('b', 4 * GIB)]
        bound = decide('binds', 12 * GIB, two)
        harm('r17-2-pre-activation-charge', bound['projected'] == 22 * GIB, bound['line'])
        harm('r17-2-cap-binds', bound['admitted'] and bound['old']['admit'] and bound['base'] == (str(17 * GIB), str(18 * GIB)),
             bound['line'])
        held = decide('binds-short', 10 * GIB, two)
        harm('r17-2-cap-admits-past-base', not held['admitted'] and not held['old']['admit'], held['line'])
        edge = [('a', 3 * GIB)]
        fits, short = decide('edge', 11 * GIB, edge), decide('edge-short', 11 * GIB - 16384, edge)
        harm('r17-2-edge', fits['projected'] == 14 * GIB and fits['base'][0] == str(14 * GIB) and fits['admitted']
             and fits['old']['admit'] and not short['admitted'] and not short['old']['admit'], fits['line'], short['line'])
        below = decide('below', 14 * GIB, ci=['c1', 'c2'])
        harm('r17-2-cap-raises-need', below['projected'] == 14 * GIB and below['admitted'] and not below['old']['admit'],
             below['line'])
        after = decide('ended', 12 * GIB, two, activated=True)
        harm('r17-2-cap-outlives-activation', not after['admitted'] and after['old']['admit'] and after['base'] == ('none', 'none')
             and after['projected'] == 22 * GIB, after['line'])

    def checkout_copy(folder):
        """A second checkout of this tree's bin/ (its own invoking checkout), as another home would run it."""
        import shutil
        other = folder / 'other-checkout'
        shutil.copytree(repo / 'bin', other / 'bin', symlinks=True)
        return other

    def lines_name_checkout_pool_and_start():
        # P6(a): every admission and waiting line names the invoking checkout (the root of the deciding fm-cpu-pass.py),
        # the pool directory, and the start's repository and branch; two checkouts starting the same repository and
        # branch record different invoking checkouts.
        folder, db, env = case('p6-lines', cores=3)
        command, checkout = client_start(folder, db, env, 'p6-a')
        other = checkout_copy(folder)
        change(db, "INSERT INTO runs (id, status) VALUES ('held', 'running')")
        first = launch(['bash', str(other / 'bin/fm-cpu-pass.sh'), 'pipeline-start', '--'] + command, env, folder / 'first', cwd=checkout)
        wait_for(lambda: 'waiting:' in (folder / 'first.stderr').read_text(), 'the first waits')
        change(db, "UPDATE runs SET status = 'completed' WHERE id = 'held'")
        wait_for(lambda: (folder / 'p6-a.started').exists(), 'the first starts')
        text = (folder / 'first.stderr').read_text()
        for word in ('checkout=%s' % os.path.realpath(other), 'pool=%s' % (folder / 'pool'), 'start_repo=repo', 'start_branch=p6-a'):
            assert word in text.split('waiting:')[1].splitlines()[0] and word in text.split('admitted:')[1].splitlines()[0], (word, text)
        (folder / 'p6-a.release').touch()
        finish(first)
        second = launch(cli + ['pipeline-start', '--'] + client_start(folder, db, env, 'p6-b')[0], env, folder / 'second', cwd=folder / 'wt-p6-b')
        wait_for(lambda: (folder / 'p6-b.started').exists(), 'the second starts')
        assert 'checkout=%s' % os.path.realpath(repo) in (folder / 'second.stderr').read_text(), (folder / 'second.stderr').read_text()
        (folder / 'p6-b.release').touch()
        finish(second)

    def pool_from_home():
        # P6(a): with no override the pool is <HOME>/.cache/fm-cpu-pool; two homes of one HOME share it (one queue, in
        # class order); a start with a different HOME, or with the override, queues in its own pool.
        folder, db, env = case('p6-pool-home', cores=3)
        change(db, "INSERT INTO runs (id, status) VALUES ('held', 'running')")
        shared = dict(env, HOME=str(folder / 'user'))
        shared.pop('FM_CPU_POOL_DIR')
        (folder / 'home-a').mkdir(); (folder / 'home-b').mkdir()
        low = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'low')], dict(shared, FM_HOME=str(folder / 'home-a')), folder / 'low')
        wait_for(lambda: len(list((folder / 'user/.cache/fm-cpu-pool').glob('pipeline-waiter-*.lock'))) == 1, 'the pool under HOME')
        high = launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'touch', str(folder / 'high')], dict(shared, FM_HOME=str(folder / 'home-b')), folder / 'high')
        wait_for(lambda: len(list((folder / 'user/.cache/fm-cpu-pool').glob('pipeline-waiter-*.lock'))) == 2, 'one queue for both homes')
        apart = dict(shared, HOME=str(folder / 'elsewhere'))
        separate = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'apart')], apart, folder / 'apart')
        wait_for(lambda: (folder / 'elsewhere/.cache/fm-cpu-pool').is_dir() and 'waiting:' in (folder / 'apart.stderr').read_text(), 'a separate pool')
        assert 'pool=%s' % (folder / 'elsewhere/.cache/fm-cpu-pool') in (folder / 'apart.stderr').read_text()
        override = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'override')], dict(shared, FM_CPU_POOL_DIR=str(folder / 'own-pool')), folder / 'override')
        wait_for(lambda: 'waiting:' in (folder / 'override.stderr').read_text(), 'the override pool')
        assert 'pool=%s' % (folder / 'own-pool') in (folder / 'override.stderr').read_text()
        change(db, "UPDATE runs SET status = 'completed' WHERE id = 'held'")
        finish(high)
        assert not (folder / 'low').exists() or (folder / 'high').stat().st_mtime_ns <= (folder / 'low').stat().st_mtime_ns
        finish(low); finish(separate); finish(override)

    def nested_first_uses_reservation():
        # P5.lock case (i), room for one (3 cores: limit 1): inside an admitted command a nested client the parser cannot
        # see (through xargs) starts first and the command's own client after it. The nested client makes progress on the
        # command's reservation; the command's own client is decided as another start with the first counted, so it
        # waits until the first one's run has ended, and is then admitted by itself.
        folder, db, env = case('lock-case-i', cores=3)
        nest_client(folder, env)
        checkout = registered_checkout(folder, db)
        line = "printf 'n\\n' | xargs -n1 -I{} no-mistakes axi run --intent reg-nested; no-mistakes axi run --intent reg-own"
        child = launch(cli + ['pipeline-start', '--', 'bash', '-c', line], env, folder / 'x', cwd=checkout)
        wait_for(lambda: any('reg-nested' in c for c in calls(folder)), 'the nested client ran')
        wait_for(lambda: any('reg-own' in c for c in calls(folder)) or held_by_count(folder / 'x.stderr'),
                 'the own client to print its waiting line', log=folder / 'x', child=child)
        assert not any('reg-own' in c for c in calls(folder)), ('the own client did not wait', calls(folder), (folder / 'x.stderr').read_text())
        change(db, "UPDATE runs SET status = 'completed' WHERE intent = 'reg-nested'")
        code = ended(child, folder, 'lock-case-i')
        text = (folder / 'x.stderr').read_text()
        assert code == 0 and any('reg-own' in c for c in calls(folder)), (code, calls(folder), text)
        assert text.count('pipeline-start admitted') == 2, text

    def script_under_any_key():
        # Main 4938 B2Q1: a script that starts a fresh run through PATH, under a measurement key outside no-mistakes. and
        # with no word naming no-mistakes in the command, meets the interception: it waits behind a full pool and is
        # admitted once; an ordinary command under that key is not queued.
        task_run = measured_run[:-2] + ['task.x', '--']
        folder, db, env = case('b2q1-script-key', cores=3, running=1)
        env.update(PATH=str(nm_bin) + os.pathsep + env['PATH'], FM_DURATION_FILE='off', CASE_NAME='script-task-key')
        (folder / 'start.sh').write_text('no-mistakes axi run --intent goal\n')
        child = launch(task_run + ['bash', str(folder / 'start.sh')], env, folder / 'x')
        pending(folder, 1)
        assert not (folder / 'order').exists() and child.poll() is None, 'a script start under task.x ran past a full pool'
        change(db, "UPDATE runs SET status='completed' WHERE id='baseline-0'")
        finish(child)
        assert (folder / 'order').read_text().splitlines() == ['script-task-key'], (folder / 'order').read_text()
        assert (folder / 'x.stderr').read_text().count('pipeline-start admitted') == 1, (folder / 'x.stderr').read_text()

    def unplaceable_other_command():
        # Main 4938 B2Q2: with the interception unplaceable (its directory 0777), a COMMAND with no word naming
        # no-mistakes runs at once through both routes, as on base, and the home records loudly that the interception
        # is unavailable; a COMMAND naming no-mistakes is still held (the F4 case above).
        import hashlib
        target = os.path.realpath(str(repo / 'bin' / 'fm-cpu-pass.sh'))
        name = 'fm-exec-intercept-%d-%s' % (os.getuid(), hashlib.sha256(target.encode()).hexdigest()[:12])
        for route_name, route in (('mem-guard', mem_guard), ('measured', measured_run[:-2] + ['task.y', '--'])):
            folder, db, env = case('b2q2-unplaceable-' + route_name, cores=3, running=1)
            (folder / 'tmp' / name).mkdir(parents=True)
            os.chmod(folder / 'tmp' / name, 0o777)
            env.update(TMPDIR=str(folder / 'tmp'), FM_DURATION_FILE='off')
            child = launch(route + ['touch', str(folder / 'ran')], env, folder / 'x')
            finish(child)
            text = (folder / 'x.stderr').read_text()
            assert (folder / 'ran').exists() and 'pipeline-start admitted' not in text, (route_name, text)
            assert 'exec interception is unavailable in this home' in text, (route_name, text)
            assert 'exec-interception-unavailable' in wakes(folder), (route_name, wakes(folder))

    def mem_guard_without_python_off_macos():
        # Main 4938 B2Q2: off macOS, with no python3 on PATH, fm-mem-guard.sh run execs its COMMAND directly, as base does.
        folder, db, env = case('b2q2-no-python', cores=3)
        tools = folder / 'tools'
        tools.mkdir()
        (tools / 'uname').write_text('#!/bin/sh\necho Linux\n'); (tools / 'uname').chmod(0o755)
        for tool in ('bash', 'sh', 'dirname', 'touch', 'cat'):
            found = shutil.which(tool)
            if found:
                os.symlink(found, tools / tool)
        lean = dict(env, PATH=str(tools))
        lean.pop('FM_MEMORY_FIXTURE_DIR', None)
        out = run_to_exit([str(tools / 'bash'), str(repo / 'bin/fm-mem-guard.sh'), 'run', '--', 'touch', str(folder / 'ran')],
                          'the lean fm-mem-guard.sh run to exit', env=lean, capture_output=True, text=True)
        assert out.returncode == 0 and (folder / 'ran').exists(), (out.returncode, out.stderr)
        classed = [str(tools / 'bash'), str(repo / 'bin/fm-mem-guard.sh'), 'run', '--pipeline-priority', 'machinery', '--',
                   'sh', '-c', 'touch "$1"; exit 7', 'sh', str(folder / 'classed')]
        out = run_to_exit(classed, 'the lean classed fm-mem-guard.sh run to exit', env=lean, capture_output=True, text=True)
        assert out.returncode == 7 and (folder / 'classed').exists(), (out.returncode, out.stderr)

    def one_run_covers_branch():
        # Main 3852 (replaces "Main 1683 a row never releases another start"): starts A and B, both admitted, live and
        # unregistered, on repo/main. The daemon keeps one active run there, which both clients reattach to or replace,
        # so B's row on repo/main covers both: a probe is admitted (counted=1 pending=0; 6 cores, limit 2). Paired: the
        # same row on repo/other covers neither: the probe waits (counted=1 pending=2).
        for branch in ('main', 'other'):
            folder, db, env = case('m3852-one-run-' + branch, cores=6)
            checkout = bound_repo(folder, db, env)
            starts = {}
            for who in ('a', 'b'):
                starts[who] = launch_in(cli + ['pipeline-start', '--', 'no-mistakes', 'axi', 'run', '--intent', 'hold-' + who],
                                        env, folder / who, checkout)
                wait_for(lambda: 'pipeline-start admitted' in (folder / (who + '.stderr')).read_text(), who + ' admitted')
            row(db, 'run-b', 'hold-b', branch)
            probe = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'probe')], env, folder / 'probe')
            if branch == 'main':
                finish(probe)
                text = (folder / 'probe.stderr').read_text()
                harm('m3852-one-run-double-charged', 'counted=1 limit=2 basis=fallback launched=0 pending=0' in text, text)
            else:
                wait_for(lambda: 'pending=2' in (folder / 'probe.stderr').read_text(), 'a row on another branch covers neither')
                harm('m3852-other-branch-covers-two', not (folder / 'probe').exists(), (folder / 'probe.stderr').read_text())
                os.killpg(probe.pid, signal.SIGKILL); probe.wait()
            for child in starts.values():
                os.killpg(child.pid, signal.SIGKILL); child.wait()

    def nested_claimant_own_branch():
        # Main 1712 item 3 under Main 3852: a nested client the parser cannot see (through xargs) claims the reservation
        # from repo/main. A counted run on repo/other never covers it: with 6 cores (limit 2) a probe waits while that run
        # and the reservation are counted. Once that run ends, the probe is admitted beside the reservation.
        folder, db, env = case('m1712-nested-own-branch', cores=6)
        checkout = bound_repo(folder, db, env)
        line = "printf 'n\\n' | xargs -n1 -I{} no-mistakes axi run --intent hold-b; no-mistakes axi run --intent own"
        outer = launch_in(cli + ['pipeline-start', '--', 'bash', '-c', line], env, folder / 'outer', checkout)
        wait_for(lambda: (folder / 'pid-hold-b').exists(), 'the nested client claims and runs')
        row(db, 'run-a', 'another', 'other')
        probe = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'probe')], env, folder / 'probe')
        wait_for(lambda: (folder / 'probe').exists() or held_by_count(folder / 'probe.stderr'),
                 'the probe to print its waiting line', log=folder / 'probe', child=probe)
        harm('m1712-other-branch-covers-claimant', not (folder / 'probe').exists(), (folder / 'probe.stderr').read_text())
        change(db, "UPDATE runs SET status = 'completed' WHERE id = 'run-a'")
        finish(probe)
        (folder / 'release-hold-b').touch()
        os.killpg(outer.pid, signal.SIGKILL); outer.wait()

    def stranger_row_before_claim():
        # Main 1712 item 3, legitimate progress: a stranger's row appears after the command is admitted and before its
        # own client claims. The claim is refused (the row could be a first client's), the client is decided on its own
        # without its own enclosing reservation counted (pending=0), and is admitted at once with room (18 cores) and
        # once the stranger ends on a tight host (3 cores: limit 1); nothing hangs.
        for label, cores in (('room', 18), ('tight', 3)):
            folder, db, env = case('m1712-stranger-first-' + label, cores=cores)
            checkout = bound_repo(folder, db, env)
            go = folder / 'go'
            line = 'while [ ! -e %s ]; do sleep 0.05; done; no-mistakes axi run --intent hold-own' % go
            outer = launch_in(cli + ['pipeline-start', '--', 'bash', '-c', line], env, folder / 'outer', checkout)
            wait_for(lambda: 'pipeline-start admitted' in (folder / 'outer.stderr').read_text(), label + ': the command is admitted')
            row(db, 'stranger', 'something else', 'main')
            go.touch()
            if label == 'tight':
                wait_for(lambda: held_by_count(folder / 'outer.stderr'), 'the client waits', log=folder / 'outer', child=outer)
                waiting = re.search(r'pipeline-start waiting: counted=\d+ limit=\d+ basis=fallback [^\n]*?\bpending=(\d+)\b',
                                    (folder / 'outer.stderr').read_text())
                assert waiting and int(waiting.group(1)) == 0, ('the client waits on the stranger alone, not on its own reservation',
                                                                (folder / 'outer.stderr').read_text())
                assert not (folder / 'pid-hold-own').exists()
                change(db, "UPDATE runs SET status = 'completed' WHERE id = 'stranger'")
            wait_for(lambda: (folder / 'pid-hold-own').exists(), label + ': the client is admitted')
            text = (folder / 'outer.stderr').read_text()
            assert text.count('pipeline-start admitted') == 2, (label, text)
            (folder / 'release-hold-own').touch()
            assert wait_exit(outer, 'outer to exit') == 0, (label, (folder / 'outer.stderr').read_text())

    def parked_run_covers_nothing():
        # Main 3852 (replaces "Main 1712 a stranger row never releases an admitted start"): A is admitted on repo/main and
        # its client runs without registering. A run on repo/main that is CI-ready, or awaiting an agent, is outside the
        # counted set and covers nothing: beside a counted run on repo/other (6 cores, limit 2) a probe waits (counted=1
        # pending=1). Paired: the same run on repo/main counted, and repo/other's ended, covers A: a probe is admitted
        # (counted=1 pending=0).
        for field in ('ci_ready_at', 'awaiting_agent_since'):
            folder, db, env = case('m3852-parked-' + field.split('_')[0], cores=6)
            checkout = bound_repo(folder, db, env)
            a = launch_in(cli + ['pipeline-start', '--', 'no-mistakes', 'axi', 'run', '--intent', 'hold-a'], env, folder / 'a', checkout)
            wait_for(lambda: (folder / 'pid-hold-a').exists(), 'A runs')
            row(db, 'parked', 'hold-a', 'main')
            change(db, "UPDATE runs SET %s = ? WHERE id = 'parked'" % field, (int(time.time()),))
            row(db, 'other', 'something else', 'other')
            first = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'first')], env, folder / 'first')
            wait_for(lambda: 'waiting: counted=1 limit=2 basis=fallback launched=0 pending=1' in (folder / 'first.stderr').read_text(),
                     field + ': the run outside the counted set covers nothing')
            harm('m3852-parked-run-covers', not (folder / 'first').exists(), field, (folder / 'first.stderr').read_text())
            os.killpg(first.pid, signal.SIGKILL); first.wait()
            change(db, "UPDATE runs SET %s = NULL WHERE id = 'parked'" % field)
            change(db, "UPDATE runs SET status = 'completed' WHERE id = 'other'")
            second = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'second')], env, folder / 'second')
            finish(second)
            text = (folder / 'second.stderr').read_text()
            assert 'counted=1 limit=2 basis=fallback launched=0 pending=0' in text, ('control', field, text)
            (folder / 'release-hold-a').touch()
            finish(a)

    def class_headroom_reserve():
        # Class headroom reserve (config/pipeline-class-reserve):
        # 1) 'slack' reserves 1 x S for higher-priority classes: with one counted active run (A=1 GiB, S=8 GiB,
        #    R=3 GiB), projected = 1 + 8 = 9 GiB. At 16 GiB available + 1 GiB held (budget=17 GiB), projected+S=17 GiB
        #    fits; one page lower (16 GiB - 16384), fresh 'other' waits with class_reserve=8 GiB while 'machinery',
        #    'merge-train', and 'vernant-build' admit in the exact same memory state.
        folder, db, env = case('class-reserve-slack', measured=True, available=16 * GIB - 16384)
        (folder / 'fmhome' / 'config').mkdir(parents=True, exist_ok=True)
        (folder / 'fmhome' / 'config' / 'pipeline-class-reserve').write_text('slack\n')
        change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
        steps(db, [('active-1', 'review', 'fixing', 4100)])
        facts(folder, available=16 * GIB - 16384, runs=[('repo', 'active-1', GIB)])
        blocked = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'other.blocked')],
                         env, folder / 'other-blocked')
        pending(folder, 1)
        wait_for(lambda: ('waiting: ' in (folder / 'other-blocked.stderr').read_text()
                          and 'class_reserve=%d' % (8 * GIB) in (folder / 'other-blocked.stderr').read_text()),
                 'fresh other waits on slack reserve')
        harm('class-reserve-other-held', not (folder / 'other.blocked').exists(),
             'slack', (folder / 'other-blocked.stderr').read_text())
        # While 'other' sits held on the reserve, higher-priority classes jump ahead and admit immediately.
        for hi in ('merge-train', 'machinery', 'vernant-build'):
            marker = folder / ('hi-%s.marker' % hi)
            finish(launch(cli + ['pipeline-start', '--priority', hi, '--', 'touch', str(marker)],
                          env, folder / ('hi-' + hi)))
            assert marker.exists() and 'class_reserve=' not in (folder / ('hi-' + hi + '.stderr')).read_text(), hi
        # Exact threshold edge: raising available by 1 page makes projected + S == budget -> blocked 'other' admits.
        facts(folder, available=16 * GIB, runs=[('repo', 'active-1', GIB)])
        finish(blocked)
        assert (folder / 'other.blocked').exists(), 'other admits at exact projected + reserve == budget'

        # 2) Sensitivity control: removing config/pipeline-class-reserve (or setting '0') in the exact same tight
        #    memory state admits fresh 'other' immediately (proves the guard, not coincidence, held it).
        for label, content in (('absent', None), ('zero', '0\n')):
            folder, db, env = case('class-reserve-ctrl-' + label, measured=True, available=16 * GIB - 16384)
            cfg = folder / 'fmhome' / 'config' / 'pipeline-class-reserve'
            if content is not None:
                cfg.parent.mkdir(parents=True, exist_ok=True)
                cfg.write_text(content)
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
            steps(db, [('active-1', 'review', 'fixing', 4100)])
            facts(folder, available=16 * GIB - 16384, runs=[('repo', 'active-1', GIB)])
            marker = folder / 'ctrl.marker'
            finish(launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(marker)],
                          env, folder / 'ctrl'))
            assert marker.exists() and 'class_reserve=' not in (folder / 'ctrl.stderr').read_text(), label

        # 3) In-flight launch-gate resumption (self_run set, priority='other') is exempt from class_reserve AND
        #    sorts ahead of a reserve-held fresh 'other' waiter so it never head-of-line deadlocks.
        #    On non-macOS hosts launch-gate refuses admitted ci launches (exit 75: no kernel process facts),
        #    so we verify the admission exemption and waiter-queue ordering directly on all platforms and
        #    exercise the full launch-gate process end-to-end when KERNEL_FACTS is true.
        if KERNEL_FACTS:
            folder, db, env = case('class-reserve-launch-gate', measured=True, available=16 * GIB - 16384)
            (folder / 'fmhome' / 'config').mkdir(parents=True, exist_ok=True)
            (folder / 'fmhome' / 'config' / 'pipeline-class-reserve').write_text('slack\n')
            wt_ci = folder / 'wt-ci'
            wt_ci.mkdir()
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
            change(db, "INSERT INTO runs (id, status, repo_id, worktree_dir) VALUES ('ci-resume', 'running', 'repo', ?)",
                   (str(wt_ci),))
            steps(db, [('active-1', 'review', 'fixing', 4100), ('ci-resume', 'ci', 'running', None)])
            prove(folder, db, 'ci-resume')
            facts(folder, available=16 * GIB - 16384, runs=[('repo', 'active-1', GIB)])
            other_wait = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'lg.other')],
                                env, folder / 'lg-other')
            pending(folder, 1)
            wait_for(lambda: 'class_reserve=%d' % (8 * GIB) in (folder / 'lg-other.stderr').read_text(),
                     'fresh other held while launch-gate arrives')
            lg_marker = folder / 'lg.resumed'
            finish(launch_in(cli + ['launch-gate', '--', 'touch', str(lg_marker)], env, folder / 'lg-ci', wt_ci))
            assert lg_marker.exists() and not (folder / 'lg.other').exists(), 'launch-gate jumped ahead of reserve-held other'
            os.killpg(other_wait.pid, signal.SIGTERM)
            finish(other_wait, -signal.SIGTERM)
        else:
            skipped_without_kernel_facts('class_headroom_reserve launch-gate end-to-end')
            import importlib.util as _iu
            _spec = _iu.spec_from_file_location('fm_cpu_pass_reserve_check', str(repo / 'bin' / 'fm-cpu-pass.py'))
            _mod = _iu.module_from_spec(_spec)
            _spec.loader.exec_module(_mod)
            _folder = root / 'class-reserve-order-portable'
            _folder.mkdir()
            _fd_other, _path_other = _mod.publish_locked(
                str(_folder), 'pipeline-waiter-',
                {'priority': 'other', 'queued_ns': 100, 'run': None, 'pid': os.getpid()},
            )
            _fd_lg, _path_lg = _mod.publish_locked(
                str(_folder), 'pipeline-waiter-',
                {'priority': 'other', 'queued_ns': 200, 'run': 'ci-resume', 'pid': os.getpid()},
            )
            try:
                _first, _waiting = _mod.first_pipeline_waiter(str(_folder))
                assert _first == _path_lg and 'ci-resume' in _waiting, (_first, _path_lg, _waiting)
            finally:
                os.close(_fd_other)
                os.close(_fd_lg)
            _report = {
                'available_bytes': 16 * GIB - 16384,
                'runs': {'no-mistakes:repo/active-1': {'rss_bytes': GIB, 'processes': 1}},
            }
            _measured = ((3 * GIB, 8 * GIB, 13), (GIB, 1))
            _running = {'active-1': ('repo', True, None), 'ci-resume': ('repo', True, None)}
            _counted = {'active-1': 'repo', 'ci-resume': 'repo'}
            _steps = {'active-1': ('review', 'fixing', 4100, None), 'ci-resume': ('ci', 'running', None, None)}
            _hist = {'active-1': 0, 'ci-resume': 0}
            _admit_fresh, _reason_fresh = _mod.admission(
                [], _report, _running, _counted, _steps, {}, 18, 'other',
                self_run=None, measured=_measured, history=_hist, class_reserve_spec=('slack', 0),
            )
            _admit_lg, _reason_lg = _mod.admission(
                [], _report, _running, _counted, _steps, {}, 18, 'other',
                self_run='ci-resume', measured=_measured, history=_hist, class_reserve_spec=('slack', 0),
            )
            assert not _admit_fresh and ('class_reserve=%d' % (8 * GIB)) in _reason_fresh, (_admit_fresh, _reason_fresh)
            assert _admit_lg and 'class_reserve=' not in _reason_lg, (_admit_lg, _reason_lg)

        # 4) Fixed GiB value + idle-host one-start minimum exemption.
        folder, db, env = case('class-reserve-gib', measured=True, available=11 * GIB)
        (folder / 'fmhome' / 'config').mkdir(parents=True, exist_ok=True)
        (folder / 'fmhome' / 'config' / 'pipeline-class-reserve').write_text('4\n')
        idle_marker = folder / 'idle.marker'
        finish(launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(idle_marker)],
                      env, folder / 'idle'))
        assert idle_marker.exists(), 'one-start minimum still admits other on idle host'
        change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
        steps(db, [('active-1', 'review', 'fixing', 4100)])
        facts(folder, available=11 * GIB, runs=[('repo', 'active-1', GIB)])
        gib_wait = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'gib.marker')],
                          env, folder / 'gib-wait')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (4 * GIB) in (folder / 'gib-wait.stderr').read_text(),
                 '4 GiB reserve holds other')
        facts(folder, available=12 * GIB, runs=[('repo', 'active-1', GIB)])
        finish(gib_wait)
        assert (folder / 'gib.marker').exists()

        # 4b) Before activation the base rule also admits, but never past the reserve: two runs with no open step row at
        #     4 GiB (R=3, S=8, A=1 GiB) project 7 + 7 + 8 = 22 GiB against 20 + 8 = 28 GiB; the base rule needs
        #     3 x 3 + 8 = 17 GiB against 20 + 3 + 3 = 26 GiB. 17 + 8 fits the base budget, but 22 + 8 = 30 GiB does not
        #     fit the budget, so fresh 'other' waits while 'machinery' admits on the same state.
        folder, db, env = case('class-reserve-interim-base', measured=True, available=20 * GIB, activated=False)
        (folder / 'fmhome' / 'config').mkdir(parents=True, exist_ok=True)
        (folder / 'fmhome' / 'config' / 'pipeline-class-reserve').write_text('slack\n')
        for run in ('a', 'b'):
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
        facts(folder, available=20 * GIB, runs=[('repo', 'a', 4 * GIB), ('repo', 'b', 4 * GIB)])
        interim = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'interim.other')],
                         env, folder / 'interim-other')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (8 * GIB) in (folder / 'interim-other.stderr').read_text(),
                 'interim base rule does not admit past the reserve')
        line = [l for l in (folder / 'interim-other.stderr').read_text().splitlines() if 'class_reserve=' in l][0]
        harm('class-reserve-interim-base-bypass', 'waiting: ' in line and 'projected=%d ' % (22 * GIB) in line
             and 'base_need=%d base_budget=%d ' % (17 * GIB, 26 * GIB) in line
             and not (folder / 'interim.other').exists(), line)
        finish(launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'touch', str(folder / 'interim.hi')],
                      env, folder / 'interim-hi'))
        assert (folder / 'interim.hi').exists() and not (folder / 'interim.other').exists()
        os.killpg(interim.pid, signal.SIGTERM)
        finish(interim, -signal.SIGTERM)

        # 5) Count fallback mode (cores=6 -> limit=2): fresh 'other' is capped at limit-1=1 while 'machinery'
        #    can still use the reserved slot.
        folder, db, env = case('class-reserve-fallback', cores=6, running=1)
        (folder / 'fmhome' / 'config').mkdir(parents=True, exist_ok=True)
        (folder / 'fmhome' / 'config' / 'pipeline-class-reserve').write_text('slack\n')
        fb_wait = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'fb.other')],
                         env, folder / 'fb-other')
        pending(folder, 1)
        wait_for(lambda: ('waiting: counted=1 limit=1 basis=fallback' in (folder / 'fb-other.stderr').read_text()
                          and 'class_reserve=1' in (folder / 'fb-other.stderr').read_text()),
                 'fallback reserves 1 slot from other')
        finish(launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'touch', str(folder / 'fb.hi')],
                      env, folder / 'fb-hi'))
        assert (folder / 'fb.hi').exists() and not (folder / 'fb.other').exists()
        os.killpg(fb_wait.pid, signal.SIGTERM)
        finish(fb_wait, -signal.SIGTERM)

        # 6) Malformed and unreadable config/pipeline-class-reserve fail closed (wait naming the file).
        for bad_name, bad_val in (('malformed-text', 'bogus\n'), ('leading-zero', '04\n'),
                                  ('negative', '-2\n'), ('two-lines', '2\n3\n'), ('comment-only', '# comment only\n'),
                                  ('comment', '# reserve one S\nslack\n'), ('empty', ''), ('dangling-file', None),
                                  ('dangling-dir', None), ('fifo', None), ('fifo-link', None),
                                  ('directory', None), ('oversize', 'slack' + ' ' * 4096 + '\n')):
            folder, db, env = case('class-reserve-bad-' + bad_name, measured=True, available=40 * GIB)
            cfg = folder / 'fmhome' / 'config' / 'pipeline-class-reserve'
            if bad_name == 'dangling-dir':
                cfg.parent.symlink_to(folder / 'missing-config')
            else:
                cfg.parent.mkdir(parents=True, exist_ok=True)
            if bad_name == 'dangling-file':
                cfg.symlink_to(folder / 'missing-reserve')
            elif bad_name == 'fifo':
                os.mkfifo(cfg)
            elif bad_name == 'fifo-link':
                os.mkfifo(folder / 'reserve-fifo')
                cfg.symlink_to(folder / 'reserve-fifo')
            elif bad_name == 'directory':
                cfg.mkdir()
            elif bad_val is not None:
                cfg.write_text(bad_val)
            bad = launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'touch', str(folder / 'bad.m')],
                         env, folder / 'bad')
            pending(folder, 1)
            wait_for(lambda: ('unknown: class reserve config' in (folder / 'bad.stderr').read_text()
                              and 'pipeline-class-reserve' in (folder / 'bad.stderr').read_text()),
                     bad_name + ' fails closed')
            harm('class-reserve-malformed', not (folder / 'bad.m').exists(), bad_name, (folder / 'bad.stderr').read_text())
            os.killpg(bad.pid, signal.SIGTERM)
            finish(bad, -signal.SIGTERM)

        if os.geteuid() != 0:
            folder, db, env = case('class-reserve-unreadable', measured=True, available=40 * GIB)
            cfg = folder / 'fmhome' / 'config' / 'pipeline-class-reserve'
            cfg.parent.mkdir(parents=True, exist_ok=True)
            cfg.write_text('slack\n')
            cfg.chmod(0o000)
            try:
                unr = launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'touch', str(folder / 'unr.m')],
                             env, folder / 'unr')
                pending(folder, 1)
                wait_for(lambda: 'class reserve config' in (folder / 'unr.stderr').read_text()
                                 and 'unreadable' in (folder / 'unr.stderr').read_text(),
                         'unreadable config fails closed')
                harm('class-reserve-unreadable', not (folder / 'unr.m').exists(),
                     'chmod000', (folder / 'unr.stderr').read_text())
                os.killpg(unr.pid, signal.SIGTERM)
                finish(unr, -signal.SIGTERM)
            finally:
                cfg.chmod(0o600)

    for name, body in (('P5.errors.fallback no A counts visible runs at R', no_term_counts_r),
                       ('P5.preempt.cancel a cancel before COMMAND begins', cancel_before_command),
                       ('P5.lock a start is uncounted only while a counted run is on its branch', branch_coverage),
                       ('Main 2422 a started run is charged once by its own run', started_run_charged_once),
                       ('Main 3852 every route is charged once', every_route_charged_once),
                       ('P5.lock the named collision under the branch rule', named_collision_branch),
                       ('R14-1 only a proven reattach adds nothing to its covering run', replacing_start_carries_r),
                       ('R17-1 no transparent wrapper hides a nonce from the charge', every_wrapper_hides_no_nonce),
                       ('P1 the line recomputes the base rule', p1_old_rule_recomputed),
                       ('R16-2 before activation a run is charged max(D, R)', pre_activation_not_stricter),
                       ('R17-2 before activation the base rule caps the need', interim_base_cap),
                       ('P6(a) lines name the checkout, the pool and the start', lines_name_checkout_pool_and_start),
                       ('P6(a) the pool follows HOME and the override', pool_from_home),
                       ('P5.lock case (i): a nested first client uses the reservation', nested_first_uses_reservation),
                       ('B2Q1 a script start under any key is admitted', script_under_any_key),
                       ('B2Q2 an unplaceable interception runs other commands and says so', unplaceable_other_command),
                       ('B2Q2 mem-guard off macOS without python3 execs directly', mem_guard_without_python_off_macos),
                       ('Main 3852 one run covers every start on its branch, none on another', one_run_covers_branch),
                       ('Main 1712 a nested claimant is covered only on its own branch', nested_claimant_own_branch),
                       ('Main 1712 a stranger row before the claim leaves the client its own decision', stranger_row_before_claim),
                       ('Main 3852 a CI-ready or parked run on the start\'s branch covers nothing', parked_run_covers_nothing),
                       ('Class headroom reserve protects high-priority starts from other saturation', class_headroom_reserve)):
        r28_case(name, body)
    (root / 'r28-admission.json').write_text(json.dumps(r28, indent=2))
    print(json.dumps(dict(r28=r28)), flush=True)
    group_done(r28)

    print(json.dumps(dict(result='pass', spacing=dict(limit=SPACING_LIMIT, burst_gaps=[round(g, 3) for g in burst_gaps], burst_median=round(statistics.median(burst_gaps), 3), injected_gaps=[round(g, 3) for g in injected_gaps], injected_median=round(statistics.median(injected_gaps), 3), injected_rejection=injected_rejection), artifacts=str(root), native_cpu_count=os.cpu_count(), invocations=records)), flush=True)
finally:
    cleanup()
