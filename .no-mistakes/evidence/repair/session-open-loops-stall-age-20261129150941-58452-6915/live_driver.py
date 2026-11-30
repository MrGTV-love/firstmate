#!/usr/bin/env python3
"""Live driver: run the real bin/fm-open-loops.sh (base vs target) against disposable
FM_HOME + NM_HOME worlds whose state.sqlite uses the real no-mistakes schema
(extracted from the installed binary) with INTEGER unix-second timestamps.

Only fm-fleet-snapshot.sh (task inventory) and fm-peek.sh (pane text) are stubbed,
because the real snapshot needs a live no-mistakes daemon run to report
current_state.source=run-step, and starting a pipeline is forbidden inside the gate.
"""
import json, os, shutil, sqlite3, subprocess, sys, time
from pathlib import Path

scratch, schema = Path(sys.argv[1]), Path(sys.argv[2]).read_text()
VERSIONS = {"base": scratch / "base-src/bin", "target": scratch / "target-src/bin"}
STRIP = ("FM_ROOT_OVERRIDE", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE",
         "FM_PROJECTS_OVERRIDE", "FM_OPEN_LOOPS_NOW", "NO_MISTAKES_GATE", "FM_GATE_REFUSE_BYPASS")
fake = scratch / "fakebin"
fake.mkdir(exist_ok=True)
for name in ("ssh", "gh", "gh-axi", "claude", "codex", "dsh", "omp", "no-mistakes"):
    (fake / name).write_text("#!/bin/sh\nexit 97\n"); (fake / name).chmod(0o755)

codes = {}
for ver, src in VERSIONS.items():
    dst = scratch / f"code-{ver}/bin"
    if not dst.exists():
        shutil.copytree(src, dst)
        snap = dst / "fm-fleet-snapshot.sh"
        snap.write_text(
            "#!/usr/bin/env python3\nimport os, sqlite3, time\nfrom pathlib import Path\n"
            "home = Path(os.environ['FM_HOME'])\nhook = home / 'snapshot_hook.py'\n"
            "if hook.is_file(): exec(hook.read_text(), {'home': home, 'sqlite3': sqlite3, 'time': time})\n"
            "print((home / 'snapshot.json').read_text())\n")
        snap.chmod(0o755)
        (dst / "fm-peek.sh").write_text('#!/bin/sh\nprintf "waiting on pipeline run\\n"\n')
        (dst / "fm-peek.sh").chmod(0o755)
    codes[ver] = dst


def git(repo, *a, env=None):
    e = {k: v for k, v in os.environ.items() if k not in STRIP}
    e.update(env or {})
    return subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True, text=True, env=e).stdout.strip()


def make_repo(path, branch, epoch):
    path.mkdir(parents=True, exist_ok=True)
    ge = {"GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.invalid", "GIT_COMMITTER_NAME": "T",
          "GIT_COMMITTER_EMAIL": "t@example.invalid", "GIT_AUTHOR_DATE": f"@{epoch} +0000",
          "GIT_COMMITTER_DATE": f"@{epoch} +0000"}
    git(path, "init", "-q", "-b", "main", env=ge)
    (path / "README.md").write_text("x\n"); git(path, "add", ".", env=ge); git(path, "commit", "-qm", "i", env=ge)
    git(path, "checkout", "-qb", branch, env=ge)
    (path / "w.txt").write_text("w\n"); git(path, "add", ".", env=ge); git(path, "commit", "-qm", "f", env=ge)
    reflog = Path(git(path, "rev-parse", "--absolute-git-dir")) / "logs/HEAD"
    os.utime(reflog, (epoch, epoch))
    return path


def world(name, now, status_line, status_epoch, store=True):
    home = scratch / "worlds" / name
    if home.exists():
        shutil.rmtree(home)
    for p in ("state", "data", "config", "projects", "nm"):
        (home / p).mkdir(parents=True)
    wt = make_repo(home / "wt", "fm/live-task", now - 7200)
    head = git(wt, "rev-parse", "HEAD")
    st = home / "state/live-worker.status"
    st.write_text(status_line); os.utime(st, (status_epoch, status_epoch))
    (home / "state/live-worker.meta").write_text(
        f"kind=ship\nproject={wt}\nworktree={wt}\nbranch=fm/live-task\nmode=no-mistakes\nbackend=tmux\nspawn_gen=g1\n")
    (home / "snapshot.json").write_text(json.dumps({
        "schema": "fm-fleet-home-input.v1", "backlog": {"present": True, "records": []},
        "tasks": [{"id": "live-worker", "kind": "ship", "project": str(wt), "branch": "fm/live-task",
                   "mode": "no-mistakes", "backend": "tmux", "spawn_gen": "g1",
                   "current_state": {"state": "working", "source": "run-step", "detail": "run fixing"},
                   "endpoint": {"exists": True, "target": "s:1", "agent_alive": "alive"},
                   "pr": {"url": ""}, "paths": {"worktree": {"path": str(wt)}}}]}))
    db = None
    if store:
        db = home / "nm/state.sqlite"
        with sqlite3.connect(db) as c:
            c.executescript(schema)
            c.execute("INSERT INTO repos (id, working_path, upstream_url, created_at) VALUES ('r1', ?, 'file:///dev/null', ?)",
                      (str(wt), now - 9000))
    return home, wt, head, db


def add_run(db, run_id, wt_repo, head, status, created, step_status, started, completed, last_act,
            log_path=None, branch="fm/live-task", repo_id="r1"):
    with sqlite3.connect(db) as c:
        c.execute("INSERT INTO runs (id, repo_id, branch, head_sha, base_sha, submitted_head_sha, status, created_at, updated_at)"
                  " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", (run_id, repo_id, branch, head, head, head, status, created, created))
        c.execute("INSERT INTO step_results (id, run_id, step_name, step_order, status, started_at, round_started_at,"
                  " completed_at, last_activity_at, log_path) VALUES (?, ?, 'review', 1, ?, ?, ?, ?, ?, ?)",
                  (run_id + "-s", run_id, step_status, started, started, completed, last_act, log_path))


def ledger(ver, home, extra=None):
    env = {k: v for k, v in os.environ.items() if k not in STRIP}
    env.update(PATH=f"{fake}:{os.environ['PATH']}", FM_HOME=str(home), NM_HOME=str(home / "nm"))
    env.update(extra or {})
    t = time.time()
    p = subprocess.run([str(codes[ver] / "fm-open-loops.sh"), "--json"], capture_output=True, text=True, env=env)
    if p.returncode != 0:
        return {"error": p.returncode, "stderr": p.stderr[-400:]}
    rep = json.loads(p.stdout)
    stall = [r for r in rep["rows"] if r["category"] == "stalled_worker" and r["subject"] == "live-worker"]
    cov = [r["evidence"] for r in rep["rows"] if r["category"] == "coverage" and r["subject"] == "ledger degraded"]
    return {"complete": rep["complete"], "stalled": bool(stall),
            "stall_evidence": stall[0]["evidence"] if stall else None,
            "stall_age": stall[0].get("age_seconds") if stall else None,
            "degraded": cov[0][:160] if cov else None, "secs": round(time.time() - t, 1)}


results = []


def scenario(name, expect_target_stalled, build, extra=None):
    out = {"scenario": name, "expect_target_stalled": expect_target_stalled}
    for ver in ("base", "target"):
        home = build()
        out[ver] = ledger(ver, home, extra)
    out["target_ok"] = out["target"].get("stalled") == expect_target_stalled
    results.append(out)
    print(json.dumps(out, indent=1), flush=True)


PAUSE_OLD = "paused [at={t}]: waiting on no-mistakes review fix round\n"

# S1: live run with a step flushing last_activity_at during a slow (2.5s) snapshot read.
def s1():
    now = int(time.time())
    home, wt, head, db = world("s1-collection-lag", now, PAUSE_OLD.format(t=now - 7200), now - 7200)
    add_run(db, "run1", wt, head, "fixing", now - 7200, "fixing", now - 7200, None, now - 7200)
    (home / "snapshot_hook.py").write_text(
        "time.sleep(2.5)\n"
        "with sqlite3.connect(home / 'nm/state.sqlite') as c:\n"
        "    c.execute('UPDATE step_results SET last_activity_at = ? WHERE id = ?', (int(time.time()), 'run1-s'))\n")
    return home
scenario("S1 live run flushes last_activity_at during collection (old pause)", False, s1)

# S2: live run whose step last activity was 20s ago (written before collection) - plain fresh progress.
def s2():
    now = int(time.time())
    home, wt, head, db = world("s2-fresh", now, PAUSE_OLD.format(t=now - 7200), now - 7200)
    add_run(db, "run2", wt, head, "running", now - 7200, "running", now - 7200, None, now - 20)
    return home
scenario("S2 live run with recent last_activity_at (old pause)", False, s2)

# S3: live step with NULL last_activity_at; only <NM_HOME>/logs/<run>/<step>.log mtime is fresh.
def s3():
    now = int(time.time())
    home, wt, head, db = world("s3-logmtime", now, PAUSE_OLD.format(t=now - 7200), now - 7200)
    add_run(db, "run3", wt, head, "fixing", now - 7200, "fixing", now - 7200, None, None)
    log = home / "nm/logs/run3/review.log"; log.parent.mkdir(parents=True); log.write_text("tick\n")
    return home
scenario("S3 NULL last_activity_at falls back to fresh step log mtime", False, s3)

# S4 (guard): hung run - all run activity 2h old - but the worker just re-declared a pause 10s ago.
def s4():
    now = int(time.time())
    home, wt, head, db = world("s4-hung-fresh-pause", now, PAUSE_OLD.format(t=now - 10), now - 10)
    add_run(db, "run4", wt, head, "fixing", now - 7200, "fixing", now - 7200, None, now - 7200)
    return home
scenario("S4 hung run is still flagged even with a fresh pause declaration", True, s4)

# S5 (guard): a terminal run with fresh activity must not suppress a genuine stall.
def s5():
    now = int(time.time())
    home, wt, head, db = world("s5-terminal", now, PAUSE_OLD.format(t=now - 7200), now - 7200)
    add_run(db, "run5", wt, head, "completed", now - 7200, "completed", now - 7200, now - 30, now - 30)
    return home
scenario("S5 terminal (completed) run with fresh activity does not hide the stall", True, s5)

# S6 (guard): a foreign sibling clone on the same branch name with fresh activity does not count.
def s6():
    now = int(time.time())
    home, wt, head, db = world("s6-foreign", now, PAUSE_OLD.format(t=now - 7200), now - 7200)
    other = make_repo(home / "sibling-clone", "fm/live-task", now - 7200)
    with sqlite3.connect(db) as c:
        c.execute("DELETE FROM repos")
        c.execute("INSERT INTO repos (id, working_path, upstream_url, created_at) VALUES ('r2', ?, 'file:///dev/null', ?)",
                  (str(other), now - 9000))
    add_run(db, "run6", other, git(other, "rev-parse", "HEAD"), "fixing", now - 7200, "fixing",
            now - 7200, None, now - 20, repo_id="r2")
    return home
scenario("S6 run in a foreign sibling clone does not hide the stall", True, s6)

# S7 (guard): clock-skew future last_activity_at (2h ahead) is rejected.
def s7():
    now = int(time.time())
    home, wt, head, db = world("s7-future", now, PAUSE_OLD.format(t=now - 7200), now - 7200)
    add_run(db, "run7", wt, head, "fixing", now - 7200, "fixing", now - 7200, None, now + 7200)
    return home
scenario("S7 future-dated last_activity_at is rejected", True, s7)

# S8 (guard): unreadable store + fresh pause -> degraded coverage AND still stalled.
def s8():
    now = int(time.time())
    home, wt, head, db = world("s8-corrupt", now, PAUSE_OLD.format(t=now - 5), now - 5)
    db.write_text("not a sqlite file\n")
    return home
scenario("S8 corrupt store with fresh pause: degraded and still stalled", True, s8)

# S9: no local store -> bounded `no-mistakes axi status` active_steps last_activity fallback.
AXI = ("#!/usr/bin/env python3\nimport os, sys\n"
       "if sys.argv[1:3] != ['axi', 'status']: sys.exit(2)\n"
       "act = os.environ['FAKE_ACT']\n"
       "print('run:\\n  id: 01LIVE\\n  branch: fm/live-task\\n  status: fixing\\n'\n"
       "      '  active_steps[1]{step,status,active_for,round_active_for,last_activity,agent_pid,round}:\\n'\n"
       "      f'    review,fixing,2h10m,20m0s,\"{act}\",\"4242\",auto-fix 1/3')\n")
axi_bin = scratch / "axibin"; axi_bin.mkdir(exist_ok=True)
(axi_bin / "no-mistakes").write_text(AXI); (axi_bin / "no-mistakes").chmod(0o755)
def s9():
    now = int(time.time())
    home, *_ = world("s9-axi", now, PAUSE_OLD.format(t=now - 7200), now - 7200, store=False)
    return home
axi_path = f"{axi_bin}:{fake}:{os.environ['PATH']}"
scenario("S9 no local store: axi status last_activity 7s ago clears stall", False, s9,
         {"PATH": axi_path, "FAKE_ACT": "7s ago: claude producing output"})
scenario("S10 no local store: axi status quiet 2h5m ago keeps stall", True, s9,
         {"PATH": axi_path, "FAKE_ACT": "quiet 2h5m ago: claude started pid=4242"})

# S11: evidence stability: same hung axi state read twice ~3s apart yields identical evidence.
h = s9()
e = {"PATH": axi_path, "FAKE_ACT": "quiet 2h5m ago: claude started pid=4242"}
a = ledger("target", h, e); time.sleep(3); b = ledger("target", h, e)
stab = {"scenario": "S11 hung axi evidence identical across reads 3s apart", "first": a, "second": b,
        "target_ok": a["stalled"] and b["stalled"] and a["stall_evidence"] == b["stall_evidence"]}
results.append(stab); print(json.dumps(stab, indent=1), flush=True)

print("\nSUMMARY")
for r in results:
    print(("PASS " if r["target_ok"] else "FAIL ") + r["scenario"]
          + (f"  [base stalled={r['base'].get('stalled')} target stalled={r['target'].get('stalled')}]" if "base" in r else ""))
json.dump(results, open(Path(sys.argv[3]), "w"), indent=1)
sys.exit(0 if all(r["target_ok"] for r in results) else 1)
