#!/usr/bin/env python3
"""Drive the real bin/fm-open-loops.sh ledger against disposable homes.

Usage: drive_ledger_scenarios.py <worktree> <base-commit> <world-dir>

Only fm-fleet-snapshot.sh (task inventory input) and fm-peek.sh (pane text) are
replaced by fixture printers; the ledger, fm_open_loops.py, fm-status-event-lib.sh,
git, sqlite, and the real `no-mistakes` CLI (for schema and the axi fallback) run as-is.
The no-mistakes store schema is created by the real `no-mistakes` binary in a
disposable NM_HOME, never the operator's ~/.no-mistakes.
"""
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import time

wt_root, base, world = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]).resolve()
world.mkdir(parents=True, exist_ok=True)
STRIP = ("FM_ROOT_OVERRIDE", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE",
         "FM_PROJECTS_OVERRIDE", "FM_OPEN_LOOPS_NOW", "NO_MISTAKES_GATE", "FM_GATE_REFUSE_BYPASS")
BASE_ENV = {k: v for k, v in os.environ.items() if k not in STRIP}
results = []


def sh(*cmd, cwd=None, env=None, check=True):
    e = dict(BASE_ENV)
    e.update(env or {})
    return subprocess.run(cmd, cwd=cwd, env=e, capture_output=True, text=True, check=check)


def git(repo, *args, when=None):
    env = {"GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com",
           "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"}
    if when:
        env.update(GIT_AUTHOR_DATE=f"@{when} +0000", GIT_COMMITTER_DATE=f"@{when} +0000")
    return sh("git", "-C", str(repo), *args, env=env).stdout.strip()


def prepare_code(dest, source):
    if source == "new":
        shutil.copytree(wt_root / "bin", dest / "bin")
    else:
        dest.mkdir(parents=True)
        archive = subprocess.run(["git", "-C", str(wt_root), "archive", base, "bin"],
                                 capture_output=True, check=True).stdout
        subprocess.run(["tar", "-x", "-C", str(dest)], input=archive, check=True)
    snap = dest / "bin/fm-fleet-snapshot.sh"
    snap.write_text("#!/bin/sh\ncat \"$FM_HOME/snapshot.json\"\n")
    snap.chmod(0o755)
    peek = dest / "bin/fm-peek.sh"
    peek.write_text('#!/bin/sh\nprintf "waiting on pipeline run\\n"\n')
    peek.chmod(0o755)
    return dest / "bin/fm-open-loops.sh"


fakebin = world / "fakebin"
fakebin.mkdir(exist_ok=True)
for name in ("gh", "gh-axi", "ssh", "claude", "codex", "omp", "dsh"):
    (fakebin / name).write_text("#!/bin/sh\nexit 97\n")
    (fakebin / name).chmod(0o755)
LEDGER = {"new": prepare_code(world / "code-new", "new"), "old": prepare_code(world / "code-old", "old")}

NOW = int(time.time())
OLD = NOW - 7200


def make_home(name, kind="ship", source="run-step", detached=False, store=True, status_line=None, status_at=None):
    """Pooled layout: primary checkout != registered pool base; task runs in a linked worktree of the pool base."""
    home = world / name
    for part in ("state", "data", "config", "projects"):
        (home / part).mkdir(parents=True, exist_ok=True)
    primary = home / "projects/demo"
    pool = home / "pool/demo-base"
    for repo in (primary, pool):
        repo.mkdir(parents=True)
        git(repo, "init", "-q", "-b", "main")
        (repo / "README.md").write_text("base\n")
        git(repo, "add", "README.md")
        git(repo, "commit", "-q", "-m", "init", when=OLD - 100)
    wt = home / "pool/slot-1/demo"
    wt.parent.mkdir(parents=True)
    git(pool, "worktree", "add", "-q", "-b", "fm/live-task", str(wt), "main")
    (wt / "work.txt").write_text("change\n")
    git(wt, "add", "work.txt")
    git(wt, "commit", "-q", "-m", "feature", when=OLD)
    head = git(wt, "rev-parse", "HEAD")
    if detached:
        git(wt, "checkout", "-q", "--detach")
    reflog = Path(git(wt, "rev-parse", "--absolute-git-dir")) / "logs/HEAD"
    os.utime(reflog, (OLD, OLD))
    task = "live-ship" if kind == "ship" else "live-scout"
    status = home / f"state/{task}.status"
    stamp = OLD if status_at is None else status_at
    status.write_text(status_line or f"paused [at={stamp}]: waiting on no-mistakes review fix round\n")
    os.utime(status, (stamp, stamp))
    mode = "scout" if kind == "scout" else "no-mistakes"
    (home / f"state/{task}.meta").write_text(
        f"kind={kind}\nproject={primary}\nworktree={wt}\nbranch=fm/live-task\nmode={mode}\n"
        "backend=tmux\nspawn_gen=gen-1\n")
    snapshot = {"schema": "fm-fleet-home-input.v1", "backlog": {"present": True, "records": []},
                "tasks": [{"id": task, "kind": kind, "project": str(primary), "branch": "fm/live-task",
                           "mode": mode, "backend": "tmux", "spawn_gen": "gen-1",
                           "current_state": {"state": "working", "source": source, "detail": "run active"},
                           "endpoint": {"exists": True, "target": "sess:1", "agent_alive": "alive"},
                           "pr": {"url": ""}, "paths": {"worktree": {"path": str(wt)}}}]}
    (home / "snapshot.json").write_text(json.dumps(snapshot))
    nm = home / "nm"
    if store:
        # The real no-mistakes binary creates and migrates the store schema in this disposable NM_HOME.
        probe = sh("no-mistakes", "axi", "status", cwd=str(primary), env={"NM_HOME": str(nm)}, check=False)
        assert (nm / "state.sqlite").exists(), probe
        with sqlite3.connect(nm / "state.sqlite") as db:
            db.execute("INSERT INTO repos (id, working_path, upstream_url, created_at) VALUES "
                       "('pool', ?, 'file:///dev/null', ?)", (str(pool), OLD))
            db.execute("INSERT INTO repos (id, working_path, upstream_url, created_at) VALUES "
                       "('primary', ?, 'file:///dev/null', ?)", (str(primary), OLD))
    return home, wt, head, nm


def add_run(nm, run_id, repo, head, status, activity, created=OLD, step_status="fixing", branch="fm/live-task"):
    with sqlite3.connect(nm / "state.sqlite") as db:
        db.execute("INSERT INTO runs (id, repo_id, branch, head_sha, base_sha, submitted_head_sha, status, "
                   "created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                   (run_id, repo, branch, head, head, head, status, created, activity))
        db.execute("INSERT INTO step_results (id, run_id, step_name, step_order, status, started_at, "
                   "round_started_at, last_activity_at) VALUES (?, ?, 'review', 1, ?, ?, ?, ?)",
                   (run_id + "-s", run_id, step_status, OLD, OLD + 1800, activity))


def ledger(home, which="new"):
    env = {"PATH": f"{fakebin}:{BASE_ENV['PATH']}", "FM_HOME": str(home), "NM_HOME": str(home / "nm")}
    db = home / "nm/state.sqlite"
    if db.exists():
        with sqlite3.connect(f"file:{db}?mode=ro", uri=True) as c:
            mode = c.execute("PRAGMA journal_mode").fetchone()[0]
        print(f"      [{home.name}/{which}] store journal_mode={mode} sidecars={sorted(p.name for p in db.parent.glob('state.sqlite-*'))}", flush=True)
    proc = sh(str(LEDGER[which]), "--json", env=env, check=False)
    assert proc.returncode == 0, (which, proc.returncode, proc.stdout[-2000:], proc.stderr[-2000:])
    report = json.loads(proc.stdout)
    stalls = {r["subject"]: r for r in report["rows"] if r["category"] == "stalled_worker"}
    coverage = [r for r in report["rows"] if r["category"] == "coverage"]
    return report, stalls, coverage


def record(name, ok, detail):
    results.append({"scenario": name, "result": "pass" if ok else "fail", "detail": detail})
    print(("PASS" if ok else "FAIL") + f": {name}\n      {detail}", flush=True)


def summary(stalls, task):
    row = stalls.get(task)
    return "no stalled_worker row" if row is None else \
        f"stalled_worker overdue={row.get('overdue')} age={row.get('age_seconds')} evidence={row.get('evidence')!r}"


# S1 core fix + reproduction on old code.
home, wt, head, nm = make_home("s1-live-run")
add_run(nm, "run-live", "pool", head, "fixing", NOW - 60)
rep_new, st_new, _ = ledger(home, "new")
rep_old, st_old, _ = ledger(home, "old")
record("S1 live pooled ship run with old paused declaration is NOT flagged stalled (new code)",
       rep_new["complete"] and "live-ship" not in st_new,
       f"new: complete={rep_new['complete']} {summary(st_new, 'live-ship')} | "
       f"old(base {base[:9]}): complete={rep_old['complete']} {summary(st_old, 'live-ship')}")
record("S1b base code reproduces the false stall on the same fixture",
       "live-ship" in st_old, summary(st_old, "live-ship"))

# S2 WAL store with a concurrent open writer that commits fresh activity right before the read.
home, wt, head, nm = make_home("s2-wal-writer")
add_run(nm, "run-wal", "pool", head, "fixing", OLD)
writer = subprocess.Popen([sys.executable, "-c", (
    "import sqlite3,sys,time\n"
    "db=sqlite3.connect(sys.argv[1], isolation_level=None)\n"
    "db.execute('PRAGMA journal_mode=WAL')\n"
    "db.execute('UPDATE step_results SET last_activity_at=? WHERE id=?', (int(time.time())-30, 'run-wal-s'))\n"
    "print('ready', flush=True)\n"
    "sys.stdin.read()\n"), str(nm / "state.sqlite")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
assert writer.stdout.readline().strip() == "ready"
sidecars = sorted(p.name for p in nm.glob("state.sqlite-*"))
rep, st, _ = ledger(home)
writer.stdin.close(); writer.wait(timeout=10)
record("S2 WAL store with a live writer connection: fresh committed activity clears the stall",
       rep["complete"] and "live-ship" not in st, f"sidecars during read={sidecars}; complete={rep['complete']} {summary(st, 'live-ship')}")

# S3 genuine stall: executing run but activity older than the limit.
home, wt, head, nm = make_home("s3-genuine-stall")
add_run(nm, "run-stale", "pool", head, "fixing", OLD)
rep, st, _ = ledger(home)
row = st.get("live-ship")
record("S3 genuine stall (run activity 2h old) is still flagged with the pipeline step named",
       rep["complete"] and row is not None and row["overdue"] and "pipeline step review" in row["evidence"],
       summary(st, "live-ship"))

# S4 scout never borrows ship pipeline activity.
home, wt, head, nm = make_home("s4-scout", kind="scout", source="pane")
add_run(nm, "run-scout", "pool", head, "fixing", NOW - 60)
rep, st, _ = ledger(home)
record("S4 scout with a fresh same-branch run is still flagged stalled",
       rep["complete"] and "live-scout" in st, summary(st, "live-scout"))

# S5 detached HEAD worktree attributes no run.
home, wt, head, nm = make_home("s5-detached", detached=True)
add_run(nm, "run-det", "pool", head, "fixing", NOW - 60)
rep, st, _ = ledger(home)
record("S5 detached-HEAD worktree cannot borrow the branch's fresh run",
       rep["complete"] and "live-ship" in st, summary(st, "live-ship"))

# S6 terminal (completed) newest run does not count.
home, wt, head, nm = make_home("s6-terminal")
add_run(nm, "run-done", "pool", head, "completed", NOW - 60, step_status="completed")
rep, st, _ = ledger(home)
record("S6 completed run with fresh timestamps does not suppress the stall",
       rep["complete"] and "live-ship" in st, summary(st, "live-ship"))

# S7 two executing runs on the branch: no exclusive owner.
home, wt, head, nm = make_home("s7-competing")
add_run(nm, "run-a", "pool", head, "fixing", NOW - 60, created=OLD)
add_run(nm, "run-b", "pool", head, "running", NOW - 30, created=OLD + 10)
rep, st, _ = ledger(home)
record("S7 two executing runs on one branch do not suppress the stall",
       rep["complete"] and "live-ship" in st, summary(st, "live-ship"))

# S8 fresh run registered only at the primary checkout (wrong repo) must not bleed in.
home, wt, head, nm = make_home("s8-primary-bleed")
add_run(nm, "run-prim", "primary", head, "fixing", NOW - 60)
rep, st, _ = ledger(home)
record("S8 fresh run on the primary checkout (not the task's repo) does not suppress the stall",
       rep["complete"] and "live-ship" in st, summary(st, "live-ship"))

# S9 head-incompatible run outside run-step (pane source).
home, wt, head, nm = make_home("s9-head-mismatch", source="pane")
other = git(home / "projects/demo", "rev-parse", "HEAD")
add_run(nm, "run-mm", "pool", other, "fixing", NOW - 60)
rep, st, _ = ledger(home)
record("S9 pane-source ship: run whose head is not the worktree HEAD does not suppress the stall",
       rep["complete"] and "live-ship" in st, summary(st, "live-ship"))

# S10 no local store: real `no-mistakes axi status` fallback on an uninitialized repo is benign.
home, wt, head, nm = make_home("s10-axi-fallback", store=False)
rep, st, cov = ledger(home)
record("S10 no state.sqlite: real no-mistakes axi status fallback ('repo not initialized') keeps ledger complete and the stall visible",
       rep["complete"] and "live-ship" in st and not any("axi" in json.dumps(c) for c in cov),
       f"complete={rep['complete']} coverage_rows={len(cov)} {summary(st, 'live-ship')}")

# S11 run-step ship, FRESH paused declaration, stale run: still flagged (pause mtime ignored); base code differs.
FRESH = NOW - 120
home, wt, head, nm = make_home("s11-fresh-pause-stale-run", status_at=FRESH)
add_run(nm, "run-s11", "pool", head, "fixing", OLD)
rep, st, _ = ledger(home)
_, st_old, _ = ledger(home, "old")
record("S11 run-step ship with a fresh standing pause and a stale run is still flagged (pause mtime is not progress)",
       rep["complete"] and "live-ship" in st,
       f"new: {summary(st, 'live-ship')} | old: {summary(st_old, 'live-ship')}")

# S12 same as S11 but a fresh NON-paused status line counts as progress.
home, wt, head, nm = make_home("s12-fresh-working-line", status_at=FRESH,
                               status_line=f"working [at={FRESH}]: editing locally\n")
add_run(nm, "run-s12", "pool", head, "fixing", OLD)
rep, st, _ = ledger(home)
record("S12 run-step ship with a fresh non-paused status line is not flagged",
       rep["complete"] and "live-ship" not in st, summary(st, "live-ship"))

# S13 pane-source ship with a fresh paused status mtime and no fresh run: status mtime still counts (early return).
home, wt, head, nm = make_home("s13-pane-fresh-status", source="pane", status_at=FRESH)
add_run(nm, "run-s13", "pool", head, "fixing", OLD)
rep, st, _ = ledger(home)
record("S13 pane-source ship with a fresh status mtime is not flagged",
       rep["complete"] and "live-ship" not in st, summary(st, "live-ship"))

# S14 scout with a fresh status mtime is not flagged.
home, wt, head, nm = make_home("s14-scout-fresh-status", kind="scout", source="pane", status_at=FRESH,
                               status_line=f"working [at={FRESH}]: investigating\n")
rep, st, _ = ledger(home)
record("S14 scout with a fresh status mtime is not flagged",
       rep["complete"] and "live-scout" not in st, summary(st, "live-scout"))

# S15 positive control for S4/S9: pane-source ship, matching head, fresh executing run clears the stall.
home, wt, head, nm = make_home("s15-pane-matching-head", source="pane")
add_run(nm, "run-s15", "pool", head, "fixing", NOW - 60)
rep, st, _ = ledger(home)
record("S15 pane-source ship with a head-matching fresh executing run is not flagged (control for S4/S9)",
       rep["complete"] and "live-ship" not in st, summary(st, "live-ship"))

(world / "results.json").write_text(json.dumps(results, indent=2))
sys.exit(0 if all(r["result"] == "pass" for r in results) else 1)
