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


say('checkout=%s label=%s' % (checkout, label))
say('git=%s' % subprocess.run(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], capture_output=True, text=True).stdout.strip() if (checkout / '.git').exists() else 'git=archive of base 51bb88aec')
live = [('test-fixing', int(0.70 * GIB)), ('review-a', int(0.43 * GIB)), ('lint', int(2.22 * GIB)),
        ('review-b', int(0.13 * GIB)), ('pr', int(0.13 * GIB)), ('test', int(0.43 * GIB)), ('review-c', int(0.73 * GIB))]
ci = ['ci-361', 'ci-367', 'ci-369', 'ci-3609']

# P1(a): 11 counted, 4 CI waiters with no agent and 0 RSS, 32.82 GiB available, pressure 1.
w, db, env = world('p1a', int(32.82 * GIB) // 16384 * 16384, live, ci)
p = start(env, w, ['sh', '-c', 'exit 3'], 'p1a', 'machinery')
report(w, 'p1a', settle(p, w, 'p1a', 20), '(expect head: admitted at first poll, COMMAND exit 3 passed through)')
if p.poll() is None: stop(p)

# P1(b): 12 counted runs holding 20.1 GiB together, 25.27 GiB available.
recorded = [21299200, 118226944, 491290624, 545144832, 574226432, 652591104, 673792000, 1083260928,
            1926561792, 3074097152, 5121441792, 7301611520]
shape = [('run-%02d' % i, v) for i, v in enumerate(recorded)]
w, db, env = world('p1b', 27132805120 // 16384 * 16384, shape)
marker = w / 'p1b.marker'
p = start(env, w, ['touch', str(marker)], 'p1b')
rc = settle(p, w, 'p1b', 20)
report(w, 'p1b', rc, 'marker_exists=%s (expect head: admitted)' % marker.exists())
if p.poll() is None: stop(p)

# P1(c): same as (b) with available lowered to 8 GiB: the fit fails, the start waits and names inputs.
w, db, env = world('p1c', 8 * GIB, shape)
marker = w / 'p1c.marker'
p = start(env, w, ['touch', str(marker)], 'p1c')
rc = settle(p, w, 'p1c', 6)
report(w, 'p1c', rc, 'marker_exists=%s (expect: waiting, COMMAND not run)' % marker.exists())
if p.poll() is None:
    # Raise available memory: the same waiter is admitted by itself, no signal or human act.
    facts(w, 40 * GIB, shape, 1)
    rc = settle(p, w, 'p1c', 20)
    report(w, 'p1c', rc, 'after available raised to 40 GiB: marker_exists=%s (expect: admitted by itself)' % marker.exists())
    if p.poll() is None: stop(p)

# P4(a): native pressure 2 holds even with ample memory; turning pressure back to 1 admits by itself.
w, db, env = world('p4-pressure', 60 * GIB, live[:2], pressure=2)
marker = w / 'p4.marker'
p = start(env, w, ['touch', str(marker)], 'p4-pressure')
rc = settle(p, w, 'p4-pressure', 6)
report(w, 'p4-pressure', rc, 'marker_exists=%s (expect: held at pressure 2)' % marker.exists())
if p.poll() is None:
    facts(w, 60 * GIB, live[:2], 1)
    t0 = time.time()
    rc = settle(p, w, 'p4-pressure', 20)
    report(w, 'p4-pressure', rc, 'after pressure 1: admitted in %.1fs marker_exists=%s' % (time.time() - t0, marker.exists()))
    if p.poll() is None: stop(p)

# P5(a): class order. Hold all starts at pressure 2, queue other, vernant-build, machinery, merge-train, then release.
w, db, env = world('p5-order', 60 * GIB, [], pressure=2)
procs = []
for cls in ('other', 'vernant-build', 'machinery', 'merge-train'):
    procs.append((cls, start(env, w, ['sh', '-c', 'date +%%s.%%N >/dev/null; python3 -c "import time;print(time.time())" > %s/%s.at; sleep 1' % (w, cls)], 'order-' + cls, cls)))
    time.sleep(1.0)
time.sleep(2)
facts(w, 60 * GIB, [], 1)
for cls, p in procs:
    rc = settle(p, w, 'order-' + cls, 30)
order = sorted(((float((w / (cls + '.at')).read_text()), cls) for cls, _ in procs if (w / (cls + '.at')).exists()))
say('--- p5-order: admission order = %s (expect merge-train, machinery, vernant-build, other)' % [c for _, c in order])
for cls, p in procs:
    if p.poll() is None: stop(p)
    report(w, 'order-' + cls, p.returncode)

# P5(e): an unreadable run database refuses with 125.
w, db, env = world('p5-nodb', 40 * GIB, [])
db.unlink()
p = start(env, w, ['touch', str(w / 'nodb.marker')], 'p5-nodb')
report(w, 'p5-nodb', settle(p, w, 'p5-nodb', 20), 'marker_exists=%s (expect 125, not run)' % (w / 'nodb.marker').exists())
out.close()
