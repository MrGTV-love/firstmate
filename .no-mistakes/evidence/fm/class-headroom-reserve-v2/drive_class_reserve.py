#!/usr/bin/env python3
"""Live driver for the class headroom reserve: runs the real bin/fm-cpu-pass.sh CLI against disposable homes.

Usage: drive_class_reserve.py REPO TMP PYTHON GROUP
The run database, the memory facts and the process facts come from the repository's own fixture seam
(tests/fm_cpu_pass_fixture.py); the engine, the queue, the start lock and the config reader are the real product.
"""
import os
import signal
import subprocess
import sys
import time
import traceback
from pathlib import Path

group = sys.argv.pop(4)
sys.argv[2] = os.path.realpath(sys.argv[2])  # the launch gate maps a run by its real worktree path
sys.path.insert(0, str(Path(sys.argv[1]).resolve() / 'tests'))
import fm_cpu_pass_fixture as fx  # noqa: E402
from fm_cpu_pass_fixture import (GIB, KERNEL_FACTS, calibrate, case, change, children, cleanup, cli, facts,  # noqa: E402
                                 finish, launch, pending, prove, records, repo, wait_for)

fx.HANG_BACKSTOP_SECS = int(os.environ.get('DRIVER_BACKSTOP', '150'))
results = {}


def steps(db, rows):
    for run, name, status, pid in rows:
        change(db, 'INSERT INTO step_results (id, run_id, step_name, step_order, status, agent_pid) VALUES (?, ?, ?, ?, ?, ?)',
               (run + '-' + name, run, name, 1, status, pid))


def launch_in(command, env, log, cwd):
    out, err = open(str(log) + '.stdout', 'w'), open(str(log) + '.stderr', 'w')
    child = subprocess.Popen(command, env=env, stdout=out, stderr=err, start_new_session=True, cwd=str(cwd))
    out.close(); err.close()
    children.append(child)
    records.append(dict(command=command, stdout=str(log) + '.stdout', stderr=str(log) + '.stderr'))
    return child


def text(folder, name):
    path = folder / (name + '.stderr')
    return path.read_text() if path.exists() else ''


def show(label, folder, name, needle):
    """Print the first product line of NAME's stderr that holds NEEDLE."""
    for line in text(folder, name).splitlines():
        if needle in line:
            print('    [%s] %s' % (label, line[:900]), flush=True)
            return line
    print('    [%s] (no line with %r)' % (label, needle), flush=True)
    return ''


def stop(child):
    if child.poll() is None:
        os.killpg(child.pid, signal.SIGTERM)
    finish(child, -signal.SIGTERM)


def start(env, folder, name, priority, marker):
    return launch(cli + ['pipeline-start', '--priority', priority, '--', 'touch', str(marker)], env, folder / name)


def reserve_file(home, content):
    cfg = home / 'config' / 'pipeline-class-reserve'
    cfg.parent.mkdir(parents=True, exist_ok=True)
    cfg.write_text(content)
    return cfg


def one_active(folder, db, available):
    """One visible active run holding 1 GiB (A = 1 GiB, R = 3 GiB, S = 8 GiB): projected = 1 + 8 = 9 GiB."""
    change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
    steps(db, [('active-1', 'review', 'fixing', 4100)])
    facts(folder, available=available, runs=[('repo', 'active-1', GIB)])


def scenario(name):
    def wrap(body):
        print('\n=== %s ===' % name, flush=True)
        try:
            body()
            results[name] = 'pass'
        except Exception as exc:  # noqa: BLE001
            traceback.print_exc()
            results[name] = 'FAIL: %s: %s' % (type(exc).__name__, str(exc)[:600])
        print('--- result: %s' % results[name], flush=True)
        return body
    return wrap


def group_reserve():
    @scenario('S1 slack reserve holds a fresh other start; merge-train, machinery, vernant-build admit in the same state; other admits at the exact boundary')
    def _():
        folder, db, env = case('s1', measured=True, available=16 * GIB - 16384)
        reserve_file(folder / 'fmhome', 'slack\n')
        one_active(folder, db, 16 * GIB - 16384)
        other = start(env, folder, 'other', 'other', folder / 'other.m')
        pending(folder, 1)
        wait_for(lambda: 'waiting: ' in text(folder, 'other') and 'class_reserve=%d' % (8 * GIB) in text(folder, 'other'),
                 'other waits on slack reserve', child=other)
        show('other', folder, 'other', 'class_reserve=')
        assert not (folder / 'other.m').exists()
        for hi in ('merge-train', 'machinery', 'vernant-build'):
            finish(start(env, folder, hi, hi, folder / (hi + '.m')))
            line = show(hi, folder, hi, 'admitted: ')
            assert (folder / (hi + '.m')).exists() and 'class_reserve=' not in text(folder, hi), hi
            assert 'priority=' + hi in line
        assert other.poll() is None and not (folder / 'other.m').exists(), 'other must still wait'
        facts(folder, available=16 * GIB, runs=[('repo', 'active-1', GIB)])
        finish(other)
        show('other, one page more memory', folder, 'other', 'admitted: ')
        assert (folder / 'other.m').exists()

    @scenario('S2 control: with the file absent, and with 0, a fresh other start admits in the same tight state')
    def _():
        for label, content in (('absent', None), ('zero', '0\n')):
            folder, db, env = case('s2-' + label, measured=True, available=16 * GIB - 16384)
            if content is not None:
                reserve_file(folder / 'fmhome', content)
            one_active(folder, db, 16 * GIB - 16384)
            finish(start(env, folder, 'ctrl', 'other', folder / 'ctrl.m'))
            show(label, folder, 'ctrl', 'admitted: ')
            assert (folder / 'ctrl.m').exists() and 'class_reserve=' not in text(folder, 'ctrl'), label

    @scenario('S3 fixed 4 GiB reserve holds other; an idle host still admits one other start (one-start minimum)')
    def _():
        folder, db, env = case('s3', measured=True, available=11 * GIB)
        reserve_file(folder / 'fmhome', '4\n')
        finish(start(env, folder, 'idle', 'other', folder / 'idle.m'))
        show('idle host', folder, 'idle', 'admitted: ')
        assert (folder / 'idle.m').exists()
        one_active(folder, db, 11 * GIB)
        held = start(env, folder, 'held', 'other', folder / 'held.m')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (4 * GIB) in text(folder, 'held'), '4 GiB reserve holds other', child=held)
        show('one active run, 11 GiB', folder, 'held', 'class_reserve=')
        assert not (folder / 'held.m').exists()
        facts(folder, available=12 * GIB, runs=[('repo', 'active-1', GIB)])
        finish(held)
        show('12 GiB', folder, 'held', 'admitted: ')
        assert (folder / 'held.m').exists()

    @scenario('S4 count fallback: other is capped one slot below the limit; machinery takes the reserved slot')
    def _():
        folder, db, env = case('s4', cores=6, running=1)
        reserve_file(folder / 'fmhome', 'slack\n')
        other = start(env, folder, 'other', 'other', folder / 'other.m')
        pending(folder, 1)
        wait_for(lambda: 'waiting: counted=1 limit=1 basis=fallback' in text(folder, 'other')
                 and 'class_reserve=1' in text(folder, 'other'), 'fallback reserves one slot', child=other)
        show('other', folder, 'other', 'basis=fallback')
        finish(start(env, folder, 'hi', 'machinery', folder / 'hi.m'))
        show('machinery', folder, 'hi', 'admitted: ')
        assert (folder / 'hi.m').exists() and not (folder / 'other.m').exists()
        stop(other)

    @scenario('S5 adversarial: before activation the base rule admits, but never past the reserve')
    def _():
        folder, db, env = case('s5', measured=True, available=20 * GIB, activated=False)
        reserve_file(folder / 'fmhome', 'slack\n')
        for run in ('a', 'b'):
            change(db, "INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
        facts(folder, available=20 * GIB, runs=[('repo', 'a', 4 * GIB), ('repo', 'b', 4 * GIB)])
        other = start(env, folder, 'other', 'other', folder / 'other.m')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (8 * GIB) in text(folder, 'other'), 'interim base rule holds', child=other)
        line = show('other', folder, 'other', 'class_reserve=')
        assert 'waiting: ' in line and 'base_need=%d base_budget=%d ' % (17 * GIB, 26 * GIB) in line, line
        finish(start(env, folder, 'hi', 'machinery', folder / 'hi.m'))
        show('machinery', folder, 'hi', 'admitted: ')
        assert (folder / 'hi.m').exists() and not (folder / 'other.m').exists()
        stop(other)


def group_gate():
    @scenario('S6 a launch-gate CI resumption that arrives later runs ahead of a reserve-held fresh other start and is exempt from the reserve')
    def _():
        assert KERNEL_FACTS, 'this host has no macOS kernel process facts'
        folder, db, env = case('s6', measured=True, available=16 * GIB - 16384)
        reserve_file(folder / 'fmhome', 'slack\n')
        wt = folder / 'wt-ci'
        wt.mkdir()
        change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
        change(db, "INSERT INTO runs (id, status, repo_id, worktree_dir) VALUES ('ci-resume', 'running', 'repo', ?)", (str(wt),))
        steps(db, [('active-1', 'review', 'fixing', 4100), ('ci-resume', 'ci', 'running', None)])
        prove(folder, db, 'ci-resume')
        facts(folder, available=16 * GIB - 16384, runs=[('repo', 'active-1', GIB)])
        other = start(env, folder, 'other', 'other', folder / 'other.m')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (8 * GIB) in text(folder, 'other'), 'other held first', child=other)
        show('other, queued first', folder, 'other', 'class_reserve=')
        finish(launch_in(cli + ['launch-gate', '--', 'touch', str(folder / 'gate.m')], env, folder / 'gate', wt))
        line = show('launch-gate, queued later', folder, 'gate', 'launch-gate admitted: ')
        for other_line in sorted(set(text(folder, 'gate').splitlines())):
            if 'launch-gate admitted: ' not in other_line:
                print('    [launch-gate stderr] %s' % other_line[:600], flush=True)
        assert 'behind a higher-priority or earlier start' not in text(folder, 'gate'), 'the gate must not queue behind the fresh start'
        assert (folder / 'gate.m').exists() and not (folder / 'other.m').exists()
        assert line and 'class_reserve=' not in line, line
        assert other.poll() is None, 'the fresh other start must still wait'
        stop(other)


def group_gate_linux():
    @scenario('S6-linux without macOS kernel process facts, a later launch-gate CI resumption is still decided ahead of the reserve-held fresh other start (it reaches its documented exit 75 refusal; the other start keeps waiting)')
    def _():
        assert not KERNEL_FACTS, 'this group is for hosts without macOS kernel process facts'
        folder, db, env = case('s6l', measured=True, available=16 * GIB - 16384)
        reserve_file(folder / 'fmhome', 'slack\n')
        wt = folder / 'wt-ci'
        wt.mkdir()
        change(db, "INSERT INTO runs (id, status, repo_id) VALUES ('active-1', 'running', 'repo')")
        change(db, "INSERT INTO runs (id, status, repo_id, worktree_dir) VALUES ('ci-resume', 'running', 'repo', ?)", (str(wt),))
        steps(db, [('active-1', 'review', 'fixing', 4100), ('ci-resume', 'ci', 'running', None)])
        prove(folder, db, 'ci-resume')
        facts(folder, available=16 * GIB - 16384, runs=[('repo', 'active-1', GIB)])
        other = start(env, folder, 'other', 'other', folder / 'other.m')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=%d' % (8 * GIB) in text(folder, 'other'), 'other held first', child=other)
        show('other, queued first', folder, 'other', 'class_reserve=')
        gate = launch_in(cli + ['launch-gate', '--', 'touch', str(folder / 'gate.m')], env, folder / 'gate', wt)
        code = fx.wait_exit(gate, 'the gate to be decided')
        print('    [launch-gate, queued later] exit=%d' % code, flush=True)
        for line in sorted(set(text(folder, 'gate').splitlines())):
            print('    [launch-gate stderr] %s' % line[:900], flush=True)
        assert code == 75 and not (folder / 'gate.m').exists(), code
        # Exit 75 alone does not show the order: a gate held behind the fresh start also ends with 75 (hold bound reached).
        # The refusal must be the one that follows admission, and the gate must never have queued behind the fresh start.
        assert 'launch-gate refused: process facts unreadable' in text(folder, 'gate'), 'the gate was not admitted first'
        assert 'behind a higher-priority or earlier start' not in text(folder, 'gate'), 'the gate queued behind the fresh start'
        assert 'hold bound reached' not in text(folder, 'gate')
        assert 'class_reserve=' not in text(folder, 'gate')
        assert other.poll() is None and not (folder / 'other.m').exists(), 'the fresh other start must still wait'
        stop(other)


BIND = 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n'


def shell_root(home):
    """What the records' writer (bin/fm-secondmate-parent-lib.sh fm_firstmate_root_home) says for HOME."""
    done = subprocess.run(['bash', '-c', '. "$1" && fm_firstmate_root_home "$2"', 'bash',
                           str(repo / 'bin/fm-secondmate-parent-lib.sh'), str(home)],
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
    return done.returncode, done.stdout.strip()


def group_walk():
    @scenario('S7a a secondmate home two bindings below the root reads the root home reserve (4 GiB), not its own (slack = 8 GiB)')
    def _():
        folder, db, env = case('s7a', measured=True, available=11 * GIB)
        (folder / 'fmhome').rename(folder / 'rootfm')
        for name, parent in (('midfm', 'rootfm'), ('childfm', 'midfm')):
            (folder / name).mkdir()
            (folder / name / '.fm-secondmate-parent').write_text(BIND % (folder / parent))
        reserve_file(folder / 'rootfm', '4\n')
        reserve_file(folder / 'childfm', 'slack\n')
        env['FM_HOME'] = str(folder / 'childfm')
        one_active(folder, db, 11 * GIB)
        held = start(env, folder, 'held', 'other', folder / 'held.m')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=' in text(folder, 'held'), 'reserve applied', child=held)
        line = show('FM_HOME=childfm', folder, 'held', 'class_reserve=')
        assert 'class_reserve=%d' % (4 * GIB) in line and 'waiting: ' in line, line
        code, shell = shell_root(folder / 'childfm')
        print('    [shell fm_firstmate_root_home] exit=%d %s' % (code, shell.replace(str(folder), '<case>')), flush=True)
        assert code == 0 and os.path.realpath(shell) == os.path.realpath(folder / 'rootfm')
        stop(held)

    @scenario('S7b a remote-route binding ends the walk at the child home, which then owns the reserve')
    def _():
        folder, db, env = case('s7b', measured=True, available=11 * GIB)
        (folder / 'fmhome/.fm-secondmate-parent').write_text('schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=far-host\n')
        reserve_file(folder / 'fmhome', '4\n')
        one_active(folder, db, 11 * GIB)
        held = start(env, folder, 'held', 'other', folder / 'held.m')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=' in text(folder, 'held') or 'unknown: ' in text(folder, 'held'), 'a decision', child=held)
        line = show('route=remote', folder, 'held', 'waiting: ')
        assert 'class_reserve=%d' % (4 * GIB) in line, line
        stop(held)

    @scenario('S7c adversarial: a garbage binding, a binding loop, a missing parent and a linked binding each hold every start and name the reserve file')
    def _():
        for label in ('garbage', 'loop', 'missing-parent', 'linked-binding'):
            folder, db, env = case('s7c-' + label, measured=True, available=40 * GIB)
            home = folder / 'fmhome'
            if label == 'garbage':
                (home / '.fm-secondmate-parent').write_text('garbage\n')
            elif label == 'loop':
                (folder / 'otherfm').mkdir()
                (home / '.fm-secondmate-parent').write_text(BIND % (folder / 'otherfm'))
                (folder / 'otherfm/.fm-secondmate-parent').write_text(BIND % home)
            elif label == 'missing-parent':
                (home / '.fm-secondmate-parent').write_text(BIND % (folder / 'nowhere'))
            else:
                (folder / 'real-binding').write_text('schema=fm-secondmate-parent.v1\nroute=remote\n')
                (home / '.fm-secondmate-parent').symlink_to(folder / 'real-binding')
            child = start(env, folder, 'held', 'machinery', folder / 'held.m')
            pending(folder, 1)
            needle = 'class reserve config <root home>/config/pipeline-class-reserve unreadable: root home unresolved'
            wait_for(lambda: 'unknown: ' in text(folder, 'held') and needle in text(folder, 'held'), label + ' holds', child=child)
            line = show(label, folder, 'held', 'unknown: ')
            print('    [%s] ...%s' % (label, line[line.find('root home unresolved'):][:300].replace(str(folder), '<case>')), flush=True)
            code, shell = shell_root(home)
            print('    [%s shell fm_firstmate_root_home] exit=%d' % (label, code), flush=True)
            assert code != 0, 'the shell walk must also refuse ' + label
            time.sleep(1)
            assert child.poll() is None and not (folder / 'held.m').exists(), label
            stop(child)


def group_nonregular():
    @scenario('S8 adversarial: a FIFO with no writer at the reserve path does not block the start lock; the head start reports it, a second start still reads the queue, and both run once it is removed')
    def _():
        folder, db, env = case('s8', measured=True, available=40 * GIB)
        cfg = folder / 'fmhome/config/pipeline-class-reserve'
        cfg.parent.mkdir(parents=True)
        os.mkfifo(cfg)
        began = time.monotonic()
        first = start(env, folder, 'first', 'machinery', folder / 'first.m')
        second = start(env, folder, 'second', 'other', folder / 'second.m')
        wait_for(lambda: 'unknown: class reserve config' in text(folder, 'first'), 'first reports the FIFO', child=first)
        line = show('first, head of the queue', folder, 'first', 'unknown: class reserve config')
        assert 'pipeline-class-reserve' in line
        # Only the head of the queue decides. The second start must still take the start lock to see its place.
        wait_for(lambda: 'behind a higher-priority or earlier start' in text(folder, 'second'), 'second sees the queue', child=second)
        show('second, behind the first', folder, 'second', 'behind a higher-priority or earlier start')
        print('    both starts reported %.1f s after launch; neither is stuck on the FIFO' % (time.monotonic() - began), flush=True)
        repeats = text(folder, 'first').count('unknown: class reserve config')
        time.sleep(5)
        assert first.poll() is None and second.poll() is None
        assert not (folder / 'first.m').exists() and not (folder / 'second.m').exists()
        cfg.unlink()
        finish(first)
        finish(second)
        show('first, FIFO removed', folder, 'first', 'admitted: ')
        show('second, FIFO removed', folder, 'second', 'admitted: ')
        assert (folder / 'first.m').exists() and (folder / 'second.m').exists()

    @scenario('S9 adversarial: every other bad reserve file holds the start and names the file')
    def _():
        for label, content in (('bogus-text', 'bogus\n'), ('leading-zero', '04\n'), ('negative', '-2\n'), ('seven-digits', '1000000\n'),
                               ('two-lines', '2\n3\n'), ('empty', ''), ('oversize', 'slack' + ' ' * 4096 + '\n'),
                               ('fifo-behind-link', None), ('directory', None), ('dangling-link', None),
                               ('dangling-config-dir', None), ('mode-000', 'slack\n')):
            folder, db, env = case('s9-' + label, measured=True, available=40 * GIB)
            cfg = folder / 'fmhome/config/pipeline-class-reserve'
            if label == 'dangling-config-dir':
                cfg.parent.symlink_to(folder / 'missing-config')
            else:
                cfg.parent.mkdir(parents=True)
            if label == 'fifo-behind-link':
                os.mkfifo(folder / 'reserve-fifo')
                cfg.symlink_to(folder / 'reserve-fifo')
            elif label == 'directory':
                cfg.mkdir()
            elif label == 'dangling-link':
                cfg.symlink_to(folder / 'missing-reserve')
            elif content is not None:
                cfg.write_text(content)
            if label == 'mode-000':
                cfg.chmod(0)
            child = start(env, folder, 'held', 'machinery', folder / 'held.m')
            try:
                wait_for(lambda: 'unknown: class reserve config' in text(folder, 'held'), label + ' holds', child=child)
                line = show(label, folder, 'held', 'unknown: class reserve config')
                print('    [%s] ...%s' % (label, line[line.find('pipeline-class-reserve'):][:200]), flush=True)
                assert 'pipeline-class-reserve' in line and not (folder / 'held.m').exists(), label
                stop(child)
            finally:
                if label == 'mode-000':
                    cfg.chmod(0o600)

    @scenario('S10 a link to a regular reserve file is followed and its value (4 GiB) is applied')
    def _():
        folder, db, env = case('s10', measured=True, available=11 * GIB)
        cfg = folder / 'fmhome/config/pipeline-class-reserve'
        cfg.parent.mkdir(parents=True)
        (folder / 'real-reserve').write_text('4\n')
        cfg.symlink_to(folder / 'real-reserve')
        one_active(folder, db, 11 * GIB)
        held = start(env, folder, 'held', 'other', folder / 'held.m')
        pending(folder, 1)
        wait_for(lambda: 'class_reserve=' in text(folder, 'held') or 'unknown: ' in text(folder, 'held'), 'a decision', child=held)
        line = show('linked file', folder, 'held', 'waiting: ')
        assert 'class_reserve=%d' % (4 * GIB) in line and 'unknown: ' not in text(folder, 'held'), line
        finish(start(env, folder, 'hi', 'vernant-build', folder / 'hi.m'))
        show('vernant-build', folder, 'hi', 'admitted: ')
        assert (folder / 'hi.m').exists() and not (folder / 'held.m').exists()
        stop(held)


try:
    dict(reserve=group_reserve, gate=group_gate, gate_linux=group_gate_linux, walk=group_walk, nonregular=group_nonregular)[group]()
finally:
    cleanup()
print('\nSUMMARY (%s)' % group, flush=True)
for name, outcome in results.items():
    print('  %s -> %s' % (outcome.split(':')[0], name), flush=True)
sys.exit(0 if results and all(value == 'pass' for value in results.values()) else 1)
