#!/usr/bin/env python3
"""Drive the real bin/fm-cpu-pass.sh pipeline-start in a disposable sandbox.

Sandbox: HOME (so ~/.no-mistakes/state.sqlite is a fixture run database), FM_HOME (root home with
calibration and readings records), FM_CPU_POOL_DIR, and FM_MEMORY_FIXTURE_DIR (fm-mem-guard's own
native-facts fixture boundary). No test proxy: the shipped shell wrapper and engine run as-is.
Usage: live.py CHECKOUT LABEL OUTFILE
"""
import json, os, signal, socket, sqlite3, subprocess, sys, tempfile, time
from pathlib import Path

checkout, label, outfile = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
GIB = 2 ** 30
work = Path(tempfile.mkdtemp(prefix='fmlive-' + label + '-', dir='/tmp/fmrun'))
pybin = work / 'pybin'; pybin.mkdir()
(pybin / 'python3').symlink_to(sys.executable)
out = open(outfile, 'w')


def say(text=''):
    out.write(text + '\n'); out.flush()


def world(name, available, active, ci=(), pressure=1, activated=True):
    w = work / name
    (w / 'home/.no-mistakes').mkdir(parents=True)
    (w / 'fmhome/state').mkdir(parents=True)
    (w / 'pool').mkdir()
    (w / 'native').mkdir()
    if activated:
        (w / 'pool/gate-activation.json').write_text(json.dumps(dict(activated_at=int(time.time()) - 10, gate_sha256='0' * 64)))
    db = w / 'home/.no-mistakes/state.sqlite'
    with sqlite3.connect(db) as c:
        c.execute("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)), launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        c.execute('CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL, step_order INTEGER NOT NULL, status TEXT NOT NULL, agent_pid INTEGER, round_started_at INTEGER)')
        c.execute('CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)')
        c.execute("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
        for i, (run, _) in enumerate(active):
            c.execute("INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
            c.execute("INSERT INTO step_results VALUES (?, ?, 'review', 1, 'fixing', NULL, NULL)", (run + '-s', run))
        for run in ci:
            c.execute("INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
            c.execute("INSERT INTO step_results VALUES (?, ?, 'ci', 1, 'running', NULL, NULL)", (run + '-s', run))
            # Every earlier launch of the CI waiter is shown ended (its own session key and an ended attempt record).
            c.execute("INSERT INTO agent_invocations VALUES (?, ?, 'ci', 'ci', 1, 2, 1, 'proof', ?, 'claude')", ('proof-' + run, run, 'proof-' + run))
            (w / 'pool' / ('attempt-proof-%s.json' % run)).write_text(json.dumps(dict(
                id='proof-' + run, run=run, repo='repo', step='ci', reserves=True, t0_us=1, root=[1, 0], gate=None,
                watcher=None, coalition=None, session_key='proof-' + run, members=[], ended_us=1)))
    host = socket.gethostname()
    # Calibration: 13 recorded runs; nearest-rank p75 (10th) = 5.77 GiB = R, max = 13.39 GiB = S.
    peaks = [0.5, 0.6, 0.7, 0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 5.77, 6.0, 7.0, 13.39]
    runs = {'no-mistakes:repo/cal-%d' % i: dict(peak_bytes=int(p * GIB), samples=2, incomplete_samples=0,
                                                 first_seen='x', last_seen='x', max_gap_seconds=0) for i, p in enumerate(peaks)}
    (w / 'fmhome/state/.memory-calibration.json').write_text(json.dumps(dict(
        schema='fm-memory-calibration.v1', host=host, total_bytes=128 * GIB, runs=runs, pressured=None)))
    # Readings: the 2026-11-03 14:14Z shape, 12 runs holding 20.1 GiB together.
    recorded = [21299200, 118226944, 491290624, 545144832, 574226432, 652591104, 673792000, 1083260928,
                1926561792, 3074097152, 5121441792, 7301611520]
    reading = dict(host=host, total_bytes=128 * GIB, errors=[], runs={'no-mistakes:r/%d' % i: dict(rss_bytes=v) for i, v in enumerate(recorded)})
    (w / 'fmhome/state/memory-readings.jsonl').write_text(json.dumps(reading) + '\n')
    facts(w, available, active, pressure)
    env = dict(os.environ, HOME=str(w / 'home'), FM_HOME=str(w / 'fmhome'), FM_CPU_POOL_DIR=str(w / 'pool'),
               FM_MEMORY_FIXTURE_DIR=str(w / 'native'), FM_DURATION_FILE='off',
               PATH=str(pybin) + os.pathsep + str(checkout / 'tests/assets/fake-bin') + os.pathsep + os.environ['PATH'])
    for key in ('FM_CPU_PASS_HELD', 'FM_CPU_PASS_TOKENS', 'NO_MISTAKES_GATE'):
        env.pop(key, None)
    return w, db, env


def facts(w, available, active, pressure):
    n = w / 'native'
    (n / 'sysctl').write_text('%d\n%d\ntotal = 3072.00M used = 1565.88M free = 1506.12M\n' % (128 * GIB, pressure))
    (n / 'vm_stat').write_text('Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free: 1000.\n'
                               'Pages speculative: 100.\nAnonymous pages: 1048576.\nFile-backed pages: %d.\n'
                               'Pages purgeable: 100.\nPages occupied by compressor: 32768.\n' % (available // 16384 - 1100))
    rows = [dict(pid=101, ppid=1, comm='daemon', started='s101', rss_bytes=GIB, fleet=False, run=None)]
    for i, (run, rss) in enumerate(active):
        rows.append(dict(pid=200 + i, ppid=1, comm='node', started='s%d' % i, rss_bytes=rss, fleet=True, run='no-mistakes:repo/' + run))
    (n / 'processes.json').write_text(json.dumps(rows))


def start(env, w, cmd, name, priority=None):
    pre = ['bash', str(checkout / 'bin/fm-cpu-pass.sh'), 'pipeline-start']
    if priority:
        pre += ['--priority', priority]
    err = open(w / (name + '.stderr'), 'w')
    p = subprocess.Popen(pre + ['--'] + cmd, env=env, stdout=err, stderr=err, start_new_session=True, cwd=str(w))
    return p


def settle(p, w, name, secs):
    try:
        rc = p.wait(secs)
    except subprocess.TimeoutExpired:
        rc = None
    return rc


def report(w, name, rc, extra=''):
    text = (w / (name + '.stderr')).read_text()
    say('--- %s: exit=%s %s' % (name, 'still-waiting' if rc is None else rc, extra))
    for line in text.splitlines():
        say('  ' + line)


def stop(p):
    with __import__('contextlib').suppress(ProcessLookupError):
        os.killpg(p.pid, signal.SIGTERM)
    return p.wait(10)


# Route scenarios: the fit fails (12 runs, 8 GiB available, pressure 1), so a fresh start must wait in the queue
# while a reattachment must run at once. A stand-in no-mistakes client records each call it receives.
fake_dir = work / 'fakebin'; fake_dir.mkdir()
fake = fake_dir / 'no-mistakes'
fake.write_text('#!/bin/sh\necho "client argv: $*" >> "$CALLS"\nexit 0\n'); fake.chmod(0o755)
recorded = [21299200, 118226944, 491290624, 545144832, 574226432, 652591104, 673792000, 1083260928,
            1926561792, 3074097152, 5121441792, 7301611520]
shape = [('run-%02d' % i, v) for i, v in enumerate(recorded)]
say('checkout=%s' % checkout)
cases = [
    ('dur-fresh-intent', ['python3', str(checkout / 'bin/fm-duration.py'), 'run', '--pipeline-priority', 'machinery', 'no-mistakes.run', '--', 'no-mistakes', 'axi', 'run', '--intent', 'x'], 'wait'),
    ('dur-fresh-intent-file-eq', ['python3', str(checkout / 'bin/fm-duration.py'), 'run', 'k', '--', 'no-mistakes', 'axi', 'run', '--intent-file=/dev/null'], 'wait'),
    ('dur-fresh-abs-path', ['python3', str(checkout / 'bin/fm-duration.py'), 'run', 'k', '--', str(fake), 'axi', 'run', '--intent', '-'], 'wait'),
    ('dur-rerun', ['python3', str(checkout / 'bin/fm-duration.py'), 'run', 'k', '--', 'no-mistakes', 'rerun'], 'wait'),
    ('dur-shell-wrapped', ['python3', str(checkout / 'bin/fm-duration.py'), 'run', 'k', '--', 'sh', '-c', 'cd . && no-mistakes axi run --intent wrapped'], 'wait'),
    ('dur-reattach-wait', ['python3', str(checkout / 'bin/fm-duration.py'), 'run', 'k', '--', 'no-mistakes', 'axi', 'run', '--wait'], 'run'),
    ('dur-respond', ['python3', str(checkout / 'bin/fm-duration.py'), 'run', 'k', '--', 'no-mistakes', 'axi', 'respond', '--action', 'approve'], 'run'),
    ('dur-status', ['python3', str(checkout / 'bin/fm-duration.py'), 'run', 'k', '--', 'no-mistakes', 'axi', 'status'], 'run'),
    ('memguard-fresh', ['bash', str(checkout / 'bin/fm-mem-guard.sh'), 'run', '--', 'no-mistakes', 'axi', 'run', '--intent', 'x'], 'wait'),
    ('memguard-reattach', ['bash', str(checkout / 'bin/fm-mem-guard.sh'), 'run', '--', 'no-mistakes', 'axi', 'run'], 'run'),
    ('memguard-other', ['bash', str(checkout / 'bin/fm-mem-guard.sh'), 'run', '--', 'sh', '-c', 'echo other-command > "$CALLS"'], 'run'),
]
for name, cmd, expect in cases:
    w, db, env = world(name, 8 * GIB, shape)
    env['PATH'] = str(fake_dir) + os.pathsep + env['PATH']
    env['CALLS'] = str(w / 'calls')
    err = open(w / 'err', 'w')
    p = subprocess.Popen(cmd, env=env, stdout=err, stderr=err, start_new_session=True, cwd=str(w), stdin=subprocess.DEVNULL)
    try:
        rc = p.wait(8)
    except subprocess.TimeoutExpired:
        rc = None
    calls = (w / 'calls').read_text().strip() if (w / 'calls').exists() else ''
    waiters = sorted(x.name for x in (w / 'pool').glob('pipeline-waiter-*'))
    verdict = ('PASS' if (expect == 'wait' and rc is None and not calls) or (expect == 'run' and rc == 0 and calls) else 'FAIL')
    say('--- %s [%s] expect=%s exit=%s client_called=%r waiter_files=%s' % (name, verdict, expect, 'still-waiting' if rc is None else rc, calls, waiters))
    for line in (w / 'err').read_text().splitlines():
        say('  ' + line[:330])
    if rc is None:
        # Now the fit passes: the same queued start is admitted by itself and its client runs.
        facts(w, 60 * GIB, shape, 1)
        try:
            rc = p.wait(20)
        except subprocess.TimeoutExpired:
            rc = None
            os.killpg(p.pid, signal.SIGTERM); p.wait(10)
        calls = (w / 'calls').read_text().strip() if (w / 'calls').exists() else ''
        say('    after memory freed: exit=%s client_called=%r' % (rc, calls))
out.close()
