import json, os, re, shutil, signal, socket, sqlite3, subprocess, sys, time, traceback
from pathlib import Path
WT, LAB, EV = Path(sys.argv[1]), Path(sys.argv[2]).resolve(), Path(sys.argv[3])
BASE = LAB / 'base'
CORES = os.cpu_count(); LIMIT = max(1, CORES // 3)
out = open(EV / 'launch-gate-live-head-898510c40.txt', 'w')
procs = []
def clean(t):
    return t.replace(str(LAB.resolve()), '<lab>').replace(str(LAB), '<lab>').replace(str(WT), '<worktree>').replace(socket.gethostname(), '<host>')
def say(*a):
    t = clean(' '.join(str(x) for x in a)); print(t, flush=True); out.write(t + '\n'); out.flush()

class Lab:
    def __init__(s, name, config=b'agent: [claude]\n', engine=WT, activate=True):
        s.d = LAB / name; s.engine = engine
        (s.d / 'home/.no-mistakes').mkdir(parents=True); (s.d / 'fm/state').mkdir(parents=True); (s.d / 'pool').mkdir()
        s.cfg = s.d / 'home/.no-mistakes/config.yaml'
        if config is not None: s.cfg.write_bytes(config)
        env = {k: v for k, v in os.environ.items() if not k.startswith(('FM_', 'NO_MISTAKES'))}
        env.update(HOME=str(s.d / 'home'), FM_HOME=str(s.d / 'fm'), FM_CPU_POOL_DIR=str(s.d / 'pool'),
                   PATH=os.path.dirname(os.path.realpath(sys.executable)) + os.pathsep + env['PATH'])
        s.env = env
        s.db = s.d / 'home/.no-mistakes/state.sqlite'
        s.sql("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER DEFAULT (CAST(strftime('%s','now') AS INTEGER)), launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        s.sql('CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL, step_order INTEGER NOT NULL, status TEXT NOT NULL, agent_pid INTEGER, round_started_at INTEGER)')
        s.sql('CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)')
        s.sql("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
        if activate:
            (s.d / 'gate-file').write_text('launcher\n')
            r = s.tool('activate', '--gate', str(s.d / 'gate-file')); assert r.returncode == 0, r.stderr
            time.sleep(1.2)
    def sql(s, q, p=()):
        c = sqlite3.connect(s.db)
        with c: r = c.execute(q, p).fetchall()
        c.close(); return r
    def history(s, ms):
        s.sql("INSERT INTO agent_invocations (id,run_id,step_name,purpose,started_at,completed_at,duration_ms,exit_status) VALUES ('h','old','ci','ci',1000,?,?,'ok')", (1000 + ms // 1000, ms))
    def run(s, rid, step='ci', status='running', age=7, ci_ready=None):
        wt = s.d / ('wt-' + rid); wt.mkdir()
        s.sql("INSERT INTO runs (id,status,repo_id,worktree_dir,branch,ci_ready_at) VALUES (?,'running','repo',?,?,?)", (rid, str(wt), 'fm/' + rid, ci_ready))
        s.sql('INSERT INTO step_results VALUES (?,?,?,1,?,NULL,?)', (rid + '-s', rid, step, status, int(time.time()) - age))
        (s.d / 'fm/state' / (rid + '.meta')).write_text('kind=ship\n')
    def fill(s, n):
        for i in range(n): s.run('busy%d' % i, step='review')
    def free(s, n=None):
        ids = [r[0] for r in s.sql("SELECT id FROM runs WHERE id LIKE 'busy%' AND status='running' ORDER BY id")]
        for i in ids[:n]: s.sql("UPDATE runs SET status='completed' WHERE id=?", (i,))
    def tool(s, *a, **k):
        return subprocess.run(['bash', str(s.engine / 'bin/fm-cpu-pass.sh'), *a], env=s.env, capture_output=True, text=True, timeout=60, **k)
    def start(s, tag, args, cwd):
        err = s.d / (tag + '.stderr')
        with open(err, 'w') as e, open(s.d / (tag + '.stdout'), 'w') as o:
            p = subprocess.Popen(['bash', str(s.engine / 'bin/fm-cpu-pass.sh'), *args], env=s.env, cwd=cwd, stdout=o, stderr=e, start_new_session=True)
        p.err = err; p.out = s.d / (tag + '.stdout'); procs.append(p)
        say('$ fm-cpu-pass.sh', ' '.join(args), ' (cwd', str(cwd) + ')'); return p
    def gate(s, rid, tag=None):
        marker = s.d / ((tag or rid) + '.agent')
        p = s.start('gate-' + (tag or rid), ['launch-gate', '--', 'sh', '-c', 'echo started > "$1"; echo agent-output; exit 7', 'agent', str(marker)], s.d / ('wt-' + rid))
        p.marker = marker; return p
    def wakes(s):
        f = s.d / 'fm/state/.wake-queue'; return f.read_text() if f.exists() else ''

def wait(cond, what, secs=45):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return
        time.sleep(0.1)
    raise AssertionError('timed out: ' + what)
def show(p, label):
    say('--- %s: stderr' % label); say(p.err.read_text().rstrip() or '(empty)')
    say('--- %s: exit=%s' % (label, p.poll()))
def end(p, code, secs=45):
    wait(lambda: p.poll() is not None, 'exit', secs); assert p.returncode == code, (p.returncode, p.err.read_text())
def held(L, p, secs):
    wait(lambda: 'held for capacity' in L.wakes(), 'hold wake')
    time.sleep(secs)
    assert p.poll() is None and not p.marker.exists(), (p.poll(), p.err.read_text())
    assert 'refused' not in L.wakes()

results = {}
def scenario(name):
    def deco(fn):
        if len(sys.argv) > 4 and not re.search(sys.argv[4], name): return fn
        say('\n=================== ' + name)
        try: fn(); results[name] = 'PASS'
        except Exception: results[name] = 'FAIL'; say(traceback.format_exc())
        finally:
            for p in procs:
                if p.poll() is None:
                    try: os.killpg(p.pid, signal.SIGCONT); os.killpg(p.pid, signal.SIGKILL)
                    except OSError: pass
                    p.wait()
            procs.clear()
        say('RESULT', name, results[name]); return fn
    return deco

say('host logical CPUs=%d, count-fallback limit=%d (no calibration record in the lab home), real host memory/process readings' % (CORES, LIMIT))

@scenario('S1-before: base commit refuses the observed CI-fix launch at hold bound zero')
def _():
    L = Lab('before', engine=BASE); L.history(9461000); L.run('x'); L.fill(LIMIT + 1)
    p = L.gate('x'); end(p, 75); show(p, 'BASE gate'); say('--- wake queue'); say(L.wakes())
    assert 'hold bound reached' in p.err.read_text() and 'hold_bound=0s budget=1800s' in p.err.read_text() and not p.marker.exists()

@scenario('S1-after: target holds the same launch (>65s) and starts the agent once capacity returns')
def _():
    L = Lab('after'); L.history(9461000); L.run('x'); L.fill(LIMIT + 1)
    p = L.gate('x'); held(L, p, 66); show(p, 'TARGET gate after 66s'); say('--- wake queue'); say(L.wakes())
    say('>>> finishing %d busy runs in the lab run database' % (LIMIT + 1)); L.free()
    end(p, 7); show(p, 'TARGET gate'); say('agent stdout:', p.out.read_text().strip()); say('--- wake queue'); say(L.wakes())
    assert p.marker.exists() and p.out.read_text() == 'agent-output\n' and 'admitted after' in L.wakes() and 'refused' not in L.wakes()

CONFIGS = [('no-file', None), ('omitted', b'agent: [claude]\n'), ('zero', b'agent_timeout: "0"\n'), ('zero-s', b'agent_timeout: "0s"\n'),
           ('positive-2s', b'agent_timeout: "2s"\n'), ('invalid-utf8', b'agent_timeout: 2s\n\xff\xfe\n'), ('unreadable', b'agent_timeout: 2s\n')]
@scenario('S2: every daemon config shape (incl. positive, corrupt, unreadable) holds past the old bound, then admits')
def _():
    cases = []
    for label, cfg in CONFIGS:
        L = Lab('cfg-' + label, config=cfg); L.history(1000); L.run('x'); L.fill(LIMIT + 1)
        if label == 'unreadable': L.cfg.chmod(0)
        cases.append((label, L, L.gate('x')))
    time.sleep(12)
    for label, L, p in cases:
        held(L, p, 0); say(label, ': still held after 12s, agent not started, no refusal'); L.free()
    for label, L, p in cases:
        end(p, 7); assert p.marker.exists() and 'admitted after' in L.wakes()
        say(label, ':', [l for l in L.wakes().splitlines() if 'admitted after' in l][0])

@scenario('S3: no admission without a fit - partial capacity release keeps holding; uncounted run waits too')
def _():
    for label, ready in (('counted', None), ('uncounted', 1)):
        L = Lab('fit-' + label); L.run('x', ci_ready=ready); L.fill(LIMIT + 2)
        p = L.gate('x'); held(L, p, 3)
        L.free(2); time.sleep(5); held(L, p, 0)
        say(label, ': %d busy runs left (== limit) -> still held' % LIMIT)
        L.free(1); end(p, 7); show(p, label); assert p.marker.exists()
        assert 'counted=%d limit=%d basis=fallback' % (LIMIT - 1, LIMIT) in p.err.read_text()

@scenario('S4: measured-memory mode on the real host reading - holds while projection exceeds budget, admits after')
def _():
    L = Lab('measured'); L.history(9461000); L.run('x'); L.fill(2)
    total = int(subprocess.check_output(['sysctl', '-n', 'hw.memsize']))
    def cal(big):
        runs = {'no-mistakes:r/%d' % i: dict(peak_bytes=v, samples=2, incomplete_samples=0, first_seen='x', last_seen='x', max_gap_seconds=0)
                for i, v in enumerate([1 << 20] * 4 + [big])}
        (L.d / 'fm/state/.memory-calibration.json').write_text(json.dumps(dict(schema='fm-memory-calibration.v1', host=socket.gethostname(), total_bytes=total, runs=runs, pressured=None)))
    cal(total * 8)
    p = L.gate('x'); held(L, p, 8); show(p, 'measured, S = 8x RAM')
    assert 'basis=fallback' not in L.wakes(); say(L.wakes())
    cal(1 << 20); say('>>> lab calibration S lowered to 1 MiB'); end(p, 7); show(p, 'measured, S = 1MiB'); assert p.marker.exists()

@scenario('S5: one-slot priority cycle - counted CI resumption passes a fresh merge-train start that cannot fit')
def _():
    L = Lab('cycle'); L.run('x'); L.fill(LIMIT - 1)
    marker = L.d / 'fresh.started'
    f = L.start('fresh', ['pipeline-start', '--priority', 'merge-train', '--', 'touch', str(marker)], L.d)
    wait(lambda: 'pipeline-start waiting' in f.err.read_text(), 'fresh held')
    p = L.gate('x'); end(p, 7); show(p, 'resumption of counted run x'); show(f, 'fresh merge-train start')
    assert p.marker.exists() and f.poll() is None and not marker.exists()
    L.sql("UPDATE runs SET status='completed' WHERE id='x'"); end(f, 0); assert marker.exists(); show(f, 'fresh start after x ended')

@scenario('S6: behind a stalled higher-priority head, only a counted resumption that fits passes; others stay held')
def _():
    L = Lab('head'); L.run('x'); L.run('y', ci_ready=1); L.run('z'); L.fill(LIMIT + 1)
    marker = L.d / 'fresh.started'
    f = L.start('fresh', ['pipeline-start', '--priority', 'merge-train', '--', 'touch', str(marker)], L.d)
    wait(lambda: 'pipeline-start waiting' in f.err.read_text(), 'fresh held')
    os.killpg(f.pid, signal.SIGSTOP); say('>>> SIGSTOP the head (merge-train fresh start) while it is queued')
    nonmember = L.gate('y'); time.sleep(1)
    member = L.gate('x'); time.sleep(6)
    assert member.poll() is None and not member.marker.exists(); say('capacity full: counted resumption x behind head is NOT admitted')
    L.free(); say('>>> all busy runs finished: both would fit')
    end(member, 7); assert member.marker.exists(); show(member, 'counted resumption x')
    time.sleep(5); assert nonmember.poll() is None and not nonmember.marker.exists(); say('uncounted y still held behind head'); show(nonmember, 'uncounted y (held)')
    os.killpg(f.pid, signal.SIGCONT); say('>>> SIGCONT head'); end(f, 0); end(nonmember, 7); assert marker.exists() and nonmember.marker.exists(); show(nonmember, 'uncounted y')

@scenario('S7: an unwritable wake queue still refuses a hold visibly (exit 75, agent never starts)')
def _():
    L = Lab('nowake'); L.run('x'); L.fill(LIMIT + 1); L.env['FM_STATE_OVERRIDE'] = str(L.d / 'ro')
    (L.d / 'ro').mkdir(); (L.d / 'ro').chmod(0o500)
    p = L.gate('x'); end(p, 75); show(p, 'gate'); assert 'hold line not recorded' in p.err.read_text() and not p.marker.exists()
    status = (L.d / 'fm/state/x.status'); say('status log:', status.read_text() if status.exists() else '(none)')
    (L.d / 'ro').chmod(0o700)

@scenario('S8: a leftover read-only launch-holds.jsonl no longer fails a hold')
def _():
    L = Lab('ledger'); L.run('x'); L.fill(LIMIT + 1)
    f = L.d / 'pool/launch-holds.jsonl'; f.write_text('garbage\n'); f.chmod(0o400)
    p = L.gate('x'); held(L, p, 3); L.free(); end(p, 7); show(p, 'gate'); assert f.read_text() == 'garbage\n' and p.marker.exists()
    b = Lab('ledger-base', engine=BASE, config=b'agent_timeout: "240m"\n'); b.history(1000); b.run('x'); b.fill(LIMIT + 1)
    g = b.d / 'pool/launch-holds.jsonl'; g.write_text(''); g.chmod(0o400)
    q = b.gate('x'); end(q, 75); show(q, 'BASE control with read-only ledger')

@scenario('S9: an unbounded hold can still be stopped (SIGINT/SIGTERM) without starting the agent or leaving a waiter')
def _():
    L = Lab('stop'); L.run('x'); L.fill(LIMIT + 1)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
        p = L.gate('x', tag='x'); wait(lambda: 'held for capacity' in L.wakes(), 'held'); time.sleep(2)
        os.killpg(p.pid, sig); wait(lambda: p.poll() is not None, 'stopped', 10); time.sleep(0.5)
        say(sig.name, '-> exit', p.returncode, '; agent started:', p.marker.exists(), '; waiter files:', [x.name for x in (L.d / 'pool').glob('pipeline-waiter-*')])
        assert not p.marker.exists()
        if sig == signal.SIGINT: assert p.returncode == 130
    L.free(); p = L.gate('x', tag='x'); end(p, 7); say('next launch after the stops: admitted, exit', p.returncode)

@scenario('S10: start-lock contention alone is an unbounded hold too, recorded, then admitted')
def _():
    import fcntl
    L = Lab('lock', config=b'agent_timeout: "2s"\n'); L.history(1000); L.run('x')
    fd = os.open(L.d / 'pool/pipeline-start.lock', os.O_RDWR | os.O_CREAT, 0o600); fcntl.flock(fd, fcntl.LOCK_EX)
    say('>>> another process holds pipeline-start.lock')
    p = L.gate('x'); held(L, p, 20); show(p, 'gate after 20s of lock contention (legacy 2s agent_timeout)')
    fcntl.flock(fd, fcntl.LOCK_UN); os.close(fd); say('>>> lock released'); end(p, 7); show(p, 'gate'); say(L.wakes())
    assert 'another start is registering' in L.wakes() and 'admitted after' in L.wakes() and 'refused' not in L.wakes()

say('\n' + json.dumps(results, indent=1))
