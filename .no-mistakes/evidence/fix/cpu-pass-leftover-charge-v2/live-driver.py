"""Drive the real fm-cpu-pass.sh (new and base) on this Mac: real process table and memory readings, disposable HOME,
run database, root home and pool."""
import json, os, signal, socket, sqlite3, subprocess, sys, threading, time, glob
from pathlib import Path
D = Path(sys.argv[1]); NEW = Path(sys.argv[2]) / 'bin'; OLD = D / 'base/bin'
sys.path.insert(0, str(NEW))
import importlib.util
def load(p, n):
    s = importlib.util.spec_from_file_location(n, p); m = importlib.util.module_from_spec(s); s.loader.exec_module(m); return m
guard = load(NEW / 'fm-mem-guard.py', 'g')
GIB = 2 ** 30
spawned, workers, masters = [], [], []
def say(*a): print(*a, flush=True)
def sample():
    r = guard.admission_sample(); assert not r['errors'], r['errors']; return r
class Case:
    def __init__(self, name, xcounted=False):
        self.d = D / name; self.d.mkdir()
        home = self.d / 'home'; nm = home / '.no-mistakes'
        for r in 'xy': (nm / 'worktrees/repo' / r).mkdir(parents=True)
        (self.d / 'fm/state').mkdir(parents=True); (self.d / 'pool').mkdir(mode=0o700)
        self.db = nm / 'state.sqlite'
        with sqlite3.connect(self.db) as c:
            c.execute("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER, launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
            c.execute('CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, step_order INTEGER, status TEXT, agent_pid INTEGER, round_started_at INTEGER)')
            c.execute('CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT)')
            c.execute("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
            for r, ready in (('x', 1), ('y', None)):
                c.execute('INSERT INTO runs (id,status,ci_ready_at,repo_id,worktree_dir,branch,created_at) VALUES (?,?,?,?,?,?,?)',
                          (r, 'running', ready, 'repo', os.path.realpath(nm / 'worktrees/repo' / r), 'fm/' + r, int(time.time())))
                c.execute("INSERT INTO step_results VALUES (?,?,'ci',1,'running',NULL,?)", (r + '-s', r, int(time.time())))
        (self.d / 'pool/gate-activation.json').write_text(json.dumps(dict(activated_at=int(time.time()) - 60, gate_sha256='0' * 64)))
        self.env = dict(PATH=os.path.dirname(sys.executable) + ':/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(home),
                        TMPDIR=os.environ.get('TMPDIR', '/tmp'), FM_HOME=str(self.d / 'fm'), FM_CPU_POOL_DIR=str(self.d / 'pool'), LIVE_DIR=str(self.d))
        for f in ('worker.py', 'stuck.py'): (self.d / f).write_text((D / f).read_text())
        # A real hold bound, so a launch gate that meets a momentarily unreadable fact waits and decides again.
        (nm / 'config.yaml').write_text('agent_timeout: 30m\n')
        for i in range(3):
            self.sql("INSERT INTO agent_invocations (id,run_id,step_name,duration_ms,exit_status) VALUES ('d%d','z','ci',1000,'ok')" % i)
        self.calibrate(GIB // 100)
        self.n = 0
    def sql(self, q):
        with sqlite3.connect(self.db) as c: c.execute(q)
    def calibrate(self, r, active=None):
        s = sample()
        runs = {'no-mistakes:r/%d' % i: dict(peak_bytes=int(r), samples=2) for i in range(4)}
        p = self.d / 'fm/state/.memory-calibration.json'
        p.write_text(json.dumps(dict(schema='fm-memory-calibration.v1', host=s['host'], total_bytes=s['total_bytes'], runs=runs, pressured=None)))
        if active:
            (self.d / 'fm/state/memory-readings.jsonl').write_text(json.dumps(dict(host=s['host'], total_bytes=s['total_bytes'], errors=[],
                runs={'no-mistakes:r/a': dict(rss_bytes=active), 'no-mistakes:r/b': dict(rss_bytes=active)})) + '\n')
    def launch(self, name, cmd, cwd=None, env=None):
        err = self.d / (name + '.stderr')
        p = subprocess.Popen(cmd, env=env or self.env, cwd=str(cwd or self.d), stdin=subprocess.DEVNULL,
                             stdout=open(self.d / (name + '.stdout'), 'w'), stderr=open(err, 'w'), start_new_session=True)
        spawned.append(p); p.err = err; return p
    def gate(self, run, name, mode, engine=NEW):
        env = dict(self.env, LIVE_NAME=name, LIVE_MODE=mode)
        return self.launch(name, ['bash', str(engine / 'fm-cpu-pass.sh'), 'launch-gate', '--', sys.executable, str(D / 'agent.py')],
                           cwd=self.d / 'home/.no-mistakes/worktrees/repo' / run, env=env)
    def agent(self, name, p):
        wait(lambda: (self.d / (name + '.agent')).exists(), name + ' agent started', p)
        info = json.loads((self.d / (name + '.agent')).read_text())
        if info.get('worker'): workers.append((name, self.d, info['worker']))
        return info
    def start(self, engine=NEW):
        self.n += 1; name = 'start%d' % self.n
        marker = self.d / (name + '.ran')
        p = self.launch(name, ['bash', str(engine / 'fm-cpu-pass.sh'), 'pipeline-start', '--', 'touch', str(marker)])
        p.marker = marker; return p
    def records(self):
        return [json.loads(Path(f).read_text()) for f in glob.glob(str(self.d / 'pool/attempt-*.json'))]
def wait(pred, what, p=None, secs=60):
    t = time.time()
    while not pred():
        if p is not None and p.poll() is not None and not pred():
            raise AssertionError('%s: process exited %s: %s' % (what, p.returncode, p.err.read_text()))
        if time.time() - t > secs: raise AssertionError('timeout: ' + what + (': ' + p.err.read_text()[-2000:] if p else ''))
        time.sleep(0.05)
def lines(p): return p.err.read_text().strip().splitlines()
def decided(p):
    wait(lambda: p.poll() is not None or any(' waiting: ' in l and 'another start is registering' not in l for l in lines(p)), 'a decision', p)
def show(tag, p):
    for l in lines(p)[-2:]: say('   [%s] %s' % (tag, l[:900]))
def last(t): return [l for l in t.splitlines() if 'projected=' in l][-1]
def charges(t, unit):
    import re
    m = re.search(r'x:launched:(\d+)', last(t)); return round(int(m.group(1)) / unit) if m else 0
def stop(p):
    if p.poll() is None: os.killpg(p.pid, signal.SIGINT); p.wait(30)
def admitted(c, tag, engine=NEW):
    p = c.start(engine); wait(lambda: p.poll() is not None, tag + ' admitted', p, 180); show(tag, p)
    assert p.returncode == 0 and p.marker.exists(), p.err.read_text()
def projected_wait(c, engine, tag):
    """A waiting start whose first notice carries a projection (a start prints at once, then once a minute; a notice
    naming a momentarily unjoined host process is that live-attempt wait, shown and retried)."""
    for attempt in range(30):
        p = c.start(engine); decided(p)
        assert not p.marker.exists(), 'expected a wait: ' + p.err.read_text()
        if any('projected=' in l and ' waiting: ' in l for l in lines(p)): return p
        say('   (retry: %s)' % lines(p)[-1][:170]); stop(p); time.sleep(2)
    raise AssertionError(tag + ': no projected decision')
def held(c, tag, engine=NEW, secs=3, want=True):
    if want: p = projected_wait(c, engine, tag)
    else: p = c.start(engine); decided(p)
    time.sleep(secs); show(tag, p)
    assert p.poll() is None and not p.marker.exists(), 'expected a wait: ' + p.err.read_text()
    text = p.err.read_text(); stop(p); return text
def admitted(c, tag, engine=NEW):
    p = c.start(engine); wait(lambda: p.poll() is not None, tag + ' admitted', p, 180); show(tag, p)
    assert p.returncode == 0 and p.marker.exists(), p.err.read_text()
def alive(pid):
    return subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()

def leftovers():
    say('== A. live agents keep their charge; their leftovers are charged once')
    c = Case('a')
    gates = {}
    for i in range(4):
        n = 'x%d' % i; gates[n] = c.gate('x', n, 'worker'); c.agent(n, gates[n])
    avail = sample()['available_bytes']; unit = int(avail * 0.65)
    say('   available=%d R=S=%d (0.65 of available); 4 real attempts of run x, each agent with a 150 MiB worker' % (avail, unit))
    c.calibrate(unit)
    t = held(c, 'new, 4 live agents'); assert charges(t, unit) == 4, t
    for i in range(3):
        (c.d / ('x%d.release' % i)).touch(); gates['x%d' % i].wait(30)
    c.sql("UPDATE runs SET status='cancelled' WHERE id='x'")
    p = projected_wait(c, NEW, 'one live'); time.sleep(3); show('new, 3 leftovers + 1 live, run x stopped', p)
    assert p.poll() is None and not p.marker.exists() and charges(p.err.read_text(), unit) == 1, p.err.read_text()
    (c.d / 'x3.release').touch(); gates['x3'].wait(30)
    wait(lambda: p.poll() is not None, 'the waiting start admits once the last agent exits', p, 180); show('same waiting start after last agent exited', p)
    assert p.returncode == 0 and p.marker.exists()
    recs = c.records()
    say('   attempt records after: %d, ended_us=%s' % (len(recs), [r['ended_us'] for r in recs]))
    assert len(recs) == 4 and all(r['ended_us'] is None for r in recs)
    t = held(c, 'BASE engine, same state (4 leftovers)', OLD); assert charges(t, unit) == 4, t
    admitted(c, 'new engine, same state (4 leftovers)')
    say('== A2. a CI fix round (launch gate) is admitted past leftovers')
    for k in range(30):
        g = c.gate('y', 'yold%d' % k, 'plain', OLD)
        wait(lambda: g.poll() is not None or 'waiting:' in g.err.read_text(), 'base gate decision', g)
        time.sleep(1); assert not (c.d / ('yold%d.agent' % k)).exists()
        done = 'projected=' in g.err.read_text(); show('BASE launch-gate for y, still waiting=%s' % (g.poll() is None), g); stop(g)
        if done: break
    assert done
    (c.d / 'ynew.release').touch(); g = c.gate('y', 'ynew', 'plain'); g.wait(30); show('new launch-gate for y, rc=%s' % g.returncode, g)
    assert g.returncode == 0 and (c.d / 'ynew.agent').exists()
    say('== A3. a leftover is reserved at its current size, measured again at each decision (run x counted, A=1 MiB)')
    c.calibrate(unit, active=1 << 20)
    c.sql("UPDATE runs SET status='running', ci_ready_at=NULL WHERE id='x'")
    c.sql("UPDATE step_results SET step_name='review' WHERE run_id='x'")
    import re
    def figure():
        env = dict(c.env); return json.loads(subprocess.check_output([sys.executable, '-c', 'import sys,json,importlib.util as u; s=u.spec_from_file_location("g",sys.argv[1]); m=u.module_from_spec(s); s.loader.exec_module(m); print(json.dumps(m.admission_sample()["runs"].get("no-mistakes:repo/x")))', str(NEW / 'fm-mem-guard.py')], env=env))
    def decision():
        c.calibrate(int(sample()['available_bytes'] * 1.4), active=1 << 20)
        return held(c, 'new, counted x holding only leftovers', secs=1)
    before = figure(); t1 = decision()
    (c.d / 'x0.grow').touch(); wait(lambda: (c.d / 'x0.grown').exists(), 'worker grew'); time.sleep(1)
    after = figure(); t2 = decision()
    say('   measured x resident before=%s after=%s' % (before, after))
    m = [re.findall(r'x:active:(\d+)', t.splitlines()[-1]) for t in (t1, t2)]
    say('   x demand in the two decisions: %s' % m)
    assert 'x:launched' not in t1 + t2 and int(m[1][0]) - int(m[0][0]) > 500 << 20, (t1, t2)
    say('== A4. nothing reaped or signalled')
    for n, d, pid in workers:
        s = alive(pid); say('   worker %s pid %d stat=%s signalled=%s' % (n, pid, s, (d / (n + '.signalled')).exists()))
        assert s and 'Z' not in s and not (d / (n + '.signalled')).exists()
    say('== A5. adversarial: an unreadable attempt record still makes the decision wait, leftovers notwithstanding')
    c.calibrate(GIB // 100)
    (c.d / 'pool/attempt-broken.json').write_text('{"id":')
    t = held(c, 'new, malformed record', secs=3, want=False); assert 'unknown:' in t and 'attempt-broken' in t, t
    (c.d / 'pool/attempt-broken.json').unlink()

def fallback():
    say('== D. no measured record (count fallback): leftovers take no start slot')
    c = Case('d'); limit = max(1, os.cpu_count() // 3)
    for i in range(limit + 1):
        n = 'x%d' % i; (c.d / (n + '.release')).touch(); g = c.gate('x', n, 'worker'); c.agent(n, g); g.wait(90); assert g.returncode == 0, g.err.read_text()
    c.sql("UPDATE runs SET status='cancelled' WHERE id='x'")
    (c.d / 'fm/state/.memory-calibration.json').unlink()
    say('   cpus=%d fallback limit=%d leftover attempts=%d' % (os.cpu_count(), limit, len(c.records())))
    p = c.start(OLD); decided(p); time.sleep(3); show('BASE', p); assert p.poll() is None and not p.marker.exists(); stop(p)
    admitted(c, 'new')

def receive(c):
    os.chdir(c.d)
    server = socket.socket(socket.AF_UNIX); server.bind('s'); server.listen(1)
    def serve():
        conn, _ = server.accept()
        while True:
            data, fds, _, _ = socket.recv_fds(conn, 1, 20)
            if not data: break
            masters.extend(fds); conn.send(b'k')
    threading.Thread(target=serve, daemon=True).start()
def drain():
    while masters: os.close(masters.pop())

def midexit_orphan():
    say('== B. a real orphaned process stuck mid-exit beside a live attempt')
    for tag, engine in (('BASE', OLD), ('new', NEW)):
        c = Case('b-' + tag); g = c.gate('x', 'x0', 'worker'); info = c.agent('x0', g)
        receive(c)
        env = dict(c.env, LIVE_NAME='orphan')
        subprocess.run([sys.executable, '-c', 'import subprocess,sys; subprocess.Popen([sys.executable, "stuck.py"], start_new_session=True)'], cwd=c.d, env=env, check=True)
        wait(lambda: (c.d / 'orphan.exiting').exists(), 'orphan began exit')
        time.sleep(1); pid = int((c.d / 'orphan.exiting').read_text())
        s = subprocess.run(['ps', '-o', 'pid=,ppid=,stat=,command=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()
        say('   ps: ' + s); assert 'E' in s.split()[2] and s.split()[1] == '1', s
        if engine == OLD:
            t = held(c, 'BASE', OLD, secs=4, want=False); assert 'unknown:' in t and str(pid) in t, t
        else:
            p = c.start(); wait(lambda: p.poll() is not None, 'new admits', p, 20); show('new', p); assert p.marker.exists()
            assert 'x:launched' in p.err.read_text(), 'live x keeps its charge'
        s2 = alive(pid); say('   orphan after decision: stat=%s' % s2); assert 'E' in s2
        say('   x record held: %s' % [r['ended_us'] is None for r in c.records()])
        assert [r['ended_us'] for r in c.records()] == [None]
        (c.d / 'x0.release').touch(); g.wait(30); drain(); os.unlink(c.d / 's')

def why(c, agent):
    e = load(NEW / 'fm-cpu-pass.py', 'e'); i = load(NEW / 'fm-proc-info.py', 'i')
    for r in c.records():
        mine, reason, possible = e.judge_once([('x', r)], e.kernel_snapshot())['x']
        say('   read-only judge of x now: agent=%d proven=%s reason=%s' % (agent, mine, reason))
        say('   members=%s t0=%s' % (r['members'], r['t0_us']))
def midexit_agent():
    say('== C. the agent itself stuck mid-exit: its attempt is not charged and ends, though the kernel still lists it')
    c = Case('c'); g = c.gate('x', 'x0', 'midexit'); info = c.agent('x0', g)
    receive(c)
    unit = int(sample()['available_bytes'] * 0.65); c.calibrate(unit)
    t = held(c, 'new, agent alive (control)', secs=3); assert 'x:launched' in t, t
    (c.d / 'x0.release').touch()
    wait(lambda: (c.d / 'x0.exiting').exists(), 'agent began exit'); time.sleep(1)
    pid = info['agent']; say('   agent stat=%s gate running=%s' % (alive(pid), g.poll() is None)); assert 'E' in alive(pid)
    t = held(c, 'BASE, agent mid-exit', OLD, secs=3); assert 'x:launched' in t, t
    assert [r['ended_us'] for r in c.records()] == [None]
    admitted(c, 'new, agent mid-exit')
    why(c, pid)
    # The record's end needs two censuses with no other process that could be x's; repeat decisions while the agent is stuck.
    for k in range(8):
        if c.records()[0]['ended_us'] is not None or 'E' not in alive(pid): break
        admitted(c, 'new again, agent mid-exit'); time.sleep(1)
    s = alive(pid); ended = [r['ended_us'] for r in c.records()]
    say('   after admission: agent stat=%s record ended_us=%s' % (s, ended))
    drain(); g.wait(60); say('   gate rc after the pty drained: %s' % g.returncode)

try:
    for name in sys.argv[3:]: globals()[name]()
    say('ALL OK: ' + ' '.join(sys.argv[3:]))
finally:
    drain()
    for p in spawned:
        if p.poll() is None:
            try: os.killpg(p.pid, signal.SIGKILL)
            except OSError: pass
    for n, d, pid in workers:
        try: os.kill(pid, signal.SIGKILL)
        except OSError: pass
