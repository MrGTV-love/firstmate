#!/usr/bin/env python3
"""Live launch-gate driver: real engine, real host memory/process readings; disposable HOME, FM_HOME, pool, run DB.
Usage: live_launch_gate.py TARGET_REPO BASE_TREE"""
import fcntl, glob, json, os, re, signal, socket, sqlite3, subprocess, sys, tempfile, time
from pathlib import Path
TARGET, BASE = Path(sys.argv[1]), Path(sys.argv[2])
ROOT = Path(tempfile.mkdtemp(prefix='gate-live-'))
GIB = 2**30
TOTAL = int(subprocess.check_output(['sysctl', '-n', 'hw.memsize']))
T0 = time.time()
procs = []
def say(*a): print('[%6.1fs]' % (time.time()-T0), *a, flush=True)

def calibrate(f, gib):
    run = dict(peak_bytes=int(gib*GIB), samples=2, incomplete_samples=0, first_seen='x', last_seen='x', max_gap_seconds=0)
    p = f/'fm/state/.memory-calibration.json'
    t = p.with_suffix('.new')
    t.write_text(json.dumps(dict(schema='fm-memory-calibration.v1', host=socket.gethostname(), total_bytes=TOTAL,
        runs={'no-mistakes:r/a': run, 'no-mistakes:r/b': run, 'no-mistakes:r/c': run}, pressured=None)))
    t.replace(p)

def host(name, config=None, history_ms=9461000, others=1, demand=100000):
    """demand GiB per run: 100000 can never fit beside another run on this host. None: no calibration (count fallback)."""
    f = ROOT/name
    (f/'home/.no-mistakes').mkdir(parents=True); (f/'fm/state').mkdir(parents=True)
    if config is not None: (f/'home/.no-mistakes/config.yaml').write_bytes(config)
    db = f/'home/.no-mistakes/state.sqlite'
    with sqlite3.connect(db) as c:
        c.execute("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER DEFAULT (CAST(strftime('%s','now') AS INTEGER)), launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        c.execute('CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, step_order INTEGER, status TEXT, agent_pid INTEGER, round_started_at INTEGER)')
        c.execute('CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)')
        c.execute("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
        for run, step in [('x', 'ci')] + [('y%d' % i, 'review') for i in range(others)]:
            (f/('wt-'+run)).mkdir()
            c.execute("INSERT INTO runs (id,status,repo_id,worktree_dir,branch) VALUES (?,'running','repo',?,?)", (run, str(f/('wt-'+run)), 'fm/'+run))
            c.execute("INSERT INTO step_results VALUES (?,?,?,1,'running',NULL,?)", (run+'s', run, step, int(time.time())))
        c.execute("INSERT INTO agent_invocations (id,run_id,step_name,purpose,started_at,completed_at,duration_ms,exit_status) VALUES ('h','old','ci','ci',1000,?,?,'ok')", (1000+history_ms//1000, history_ms))
    if demand is not None: calibrate(f, demand)
    (f/'pool').mkdir()
    if demand is None:  # count fallback case: a deployed pool has its activation record, so run x's history is complete
        (f/'pool/gate-activation.json').write_text(json.dumps(dict(activated_at=int(time.time())-10, gate_sha256='0'*64)))
    env = {k: v for k, v in os.environ.items() if not k.startswith(('FM_', 'NO_MISTAKES'))}
    env.update(HOME=str(f/'home'), FM_HOME=str(f/'fm'), FM_CPU_POOL_DIR=str(f/'pool'), FM_DURATION_FILE='off')
    return f, db, env

def launch(f, env, args, name, cwd):
    out = open(f/(name+'.log'), 'w')
    p = subprocess.Popen(['bash'] + args, env=env, cwd=cwd, stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
    procs.append(p); return p

def gate(f, env, tree=TARGET, name='gate'):
    agent = ['/bin/sh', '-c', 'echo agent-ran-with "$@"; touch "%s"; exit 7' % (f/(name+'.agent')), 'sh', '-p', '--flag']
    return launch(f, env, [str(tree/'bin/fm-cpu-pass.sh'), 'launch-gate', '--'] + agent, name, f/'wt-x')

log = lambda f, n='gate': (f/(n+'.log')).read_text()
wakes = lambda f: (f/'fm/state/.wake-queue').read_text() if (f/'fm/state/.wake-queue').exists() else ''
def wait(pred, what, secs=120):
    end = time.time()+secs
    while not pred():
        assert time.time() < end, 'timed out: ' + what
        time.sleep(0.1)
def show(label, text):
    for l in text.strip().splitlines(): print('      %s| %s' % (label, l[:420]))

results = {}
completed = False
ONLY_E = os.environ.get('ONLY_E')
def check(name, cond, *detail):
    results[name] = results.get(name, True) and bool(cond)
    say(('PASS ' if cond else 'FAIL ') + name, *([] if cond else detail))

try:
    say('workspace', ROOT, 'target', TARGET)
    if not ONLY_E:
        say('== A. BASE engine reproduces the reported failure (no agent_timeout, CI-fix p99 9461s, no capacity)')
        f, db, env = host('base-incident', config=b'agent: [claude]\n')
        p = gate(f, env, tree=BASE); rc = p.wait(60)
        show('base', log(f)); show('base-wake', wakes(f))
        check('base-reproduces-hold_bound=0s-refusal', rc == 75 and 'hold_bound=0s budget=1800s' in log(f) and not (f/'gate.agent').exists(), rc)

        say('== B. TARGET engine, every config shape; plus the base engine with explicit 20s budget (former bound ~19s)')
        cfgs = {'incident-key-omitted': b'agent: [claude]\n', 'no-file': None, 'zero': b'agent_timeout: "0"\n',
                'zero-seconds': b'agent_timeout: "0s"\n', 'legacy-20s': b'agent_timeout: "20s"\n', 'invalid-utf8': b'agent_timeout: 20s\n\xff\xfe\n'}
        cases = {}
        for n, c in cfgs.items():
            f, db, env = host('new-'+n, config=c, history_ms=1000 if n == 'legacy-20s' else 9461000)
            cases[n] = (f, gate(f, env))
        bf, db, benv = host('base-20s', config=cfgs['legacy-20s'], history_ms=1000)
        base_p = gate(bf, benv, tree=BASE); base_start = time.time()
        rc = base_p.wait(90)
        say('base with 20s budget exited %s after %.1fs' % (rc, time.time()-base_start)); show('base', log(bf))
        check('base-refuses-at-explicit-former-bound', rc == 75 and 'hold bound reached' in log(bf), rc)
        wait(lambda: all('held for capacity' in wakes(f) for f, _ in cases.values()), 'all held')
        time.sleep(max(0, 75 - (time.time()-base_start)))
        for n, (f, p) in cases.items():
            check('held-past-former-bound[%s]' % n, p.poll() is None and not (f/'gate.agent').exists() and 'refused' not in wakes(f)+log(f)
                  and len(re.findall('launch-gate waiting:', log(f))) >= 2, log(f))
        f, p = cases['incident-key-omitted']
        show('held', log(f)); show('held-wake', wakes(f))
        subprocess.run(['bash', str(TARGET/'bin/fm-cpu-pass.sh'), 'status'], env=dict(os.environ, FM_CPU_POOL_DIR=str(f/'pool')), stdout=subprocess.DEVNULL)
        say('-- capacity returns (recorded per-run demand drops to 1 MiB)')
        for n, (f, p) in cases.items(): calibrate(f, 0.001)
        for n, (f, p) in cases.items():
            rc = p.wait(90)
            check('admitted-once-fit-exit-status-passed[%s]' % n, rc == 7 and (f/'gate.agent').exists() and 'agent-ran-with -p --flag' in log(f)
                  and 'admitted after' in wakes(f) and 'refused' not in wakes(f), rc, log(f))
        f, p = cases['incident-key-omitted']
        show('admitted', log(f)); show('wake-queue', wakes(f))

        say('== C. Signals during an unbounded hold: gate ends, agent never starts, the queue is left free')
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGKILL):
            f, db, env = host('signal-%s' % sig.name)
            p = gate(f, env); wait(lambda: 'held for capacity' in wakes(f), 'held')
            os.kill(p.pid, sig); rc = p.wait(30)
            calibrate(f, 0.001); time.sleep(1.5)
            ran = (f/'gate.agent').exists()
            q = gate(f, env, name='retry'); rc2 = q.wait(60)
            say(sig.name, 'exit', rc, 'agent ran:', ran, '; retry exit', rc2)
            check('signal-during-hold[%s]' % sig.name, rc not in (0, 7, 75) and not ran and rc2 == 7, rc, rc2, log(f))

        say('== D. A hold whose wake cannot be written refuses visibly instead of waiting silently forever')
        f, db, env = host('unwritable')
        (f/'locked').mkdir(); (f/'locked').chmod(0o500)
        p = gate(f, dict(env, FM_STATE_OVERRIDE=str(f/'locked'))); rc = p.wait(60); (f/'locked').chmod(0o700)
        show('gate', log(f))
        check('unrecorded-hold-refuses', rc == 75 and 'hold line not recorded' in log(f) and not (f/'gate.agent').exists(), rc)

    say('== E. Counted CI resumption behind a higher-class start that cannot fit (count fallback, 18 CPUs -> limit 6)')
    for label, ready in (('counted', False), ('not-counted', True)):
        f, db, env = host('head-'+label, others=5 if not ready else 6, demand=None)
        if ready:
            with sqlite3.connect(db) as c: c.execute("UPDATE runs SET ci_ready_at=1 WHERE id='x'")
        marker = f/'fresh-started'
        fresh = launch(f, env, [str(TARGET/'bin/fm-cpu-pass.sh'), 'pipeline-start', '--priority', 'merge-train', '--', 'touch', str(marker)], 'fresh', f/'fm')
        wait(lambda: 'basis=fallback' in log(f, 'fresh'), 'fresh held')
        p = gate(f, env)
        if not ready:
            try:
                wait(lambda: p.poll() is not None, 'counted resumption admitted', 30)
            except AssertionError:
                show('gate-stuck', log(f)); raise
            rc = p.returncode
            show('fresh', log(f, 'fresh')); show('gate', log(f))
            check('counted-resumption-passes-stuck-head', rc == 7 and fresh.poll() is None and not marker.exists(), rc)
        else:
            time.sleep(6); show('gate', log(f))
            check('non-member-stays-behind-head', p.poll() is None and not (f/'gate.agent').exists() and 'behind a higher-priority' in log(f), log(f))
        with sqlite3.connect(db) as c: c.execute("UPDATE runs SET status='completed' WHERE id LIKE 'y%'")
        frc = fresh.wait(60)
        grc = p.wait(60)
        check('both-eventually-start[%s]' % label, frc == 0 and marker.exists() and grc == 7, frc, grc, log(f))
    completed = True
finally:
    for p in procs:
        if p.poll() is None:
            os.killpg(p.pid, signal.SIGKILL); p.wait()
    import shutil; shutil.rmtree(ROOT, ignore_errors=True)
    say('SUMMARY', json.dumps(results, indent=1))
    say('all passed' if completed and results and all(results.values()) else 'FAILURES or aborted')
