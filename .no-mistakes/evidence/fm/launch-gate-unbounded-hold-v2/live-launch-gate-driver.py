"""Drive the real launch gate (no proxy, real host readings) against a disposable HOME, run database, root home and pool."""
import os, signal, sqlite3, subprocess, sys, time, json, pathlib
SB = pathlib.Path(os.path.realpath(sys.argv[1])); TARGET = pathlib.Path(sys.argv[2]); BASE = SB / 'base'
LIMIT = max(1, os.cpu_count() // 3)
procs = []
def say(*a): print('[%6.1fs]' % (time.monotonic() - T0), *a, flush=True)
T0 = time.monotonic()
def sql(db, q, p=()):
    with sqlite3.connect(db) as c: c.execute(q, p)
def host(name, others=LIMIT, config=b'agent: [claude]\n', round_age=7, members=(('x', 'ci'),), activate=None):
    d = SB / name; d.mkdir(); (d / 'home/.no-mistakes').mkdir(parents=True); (d / 'fmhome/state').mkdir(parents=True)
    (d / 'pool').mkdir(mode=0o700)
    db = d / 'home/.no-mistakes/state.sqlite'
    with sqlite3.connect(db) as c:
        c.execute("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER, launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        c.execute('CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL, step_order INTEGER NOT NULL, status TEXT NOT NULL, agent_pid INTEGER, round_started_at INTEGER)')
        c.execute('CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)')
        c.execute("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
        # the observed CI-fix p99 (9461 s) as one completed invocation
        c.execute("INSERT INTO agent_invocations (id, run_id, step_name, purpose, started_at, completed_at, duration_ms, exit_status) VALUES ('h','old','ci','ci',1000,10461,9461000,'ok')")
        now = int(time.time())
        if activate:
            launcher = d / 'launcher'; launcher.write_text('exec %s/bin/fm-cpu-pass.sh launch-gate -- agent "$@"\n' % activate)
            subprocess.run(['bash', str(activate / 'bin/fm-cpu-pass.sh'), 'activate', '--gate', str(launcher)], check=True,
                           env=dict(os.environ, HOME=str(d / 'home'), FM_CPU_POOL_DIR=str(d / 'pool')))
        born = now + 60 if activate else now - 3600
        rows = [(r, s) for r, s in members] + [('other%d' % i, 'review') for i in range(others - sum(1 for _ in members))]
        for run, step in rows:
            (d / ('wt-' + run)).mkdir()
            c.execute("INSERT INTO runs (id,status,repo_id,worktree_dir,branch,created_at) VALUES (?, 'running','repo',?,?,?)", (run, str(d / ('wt-' + run)), 'fm/' + run, born))
            c.execute("INSERT INTO step_results (id,run_id,step_name,step_order,status,round_started_at) VALUES (?,?,?,1,'running',?)", (run + '-s', run, step, now - round_age))
    if config is not None: (d / 'home/.no-mistakes/config.yaml').write_bytes(config)
    env = {k: v for k, v in os.environ.items() if not (k.startswith('FM_') and k != 'FM_GATE_REFUSE_BYPASS')}
    env.update(HOME=str(d / 'home'), FM_HOME=str(d / 'fmhome'), FM_CPU_POOL_DIR=str(d / 'pool'), FM_DURATION_FILE='off')
    return d, db, env
def gate(tree, d, env, run, tag=None):
    tag = tag or run
    marker = d / (tag + '.agent')
    agent = ['/bin/sh', '-c', 'echo "agent ran: $(cat)"; touch "$1"; exit 7', 'agent', str(marker)]
    out = open(d / (tag + '.out'), 'w'); err = open(d / (tag + '.err'), 'w')
    p = subprocess.Popen(['bash', str(tree / 'bin/fm-cpu-pass.sh'), 'launch-gate', '--'] + agent, cwd=d / ('wt-' + run), env=env,
                         stdin=subprocess.PIPE, stdout=out, stderr=err, start_new_session=True)
    p.stdin.write(b'prompt'); p.stdin.close(); procs.append(p)
    return p, marker
def read(p): return p.read_text() if p.exists() else ''
def wakes(d): return read(d / 'fmhome/state/.wake-queue')
def wait(cond, what, secs=40):
    end = time.monotonic() + secs
    while not cond():
        if time.monotonic() > end: raise AssertionError('timed out: ' + what)
        time.sleep(0.1)
def dump(d, tag):
    for label, text in (('stderr', read(d / (tag + '.err'))), ('stdout', read(d / (tag + '.out'))), ('wake queue', wakes(d))):
        if text: print('  --- %s %s ---\n  ' % (tag, label) + text.strip().replace('\n', '\n  '))
def free(db, n=3):
    for i in range(n): sql(db, "UPDATE runs SET status='completed' WHERE id=?", ('other%d' % i,))
results = {}
def case(fn):
    say('=== ' + fn.__name__)
    try: fn(); results[fn.__name__] = 'pass'; say('PASS', fn.__name__)
    except Exception as e: results[fn.__name__] = 'FAIL %r' % e; say('FAIL', fn.__name__, repr(e))

def base_reproduces_reported_refusal():
    d, db, env = host('base-omitted')
    p, m = gate(BASE, d, env, 'x'); p.wait(timeout=40); dump(d, 'x')
    say('BASE exit', p.returncode, 'agent started:', m.exists())
    assert p.returncode == 75 and not m.exists() and 'hold bound reached' in read(d / 'x.err') and 'budget=1800s' in read(d / 'x.err')

def target_holds_under_every_config():
    variants = [('no-file', None), ('key-omitted', b'agent: [claude]\n'), ('zero', b'agent_timeout: "0"\n'), ('zero-seconds', b'agent_timeout: "0s"\n'),
                ('legacy-positive-9480s', b'agent_timeout: "9480s"\n'), ('unreadable-0000', b'agent_timeout: "240m"\n')]
    live = []
    for label, cfg in variants:
        d, db, env = host('hold-' + label, config=cfg, round_age=7)
        if label.startswith('unreadable'): os.chmod(d / 'home/.no-mistakes/config.yaml', 0)
        p, m = gate(TARGET, d, env, 'x'); live.append((label, d, db, p, m))
    for label, d, db, p, m in live: wait(lambda: 'held for capacity' in wakes(d), label + ' held')
    # past the former 12 s bound of the 9480s variant (9480 - 7 elapsed - 9461 p99) and well past a zero bound
    time.sleep(35)
    for label, d, db, p, m in live:
        say(label, 'after 35s: gate alive:', p.poll() is None, 'agent started:', m.exists(), 'refusals:', wakes(d).count('refused'))
        assert p.poll() is None and not m.exists() and 'refused' not in wakes(d) + read(d / 'x.err')
    for label, d, db, p, m in live:
        free(db); p.wait(timeout=40)
        say(label, 'capacity freed: exit', p.returncode, 'agent started:', m.exists(), read(d / 'x.out').strip())
        assert p.returncode == 7 and m.exists() and 'admitted after' in wakes(d) and 'refused' not in wakes(d)
    dump(live[1][1], 'x')

def base_legacy_positive_refuses_after_12s():
    d, db, env = host('base-legacy', config=b'agent_timeout: "9480s"\n')
    t = time.monotonic(); p, m = gate(BASE, d, env, 'x'); p.wait(timeout=60); dump(d, 'x')
    say('BASE exit', p.returncode, 'after %.0fs' % (time.monotonic() - t)); assert p.returncode == 75 and not m.exists() and 'hold bound reached' in read(d / 'x.err') and 'hold bound reached' in read(d / 'x.err')

def old_round_still_holds():
    d, db, env = host('old-round', round_age=10 * 86400)
    p, m = gate(TARGET, d, env, 'x'); wait(lambda: 'held for capacity' in wakes(d), 'held'); time.sleep(3)
    assert p.poll() is None and not m.exists() and 'refused' not in wakes(d)
    free(db); p.wait(timeout=40); say('round 10 days old: held then admitted, exit', p.returncode); assert p.returncode == 7

def readonly_legacy_ledger_is_ignored():
    for tree, label in ((BASE, 'base'), (TARGET, 'target')):
        d, db, env = host('ledger-' + label, config=b'agent_timeout: "240m"\n')
        f = d / 'pool/launch-holds.jsonl'; f.write_text(''); f.chmod(0o400)
        p, m = gate(tree, d, env, 'x')
        wait(lambda: p.poll() is not None or 'held for capacity' in wakes(d), label); time.sleep(3)
        say(label, 'exit', p.poll(), 'agent started', m.exists()); dump(d, 'x')
        if tree == TARGET:
            assert p.poll() is None and 'refused' not in wakes(d); free(db); p.wait(timeout=40); assert p.returncode == 7 and f.read_text() == ''
        else: assert p.poll() == 75

def unwritable_wake_still_refuses():
    d, db, env = host('nowake'); locked = d / 'locked'; locked.mkdir(mode=0o500)
    p, m = gate(TARGET, d, dict(env, FM_STATE_OVERRIDE=str(locked)), 'x'); p.wait(timeout=40); dump(d, 'x'); locked.chmod(0o700)
    assert p.returncode == 75 and not m.exists() and 'hold line not recorded' in read(d / 'x.err')

def unbounded_hold_is_cancellable():
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
        d, db, env = host('cancel-' + sig.name)
        p, m = gate(TARGET, d, env, 'x'); wait(lambda: 'held for capacity' in wakes(d), 'held'); time.sleep(1)
        os.killpg(p.pid, sig); p.wait(timeout=15); free(db); time.sleep(3)
        locked = []
        import fcntl
        for w in (d / 'pool').glob('pipeline-waiter-*'):
            with open(w) as h:
                try: fcntl.flock(h, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except OSError: locked.append(w.name)
        say(sig.name, 'exit', p.returncode, 'agent started', m.exists(), 'live waiters', locked)
        assert not m.exists() and not locked and p.returncode in ((130,) if sig == signal.SIGINT else (-sig,))

def fresh(tree, d, env, priority='merge-train'):
    marker = d / 'fresh-started'
    err = open(d / 'fresh.err', 'w')
    p = subprocess.Popen(['bash', str(tree / 'bin/fm-cpu-pass.sh'), 'pipeline-start', '--priority', priority, '--', 'touch', str(marker)],
                         env=env, cwd=d, stdin=subprocess.DEVNULL, stdout=err, stderr=err, start_new_session=True); procs.append(p)
    return p, marker

def counted_resumption_breaks_cycle():
    for tree, label in ((BASE, 'base'), (TARGET, 'target')):
        d, db, env = host('cycle-' + label, activate=tree, config=b'agent_timeout: "0s"\n' if tree == TARGET else b'agent_timeout: "240m"\n')
        f, fm = fresh(tree, d, env); wait(lambda: 'limit=%d basis=fallback' % LIMIT in read(d / 'fresh.err'), 'fresh held')
        p, m = gate(tree, d, env, 'x')
        if tree == BASE:
            time.sleep(12); say('BASE: fresh started', fm.exists(), 'resumption started', m.exists()); dump(d, 'x')
            assert not fm.exists() and not m.exists() and 'behind a higher-priority' in wakes(d)
            for q in (p, f): os.killpg(q.pid, signal.SIGKILL); q.wait()
        else:
            p.wait(timeout=40); say('TARGET: resumption exit', p.returncode, 'fresh started', fm.exists(), 'fresh alive', f.poll() is None); dump(d, 'x')
            print(read(d / 'fresh.err'))
            assert p.returncode == 7 and m.exists() and not fm.exists() and f.poll() is None
            free(db); f.wait(timeout=40); say('fresh after capacity freed: started', fm.exists(), 'exit', f.returncode); assert fm.exists()

def non_member_stays_behind_head():
    d, db, env = host('control', members=(('x', 'ci'), ('y', 'ci')))
    sql(db, "UPDATE runs SET ci_ready_at=1 WHERE id='x'")  # x is outside the counted set
    sql(db, "INSERT INTO runs (id,status,repo_id,branch,created_at) VALUES ('filler','running','repo','fm/filler',1)")
    sql(db, "INSERT INTO step_results (id,run_id,step_name,step_order,status) VALUES ('filler-s','filler','review',1,'running')")
    f, fm = fresh(TARGET, d, env); wait(lambda: 'basis=fallback' in read(d / 'fresh.err'), 'fresh held')
    os.killpg(f.pid, signal.SIGSTOP)  # the head stays queued and cannot take its turn
    free(db, 4)
    p, m = gate(TARGET, d, env, 'x'); wait(lambda: 'held for capacity' in wakes(d), 'x held'); time.sleep(8)
    say('non-member x behind stopped head, room available: started', m.exists()); dump(d, 'x')
    assert p.poll() is None and not m.exists() and 'behind a higher-priority or earlier start' in wakes(d)
    q, n = gate(TARGET, d, env, 'y'); q.wait(timeout=40)
    say('counted y behind the same head: exit', q.returncode, 'started', n.exists(), '| x started', m.exists()); dump(d, 'y')
    assert q.returncode == 7 and n.exists() and not m.exists()
    os.killpg(f.pid, signal.SIGCONT); f.wait(timeout=40); p.wait(timeout=40)
    say('head resumed: fresh started', fm.exists(), '| x exit', p.returncode); assert fm.exists() and p.returncode == 7

def counted_resumption_without_fit_waits():
    d, db, env = host('member-nofit', others=LIMIT + 3)
    f, fm = fresh(TARGET, d, env); wait(lambda: 'basis=fallback' in read(d / 'fresh.err'), 'fresh held')
    p, m = gate(TARGET, d, env, 'x'); wait(lambda: 'held for capacity' in wakes(d), 'held'); time.sleep(10)
    say('counted resumption on an over-full host: started', m.exists(), 'alive', p.poll() is None); dump(d, 'x')
    assert p.poll() is None and not m.exists() and not fm.exists()

say('host cpus', os.cpu_count(), 'count-fallback limit', LIMIT)
try:
    for c in [globals()[n] for n in sys.argv[3:]]: case(c)
finally:
    for p in procs:
        if p.poll() is None:
            try: os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError: pass
print(json.dumps(results, indent=1))
