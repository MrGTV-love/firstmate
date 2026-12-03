import importlib.util, json, os, shutil, signal, socket, sqlite3, subprocess, sys, time
from pathlib import Path
HEAD, BASE, ROOT = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
PY = sys.executable; GIB = 2**30
TOTAL = int(subprocess.check_output(['sysctl','-n','hw.memsize']))
spawned = []
def say(*a): print(*a, flush=True)

def available():
    out = subprocess.check_output(['/usr/bin/vm_stat'], text=True); import re
    page = int(re.search(r'page size of (\d+)', out)[1])
    return sum(int(re.search('^'+n+r':\s*(\d+)\.', out, re.M)[1]) for n in ('Pages free','File-backed pages','Pages purgeable'))*page
import threading

NATIVE = ROOT.parent/(ROOT.name+'-native'); NATIVE.mkdir(parents=True, exist_ok=True)
def put(name, text):
    (NATIVE/(name+'.tmp')).write_text(text); os.replace(NATIVE/(name+'.tmp'), NATIVE/name)
def feed_once():
    out = lambda c: subprocess.run(c, capture_output=True, text=True, check=True, env=dict(os.environ, LC_ALL='C')).stdout
    lines = out(['/usr/sbin/sysctl','-n','hw.memsize','kern.memorystatus_vm_pressure_level','vm.swapusage']).splitlines()
    lines[1] = '1'
    put('sysctl', '\n'.join(lines)+'\n'); put('vm_stat', out(['/usr/bin/vm_stat']))
    put('processes.json', out([PY, str(HEAD/'bin/fm-proc-info.py'), 'memory']))
def feeder():
    while True:
        try: feed_once()
        except Exception as e: print('feed error', e, flush=True)
        time.sleep(0.4)
feed_once(); threading.Thread(target=feeder, daemon=True).start()
say('memory reading: live host sysctl/vm_stat/process memory refreshed every 0.4s; the ONLY altered fact is pressure level -> 1 (this loaded host oscillates to 2, which defers every start)')
say('host reading; available now %.1f GiB, native pressure level %s' % (available()/2**30, subprocess.check_output(['sysctl','-n','kern.memorystatus_vm_pressure_level'],text=True).strip()))

AGENT = r'''import os, subprocess, sys, time
folder, run, mode = sys.argv[1], sys.argv[2], sys.argv[3]
def note(name, text):
    open(os.path.join(folder, name + '.tmp'), 'w').write(text); os.replace(os.path.join(folder, name + '.tmp'), os.path.join(folder, name))
if mode in ('leftover', 'live'):
    p = subprocess.Popen([sys.executable, '-c', "import time,os,sys; b=bytearray(os.urandom(1<<20))*45; open(sys.argv[1],'w').close(); time.sleep(900)",
        os.path.join(folder, run + '.alloc')], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    note(run + '.child', str(p.pid))
    while not os.path.exists(os.path.join(folder, run + '.alloc')): time.sleep(0.05)
if mode == 'onlystuck':  # hand the unread pty master to the observer outside the attempt, then exit
    import pty, socket
    pid, m = pty.fork()
    if pid == 0: os.execv('/bin/sh', ['sh', '-c', 'printf hello; exit 0'])
    s = socket.socket(socket.AF_UNIX); os.chdir(folder); s.connect('m.sock'); socket.send_fds(s, [b'x'], [m]); s.close()
    note(run + '.child', str(pid))
    time.sleep(2)
if mode == 'stuck':  # a detached holder keeps a pty master it never reads; the shell on that pty sticks mid-exit
    holder = "import os,pty,sys,time\npid,m=pty.fork()\nif pid==0: os.execv('/bin/sh',['sh','-c','printf hello; exit 0'])\nopen(sys.argv[1],'w').write(str(pid))\ntime.sleep(900)"
    p = subprocess.Popen([sys.executable, '-c', holder, os.path.join(folder, run + '.stuck')], start_new_session=True,
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    note(run + '.child', str(p.pid))
    time.sleep(2)
note(run + '.ready', str(os.getpid()))
if mode == 'live':
    while not os.path.exists(os.path.join(folder, run + '.release')): time.sleep(0.05)
'''

def sql(db, q, p=()):
    with sqlite3.connect(db) as c: c.execute(q, p)

def calib(f, peak, active=GIB):
    s = f/'fmhome/state'; s.mkdir(parents=True, exist_ok=True); h = socket.gethostname()
    (s/'memory-readings.jsonl').write_text(json.dumps(dict(host=h,total_bytes=TOTAL,errors=[],runs={'no-mistakes:r/a':dict(rss_bytes=int(active)),'no-mistakes:r/b':dict(rss_bytes=int(5*active))}))+'\n')
    runs = {'no-mistakes:repo/run-%d'%i: dict(peak_bytes=int(peak),samples=2,incomplete_samples=0,first_seen='x',last_seen='x',max_gap_seconds=0) for i in range(10)}
    (s/'.memory-calibration.json').write_text(json.dumps(dict(schema='fm-memory-calibration.v1',host=h,total_bytes=TOTAL,runs=runs,pressured=None)))

def world(name):
    f = ROOT/name; (f/'home/.no-mistakes').mkdir(parents=True)
    (f/'home/.no-mistakes/config.yaml').write_text('agent: [claude]\nagent_timeout: "240m"\n')
    db = f/'home/.no-mistakes/state.sqlite'
    with sqlite3.connect(db) as c:
        c.execute("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER DEFAULT (CAST(strftime('%s','now') AS INTEGER)), launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        c.execute('CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL, step_order INTEGER NOT NULL, status TEXT NOT NULL, agent_pid INTEGER, round_started_at INTEGER)')
        c.execute('CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)')
        c.execute("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
        c.execute("INSERT INTO agent_invocations (id,run_id,step_name,purpose,started_at,completed_at,duration_ms,exit_status) VALUES ('o','old','ci','ci',1,2,60000,'ok')")
    (f/'agent.py').write_text(AGENT); calib(f, GIB)
    env = {k:v for k,v in os.environ.items() if not k.startswith(('FM_','NM_','NO_MISTAKES'))}
    env.update(FM_MEMORY_FIXTURE_DIR=str(NATIVE), HOME=str(f/'home'), FM_HOME=str(f/'fmhome'), FM_CPU_POOL_DIR=str(f/'pool'))
    (f/'gatefile').write_text('gate\n')
    r = subprocess.run(['bash', str(HEAD/'bin/fm-cpu-pass.sh'),'activate','--gate',str(f/'gatefile')], env=env, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    time.sleep(1.1)
    return f, db, env

def add_run(f, db, run):
    (f/('wt-'+run)).mkdir()
    sql(db,"INSERT INTO runs (id,status,repo_id,worktree_dir,branch) VALUES (?, 'running','repo',?,?)",(run,str(f/('wt-'+run)),'fm/'+run))
    sql(db,"INSERT INTO step_results (id,run_id,step_name,step_order,status,round_started_at) VALUES (?,?,'ci',1,'running',?)",(run+'-s',run,int(time.time())+1))

def wait(path, secs=90):
    end = time.time()+secs
    while not path.exists():
        assert time.time() < end, 'timeout '+str(path); time.sleep(0.1)

def gate(f, db, env, run, mode):
    add_run(f, db, run)
    err = open(f/(run+'.gate.log'),'w')
    p = subprocess.Popen(['bash',str(HEAD/'bin/fm-cpu-pass.sh'),'launch-gate','--',PY,str(f/'agent.py'),str(f),run,mode], env=env, cwd=f/('wt-'+run), stderr=err, stdout=subprocess.DEVNULL, stdin=subprocess.DEVNULL, start_new_session=True)
    spawned.append(p.pid)
    try: wait(f/(run+'.ready'))
    except AssertionError:
        say((f/(run+'.gate.log')).read_text()[-2000:]); raise
    spawned.append(int((f/(run+'.child')).read_text()))
    return p

def start(engine, f, env, label, secs=20, pool=None):
    log = f/(label+'.log'); pool = pool or f/('pool-'+label)
    if not pool.exists(): shutil.copytree(f/'pool', pool, symlinks=True)
    with open(log,'w') as out:
        p = subprocess.Popen(['bash',str(engine/'bin/fm-cpu-pass.sh'),'pipeline-start','--','echo','COMMAND-RAN'], env=dict(env,FM_CPU_POOL_DIR=str(pool)), cwd=f, stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
        time.sleep(secs/2.0) if p.poll() is None else None
        import re
        for pid in sorted(set(re.findall(r'process (\d+) could be', log.read_text())))[-2:]:
            r = subprocess.run(['ps','-o','pid=,ppid=,stat=,lstart=,command=','-p',pid],capture_output=True,text=True).stdout.strip()
            say('    diag unjoined', pid, r[:300] or 'gone')
        try: rc = p.wait(secs/2.0); result = 'exit %d' % rc
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGINT); result = 'still waiting after %ds (interrupted, exit %d)' % (secs, p.wait(30))
    text = log.read_text()
    say('--- %s [%s engine]: %s; command ran: %s' % (label, 'target' if engine==HEAD else 'base', result, 'COMMAND-RAN\n' in text))
    for line in text.splitlines():
        if line != 'COMMAND-RAN': say('   ', line.split(' checkout=')[0][:1400])
    return 'COMMAND-RAN\n' in text, text

def ps(pid): return subprocess.run(['ps','-o','pid=,ppid=,stat=,rss=,comm=','-p',str(pid)],capture_output=True,text=True).stdout.strip() or 'gone'
def records(pool):
    return [(r['run'], 'ended' if r.get('ended_us') else 'held', r['root'][0]) for r in (json.loads(p.read_text()) for p in sorted(pool.glob('attempt-*.json')))]
avail = None
try:
    say('host memory total: %.0f GiB' % (TOTAL/GIB))
    # Big per-run reservation for the decision phase: a quarter of host memory.
    say('\n=== A. eight finished launches leave ~365 MiB of live processes behind')
    f, db, env = world('A')
    runs = ['l%d'%i for i in range(8)]
    for run in runs:
        p = gate(f, db, env, run, 'leftover'); assert p.wait(60) == 0, (f/(run+'.gate.log')).read_text()
        sql(db,"UPDATE runs SET status='completed' WHERE id=?",(run,))
    kids = [int((f/(r+'.child')).read_text()) for r in runs]
    say('leftovers before:'); [say('   ', ps(k)) for k in kids]
    say('attempt records:', records(f/'pool'))
    calib(f, 2*GIB, 8*GIB); say('disposable calibration for the decision: R = S = 2 GiB, active-run term A = 8 GiB')
    b,_ = start(BASE, f, env, 'A-base'); h,_ = start(HEAD, f, env, 'A-target', 60)
    say('leftovers after:'); [say('   ', ps(k)) for k in kids]
    say('target records after:', records(f/'pool-A-target'))
    say('RESULT A:', 'PASS' if (h and not b and all(ps(k)!='gone' and 'Z' not in ps(k) for k in kids)) else 'CHECK')
    say('\n=== A2. same pool, no calibration records (count fallback)')
    shutil.rmtree(f/'fmhome/state'); (f/'fmhome/state').mkdir()
    b,_ = start(BASE, f, env, 'A2-base', 12); h,_ = start(HEAD, f, env, 'A2-target', 40)
    say('RESULT A2:', 'PASS' if h and not b else 'CHECK')

    say('\n=== B. an attempt whose agent is still alive keeps its charge; once the agent exits it is a leftover')
    f, db, env = world('B')
    p = gate(f, db, env, 'live1', 'live'); kid = int((f/'live1.child').read_text()); root = int((f/'live1.ready').read_text())
    sql(db,"UPDATE runs SET status='completed' WHERE id='live1'")
    # reservation so large that one live charge beside the slack cannot fit
    calib(f, 2*GIB, 80*GIB); say('disposable calibration for the decision: R = S = 2 GiB, active-run term A = 80 GiB')
    bl,_ = start(BASE, f, env, 'B-live-base', 20)
    h,_ = start(HEAD, f, env, 'B-live-target', 20, pool=f/'pool')
    say('agent', ps(root)); say('child', ps(kid))
    (f/'live1.release').touch(); assert p.wait(30)==0
    say('agent after release:', ps(root), '| child:', ps(kid))
    h2,_ = start(HEAD, f, env, 'B-exited-target', 60, pool=f/'pool')
    say('RESULT B:', 'PASS' if (not h and h2 and ps(kid)!='gone') else 'CHECK')

    say('\n=== C. a shell stuck mid-exit (real untraced P_WEXIT process) left by a finished launch')
    f, db, env = world('C')
    p = gate(f, db, env, 'stk', 'stuck'); assert p.wait(60)==0
    sql(db,"UPDATE runs SET status='completed' WHERE id='stk'")
    holder = int((f/'stk.child').read_text()); stuck = int((f/'stk.stuck').read_text()); spawned.append(stuck)
    say('holder', ps(holder)); say('stuck shell', ps(stuck))
    b,bt = start(BASE, f, env, 'C-base', 15); h,ht = start(HEAD, f, env, 'C-target', 60)
    say('stuck shell after:', ps(stuck)); say('holder after:', ps(holder))
    say('RESULT C:', 'PASS' if (h and not b and 'E' in ps(stuck).split()[2]) else 'CHECK')

    say('\n=== D. the stuck shell is the only process left of a finished attempt')
    f, db, env = world('D')
    import socket as so, threading, termios
    srv = so.socket(so.AF_UNIX); cwd=os.getcwd(); os.chdir(f); srv.bind('m.sock'); os.chdir(cwd); srv.listen(1); held=[]
    def take():
        c,_=srv.accept(); held.extend(so.recv_fds(c,10,1)[1]); c.close()
    threading.Thread(target=take, daemon=True).start()
    p = gate(f, db, env, 'only', 'onlystuck'); rc = p.wait(60); say('launch-gate exit', rc)
    sql(db,"UPDATE runs SET status='completed' WHERE id='only'")
    stuck = int((f/'only.child').read_text())
    say('stuck shell', ps(stuck)); say('records before:', records(f/'pool'))
    b,_ = start(BASE, f, env, 'D-base', 15); h,_ = start(HEAD, f, env, 'D-target', 60)
    say('stuck shell after:', ps(stuck))
    probe = f/'pool-probe'; shutil.copytree(f/'pool-D-target', probe)
    spec = importlib.util.spec_from_file_location('e', str(HEAD/'bin/fm-cpu-pass.py')); e = importlib.util.module_from_spec(spec); spec.loader.exec_module(e)
    for s in e.judge_attempts(str(probe), set()).values():
        if s['record'] and s['record']['run']=='only':
            say('target judgment of attempt "only": state=%s proven=%s possible=%d stuck-shell-proven-or-possible=%s' % (s['state'], list(s['processes']), len(s.get('possible',())), any(i[0]==stuck for i in list(s['processes'])+list(s.get('possible',())))))
            for i in list(s.get('possible',()))[:6]: say('    unrelated possible process:', subprocess.run(['ps','-o','pid=,ppid=,stat=,command=','-p',str(i[0])],capture_output=True,text=True).stdout.strip()[:160] or 'gone')
    say('base records after:', records(f/'pool-D-base')); say('target records after:', records(f/'pool-D-target'))
    say('RESULT D:', 'PASS' if (h and not b and 'E' in ps(stuck) ) else 'CHECK')
    for fd in held:  # unstick: drain the pty so the shell finishes exiting
        os.set_blocking(fd, False)
        try:
            while os.read(fd, 65536): pass
        except OSError: pass
        os.close(fd)
finally:
    for pid in spawned:
        try: os.kill(pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError): pass
    time.sleep(1)
    say('\ncleanup: still present:', [ps(p) for p in spawned if ps(p)!='gone'])
