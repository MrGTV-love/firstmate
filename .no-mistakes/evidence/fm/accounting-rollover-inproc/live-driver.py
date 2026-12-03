import json, os, shutil, signal, subprocess, sys, time, hashlib, resource
from pathlib import Path
WT = Path.cwd(); LAB = WT / ".lab-acct" / "run"
shutil.rmtree(LAB, ignore_errors=True); LAB.mkdir()
FAKE = LAB / "fakebin"; FAKE.mkdir()
def script(p, body):
    p.parent.mkdir(parents=True, exist_ok=True); p.write_text(body); p.chmod(0o755); return p
script(FAKE / "gh-axi", "#!/bin/sh\nprintf 'api_response:\\n  body: used=1 reset=1794000000 limit=5000 remaining=4999\\n'\n")
GH = script(LAB / "tools" / "gh", "#!/bin/sh\nsleep ${GH_SLEEP:-6}\ntrue\n")
(LAB / "home").mkdir()
BASE = {"PATH": f"{FAKE}:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(LAB / "home"), "TMPDIR": os.environ.get("TMPDIR", "/tmp")}
FAILS = []
def say(*a): print(*[str(x).replace(str(WT), "<worktree>") for x in a], flush=True)
def check(label, ok, detail=""):
    say(("  PASS " if ok else "  FAIL ") + label, detail)
    if not ok: FAILS.append(label)
def copybin(name):
    d = LAB / name / "bin"; d.mkdir(parents=True)
    for f in ("fm-github-accounting.py", "fm-duration.py", "fm-proc-budget-tree.py", "fm-proc-info.py"):
        shutil.copy2(WT / "bin" / f, d / f)
    return d / "fm-github-accounting.py"
def env(name, **extra):
    return dict(BASE, FM_HOME=str(LAB / name / "home"), FM_STATE_OVERRIDE=str(LAB / name / "state"), **extra)
def cli(owner, e, *args, timeout=60):
    r = subprocess.run([sys.executable, str(owner), *args], env=e, capture_output=True, text=True, timeout=timeout)
    say(f"  $ fm-github-accounting.py {' '.join(args)} -> rc={r.returncode}", (r.stderr.strip() or (r.stdout.strip() if args[0] != "records" else "")))
    return r
def status(owner, e):
    return json.loads(subprocess.run([sys.executable, str(owner), "status"], env=e, capture_output=True, text=True).stdout)
def records(owner, e):
    r = subprocess.run([sys.executable, str(owner), "records"], env=e, capture_output=True, text=True)
    return [json.loads(l) for l in r.stdout.splitlines()]
def proc_row(rows, pid):
    return next((r for r in rows if r["kind"] == "process" and r["pid"] == pid), None)
def wait(pred, secs):
    end = time.time() + secs
    while time.time() < end:
        if pred(): return True
        time.sleep(0.2)
    return False
def alive(pid):
    r = subprocess.run(["/bin/ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(r) and not r.startswith("Z")

def s1():
    say("\n== S1 capture + redaction through the real detached owner")
    o = copybin("s1"); e = env("s1")
    cli(o, e, "start"); first = status(o, e)
    cli(o, e, "start"); check("repeat start keeps same owner", status(o, e).get("run_id") == first["run_id"])
    ge = dict(BASE, GH_SLEEP="6")
    plain = subprocess.Popen([str(GH), "pr", "list", "--repo", "private-org/private-repo", "SECRET-ARG"], env=ge)
    # ancestors with hostile argv: custom title, spaced script path, empty argv0 with a secret environment
    def parent(argv, extra=None, exe="/bin/sh"):
        pidfile = LAB / f"child{time.time_ns()}"
        p = subprocess.Popen(argv, executable=exe, stdin=subprocess.PIPE, env=dict(ge, **(extra or {})), text=True)
        p.stdin.write(f"'{GH}' api rate_limit & echo $! > '{pidfile}'; wait\n"); p.stdin.close()
        wait(lambda: pidfile.exists() and pidfile.read_text().strip(), 5)
        return p, int(pidfile.read_text())
    title = parent(["worker private/secret"])
    empty = parent([""], {"AAA_LEAK": "ENV-SECRET-MARKER"})
    spaced = script(LAB / "dir" / "foo bar" / "secret.sh", f"sleep 0\n'{GH}' api x & echo $! > '{LAB}/spaced.pid'; wait\n")
    sp = subprocess.Popen(["/bin/sh", str(spaced)], env=ge)
    wait(lambda: (LAB / "spaced.pid").exists() and (LAB / "spaced.pid").read_text().strip(), 5)
    big = subprocess.Popen([str(GH), "api", "x" * 200000], env=ge)
    for p in (plain, title[0], empty[0], sp, big): p.wait()
    time.sleep(2.5); cli(o, e, "stop")
    rows = records(o, e)
    for label, pid in (("plain gh", plain.pid), ("under 'worker private/secret'", title[1]), ("under empty argv0", empty[1]),
                       ("under spaced script path", int((LAB / "spaced.pid").read_text())), ("200k argv", big.pid)):
        r = proc_row(rows, pid)
        check(f"{label}: process row recorded", r is not None)
        if not r: continue
        anc = r["ancestors"][0]["argv"] if r["ancestors"] else None
        say(f"    argv_source={r['argv_source']} argv={r['argv']} parent_argv={anc}")
        check(f"{label}: darwin-kern-procargs2", r["argv_source"] == "darwin-kern-procargs2")
        check(f"{label}: process_end row", any(x["kind"] == "process_end" and x["pid"] == pid for x in rows))
        mine = json.dumps([r["argv"], r["ancestors"][:1]])
        check(f"{label}: no secret text", not any(s in mine for s in ("SECRET-ARG", "private", "ENV-SECRET", "secret", "bar", "xxxx")))
    check("env marker absent from whole database", "ENV-SECRET-MARKER" not in json.dumps(rows))
    check("quota row observed", any(r["kind"] == "quota" and r["status"] == "observed" for r in rows))

def caller(o, e, secs=3):
    p = subprocess.Popen([str(GH), "pr", "view"], env=dict(BASE, GH_SLEEP=str(secs))); p.wait(); time.sleep(1.5); return p.pid

def s2():
    say("\n== S2 ps fallback: FORCE_PS, and a custom ps toggled on PATH while the owner runs")
    o = copybin("s2")
    for val, want in (("1", "ps-command-line-projection"), ("0", "darwin-kern-procargs2"), ("", "darwin-kern-procargs2")):
        e = env("s2", FM_GITHUB_ACCOUNTING_FORCE_PS=val)
        cli(o, e, "start"); pid = caller(o, e); cli(o, e, "stop")
        r = proc_row(records(o, e), pid)
        check(f"FORCE_PS={val!r} -> {want}", bool(r) and r["argv_source"] == want, r and r["argv_source"])
    log = LAB / "customps.log"
    custom = script(LAB / "psdir" / "ps", f"#!/bin/sh\necho x >> '{log}'\nexec /bin/ps \"$@\"\n"); custom.chmod(0o644)
    e = env("s2", PATH=f"{FAKE}:{LAB/'psdir'}:/usr/bin:/bin")
    cli(o, e, "start")
    for mode, want in ((0o644, "darwin-kern-procargs2"), (0o755, "ps-command-line-projection"), (0o644, "darwin-kern-procargs2")):
        custom.chmod(mode); time.sleep(2); pid = caller(o, e, 4)
        cli(o, e, "stop"); r = proc_row(records(o, e), pid); cli(o, e, "start")
        check(f"custom ps mode {oct(mode)} -> {want}", bool(r) and r["argv_source"] == want, r and r["argv_source"])
        # same-owner transition is checked below
    cli(o, e, "stop")
    custom.chmod(0o644); log.unlink(missing_ok=True); cli(o, e, "start"); run_id = status(o, e)["run_id"]
    time.sleep(3); check("non-executable custom ps never invoked", not log.exists())
    custom.chmod(0o755); check("same running owner picks up custom ps", wait(log.exists, 5))
    custom.chmod(0o644); time.sleep(2.5); n = len(log.read_text()); time.sleep(3)
    check("same running owner drops custom ps after chmod -x", len(log.read_text()) == n and status(o, e)["run_id"] == run_id)
    cli(o, e, "stop")

def s3():
    say("\n== S3 code-digest self-rollover")
    o = copybin("s3"); e = env("s3")
    cli(o, e, "start"); a = status(o, e)
    check("owner.lock records code_sha256", len(a.get("code_sha256", "")) == 64, a.get("code_sha256"))
    time.sleep(17); check("unchanged code: no rollover after a quota tick", status(o, e).get("run_id") == a["run_id"])
    for name in ("fm-proc-info.py", "fm-duration.py", "fm-proc-budget-tree.py", "fm-github-accounting.py"):
        cur = status(o, e)
        if cur["state"] == "stopped": cli(o, e, "start"); cur = status(o, e)
        t = time.time()
        with open(o.with_name(name), "a") as f: f.write("\n# deployed change\n")
        ok = wait(lambda: status(o, e)["state"] == "stopped", 25)
        check(f"changing {name}: running owner exits itself", ok, f"after {time.time()-t:.1f}s")
        check(f"changing {name}: action=code-rollover recorded",
              any(r["kind"] == "owner" and r.get("action") == "code-rollover" and r["run_id"] == cur["run_id"] for r in records(o, e)))
    cli(o, e, "start"); b = status(o, e)
    with open(o.with_name("fm-duration.py"), "a") as f: f.write("# again\n")
    cli(o, e, "start"); c = status(o, e)
    check("start replaces a live owner with a stale digest", c["run_id"] != b["run_id"] and c["code_sha256"] != b["code_sha256"] and not alive(b["pid"]))
    cli(o, e, "stop")
    fg = subprocess.Popen([sys.executable, str(o), "run"], env=e)
    wait(lambda: status(o, e)["state"] == "running", 10)
    with open(o, "a") as f: f.write("# fg change\n")
    try: rc = fg.wait(25)
    except subprocess.TimeoutExpired: rc = None; fg.kill()
    check("foreground run rolls over and exits 0", rc == 0, rc)

def s4():
    say("\n== S4 runtime owner.log bounding and refusal of symlink / non-regular files")
    o = copybin("s4"); e = env("s4"); log = LAB / "s4" / "state" / "github-accounting" / "owner.log"
    cli(o, e, "start"); s = status(o, e); time.sleep(1)
    with open(log, "ab") as f: f.write(b"".join(b"diag line %06d\n" % i for i in range(8000)))
    before = log.stat(); tail = log.read_bytes()[-32768:]
    ok = wait(lambda: log.stat().st_size <= 65536, 20)
    check("running owner trims owner.log within one tick", ok, f"{before.st_size} -> {log.stat().st_size} bytes")
    check("newest 32 KiB retained", log.read_bytes().startswith(tail))
    out = subprocess.run(["/usr/sbin/lsof", "-a", "-p", str(s["pid"]), "-d", "2", "-F", "ifG"], capture_output=True, text=True).stdout.split()
    say("    lsof fd2:", out, "log inode:", log.stat().st_ino)
    check("owner stderr follows the new owner.log", f"i{log.stat().st_ino}" in out)
    check("no NUL holes, owner still the same", b"\0" not in log.read_bytes() and status(o, e).get("run_id") == s["run_id"])
    target = LAB / "victim"; target.write_bytes(b"V" * 100000)
    log.unlink(); log.symlink_to(target)
    ok = wait(lambda: not alive(s["pid"]), 20)
    check("running owner refuses the planted symlink and exits", ok)
    check("symlink planted at runtime: target untouched", target.read_bytes() == b"V" * 100000)
    r = cli(o, e, "start"); check("start refuses symlinked owner.log", r.returncode == 1 and target.read_bytes() == b"V" * 100000)
    log.unlink(); os.mkfifo(log)
    r = cli(o, e, "start", timeout=20); check("start refuses FIFO owner.log without hanging", r.returncode == 1)
    log.unlink(); r = cli(o, e, "start"); check("starts again once repaired", r.returncode == 0); cli(o, e, "stop")

def s5():
    say("\n== S5 host-scope state root and precedence")
    o = copybin("s5"); x = LAB / "s5" / "xdg"
    h = lambda n, **k: dict(BASE, FM_HOME=str(LAB / "s5" / n), **k)
    cli(o, h("a"), "prune"); default_db = LAB / "s5/a/state/github-accounting/observations.sqlite"
    check("default layout is <FM_HOME>/state/github-accounting", default_db.exists())
    old = default_db.read_bytes()
    k = dict(FM_GITHUB_ACCOUNTING_HOST_SCOPE="1", XDG_STATE_HOME=str(x))
    cli(o, h("a", **k), "start"); a = status(o, h("a", **k))
    cli(o, h("b", **k), "start"); b = status(o, h("b", **k))
    check("two homes share one host owner", a["run_id"] == b["run_id"])
    check("state under XDG_STATE_HOME/firstmate/github-accounting", (x / "firstmate/github-accounting/owner.lock").exists())
    check("prior per-home files not migrated or altered", default_db.read_bytes() == old and not (LAB / "s5/b/state").exists())
    ov = h("a", **k, FM_STATE_OVERRIDE=str(LAB / "s5/override"))
    check("FM_STATE_OVERRIDE wins over host scope", status(o, ov)["state"] == "stopped" and (LAB / "s5/override/github-accounting/owner.lock").exists())
    cli(o, h("a", **k), "stop")
    cli(o, h("a", FM_GITHUB_ACCOUNTING_HOST_SCOPE="1"), "prune")
    check("without XDG_STATE_HOME uses ~/.local/state", (LAB / "home/.local/state/firstmate/github-accounting/observations.sqlite").exists())

def watch(name, extra, expect_dir):
    base = LAB / name; (base / "home" / "state").mkdir(parents=True)
    e = dict(BASE, PATH=f"{FAKE}:{os.environ['PATH']}", FM_HOME=str(base / "home"), FM_POLL="1", FM_SIGNAL_GRACE="1",
             FM_CHECK_INTERVAL="99999999", FM_HEARTBEAT="99999999", FM_HOME_SUMMARY_INTERVAL="99999999",
             FM_OPEN_LOOPS_INTERVAL="99999999", FM_SECONDMATE_LIVENESS_SECS="99999999", FM_IDLE_REAP_INTERVAL="0",
             FM_TYPESAFE_HEALTH_INTERVAL="0", FM_LAVISH_AUTO_RETIRE_INTERVAL="0", FM_GITHUB_ACCOUNTING="1",
             FM_MEMORY_HEALTH_INTERVAL="0", **extra)
    o = WT / "bin" / "fm-github-accounting.py"
    out = open(base / "watch.log", "w")
    e["FM_MEMORY_GUARD_BIN"] = "/usr/bin/true"
    # A wake ends one watcher cycle; re-arm it the way supervision does.
    arm = lambda: subprocess.Popen([str(WT / "bin/fm-watch.sh")], env=e, stdout=out, stderr=out)
    w = [arm()]; arms = [1]
    def rearm():
        if w[0].poll() is not None:
            w[0] = arm(); arms[0] += 1
    def until(pred, secs):
        def step():
            rearm(); return pred()
        return wait(step, secs)
    lock = expect_dir / "owner.lock"
    try:
        ok = until(lambda: lock.exists() and status(o, e)["state"] == "running", 40)
        check(f"{name}: watcher started owner in expected dir", ok, expect_dir)
        if ok:
            s = status(o, e); until(lambda: False, 6)
            check(f"{name}: standalone status sees same owner after more cycles", status(o, e)["run_id"] == s["run_id"])
            os.kill(s["pid"], 9)  # the lab owner this run started
            check(f"{name}: watcher recovers a killed owner", until(lambda: status(o, e).get("run_id") not in (None, s["run_id"]), 40))
        say(f"    watcher arms: {arms[0]}")
    finally:
        if w[0].poll() is None:
            w[0].terminate()
        w[0].wait(15)
        cli(o, e, "stop")
    return base

def s6():
    say("\n== S6 real bin/fm-watch.sh with host scope")
    x = LAB / "s6x"
    b = watch("s6host", dict(FM_GITHUB_ACCOUNTING_HOST_SCOPE="1", XDG_STATE_HOME=str(x)), x / "firstmate/github-accounting")
    check("no per-home owner dir created", not (b / "home/state/github-accounting").exists())
    x2 = LAB / "s6x2"; ov = LAB / "s6ov"
    watch("s6override", dict(FM_GITHUB_ACCOUNTING_HOST_SCOPE="1", XDG_STATE_HOME=str(x2), FM_STATE_OVERRIDE=str(ov)), ov / "github-accounting")
    check("override: nothing under XDG", not x2.exists())

def s7():
    say("\n== S7 stop with misbehaving ps children leaves nothing behind")
    cases = {
        "closed-pipes-but-alive": "exec 1>&- 2>&-\necho $$ >> '{p}'\nexec sleep 600\n",
        "exited-leader-descendant-holds-pipe": "sleep 600 &\necho $! >> '{p}'\nexit 0\n",
        "hung": "echo $$ >> '{p}'\nexec sleep 600\n",
    }
    for name, body in cases.items():
        o = copybin(name); pids = LAB / name / "pids"
        script(LAB / name / "ps" / "ps", "#!/bin/sh\n" + body.format(p=pids))
        e = env(name, PATH=f"{FAKE}:{LAB/name/'ps'}:/usr/bin:/bin")
        cli(o, e, "start"); wait(pids.exists, 10); time.sleep(3); s = status(o, e)
        t = time.time()
        try: r = cli(o, e, "stop", timeout=30); rc = r.returncode
        except subprocess.TimeoutExpired: rc = "hang"
        check(f"{name}: stop completes", rc == 0, f"{time.time()-t:.2f}s")
        time.sleep(1)
        spawned = [int(v) for v in pids.read_text().split()]
        left = [v for v in spawned if alive(v)]
        check(f"{name}: no leftover ps processes", spawned and not left and not alive(s["pid"]), f"spawned={len(spawned)} left={left}")
        for v in left: os.kill(v, 9)

def s8():
    say("\n== S8 CPU cost per scan, product functions against the live process table")
    code = ("import runpy,sys,resource,json\nm=runpy.run_path(sys.argv[1])\n"
            "def cpu():\n return sum(getattr(resource.getrusage(w),a) for w in (resource.RUSAGE_SELF,resource.RUSAGE_CHILDREN) for a in ('ru_utime','ru_stime'))\n"
            "res={}\nfor n in ('process_table_with_source','ps_process_table'):\n"
            " m[n](); t=cpu()\n for i in range(20): r=m[n]()\n"
            " res[n]=(round((cpu()-t)/20,4), r[1] if isinstance(r,tuple) else 'ps', len(r[0] if isinstance(r,tuple) else r))\nprint(json.dumps(res))")
    r = subprocess.run([sys.executable, "-c", code, str(WT / "bin/fm-github-accounting.py")], env=BASE, capture_output=True, text=True)
    say("   ", r.stdout.strip(), r.stderr.strip()[-500:])
    res = json.loads(r.stdout)
    a, b = res["process_table_with_source"], res["ps_process_table"]
    check("default scan is native and cheaper than ps", a[1] == "darwin-kern-procargs2" and a[0] < b[0], f"{a[0]}s vs {b[0]}s CPU/scan")

for name in sys.argv[1:]:
    try: globals()[name]()
    except Exception as ex:
        import traceback; say(traceback.format_exc()); FAILS.append(f"{name} crashed")
say("\nFAILURES:", FAILS)
