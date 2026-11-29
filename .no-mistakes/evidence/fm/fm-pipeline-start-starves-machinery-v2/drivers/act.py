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


# Activation: the record is the opt-in deployment step, so at merge no record exists.
live = [('test-fixing', int(0.70 * GIB)), ('review-a', int(0.43 * GIB)), ('lint', int(2.22 * GIB)),
        ('review-b', int(0.13 * GIB)), ('pr', int(0.13 * GIB)), ('test', int(0.43 * GIB)), ('review-c', int(0.73 * GIB))]
ci = ['ci-361', 'ci-367', 'ci-369', 'ci-3609']
say('checkout=%s' % checkout)

# A1: no activation record, P1(a) world.
w, db, env = world('a1-noact-p1a', int(32.82 * GIB) // 16384 * 16384, live, ci, activated=False)
p = start(env, w, ['sh', '-c', 'exit 3'], 'a1', 'machinery')
rc = settle(p, w, 'a1', 8); report(w, 'a1', rc, '(no activation record, P1(a) world)')
if p.poll() is None: stop(p)

# A2: no activation record, a world the base rule admits: 2 active runs, 60 GiB available.
w, db, env = world('a2-noact-baseok', 60 * GIB, live[:2], activated=False)
m = w / 'a2.marker'
p = start(env, w, ['touch', str(m)], 'a2')
rc = settle(p, w, 'a2', 15); report(w, 'a2', rc, 'marker=%s (base admits this world; head must admit too)' % m.exists())
if p.poll() is None: stop(p)

# A3: real activate, a refused second activate, then P1(a) with runs created after activation.
w, db, env = world('a3-activate', int(32.82 * GIB) // 16384 * 16384, [], [], activated=False)
gatefile = w / 'claude-teamclaude.copy'; gatefile.write_text('#!/bin/sh\nexec fm-cpu-pass.sh launch-gate -- claude "$@"\n')
r = subprocess.run(['bash', str(checkout / 'bin/fm-cpu-pass.sh'), 'activate', '--gate', str(gatefile)], env=env, capture_output=True, text=True)
say('--- a3 activate: exit=%d stdout=%s stderr=%s' % (r.returncode, r.stdout.strip(), r.stderr.strip()))
r = subprocess.run(['bash', str(checkout / 'bin/fm-cpu-pass.sh'), 'activate', '--gate', str(gatefile)], env=env, capture_output=True, text=True)
say('--- a3 second activate: exit=%d stdout=%s stderr=%s' % (r.returncode, r.stdout.strip(), r.stderr.strip()))
time.sleep(2)
with sqlite3.connect(db) as c:
    for run, _ in live:
        c.execute("INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
        c.execute("INSERT INTO step_results VALUES (?, ?, 'review', 1, 'fixing', NULL, NULL)", (run + '-s', run))
    for run in ci:
        c.execute("INSERT INTO runs (id, status, repo_id) VALUES (?, 'running', 'repo')", (run,))
        c.execute("INSERT INTO step_results VALUES (?, ?, 'ci', 1, 'running', NULL, NULL)", (run + '-s', run))
        c.execute("INSERT INTO agent_invocations VALUES (?, ?, 'ci', 'ci', 1, 2, 1, 'proof', ?, 'claude')", ('proof-' + run, run, 'proof-' + run))
        (w / 'pool' / ('attempt-proof-%s.json' % run)).write_text(json.dumps(dict(
            id='proof-' + run, run=run, repo='repo', step='ci', reserves=True, t0_us=1, root=[1, 0], gate=None,
            watcher=None, coalition=None, session_key='proof-' + run, members=[], ended_us=1)))
facts(w, int(32.82 * GIB) // 16384 * 16384, live, 1)
p = start(env, w, ['sh', '-c', 'exit 3'], 'a3', 'machinery')
rc = settle(p, w, 'a3', 15); report(w, 'a3', rc, '(after real activate: P1(a) world)')
if p.poll() is None: stop(p)

# F1-F3 false-release attempts on a world where one full R decides (2 active + 1 subject run, 18 GiB available).
def subject(name, step, pid):
    w, db, env = world(name, 18 * GIB, live[:2])
    with sqlite3.connect(db) as c:
        c.execute("INSERT INTO runs (id, status, repo_id) VALUES ('subj', 'running', 'repo')")
        if step:
            c.execute("INSERT INTO step_results VALUES ('subj-s', 'subj', ?, 1, 'running', ?, NULL)", (step, pid))
        if step == 'ci':
            c.execute("INSERT INTO agent_invocations VALUES ('proof-subj', 'subj', 'ci', 'ci', 1, 2, 1, 'proof', 'proof-subj', 'claude')")
            (w / 'pool/attempt-proof-subj.json').write_text(json.dumps(dict(id='proof-subj', run='subj', repo='repo', step='ci',
                reserves=True, t0_us=1, root=[1, 0], gate=None, watcher=None, coalition=None, session_key='proof-subj', members=[], ended_us=1)))
    p = start(env, w, ['true'], name)
    rc = settle(p, w, name, 6); report(w, name, rc, '')
    if p.poll() is None: stop(p)

holder = subprocess.Popen(['sleep', '60'])
subject('f0-ci-no-agent', 'ci', None)
subject('f1-ci-live-agent-pid', 'ci', holder.pid)
subject('f2-just-registered', None, None)
subject('f3-other-step-invisible', 'review', None)
holder.terminate(); holder.wait()
out.close()
