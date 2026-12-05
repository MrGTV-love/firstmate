"""Live driver: the real `bin/fm-cpu-pass.sh` against this host's real memory/process readings.
Only the run database, HOME, FM_HOME and pool directory are disposable. No shims or injected facts.
Usage: live.py WORKDIR HEAD_ROOT BASE_ROOT UNFIXED_ROOT SCENARIO..."""
import fcntl, json, os, shutil, signal, sqlite3, subprocess, sys, time
from pathlib import Path

work, HEAD, BASE, UNFIXED = (Path(a) for a in sys.argv[1:5])
CORES = os.cpu_count(); LIMIT = max(1, CORES // 3)
started = time.time(); children = []

def say(*a): print("[%6.1fs]" % (time.time() - started), *a, flush=True)

class World:
    def __init__(self, name, ci=(), filler=0, config=None, activated=True):
        self.d = work / name; self.d.mkdir()
        home = self.d / "home"; (home / ".no-mistakes").mkdir(parents=True)
        if config is not None: (home / ".no-mistakes/config.yaml").write_text(config)
        (self.d / "fmhome/state").mkdir(parents=True); (self.d / "pool").mkdir(mode=0o700)
        self.db = home / ".no-mistakes/state.sqlite"
        self.sql("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER, launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        self.sql("CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, step_order INTEGER, status TEXT, agent_pid INTEGER, round_started_at INTEGER)")
        self.sql("CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT)")
        self.sql("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT)")
        # The reported p99 of completed CI-fix invocations (9461 s), the input the old bound subtracted.
        self.sql("INSERT INTO agent_invocations (id,run_id,step_name,purpose,started_at,completed_at,duration_ms,exit_status) VALUES ('h','old','ci','ci',1000,10461,9461000,'ok')")
        env = {k: v for k, v in os.environ.items() if not k.startswith(("FM_", "NO_MISTAKES"))}
        env.update(HOME=str(home), FM_HOME=str(self.d / "fmhome"), FM_CPU_POOL_DIR=str(self.d / "pool"),
                   PATH=os.path.dirname(sys.executable) + os.pathsep + os.environ["PATH"])
        self.env = env
        if activated:
            # The product's own deployment step; runs created after it have a complete launch history.
            subprocess.run(["bash", str(HEAD / "bin/fm-cpu-pass.sh"), "activate", "--gate", str(HEAD / "bin/fm-cpu-pass.sh")], env=env, check=True, stdout=subprocess.DEVNULL)
            time.sleep(1.1)
        for r in ci: self.run(r, "ci")
        for i in range(filler): self.run("f%d" % i, "review")
        self.agent = self.d / "agent.sh"
        self.agent.write_text('#!/bin/sh\necho $$ >"$1/$2.agent"\nwhile [ ! -e "$1/$2.release" ]; do sleep 0.1; done\n')
        self.agent.chmod(0o755)
    def sql(self, q, p=()):
        c = sqlite3.connect(self.db)
        with c: c.execute(q, p)
        c.close()
    def run(self, r, step):
        (self.d / ("wt-" + r)).mkdir()
        self.sql("INSERT INTO runs (id,status,repo_id,worktree_dir,branch,created_at) VALUES (?,'running','repo',?,?,?)", (r, str(self.d / ("wt-" + r)), "fm/" + r, int(time.time())))
        self.sql("INSERT INTO step_results VALUES (?,?,?,1,'running',NULL,?)", (r + "-s", r, step, int(time.time())))
    def complete(self, r): self.sql("UPDATE runs SET status='completed' WHERE id=?", (r,))
    def spawn(self, label, args, cwd):
        err = open(self.d / (label + ".stderr"), "w")
        p = subprocess.Popen(args, env=self.env, cwd=cwd, stdout=err, stderr=err, start_new_session=True)
        children.append(p); return p
    def gate(self, engine, r, label=None):
        return self.spawn(label or r, ["bash", str(engine / "bin/fm-cpu-pass.sh"), "launch-gate", "--", str(self.agent), str(self.d), r], self.d / ("wt-" + r))
    def fresh(self, engine, priority="other"):
        return self.spawn("fresh", ["bash", str(engine / "bin/fm-cpu-pass.sh"), "pipeline-start", "--priority", priority, "--", "touch", str(self.d / "fresh-started")], self.d)
    def err(self, label): return (self.d / (label + ".stderr")).read_text()
    def wakes(self):
        q = self.d / "fmhome/state/.wake-queue"; return q.read_text() if q.exists() else ""
    def live(self, runs): return [r for r in runs if (self.d / (r + ".agent")).exists() and not (self.d / (r + ".release")).exists()]
    def release(self, r): (self.d / (r + ".release")).touch()

def until(cond, what, timeout=60):
    end = time.time() + timeout
    while not cond():
        assert time.time() < end, "timed out: " + what
        time.sleep(0.1)

def show(title, text):
    say("----", title)
    for line in text.strip().splitlines(): print("    " + line.replace(str(work), "$W"), flush=True)

def reported_failure():
    say("== reported failure: no config.yaml, ci_fix_p99=9461s, no free capacity (counted=%d limit=%d, %d cores)" % (LIMIT, LIMIT, CORES))
    w = World("base-engine", ci=["x"], filler=LIMIT, config="agent: [claude]\n")
    p = w.gate(BASE, "x"); rc = p.wait(60)
    show("BASE 9418e3471 stderr (exit %d, agent started: %s)" % (rc, (w.d / "x.agent").exists()), w.err("x"))
    assert rc == 75 and "hold bound reached" in w.err("x") and not (w.d / "x.agent").exists()
    w = World("head-engine", ci=["x"], filler=LIMIT, config="agent: [claude]\n")
    p = w.gate(HEAD, "x")
    until(lambda: "held for capacity" in w.wakes(), "held wake")
    until(lambda: w.err("x").count("launch-gate waiting:") >= 2, "second periodic notice", 90)
    assert p.poll() is None and not (w.d / "x.agent").exists() and "refused" not in w.wakes() + w.err("x")
    say("HEAD still holding, no agent, no refusal")
    w.complete("f0"); say("one counted run completes -> capacity frees")
    until(lambda: (w.d / "x.agent").exists(), "admitted")
    w.release("x"); rc = p.wait(30)
    show("HEAD stderr (exit %d)" % rc, w.err("x")); show("HEAD wake queue", w.wakes())
    assert rc == 0 and "admitted after" in w.wakes() and "refused" not in w.wakes()

def configs():
    say("== every config.yaml shape holds and is admitted")
    for label, cfg in (("no-file", None), ("omitted", "agent: [claude]\n"), ("zero", 'agent_timeout: "0"\n'),
                       ("zero-s", 'agent_timeout: "0s"\n'), ("positive-1s", 'agent_timeout: "1s"\n'), ("positive-240m", 'agent_timeout: "240m"\n')):
        w = World("cfg-" + label, ci=["x"], filler=LIMIT, config=cfg)
        p = w.gate(HEAD, "x")
        until(lambda: "launch-gate waiting:" in w.err("x"), label + " notice")
        time.sleep(2)
        held = p.poll() is None and not (w.d / "x.agent").exists()
        w.complete("f0"); until(lambda: (w.d / "x.agent").exists(), label + " admitted"); w.release("x"); rc = p.wait(30)
        say("config=%-13s held=%s admitted exit=%d refused=%s" % (label, held, rc, "refused" in w.wakes()))
        assert held and rc == 0 and "refused" not in w.wakes()

def cancel_and_unwritable():
    say("== cancelling an unbounded hold, and a hold whose wake cannot be written")
    for sig in (signal.SIGTERM, signal.SIGINT):
        w = World("cancel-" + sig.name, ci=["x"], filler=LIMIT)
        p = w.gate(HEAD, "x"); until(lambda: "held for capacity" in w.wakes(), "held")
        os.killpg(p.pid, sig); rc = p.wait(20)
        w.complete("f0"); time.sleep(2)
        waiters = []
        for f in (w.d / "pool").glob("pipeline-waiter-*"):
            fd = os.open(f, os.O_RDWR)
            try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError: waiters.append(f.name)
            finally: os.close(fd)
        say("%s to a held gate: exit=%d agent_started_even_after_capacity_freed=%s still_locked_queue_entries=%s" % (sig.name, rc, (w.d / "x.agent").exists(), waiters))
        assert rc != 0 and not (w.d / "x.agent").exists() and not waiters
    w = World("unwritable", ci=["x"], filler=LIMIT)
    ro = w.d / "ro-state"; ro.mkdir(mode=0o500); w.env["FM_STATE_OVERRIDE"] = str(ro)
    p = w.gate(HEAD, "x"); rc = p.wait(30); show("unwritable wake queue (exit %d)" % rc, w.err("x"))
    ro.chmod(0o700)
    assert rc == 75 and "hold line not recorded" in w.err("x") and not (w.d / "x.agent").exists()

def head_of_line():
    say("== counted CI resumption queued behind a higher-class fresh start that cannot fit")
    w = World("head-of-line", ci=["x"], filler=LIMIT - 1)
    f = w.fresh(HEAD, "merge-train"); until(lambda: "pipeline-start waiting:" in w.err("fresh"), "fresh held")
    p = w.gate(HEAD, "x"); until(lambda: (w.d / "x.agent").exists(), "resumption admitted")
    assert f.poll() is None and not (w.d / "fresh-started").exists()
    show("resumption stderr", w.err("x")); say("merge-train fresh start still waiting: True")
    w.release("x"); p.wait(30); time.sleep(2); assert f.poll() is None
    w.complete("x"); f.wait(30); say("after run x completes, fresh start exit=%d ran=%s" % (f.returncode, (w.d / "fresh-started").exists()))

def mutual_wait():
    runs = ["c%d" % i for i in range(LIMIT + 2)]
    say("== %d counted CI runs all waiting for a fix agent, no calibration (count fallback limit %d)" % (len(runs), LIMIT))
    def launch_all(name, engine):
        w = World(name, ci=runs)
        lock = os.open(str(w.d / "pool/pipeline-start.lock"), os.O_RDWR | os.O_CREAT, 0o600); fcntl.flock(lock, fcntl.LOCK_EX)
        gates = {}
        for r in runs:
            gates[r] = w.gate(engine, r)
        until(lambda: len(list((w.d / "pool").glob("pipeline-waiter-*"))) == len(runs), "all queued")
        fresh = w.fresh(engine); until(lambda: len(list((w.d / "pool").glob("pipeline-waiter-*"))) == len(runs) + 1, "fresh queued")
        os.close(lock)
        return w, gates, fresh
    w, gates, fresh = launch_all("mutual-unfixed", UNFIXED)
    time.sleep(15)
    say("UNFIXED 1ce504b51 after 15s: live agents=%d held gates=%d" % (len(w.live(runs)), sum(g.poll() is None for g in gates.values())))
    show("UNFIXED c7 last notice", w.err("c7").strip().splitlines()[-1])
    assert not w.live(runs)
    for p in list(gates.values()) + [fresh]: os.killpg(p.pid, signal.SIGKILL)
    w, gates, fresh = launch_all("mutual-head", HEAD)
    peak = [0]
    def settle(seconds):
        end = time.time() + seconds
        while time.time() < end:
            peak[0] = max(peak[0], len(w.live(runs))); time.sleep(0.05)
    def state(tag):
        live = w.live(runs); held = [r for r in runs if gates[r].poll() is None and not (w.d / (r + ".agent")).exists()]
        say("%s: live=%d %s held=%s fresh_started=%s" % (tag, len(live), live, held, (w.d / "fresh-started").exists()))
        return live, held
    until(lambda: len(w.live(runs)) >= LIMIT, "limit agents live"); settle(8)
    live, held = state("HEAD after admission"); assert len(live) == LIMIT and len(held) == 2
    first = live[0]; w.release(first); gates[first].wait(30); settle(8)
    live, held2 = state("agent of %s exited, its run still counted (awaiting CI)" % first)
    assert len(live) == LIMIT - 1 and held2 == held
    w.complete(first); until(lambda: len(w.live(runs)) == LIMIT, "one more admitted"); settle(8)
    live, held3 = state("run %s completed" % first); assert len(live) == LIMIT and len(held3) == 1
    second = live[0]; w.release(second); gates[second].wait(30)
    w.complete(second); until(lambda: (w.d / (held3[0] + ".agent")).exists(), "last admitted"); settle(3)
    state("run %s completed" % second)
    assert fresh.poll() is None and not (w.d / "fresh-started").exists()
    say("peak concurrent live agents=%d (limit %d); refusals=%d" % (peak[0], LIMIT, w.wakes().count("refused")))
    assert peak[0] == LIMIT and "refused" not in w.wakes()
    for r in w.live(runs): w.release(r)
    for r in runs: gates[r].wait(30); w.complete(r)
    fresh.wait(60); say("all runs completed: fresh start exit=%d ran=%s" % (fresh.returncode, (w.d / "fresh-started").exists()))

def unproven_waiters():
    runs = ["c%d" % i for i in range(LIMIT + 2)]
    say("== boundary: same mutual wait, but the pool was never activated (every run's launch history unproven)")
    w = World("mutual-unproven", ci=runs, activated=False)
    gates = {r: w.gate(HEAD, r) for r in runs}
    time.sleep(25)
    say("HEAD after 25s: live agents=%d held gates=%d" % (len(w.live(runs)), sum(g.poll() is None for g in gates.values())))
    show("last notice of c0", w.err("c0").strip().splitlines()[-1])

failed = []
try:
    for name in sys.argv[5:]:
        try: globals()[name](); say("PASS", name)
        except Exception as exc:
            failed.append(name); say("FAIL", name, repr(exc))
            for f in work.glob("*/*.stderr"): print(str(f).replace(str(work), "$W"), f.read_text()[-600:])
finally:
    for p in children:
        if p.poll() is None:
            try: os.killpg(p.pid, signal.SIGKILL)
            except OSError: pass
sys.exit(1 if failed else 0)
