"""Disposable host for the real gate: own HOME/NM_HOME/FM_HOME/pool; real kernel process table and real memory reading."""
import re, json, os, pty, shutil, signal, socket, sqlite3, subprocess, sys, tempfile, time, glob
from pathlib import Path
T = Path(__file__).resolve().parent.parent
TARGET = Path(os.environ['REPO']); BASE = T / 'base'
LIB = T / 'lib'; GIB = 1 << 30
TOTAL = int(subprocess.check_output(['/usr/sbin/sysctl', '-n', 'hw.memsize']))
def available():
    sys.path.insert(0, str(TARGET / 'bin'))
    import importlib.util
    s = importlib.util.spec_from_file_location('g', TARGET / 'bin/fm-mem-guard.py'); g = importlib.util.module_from_spec(s); s.loader.exec_module(g)
    r = g.admission_sample(); assert not r['errors'], r['errors']
    return r['available_bytes'], r['pressure_level']
class World:
    def __init__(self, name):
        self.d = Path(os.path.realpath(tempfile.mkdtemp(prefix=name + '-', dir=T)))
        for p in ('home/.no-mistakes/worktrees/repo', 'fmhome/state', 'pool', 'ctl', 'tmp'): (self.d / p).mkdir(parents=True)
        os.chmod(self.d / 'pool', 0o700)
        (self.d / 'home/.no-mistakes/config.yaml').write_text('agent: [claude]\nagent_timeout: "240m"\n')
        self.db = self.d / 'home/.no-mistakes/state.sqlite'
        self.sql("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER, launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        self.sql('CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL, step_order INTEGER NOT NULL, status TEXT NOT NULL, agent_pid INTEGER, round_started_at INTEGER)')
        self.sql('CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)')
        self.sql("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
        self.sql("INSERT INTO agent_invocations (id,run_id,step_name,purpose,started_at,completed_at,duration_ms,exit_status) VALUES ('old','old','ci','ci',1000,1060,60000,'ok')")
        (self.d / 'pool/gate-activation.json').write_text(json.dumps(dict(activated_at=int(time.time()) - 60, gate_sha256='0' * 64)))
        self.env = dict(PATH=os.environ['PATH'], HOME=str(self.d / 'home'), NM_HOME=str(self.d / 'home/.no-mistakes'),
                        FM_HOME=str(self.d / 'fmhome'), FM_CPU_POOL_DIR=str(self.d / 'pool'), FM_DURATION_FILE='off', TMPDIR=str(self.d / 'tmp'))
        self.gates = {}; self.ttys = {}; self.unknowns = {}
        self.measure(0.5 * GIB, 0.5 * GIB)
    def sql(self, q, a=()):
        with sqlite3.connect(self.db) as c: c.execute(q, a)
    def measure(self, peak, active):
        """The root home's recorded calibration (R=S=peak) and readings (A=active) for this host."""
        st = self.d / 'fmhome/state'
        run = lambda: dict(peak_bytes=int(peak), samples=2, incomplete_samples=0, first_seen='x', last_seen='x', max_gap_seconds=0)
        (st / '.memory-calibration.json').write_text(json.dumps(dict(schema='fm-memory-calibration.v1', host=socket.gethostname(), total_bytes=TOTAL, runs={'no-mistakes:repo/old-%d' % i: run() for i in range(2)}, pressured=None)))
        (st / 'memory-readings.jsonl').write_text(json.dumps(dict(host=socket.gethostname(), total_bytes=TOTAL, errors=[], runs={'no-mistakes:r/a': dict(rss_bytes=int(active)), 'no-mistakes:r/b': dict(rss_bytes=int(5 * active))})) + '\n')
    def run(self, rid, step='ci', pid=None, status='running'):
        wt = self.d / 'home/.no-mistakes/worktrees/repo' / rid; wt.mkdir(exist_ok=True)
        self.sql("INSERT INTO runs (id,status,repo_id,worktree_dir,branch,created_at) VALUES (?,?,'repo',?,?,?)", (rid, status, str(wt), 'fm/' + rid, int(time.time())))
        self.sql('INSERT INTO step_results VALUES (?,?,?,1,?,?,?)', (rid + '-s', rid, step, 'running', pid, int(time.time()) + 1))
        return wt
    def file(self, rid, suffix): return self.d / 'ctl' / (rid + suffix)
    def wait(self, pred, what, secs=60):
        end = time.time() + secs
        while not pred():
            assert time.time() < end, 'timed out: ' + what + ' ' + ' | '.join(p.read_text()[-1500:] for p in self.d.glob('*.err'))
            time.sleep(0.05)
    def launch(self, rid, mode):
        """The real `fm-cpu-pass.sh launch-gate` (target), run from the run's worktree as the daemon runs it."""
        wt = self.run(rid)
        if mode.startswith('rootstuck'):
            m, s = pty.openpty(); self.ttys[rid] = (m, s); self.file(rid, '.tty').write_text(os.ttyname(s))
        err = open(self.d / (rid + '.gate.err'), 'w')
        g = subprocess.Popen(['bash', str(TARGET / 'bin/fm-cpu-pass.sh'), 'launch-gate', '--', sys.executable, str(LIB / 'agent.py'), mode, str(self.d / 'ctl'), rid],
                             cwd=wt, env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=err, start_new_session=True)
        self.gates[rid] = g
        if mode == 'leftover':
            g.wait(90); assert g.returncode == 0, (g.returncode, (self.d / (rid + '.gate.err')).read_text())
        else:
            self.wait(self.file(rid, '.agent').exists, rid + ' agent started')
        return g
    def pid(self, rid, suffix):
        self.wait(self.file(rid, suffix).exists, rid + suffix)
        return int(self.file(rid, suffix).read_text())
    def start(self, which, label, secs=12):
        """A real `pipeline-start` of the base or target gate against this world; give up on (end) our own waiter after secs."""
        root = BASE if which == 'base' else TARGET
        marker = self.d / ('ran-%s-%s' % (which, label)); errp = self.d / (marker.name + '.err')
        began = time.time()
        with open(errp, 'w') as err:
            p = subprocess.Popen(['bash', str(root / 'bin/fm-cpu-pass.sh'), 'pipeline-start', '--', 'touch', str(marker)], cwd=self.d, env=self.env, stdout=err, stderr=err, start_new_session=True)
            try: p.wait(secs)
            except subprocess.TimeoutExpired:
                os.killpg(p.pid, signal.SIGINT); p.wait(20)
        ok = marker.exists()
        text = errp.read_text().strip()
        print('  [%s gate] pipeline-start: %s (%.1fs)' % (which.upper(), 'ADMITTED, command ran' if ok else 'WAITING after %ds' % secs, time.time() - began))
        for line in text.splitlines()[:3]: print('      ' + line[:900])
        if ok:
            print('      decision: ' + self.decision(root)[1][:900])
        return ok, text
    def decision(self, root=None):
        """One real decision of that gate's own engine (same environment), to show the projection line of a grant."""
        code = ("import importlib.util,sys,json\n"
                "s=importlib.util.spec_from_file_location('e',sys.argv[1]);e=importlib.util.module_from_spec(s);s.loader.exec_module(e)\n"
                "b,c=e.pipeline_observation();co={r:x for r,(x,y,z) in b.items() if y}\n"
                "d=e.pool_dir();print(json.dumps(e.decide(b,co,c,'other',fresh=True,directory=d)))\n")
        out = subprocess.run([sys.executable, '-c', code, str((root or TARGET) / 'bin/fm-cpu-pass.py')], env=self.env, cwd=self.d, capture_output=True, text=True, timeout=60)
        assert out.returncode == 0, out.stderr
        return json.loads(out.stdout)
    def records(self):
        found = {}
        for p in (self.d / 'pool').glob('attempt-*.json'):
            r = json.loads(p.read_text()); found[r['run']] = r
        return found
    def projection(self, root=None, tries=40):
        """Real decisions until one is not held on a momentary unjoined process; names every unknown it met."""
        for _ in range(tries):
            ok, line = self.decision(root)
            if not line.startswith('unknown:'): break
            for pid in sorted(set(re.findall(r'process (\d+)', line))):
                self.unknowns.setdefault(pid, subprocess.run(['/bin/ps', '-o', 'ppid=,stat=,lstart=,command=', '-p', pid], capture_output=True, text=True).stdout.strip()[:200])
            time.sleep(0.5)
        print('      decision (%s): admit=%s %s' % ('BASE' if root == BASE else 'TARGET', ok, line.split(' priority=')[0]))
        return ok, line
    def show_records(self):
        for run, r in sorted(self.records().items()):
            print('      record %s: root=%s members=%s ended=%s' % (run, r['root'][0], [m[0] for m in r['members']], r['ended_us'] is not None))
    def ps(self, pids):
        out = subprocess.run(['/bin/ps', '-o', 'pid=,ppid=,stat=,rss=,lstart=,comm=', '-p', ','.join(map(str, pids))], capture_output=True, text=True).stdout
        return out.rstrip()
    def identity(self, pids):
        return {int(l.split()[0]): ' '.join(l.split()[4:9]) for l in self.ps(pids).splitlines()}
    def cleanup(self):
        for f in (self.d / 'ctl').glob('*'):
            rid = f.name.split('.')[0]
            self.file(rid, '.release-orphan').touch(); self.file(rid, '.release-agent').touch()
        for m, s in self.ttys.values():
            os.close(s); os.close(m)
        self.ttys = {}
        top = list((self.d / 'ctl').glob('*.top'))
        for f in top:
            try: os.kill(int(f.read_text()), signal.SIGTERM)
            except (ProcessLookupError, PermissionError, ValueError): pass
        for g in self.gates.values():
            try: g.wait(30)
            except subprocess.TimeoutExpired: os.killpg(g.pid, signal.SIGKILL)
