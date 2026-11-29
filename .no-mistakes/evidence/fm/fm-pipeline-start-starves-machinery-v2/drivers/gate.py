#!/usr/bin/env python3
"""Drive the real bin/fm-cpu-pass.sh launch-gate in a disposable sandbox (HOME, FM_HOME, pool, native facts).

The agent is a stand-in script (the real claude is out of scope); the gate, its database reads, its
kernel process facts, its wake queue writes and its exit handling are the shipped code, unproxied.
Usage: gate.py CHECKOUT OUTFILE
"""
import json, os, signal, socket, sqlite3, subprocess, sys, tempfile, time
from pathlib import Path

checkout, outfile = Path(sys.argv[1]), Path(sys.argv[2])
GIB = 2 ** 30
work = Path(tempfile.mkdtemp(prefix='fmgate-', dir='/tmp/fmrun')).resolve()
pybin = work / 'pybin'; pybin.mkdir()
(pybin / 'python3').symlink_to(sys.executable)
agent = work / 'agent.py'
agent.write_text('''import json, os, sys, time
if os.environ.get("AGENT_PIDFILE"): open(os.environ["AGENT_PIDFILE"], "w").write(str(os.getpid()))
sys.stdout.write(json.dumps(dict(type="system", subtype="init", session_id=os.environ.get("SESSION", "s-" + str(os.getpid())))) + "\\n")
sys.stdout.write("agent argv=%r cwd=%s stdin=%r\\n" % (sys.argv[1:], os.getcwd(), sys.stdin.read()))
sys.stdout.flush()
time.sleep(float(os.environ.get("AGENT_SLEEP", "0")))
sys.exit(int(os.environ.get("AGENT_EXIT", "0")))
''')
out = open(outfile, 'w')


def say(t=''):
    out.write(t + '\n'); out.flush()


def world(name, runs, pressure=1, available=60 * GIB, timeout='240m', ci_ms=(60000,)):
    w = work / name
    (w / 'home/.no-mistakes').mkdir(parents=True)
    (w / 'fmhome/state').mkdir(parents=True)
    (w / 'pool').mkdir()
    (w / 'native').mkdir()
    (w / 'pool/gate-activation.json').write_text(json.dumps(dict(activated_at=int(time.time()) - 10, gate_sha256='0' * 64)))
    (w / 'home/.no-mistakes/config.yaml').write_text('agent: [claude]\nagent_timeout: "%s"\n' % timeout)
    db = w / 'home/.no-mistakes/state.sqlite'
    with sqlite3.connect(db) as c:
        c.execute("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)), launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        c.execute('CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL, step_order INTEGER NOT NULL, status TEXT NOT NULL, agent_pid INTEGER, round_started_at INTEGER)')
        c.execute('CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)')
        c.execute("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
        for i, ms in enumerate(ci_ms):
            c.execute("INSERT INTO agent_invocations VALUES (?, 'old', 'ci', 'ci', 1000, ?, ?, 'ok', NULL, 'claude')", ('i%d' % i, 1000 + ms // 1000, ms))
        for run, step, wt in runs:
            d = w / wt; d.mkdir(exist_ok=True)
            c.execute("INSERT INTO runs (id, status, repo_id, worktree_dir, branch) VALUES (?, 'running', 'repo', ?, ?)", (run, str(d), 'fm/' + run))
            if step:
                c.execute("INSERT INTO step_results VALUES (?, ?, ?, 1, 'running', NULL, ?)", (run + '-s', run, step, int(time.time())))
    host = socket.gethostname()
    peaks = [0.5, 0.6, 0.7, 0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 5.77, 6.0, 7.0, 13.39]
    cal = {'no-mistakes:repo/cal-%d' % i: dict(peak_bytes=int(p * GIB), samples=2, incomplete_samples=0, first_seen='x',
                                                last_seen='x', max_gap_seconds=0) for i, p in enumerate(peaks)}
    (w / 'fmhome/state/.memory-calibration.json').write_text(json.dumps(dict(schema='fm-memory-calibration.v1', host=host,
                                                                               total_bytes=128 * GIB, runs=cal, pressured=None)))
    facts(w, available, pressure)
    env = dict(os.environ, HOME=str(w / 'home'), FM_HOME=str(w / 'fmhome'), FM_CPU_POOL_DIR=str(w / 'pool'),
               FM_MEMORY_FIXTURE_DIR=str(w / 'native'), FM_DURATION_FILE='off',
               PATH=str(pybin) + os.pathsep + str(checkout / 'tests/assets/fake-bin') + os.pathsep + os.environ['PATH'])
    for k in ('FM_CPU_PASS_HELD', 'FM_CPU_PASS_TOKENS', 'NO_MISTAKES_GATE'):
        env.pop(k, None)
    return w, db, env


def facts(w, available, pressure):
    n = w / 'native'
    (n / 'sysctl').write_text('%d\n%d\ntotal = 3072.00M used = 1565.88M free = 1506.12M\n' % (128 * GIB, pressure))
    (n / 'vm_stat').write_text('Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free: 1000.\n'
                               'Pages speculative: 100.\nAnonymous pages: 1048576.\nFile-backed pages: %d.\n'
                               'Pages purgeable: 100.\nPages occupied by compressor: 32768.\n' % (available // 16384 - 1100))
    (n / 'processes.json').write_text(json.dumps([dict(pid=101, ppid=1, comm='daemon', started='s', rss_bytes=GIB, fleet=False, run=None)]))


def gate(w, env, cwd, name, stdin=b'prompt-on-stdin', **extra):
    o = open(w / (name + '.out'), 'w'); e = open(w / (name + '.err'), 'w')
    p = subprocess.Popen(['bash', str(checkout / 'bin/fm-cpu-pass.sh'), 'launch-gate', '--', sys.executable, str(agent), '-p', '--flag'],
                         env=dict(env, **extra), stdin=subprocess.PIPE, stdout=o, stderr=e, cwd=str(cwd), start_new_session=True)
    o.close(); e.close()
    p.stdin.write(stdin); p.stdin.close()
    return p


def show(w, name, rc, note):
    say('--- %s: exit=%s %s' % (name, 'still-holding' if rc is None else rc, note))
    for kind in ('out', 'err'):
        for line in (w / ('%s.%s' % (name, kind))).read_text().splitlines():
            say('  %s| %s' % (kind, line))
    q = w / 'fmhome/state/.wake-queue'
    spills = sorted((w / 'fmhome/state').glob('.wake-spill.*'))
    if q.exists() or spills:
        say('  durable wake record (%s):' % ('.wake-queue' if q.exists() else 'spill'))
        for f in ([q] if q.exists() else []) + spills:
            for line in f.read_text().splitlines():
                if line.strip():
                    say('  wake| ' + line[:400])


def wait(p, secs):
    try:
        return p.wait(secs)
    except subprocess.TimeoutExpired:
        return None


say('checkout=%s head=%s' % (checkout, subprocess.run(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], capture_output=True, text=True).stdout.strip()))

# G1 unmapped worktree.
w, db, env = world('g1', [('x', 'ci', 'wt-x')])
(w / 'elsewhere').mkdir()
p = gate(w, env, w / 'elsewhere', 'g1'); show(w, 'g1', wait(p, 20), '(expect 75 refused: unmapped worktree, agent not started)')

# G2 ambiguous worktree: two runs share one worktree_dir.
w, db, env = world('g2', [('x', 'ci', 'wt-x'), ('y', 'ci', 'wt-x')])
p = gate(w, env, w / 'wt-x', 'g2'); show(w, 'g2', wait(p, 20), '(expect 75 refused: ambiguous worktree)')

# G3 run database unreadable.
w, db, env = world('g3', [('x', 'ci', 'wt-x')])
db.write_bytes(b'not a sqlite database at all' * 100)
p = gate(w, env, w / 'wt-x', 'g3'); show(w, 'g3', wait(p, 20), '(expect 75 refused: run database unreadable)')

# G4 counted run at a non-CI step: passes through at once, stdin, argv and exit code unchanged.
w, db, env = world('g4', [('x', 'review', 'wt-x')])
p = gate(w, env, w / 'wt-x', 'g4', AGENT_EXIT='3'); show(w, 'g4', wait(p, 20), '(expect 3 from agent, no hold)')

# G5 CI fix-round launch on a healthy host: admitted, agent runs as child, exit 0.
w, db, env = world('g5', [('x', 'ci', 'wt-x')])
p = gate(w, env, w / 'wt-x', 'g5'); show(w, 'g5', wait(p, 20), '(expect 0, agent ran after admission)')

# G6 CI fix-round launch at native pressure 2: holds with a durable wake line; pressure 1 admits it by itself.
w, db, env = world('g6', [('x', 'ci', 'wt-x')], pressure=2)
p = gate(w, env, w / 'wt-x', 'g6', AGENT_EXIT='0')
rc = wait(p, 5); show(w, 'g6', rc, '(expect still holding at pressure 2, agent not started)')
if rc is None:
    facts(w, 60 * GIB, 1); t0 = time.time()
    rc = wait(p, 30); show(w, 'g6', rc, 'after pressure 1 (%.1fs): expect admitted, agent ran, exit 0, admit-after-hold wake' % (time.time() - t0))
    if rc is None: os.killpg(p.pid, signal.SIGKILL)

# G7 hold bound zero (agent_timeout 1m, CI p99 2 min): pressure 2 refuses at once with cause and next action.
w, db, env = world('g7', [('x', 'ci', 'wt-x')], pressure=2, timeout='1m', ci_ms=(120000,))
p = gate(w, env, w / 'wt-x', 'g7'); show(w, 'g7', wait(p, 20), '(expect 75 refused at once, hold bound 0)')



def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def lock_state(w):
    r = subprocess.run([sys.executable, '-c', 'import fcntl,os,sys; fd=os.open(sys.argv[1], os.O_RDWR|os.O_CREAT); fcntl.flock(fd, fcntl.LOCK_EX|fcntl.LOCK_NB); print("free")',
                        str(w / 'pool/pipeline-start.lock')], capture_output=True, text=True)
    return r.stdout.strip() or 'HELD'


# G8 signal forwarding: SIGTERM to the gate pid alone reaches the running agent; no agent is left.
w, db, env = world('g8', [('x', 'ci', 'wt-x')])
p = gate(w, env, w / 'wt-x', 'g8', AGENT_SLEEP='30', AGENT_PIDFILE=str(w / 'agent.pid'))
deadline = time.time() + 15
while time.time() < deadline and not (w / 'agent.pid').exists():
    time.sleep(0.1)
apid = int((w / 'agent.pid').read_text()) if (w / 'agent.pid').exists() else None
os.kill(p.pid, signal.SIGTERM)
rc = wait(p, 20)
time.sleep(0.5)
show(w, 'g8', rc, 'agent pid=%s alive_after=%s start-lock=%s (expect agent ended by the forwarded SIGTERM, gate returns its death by signal)' % (apid, apid and alive(apid), lock_state(w)))

# G9 the gate alone is SIGKILLed mid-run: its watcher ends the agent; the lock is free.
w, db, env = world('g9', [('x', 'ci', 'wt-x')])
p = gate(w, env, w / 'wt-x', 'g9', AGENT_SLEEP='60', AGENT_PIDFILE=str(w / 'agent.pid'))
deadline = time.time() + 15
while time.time() < deadline and not (w / 'agent.pid').exists():
    time.sleep(0.1)
apid = int((w / 'agent.pid').read_text()) if (w / 'agent.pid').exists() else None
os.kill(p.pid, signal.SIGKILL)
p.wait(10)
t0 = time.time()
while apid and alive(apid) and time.time() - t0 < 10:
    time.sleep(0.1)
gone = apid and not alive(apid)
show(w, 'g9', p.returncode, 'agent pid=%s gone=%s after %.1fs start-lock=%s (expect agent gone within 10 s, lock free)' % (apid, gone, time.time() - t0, lock_state(w)))
if apid and alive(apid):
    os.kill(apid, signal.SIGKILL)
out.close()
