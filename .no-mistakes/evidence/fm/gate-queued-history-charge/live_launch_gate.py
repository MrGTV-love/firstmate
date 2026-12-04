"""Live drive of `bin/fm-cpu-pass.sh launch-gate`: no shims, real sysctl / vm_stat / process census.

Disposable HOME, NM_HOME, FM_HOME and pool under SCRATCH. Every helper process ends on its own: leftovers and
agents watch a release file, and a gate ends once its throwaway run database no longer holds it.
Usage: live_launch_gate.py SCRATCH TREE BASE_TREE SECTION...
"""
import json, os, re, socket, sqlite3, subprocess, sys, time
from pathlib import Path

D, TREE, BASE = (Path(a) for a in sys.argv[1:4])
SECTIONS = sys.argv[4:]
GIB = 1024 ** 3
procs, hosts = [], []

AGENT = D / 'agent.py'
AGENT.write_text("import os,sys,time,pathlib\nf=pathlib.Path(sys.argv[1]);r=sys.argv[2]\n(f/(r+'.agent')).write_text(str(os.getpid()))\n"
                 "end=time.time()+900\nwhile not (f/(r+'.release')).exists() and time.time()<end: time.sleep(.05)\n")
LEFT = D / 'leftover.py'
LEFT.write_text("import sys,time,pathlib\nend=time.time()+600\nwhile not pathlib.Path(sys.argv[1]).exists() and time.time()<end: time.sleep(.05)\n")


def sh(*a):
    return subprocess.check_output(a, text=True)


def available():
    vm = sh('/usr/bin/vm_stat')
    page = int(re.search(r'page size of (\d+)', vm)[1])
    return page * sum(int(re.search(r'^%s:\s*(\d+)' % n, vm, re.M)[1])
                      for n in ('Pages free', 'File-backed pages', 'Pages purgeable'))


def host(name, runs, share, activated=True, repo='repo'):
    f = D / name
    home = f / 'home'
    nm = home / '.no-mistakes'
    fm = f / 'fmhome'
    nm.mkdir(parents=True)
    (fm / 'state').mkdir(parents=True)
    (f / 'pool').mkdir()
    db = nm / 'state.sqlite'
    with sqlite3.connect(db) as c:
        c.execute("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER DEFAULT (CAST(strftime('%s','now') AS INTEGER)), launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        c.execute('CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL, step_order INTEGER NOT NULL, status TEXT NOT NULL, agent_pid INTEGER, round_started_at INTEGER)')
        c.execute('CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)')
        c.execute("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
        c.execute("INSERT INTO agent_invocations (id,run_id,step_name,purpose,started_at,completed_at,duration_ms,exit_status) VALUES ('old','old','ci','ci',1000,1060,60000,'ok')")
        for r in runs:
            wt = nm / 'worktrees' / 'repo' / r
            wt.mkdir(parents=True)
            c.execute("INSERT INTO runs (id,status,repo_id,worktree_dir,branch) VALUES (?, 'running', ?, ?, ?)", (r, repo, str(wt), 'fm/' + r))
            c.execute("INSERT INTO step_results VALUES (?, ?, 'ci', 1, 'fixing', NULL, ?)", (r + '-s', r, int(time.time()) + 1))
            c.execute("INSERT INTO agent_invocations (id,run_id,step_name,purpose,started_at,completed_at,duration_ms,exit_status,session_key,agent) VALUES (?,?,'review','review',1,2,1,'ok',?,'acp:omp')", ('omp-' + r, r, 'omp-key-' + r))
    (nm / 'config.yaml').write_text('agent: [claude]\nagent_timeout: "240m"\n')
    total = int(sh('/usr/sbin/sysctl', '-n', 'hw.memsize'))
    av = available()
    unit = int(av * share)
    peaks = {'no-mistakes:repo/p%d' % i: dict(peak_bytes=unit, samples=2, incomplete_samples=0, first_seen='x', last_seen='x', max_gap_seconds=0) for i in range(4)}
    (fm / 'state' / '.memory-calibration.json').write_text(json.dumps(dict(schema='fm-memory-calibration.v1', host=socket.gethostname(), total_bytes=total, runs=peaks, pressured=None)))
    (fm / 'state' / 'memory-readings.jsonl').write_text(json.dumps(dict(host=socket.gethostname(), total_bytes=total, errors=[], runs={'no-mistakes:r/a': {'rss_bytes': GIB // 4}, 'no-mistakes:r/b': {'rss_bytes': GIB}})) + '\n')
    if activated:
        (f / 'pool' / 'gate-activation.json').write_text(json.dumps(dict(activated_at=int(time.time()) - 1000, gate_sha256='0' * 64)))
    env = {k: v for k, v in os.environ.items() if not k.startswith(('FM_', 'NO_MISTAKES', 'CASE_', 'NM_'))}
    env.update(HOME=str(home), NM_HOME=str(nm), FM_HOME=str(fm), FM_CPU_POOL_DIR=str(f / 'pool'))
    hosts.append((f, runs))
    print('\n=== %s: real available=%.1f GiB, calibrated R=S=%.1f GiB, activation record=%s' % (name, av / GIB, unit / GIB, activated), flush=True)
    return f, nm, env


def spawn(args, **kw):
    p = subprocess.Popen(args, start_new_session=True, **kw)
    procs.append(p)
    return p


def gate(tree, f, nm, env, r):
    return spawn(['bash', str(tree / 'bin/fm-cpu-pass.sh'), 'launch-gate', '--', sys.executable, str(AGENT), str(f), r],
                 env=env, cwd=str(nm / 'worktrees/repo' / r), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                 stderr=open(f / (r + '.log'), 'w'))


def leftover(f, nm, r, kind='plain'):
    rel = f / 'leftover.release'
    if kind == 'plain':
        argv = [sys.executable, str(LEFT), str(rel)]
    elif kind == 'lookalike-sampler':
        argv = [sys.executable, str(LEFT), str(rel), str(TREE / 'bin/fm-proc-info.py'), 'memory']
    else:  # a parent in the worktree whose child moved to /
        argv = ['/bin/bash', '-c', '(cd / && exec "$1" "$2" "$3") & wait', 'tree', sys.executable, str(LEFT), str(rel)]
    p = spawn(argv, cwd=str(nm / 'worktrees/repo' / r))
    print('leftover (%s) pid %d started in run %s worktree' % (kind, p.pid, r), flush=True)
    return rel, p


def release_leftover(left):
    left[0].touch()
    left[1].wait(timeout=30)
    print('  leftover exited', flush=True)


def log(f, r):
    p = f / (r + '.log')
    return p.read_text() if p.exists() else ''


def lines(f, r, kind):
    return [l for l in log(f, r).splitlines() if 'launch-gate ' + kind in l and 'projected=' in l]


def short(line):
    keep = [line.split(': ', 2)[1]]
    for k in ('counted', 'projected', 'budget', 'reservation', 'slack', 'reserved', 'holding_only', 'base_need'):
        m = re.search(r'\b%s=(\[[^\]]*\]|\S+)' % k, line)
        if m:
            keep.append('%s=%s' % (k, m[1]))
    return ' '.join(keep)


def show(f, r, kind='waiting'):
    found = lines(f, r, kind)
    print('  [gate %s] %s' % (r, short(found[-1]) if found else '(no %s line) %s' % (kind, log(f, r)[-500:])), flush=True)


def started(f, runs):
    return [r for r in runs if (f / (r + '.agent')).exists()]


def until(pred, secs=100):
    end = time.time() + secs
    while time.time() < end:
        if pred():
            return True
        time.sleep(0.2)
    return False


def result(name, ok):
    print('RESULT %s: %s' % ('PASS' if ok else 'FAIL', name), flush=True)


def peaks(f, value):
    """Rewrite the throwaway calibration's run peaks (R = S = value); return the previous text."""
    cal = f / 'fmhome/state/.memory-calibration.json'
    before = cal.read_text()
    data = json.loads(before)
    for entry in data['runs'].values():
        entry['peak_bytes'] = value
    cal.write_text(json.dumps(data))
    return before


def stop():
    """End every helper without signals: release leftovers and agents, then shrink the throwaway reservations so gates are admitted and leave."""
    for f, runs in hosts:
        (f / 'leftover.release').touch()
        for r in runs:
            (f / (r + '.release')).touch()
        if (f / 'native').exists():
            (f / 'native/processes.json').write_text(sh(sys.executable, str(TREE / 'bin/fm-proc-info.py'), 'memory'))
        peaks(f, 1 << 20)  # every still-queued gate now fits and leaves
    if not until(lambda: all(p.poll() is not None for p in procs), 90):
        print('STILL RUNNING:', [p.pid for p in procs if p.poll() is None], flush=True)
    procs.clear()
    hosts.clear()


def start_all(tree, f, nm, env, runs):
    for r in runs:
        gate(tree, f, nm, env, r)
        time.sleep(0.3)


def seven():
    for tree, label in ((BASE, 'base'), (TREE, 'target')):
        runs = 'abcdefg'
        f, nm, env = host(label + '-seven-runs', runs, 0.3)
        leftover(f, nm, 'g')
        real = peaks(f, 1 << 40)  # nobody fits until all seven are queued
        start_all(tree, f, nm, env, runs)
        until(lambda: len(list((f / 'pool').glob('pipeline-waiter-*.lock'))) == 7, 60)
        (f / 'fmhome/state/.memory-calibration.json').write_text(real)
        until(lambda: started(f, runs), 60)
        time.sleep(3)
        s = sorted(started(f, runs), key=lambda r: (f / (r + '.agent')).stat().st_mtime_ns)
        print('  agents started while a stray lives beside g:', s, flush=True)
        if s:
            show(f, s[0], 'admitted')
        else:
            show(f, 'a')
        if label == 'base':
            result('base control: seven queued runs, nobody admitted', not s)
        else:
            got = lines(f, s[0], 'admitted') if s else []
            charged = re.findall(r'(\w):ci-unproven', short(got[-1])) if got else []
            print('  runs charged history in the admitting decision:', charged, flush=True)
            result('target: a run is admitted (%d fit in all) and its admitting decision charges only the stray run g' % len(s),
                   bool(s) and 'g' not in s and charged == ['g'])
        stop()


def tworuns():
    for tree, label in ((BASE, 'base'), (TREE, 'target')):
        f, nm, env = host(label + '-two-runs', 'ab', 0.7)
        left = leftover(f, nm, 'b')
        real = peaks(f, 1 << 40)  # nobody fits until both are queued
        start_all(tree, f, nm, env, 'ab')
        until(lambda: len(list((f / 'pool').glob('pipeline-waiter-*.lock'))) == 2, 60)
        (f / 'fmhome/state/.memory-calibration.json').write_text(real)
        time.sleep(70)
        show(f, 'a')
        held = not started(f, 'ab') and 'b:ci-unproven' in log(f, 'a')
        if label == 'target':
            held = held and 'a:waiter' in log(f, 'a')
        result('%s: leftover beside b, nothing starts and b is charged history' % label, held)
        release_leftover(left)
        ok = until(lambda: started(f, 'ab'), 100)
        if label == 'base':
            time.sleep(40)
            show(f, 'a')
            result('base control: gate-only runs stay deadlocked after the leftover is gone', not started(f, 'ab'))
        else:
            s = started(f, 'ab')
            print('  agents started once only gates remain:', s, flush=True)
            if s:
                show(f, s[0], 'admitted')
            result('target: a run starts once each queued run holds only its gate (real census)', ok and len(s) == 1)
            if len(s) == 1:
                other = ({'a', 'b'} - set(s)).pop()
                (f / (s[0] + '.release')).touch()
                with sqlite3.connect(nm / 'state.sqlite') as c:
                    c.execute("UPDATE runs SET status='completed' WHERE id=?", (s[0],))
                ok = until(lambda: started(f, other), 90)
                show(f, other, 'admitted')
                result('after the first run completes, queued run %s starts too' % other, ok)
        stop()


def preactivation():
    for kind in ('plain', 'lookalike-sampler'):
        f, nm, env = host('preactivation-' + kind, 'x', 0.7, activated=False)
        left = leftover(f, nm, 'x', kind)
        start_all(TREE, f, nm, env, 'x')
        time.sleep(15)
        show(f, 'x')
        result('pre-activation, %s leftover keeps x charged and waiting' % kind, not started(f, 'x') and 'x:ci-unproven' in log(f, 'x'))
        release_leftover(left)
        ok = until(lambda: started(f, 'x'), 120)
        show(f, 'x', 'admitted')
        result('pre-activation, x starts once only its gate remains (%s)' % kind, ok)
        stop()


def guards():
    f, nm, env = host('descendant-outside-cwd', 'x', 0.7)
    leftover(f, nm, 'x', 'tree')
    start_all(TREE, f, nm, env, 'x')
    time.sleep(15)
    show(f, 'x')
    result('leftover tree with a child outside the worktree keeps x waiting', not started(f, 'x') and 'x:ci-unproven' in log(f, 'x'))
    stop()

    f, nm, env = host('unknown-repo', 'x', 0.7, repo=None)
    start_all(TREE, f, nm, env, 'x')
    time.sleep(15)
    show(f, 'x')
    result('unknown repository: gate-only run is still charged and waits', not started(f, 'x') and 'x:ci-unproven' in log(f, 'x'))
    stop()

    f, nm, env = host('not-queued-run', 'ax', 0.7)
    with sqlite3.connect(nm / 'state.sqlite') as c:
        c.execute("UPDATE step_results SET status='running' WHERE run_id='a'")
    start_all(TREE, f, nm, env, 'x')
    time.sleep(15)
    show(f, 'x')
    result('CI run a that is not queued keeps its history R, x waits', not started(f, 'x') and 'a:ci-unproven' in log(f, 'x'))
    stop()

    f, nm, env = host('empty-process-list', 'ab', 0.7)
    nat = f / 'native'
    nat.mkdir()
    (nat / 'sysctl').write_text(sh('/usr/sbin/sysctl', '-n', 'hw.memsize', 'kern.memorystatus_vm_pressure_level', 'vm.swapusage'))
    (nat / 'vm_stat').write_text(sh('/usr/bin/vm_stat'))
    (nat / 'processes.json').write_text('[]')
    start_all(TREE, f, nm, dict(env, FM_MEMORY_FIXTURE_DIR=str(nat)), 'ab')
    time.sleep(20)
    print('  ' + log(f, 'a').splitlines()[-1].split(' checkout=')[0], flush=True)
    result('empty process list: the gate rejects the reading and admits nobody', not started(f, 'ab') and 'no resident processes readable' in log(f, 'a'))
    stop()


def census():
    for tree, label in ((BASE, 'base'), (TREE, 'target')):
        nm = D / ('census-' + label)
        wt = nm / 'worktrees/repo/x'
        wt.mkdir(parents=True)
        rel = nm / 'release'
        other = subprocess.Popen([sys.executable, str(LEFT), str(rel)], cwd=str(wt))
        p = subprocess.Popen([sys.executable, str(tree / 'bin/fm-proc-info.py'), 'memory'], cwd=str(wt),
                             env=dict(os.environ, NM_HOME=str(nm)), stdout=subprocess.PIPE, text=True)
        rows = json.loads(p.communicate()[0])
        rel.touch()
        other.wait(timeout=30)
        mine = [(r['pid'], r['comm']) for r in rows if r['run'] == 'no-mistakes:repo/x']
        print('\n=== census %s: reader pid %d, other pid %d, rows attributed to run x: %s (total rows %d)' % (label, p.pid, other.pid, mine, len(rows)), flush=True)
        listed = p.pid in [r['pid'] for r in rows]
        if label == 'base':
            result('base control: the census counts its own reader', listed)
        else:
            result('target: census omits only its own reader; the other process is still counted', not listed and other.pid in [m[0] for m in mine])


try:
    for name in SECTIONS:
        {'tworuns': tworuns, 'seven': seven, 'preactivation': preactivation, 'guards': guards, 'census': census}[name]()
finally:
    stop()
