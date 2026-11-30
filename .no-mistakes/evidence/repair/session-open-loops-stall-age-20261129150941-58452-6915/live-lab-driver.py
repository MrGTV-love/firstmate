#!/usr/bin/env python3
"""Live lab driver: real fm-fleet-snapshot + real fm-open-loops.sh against a real
no-mistakes-created state.sqlite (schema from the real binary) in a disposable home."""
import json, os, sqlite3, subprocess, sys, time, shutil, uuid
from pathlib import Path

CODE = Path(sys.argv[1])          # bin/ root to run (worktree or base snapshot)
LAB = Path(sys.argv[2])           # disposable dir
HOME = Path(os.environ["FM_HOME"])
SCEN = sys.argv[3]
NM = LAB / "nm"
TEMPLATE = LAB / "nm-template.sqlite"
NOW = int(time.time())
OLD = NOW - 7200
SESSION = "fmlab"

def sh(*a, cwd=None, env=None, check=True):
    e = dict(os.environ); e.update(env or {})
    for k in ("FM_ROOT_OVERRIDE", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_PROJECTS_OVERRIDE", "NO_MISTAKES_GATE"):
        e.pop(k, None)
    return subprocess.run(list(a), cwd=cwd, env=e, capture_output=True, text=True, check=check)

GENV = {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@e", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@e",
        "GIT_AUTHOR_DATE": f"{OLD} +0000", "GIT_COMMITTER_DATE": f"{OLD} +0000"}

def setup_repo(tag, detached=False):
    proj = LAB / f"proj-{tag}"; wt = LAB / f"wt-{tag}"
    for p in (proj, wt):
        if p.exists():
            shutil.rmtree(p)
    proj.mkdir()
    sh("git", "init", "-q", "-b", "main", cwd=proj)
    (proj / "a").write_text("a\n")
    sh("git", "add", "a", cwd=proj, env=GENV); sh("git", "commit", "-q", "-m", "init", cwd=proj, env=GENV)
    sh("git", "worktree", "add", "-q", "-b", "fm/live-fix", str(wt), cwd=proj, env=GENV)
    (wt / "b").write_text("b\n")
    sh("git", "add", "b", cwd=wt, env=GENV); sh("git", "commit", "-q", "-m", "work", cwd=wt, env=GENV)
    head = sh("git", "rev-parse", "HEAD", cwd=wt).stdout.strip()
    if detached:
        sh("git", "checkout", "-q", "--detach", cwd=wt)
    gitdir = Path(sh("git", "rev-parse", "--absolute-git-dir", cwd=wt).stdout.strip())
    os.utime(gitdir / "logs/HEAD", (OLD, OLD))
    return proj.resolve(), wt.resolve(), head

def fresh_store():
    if NM.exists():
        shutil.rmtree(NM)
    NM.mkdir()
    for d in ("logs", "repos", "servers", "worktrees"):
        (NM / d).mkdir()
    shutil.copy(TEMPLATE, NM / "state.sqlite")

def seed_run(db, repo_path, head, status="running", branch="fm/live-fix", last_act=None, created=None):
    repo_id = "repo-" + uuid.uuid4().hex[:8]
    db.execute("INSERT OR IGNORE INTO repos (id, working_path, upstream_url, default_branch, created_at) VALUES (?,?,?,?,?)",
               (repo_id, str(repo_path), "file:///dev/null", "main", OLD))
    repo_id = db.execute("SELECT id FROM repos WHERE working_path=?", (str(repo_path),)).fetchone()[0]
    run_id = "run-" + uuid.uuid4().hex[:8]
    db.execute("INSERT INTO runs (id, repo_id, branch, head_sha, base_sha, status, created_at, updated_at) VALUES (?,?,?,?,?,?,?,?)",
               (run_id, repo_id, branch, head, head, status, created or OLD + 60, NOW - 30))
    db.execute("INSERT INTO step_results (id, run_id, step_name, step_order, status, started_at, round_started_at, last_activity_at)"
               " VALUES (?,?,?,?,?,?,?,?)",
               ("s-" + uuid.uuid4().hex[:8], run_id, "review", 1, "running", OLD + 120, OLD + 120,
                last_act if last_act is not None else NOW - 60))
    return run_id

def write_task(task_id, proj, wt, kind="ship"):
    st = HOME / "state"
    (HOME / "data" / "backlog.md").write_text("## In flight\n- [ ] live-ship - Live fix (repo: lab) (kind: ship) (since 2026-11-30)\n\n## Queued\n\n## Done\n")
    for f in st.glob(f"{task_id}.*"):
        f.unlink()
    mode = "scout" if kind == "scout" else "no-mistakes"
    (st / f"{task_id}.meta").write_text(
        f"kind={kind}\nproject={proj}\nworktree={wt}\nbranch=fm/live-fix\nmode={mode}\nharness=claude\n"
        f"backend=tmux\nwindow={SESSION}:fm-{task_id}\n")
    status = st / f"{task_id}.status"
    status.write_text(f"paused [at={OLD}]: waiting on no-mistakes review fix round\n")
    os.utime(status, (OLD, OLD))
    (st / f"{task_id}.busy-gen").write_text("g1\n")
    (st / f"{task_id}.busy-state").write_text(f"v1 gen=g1 seq=1 state=busy source=claude-hook event=UserPromptSubmit ts={NOW}\n")
    sh("tmux", "kill-session", "-t", f"={SESSION}", check=False)
    sh("tmux", "new-session", "-d", "-s", SESSION, "-n", f"fm-{task_id}", "-c", str(wt),
       "bash -c 'printf \"esc to interrupt\\n\"; exec -a claude sleep 100000'")
    time.sleep(0.5)

def ledger():
    env = {"NM_HOME": str(NM), "FM_HOME": str(HOME)}
    snap = sh("bash", str(CODE / "bin/fm-fleet-snapshot.sh"), "--home-input", env=env, check=False)
    task = None
    try:
        task = [t for t in json.loads(snap.stdout)["tasks"]][0]
    except Exception:
        pass
    out = sh(str(CODE / "bin/fm-open-loops.sh"), "--json", env=env, check=False)
    rep = json.loads(out.stdout) if out.stdout.strip().startswith("{") else {"raw": out.stdout, "err": out.stderr}
    return task, rep, out.returncode

def report(name, task, rep, rc):
    rows = [r for r in rep.get("rows", []) if r.get("subject") == "live-ship"]
    stall = [r for r in rows if r["category"] == "stalled_worker"]
    cov = [r for r in rep.get("rows", []) if r["category"] == "coverage"]
    summary = {
        "scenario": name,
        "snapshot_current_state": task and task.get("current_state"),
        "snapshot_endpoint": task and task.get("endpoint"),
        "ledger_rc": rc, "ledger_complete": rep.get("complete"),
        "stalled_worker_rows": stall,
        "coverage_rows": [{"subject": r["subject"], "evidence": r.get("evidence")} for r in cov],
        "other_task_rows": [r["category"] for r in rows if r["category"] != "stalled_worker"],
    }
    if "raw" in rep:
        summary["ledger_error"] = rep
    print(json.dumps(summary, indent=2))
    return bool(stall)

if SCEN == "template":
    sys.exit(0)

detached = SCEN == "detached"
kind = "scout" if SCEN == "scout" else "ship"
proj, wt, head = setup_repo(SCEN, detached=detached)
write_task("live-ship", proj, wt, kind=kind)
fresh_store()
writer = None
with sqlite3.connect(NM / "state.sqlite") as db:
    if SCEN in ("fresh", "detached", "scout"):
        seed_run(db, wt, head)
    elif SCEN == "terminal":
        seed_run(db, wt, head, status="completed")
    elif SCEN == "head-mismatch":
        seed_run(db, wt, "0" * 40)
    elif SCEN == "stale-run":
        seed_run(db, wt, head, last_act=OLD + 200)
    elif SCEN == "wal-live":
        seed_run(db, wt, head, last_act=OLD + 200)
if SCEN == "wal-live":
    # A concurrent writer (like the no-mistakes daemon) commits fresh activity into the WAL and keeps
    # the connection open so frames stay in -wal without a checkpoint.
    writer = sqlite3.connect(NM / "state.sqlite", isolation_level=None)
    writer.execute("PRAGMA wal_autocheckpoint=0")
    writer.execute("UPDATE step_results SET last_activity_at=?", (NOW - 45,))
    print("wal sidecars:", sorted(p.name for p in NM.glob("state.sqlite-*")),
          "wal bytes:", (NM / "state.sqlite-wal").stat().st_size)
task, rep, rc = ledger()
stalled = report(SCEN, task, rep, rc)
if writer:
    writer.close()
print("RESULT:", SCEN, "stalled_worker" if stalled else "no stalled_worker")
