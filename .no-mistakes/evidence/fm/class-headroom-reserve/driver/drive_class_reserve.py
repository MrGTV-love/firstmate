#!/usr/bin/env python3
"""Drive the real bin/fm-cpu-pass.sh pipeline-start / launch-gate against disposable homes for the class reserve.

Usage: drive_class_reserve.py REPO TMPDIR PYTHON EVIDENCE_DIR
Uses the repository's own isolation fixture (tests/fm_cpu_pass_fixture.py): private pool dir, private FM_HOME,
private sqlite daemon DB, native memory facts at the fm-mem-guard fixture boundary. Never touches fleet state.
"""
import json
import os
import shutil
import signal
import sys
import time
from pathlib import Path

evidence = Path(sys.argv.pop(4))
sys.path.insert(0, str(Path(sys.argv[1]) / 'tests'))
from fm_cpu_pass_fixture import *  # noqa: E402,F401,F403
from fm_cpu_pass_fixture import cleanup  # noqa: E402

out = evidence / 'transcripts'
results = {}


def steps(db, rows):
    for run, name, status, pid in rows:
        change(db, 'INSERT INTO step_results (id, run_id, step_name, step_order, status, agent_pid) VALUES (?, ?, ?, ?, ?, ?)',
               (run + '-' + name, run, name, 1, status, pid))


def launch_in(command, env, log, cwd):
    out_f, err_f = open(str(log) + '.stdout', 'w'), open(str(log) + '.stderr', 'w')
    child = subprocess.Popen(command, env=env, stdout=out_f, stderr=err_f, start_new_session=True, cwd=str(cwd))
    out_f.close(); err_f.close()
    children.append(child)
    return child


def text(path):
    return Path(str(path) + '.stderr').read_text() if Path(str(path) + '.stderr').exists() else ''


def save(name, folder, logs):
    with (out / (name + '.txt')).open('a') as handle:
        for log in logs:
            handle.write('$ %s\n%s\n' % (log.name, text(log).rstrip()))


def stop(child):
    os.killpg(child.pid, signal.SIGTERM)
    finish(child, -signal.SIGTERM)


def reserve(folder, value):
    cfg = folder / 'fmhome' / 'config' / 'pipeline-class-reserve'
    cfg.parent.mkdir(parents=True, exist_ok=True)
    cfg.write_text(value)
    return cfg


def one_active(db, folder, available):
    change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
    steps(db, [('active-1', 'review', 'fixing', 4100)])
    facts(folder, available=available, runs=[('repo', 'active-1', GIB)])


def scenario(name):
    def wrap(body):
        try:
            body()
            results[name] = 'pass'
        except Exception as exc:  # noqa: BLE001
            results[name] = 'FAIL: %s: %s' % (type(exc).__name__, str(exc)[:1500])
        print(name, results[name], flush=True)
        return body
    return wrap


TIGHT = 16 * GIB - 16384  # projected 9 GiB (A=1 + S=8), budget 17 GiB - 1 page: 9 + 8 > budget


try:
    @scenario('S1-slack-holds-fresh-other-then-admits-at-exact-boundary')
    def _():
        folder, db, env = case('s1', measured=True, available=TIGHT)
        reserve(folder, 'slack\n')
        one_active(db, folder, TIGHT)
        child = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'other.ran')], env, folder / 'other')
        pending(folder, 1)
        wait_for(lambda: 'waiting: ' in text(folder / 'other') and 'class_reserve=%d' % (8 * GIB) in text(folder / 'other'), 'held')
        time.sleep(1)
        assert child.poll() is None and not (folder / 'other.ran').exists()
        facts(folder, available=16 * GIB, runs=[('repo', 'active-1', GIB)])  # projected + S == budget exactly
        finish(child)
        assert (folder / 'other.ran').exists() and 'admitted: ' in text(folder / 'other')
        save('S1', folder, [folder / 'other'])

    @scenario('S2-higher-priority-classes-use-full-budget-in-same-state')
    def _():
        folder, db, env = case('s2', measured=True, available=TIGHT)
        reserve(folder, 'slack\n')
        one_active(db, folder, TIGHT)
        held = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'other.ran')], env, folder / 'other')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=' in text(folder / 'other'), 'held')
        logs = [folder / 'other']
        for hi in ('merge-train', 'machinery', 'vernant-build'):
            log = folder / ('hi-' + hi)
            finish(launch(cli + ['pipeline-start', '--priority', hi, '--', 'touch', str(folder / (hi + '.ran'))], env, log))
            assert (folder / (hi + '.ran')).exists() and 'admitted: ' in text(log) and 'class_reserve=' not in text(log), hi
            logs.append(log)
        assert not (folder / 'other.ran').exists()
        stop(held)
        save('S2', folder, logs)

    @scenario('S3-absent-or-zero-config-keeps-old-behaviour')
    def _():
        for label, content in (('absent', None), ('zero', '0\n')):
            folder, db, env = case('s3-' + label, measured=True, available=TIGHT)
            if content is not None:
                reserve(folder, content)
            one_active(db, folder, TIGHT)
            log = folder / 'other'
            finish(launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'ran')], env, log))
            assert (folder / 'ran').exists() and 'class_reserve=' not in text(log), label
            save('S3-' + label, folder, [log])

    @scenario('S4-gib-value-reserves-that-many-gib-and-idle-host-minimum-exempt')
    def _():
        folder, db, env = case('s4', measured=True, available=11 * GIB)
        reserve(folder, '4\n')
        finish(launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'idle.ran')], env, folder / 'idle'))
        assert (folder / 'idle.ran').exists(), 'idle host one-start minimum'
        one_active(db, folder, 11 * GIB)
        child = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'gib.ran')], env, folder / 'gib')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (4 * GIB) in text(folder / 'gib'), '4 GiB held')
        time.sleep(1)
        assert child.poll() is None and not (folder / 'gib.ran').exists()
        facts(folder, available=12 * GIB, runs=[('repo', 'active-1', GIB)])  # 9 + 4 == 13 == 12 + 1
        finish(child)
        assert (folder / 'gib.ran').exists()
        save('S4', folder, [folder / 'idle', folder / 'gib'])

    @scenario('S5-launch-gate-resumption-exempt-and-sorted-ahead-of-held-other')
    def _():
        folder, db, env = case('s5', measured=True, available=TIGHT)
        reserve(folder, 'slack\n')
        wt = folder / 'wt-ci'
        wt.mkdir()
        change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
        change(db, "INSERT INTO runs (id, status, repo_id, worktree_dir) VALUES ('ci-resume', 'running', 'repo', ?)", (str(wt),))
        steps(db, [('active-1', 'review', 'fixing', 4100), ('ci-resume', 'ci', 'running', None)])
        prove(folder, db, 'ci-resume')
        facts(folder, available=TIGHT, runs=[('repo', 'active-1', GIB)])
        held = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'other.ran')], env, folder / 'other')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (8 * GIB) in text(folder / 'other'), 'held')
        finish(launch_in(cli + ['launch-gate', '--', 'touch', str(folder / 'lg.ran')], env, folder / 'lg', wt))
        assert (folder / 'lg.ran').exists() and not (folder / 'other.ran').exists()
        assert 'class_reserve=' not in text(folder / 'lg')
        stop(held)
        save('S5', folder, [folder / 'other', folder / 'lg'])

    @scenario('S6-count-fallback-reserves-one-slot-from-other-only')
    def _():
        folder, db, env = case('s6', cores=6, running=1)
        reserve(folder, 'slack\n')
        held = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'other.ran')], env, folder / 'other')
        pending(folder, 1)
        wait_for(lambda: 'waiting: counted=1 limit=1 basis=fallback' in text(folder / 'other') and 'class_reserve=1' in text(folder / 'other'), 'fb')
        finish(launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'touch', str(folder / 'hi.ran')], env, folder / 'hi'))
        assert (folder / 'hi.ran').exists() and not (folder / 'other.ran').exists()
        assert 'limit=2 basis=fallback' in text(folder / 'hi')
        stop(held)
        # Adversarial: limit == 1 (cores=3) -> no slot is reserved, so 'other' still gets the one slot.
        folder2, db2, env2 = case('s6-limit1', cores=3, running=0)
        reserve(folder2, 'slack\n')
        finish(launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder2 / 'ran')], env2, folder2 / 'other'))
        assert (folder2 / 'ran').exists() and 'class_reserve=' not in text(folder2 / 'other')
        save('S6', folder, [folder / 'other', folder / 'hi'])
        save('S6', folder2, [folder2 / 'other'])

    @scenario('S7-malformed-or-unreadable-config-fails-closed-naming-file')
    def _():
        bad = [('text', 'bogus\n'), ('leading-zero', '04\n'), ('negative', '-2\n'), ('seven-digits', '1234567\n'),
               ('two-lines', '2\n3\n'), ('comment', '# one S\nslack\n'), ('empty', ''), ('plus', '+3\n'),
               ('unicode-digit', '٣\n'), ('decimal', '1.5\n'), ('dangling-link', None), ('chmod000', 'slack\n')]
        for label, value in bad:
            folder, db, env = case('s7-' + label, measured=True, available=40 * GIB)
            cfg = folder / 'fmhome' / 'config' / 'pipeline-class-reserve'
            cfg.parent.mkdir(parents=True, exist_ok=True)
            if value is None:
                cfg.symlink_to(folder / 'missing')
            else:
                cfg.write_bytes(value.encode('utf-8'))
            if label == 'chmod000':
                cfg.chmod(0o000)
            try:
                log = folder / 'bad'
                child = launch(cli + ['pipeline-start', '--priority', 'merge-train', '--', 'touch', str(folder / 'ran')], env, log)
                pending(folder, 1)
                wait_for(lambda: 'unknown: class reserve config ' + str(cfg) in text(log), label + ' names file')
                time.sleep(0.5)
                assert child.poll() is None and not (folder / 'ran').exists(), label
                stop(child)
                save('S7', folder, [log])
            finally:
                if label == 'chmod000':
                    cfg.chmod(0o600)
        # Boundary: 6 digits accepted (999999 GiB reserve: valid, holds 'other' even on a roomy host).
        folder, db, env = case('s7-six-digits', measured=True, available=40 * GIB)
        reserve(folder, '999999\n')
        one_active(db, folder, 40 * GIB)
        finish(launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'touch', str(folder / 'hi.ran')], env, folder / 'hi'))
        assert (folder / 'hi.ran').exists() and 'unknown:' not in text(folder / 'hi')
        child = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'o.ran')], env, folder / 'o')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (999999 * GIB) in text(folder / 'o'), 'six digits accepted')
        stop(child)
        save('S7-six-digits', folder, [folder / 'hi', folder / 'o'])

    @scenario('S8-interim-base-rule-cannot-bypass-reserve')
    def _():
        folder, db, env = case('s8', measured=True, available=20 * GIB, activated=False)
        reserve(folder, 'slack\n')
        for run in ('a', 'b'):
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
        facts(folder, available=20 * GIB, runs=[('repo', 'a', 4 * GIB), ('repo', 'b', 4 * GIB)])
        held = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'other.ran')], env, folder / 'other')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (8 * GIB) in text(folder / 'other'), 'held')
        line = [l for l in text(folder / 'other').splitlines() if 'class_reserve=' in l][0]
        assert 'waiting: ' in line and 'base_need=%d base_budget=%d' % (17 * GIB, 26 * GIB) in line, line
        finish(launch(cli + ['pipeline-start', '--priority', 'machinery', '--', 'touch', str(folder / 'hi.ran')], env, folder / 'hi'))
        assert (folder / 'hi.ran').exists() and not (folder / 'other.ran').exists()
        stop(held)
        save('S8', folder, [folder / 'other', folder / 'hi'])

    @scenario('S9-secondmate-home-uses-root-reserve-and-failed-walk-fails-closed')
    def _():
        folder, db, env = case('s9', measured=True, available=TIGHT)
        reserve(folder, 'slack\n')  # in the ROOT home
        (folder / 'fmhome').rename(folder / 'rootfm')
        (folder / 'childfm').mkdir()
        (folder / 'childfm/.fm-secondmate-parent').write_text(
            'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' % (folder / 'rootfm'))
        env['FM_HOME'] = str(folder / 'childfm')
        one_active(db, folder, TIGHT)
        held = launch(cli + ['pipeline-start', '--priority', 'other', '--', 'touch', str(folder / 'other.ran')], env, folder / 'other')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (8 * GIB) in text(folder / 'other'), 'secondmate reads root reserve')
        stop(held)
        save('S9-secondmate', folder, [folder / 'other'])
        folder, db, env = case('s9-walk-fails', running=6)
        calibrate(folder)
        (folder / 'fmhome/.fm-secondmate-parent').write_text('garbage\n')
        child = launch(cli + ['pipeline-start', '--', 'touch', str(folder / 'm')], env, folder / 'f')
        pending(folder, 1)
        wait_for(lambda: 'class reserve config <root home>/config/pipeline-class-reserve unreadable: root home unresolved' in text(folder / 'f'), 'walk')
        time.sleep(0.5)
        assert child.poll() is None and not (folder / 'm').exists()
        stop(child)
        save('S9-walk-fails', folder, [folder / 'f'])
finally:
    cleanup()
    (out / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
    print(json.dumps(results, indent=2))
    shutil.rmtree(root, ignore_errors=True)
sys.exit(0 if all(v == 'pass' for v in results.values()) else 1)
