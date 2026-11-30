#!/usr/bin/env bash
# Open-loop stalled_worker reconciliation with live no-mistakes run activity.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-open-loops-nm-activity)
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
import datetime as dt
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import time

OVERRIDE_KEYS = (
    "FM_ROOT_OVERRIDE",
    "FM_STATE_OVERRIDE",
    "FM_DATA_OVERRIDE",
    "FM_CONFIG_OVERRIDE",
    "FM_PROJECTS_OVERRIDE",
)

root, world = map(Path, sys.argv[1:])
code, fake = world / "code", world / "fakebin"
shutil.copytree(root / "bin", code / "bin")
fake.mkdir()

for name in ("ssh", "gh", "gh-axi", "claude", "codex", "dsh", "omp"):
    tool = fake / name
    tool.write_text('#!/bin/sh\nexit 97\n')
    tool.chmod(0o755)

snapshot = code / "bin/fm-fleet-snapshot.sh"
snapshot.write_text(
    "#!/usr/bin/env python3\n"
    "import os, sqlite3, sys, time, datetime as dt\n"
    "from pathlib import Path\n"
    "home = Path(os.environ['FM_HOME'])\n"
    "hook = home / 'snapshot_hook.py'\n"
    "if hook.is_file():\n"
    "    exec(hook.read_text(), {'home': home, 'os': os, 'time': time, 'sqlite3': sqlite3, 'dt': dt, 'Path': Path})\n"
    "print((home / 'snapshot.json').read_text())\n"
)
snapshot.chmod(0o755)

peek = code / "bin/fm-peek.sh"
peek.write_text('#!/bin/sh\nprintf "waiting on pipeline run\\n"\n')
peek.chmod(0o755)


def iso(stamp):
    return dt.datetime.fromtimestamp(stamp, dt.timezone.utc).isoformat()


def git(repo, *args, env=None):
    merged = dict(os.environ)
    for key in OVERRIDE_KEYS:
        merged.pop(key, None)
    if env:
        merged.update(env)
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
        env=merged,
    ).stdout.strip()


def make_repo(path, branch, commit_epoch):
    path.mkdir(parents=True, exist_ok=True)
    stamp = str(commit_epoch)
    git_env = {
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        "GIT_AUTHOR_DATE": f"@{stamp} +0000",
        "GIT_COMMITTER_DATE": f"@{stamp} +0000",
    }
    git(path, "init", "-q", "-b", "main", env=git_env)
    (path / "README.md").write_text("base\n")
    git(path, "add", "README.md", env=git_env)
    git(path, "commit", "-q", "-m", "initial", env=git_env)
    if branch != "main":
        git(path, "checkout", "-q", "-b", branch, env=git_env)
        (path / "work.txt").write_text("change\n")
        git(path, "add", "work.txt", env=git_env)
        git(path, "commit", "-q", "-m", "feature", env=git_env)
    reflog = Path(git(path, "rev-parse", "--absolute-git-dir")) / "logs/HEAD"
    os.utime(reflog, (commit_epoch, commit_epoch))
    return path


def make_home(name):
    home = (world / name).resolve()
    for part in ("state", "data", "config", "projects", "nm"):
        (home / part).mkdir(parents=True, exist_ok=True)
    return home


def write_task_fixture(home, task_id, project, worktree, branch, status_text, status_epoch,
                       source="run-step", state="working", kind="ship"):
    status = home / f"state/{task_id}.status"
    status.write_text(status_text)
    os.utime(status, (status_epoch, status_epoch))
    meta = home / f"state/{task_id}.meta"
    branch_line = f"branch={branch}\n" if branch is not None else ""
    mode = "scout" if kind == "scout" else "no-mistakes"
    meta.write_text(
        f"kind={kind}\nproject={project}\nworktree={worktree}\n{branch_line}"
        f"mode={mode}\nbackend=tmux\nspawn_gen=gen-1\n"
    )
    os.utime(meta, (status_epoch, status_epoch))
    snap = {
        "schema": "fm-fleet-home-input.v1",
        "backlog": {"present": True, "records": []},
        "tasks": [
            {
                "id": task_id,
                "kind": kind,
                "project": str(project),
                "branch": branch,
                "mode": mode,
                "backend": "tmux",
                "spawn_gen": "gen-1",
                "current_state": {"state": state, "source": source, "detail": "run active"},
                "endpoint": {"exists": True, "target": "sess:1", "agent_alive": "alive"},
                "pr": {"url": ""},
                "paths": {"worktree": {"path": str(worktree)}},
            }
        ],
    }
    (home / "snapshot.json").write_text(json.dumps(snap))


def init_nm_db(db_path):
    db_path.parent.mkdir(parents=True, exist_ok=True)
    with sqlite3.connect(db_path) as db:
        db.executescript(
            "CREATE TABLE IF NOT EXISTS repos (id TEXT PRIMARY KEY, working_path TEXT);"
            "CREATE TABLE IF NOT EXISTS runs ("
            "  id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, head_sha TEXT,"
            "  submitted_head_sha TEXT, created_at TEXT, status TEXT, worktree_dir TEXT"
            ");"
            "CREATE TABLE IF NOT EXISTS step_results ("
            "  id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, status TEXT, started_at TEXT,"
            "  round_started_at TEXT, completed_at TEXT, last_activity_at TEXT, log_path TEXT"
            ");"
        )


def run_ledger(home, *args, now_epoch=None, extra_env=None):
    env = dict(os.environ)
    for key in OVERRIDE_KEYS:
        env.pop(key, None)
    env.update(
        PATH=f"{fake}:{os.environ['PATH']}",
        FM_HOME=str(home),
        NM_HOME=str(home / "nm"),
    )
    if now_epoch is None:
        env.pop("FM_OPEN_LOOPS_NOW", None)
    else:
        env["FM_OPEN_LOOPS_NOW"] = str(now_epoch)
    if extra_env:
        env.update(extra_env)
    proc = subprocess.run(
        [str(code / "bin/fm-open-loops.sh"), *(args or ("--json",))],
        capture_output=True,
        text=True,
        env=env,
    )
    assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
    return json.loads(proc.stdout) if (not args or "--json" in args) else proc.stdout


def rows_by_cat(report, category):
    return {row["subject"]: row for row in report["rows"] if row["category"] == category}


# Populate caller environment with separate FM_*_OVERRIDE directories to prove complete isolation (Finding 4).
isolated_overrides = world / "isolated-overrides"
for key in OVERRIDE_KEYS:
    sub = isolated_overrides / key.lower()
    sub.mkdir(parents=True, exist_ok=True)
    os.environ[key] = str(sub)


# 1. Production wall-clock collection lag: last_activity_at written after Collector.now counts, future skew rejects.
lag_home = make_home("wallclock-lag")
t0 = int(time.time())
lag_wt = make_repo(lag_home / "wt", "fm/lag-fix", t0 - 7200)
lag_head = git(lag_wt, "rev-parse", "HEAD")
write_task_fixture(lag_home, "lag-worker", lag_wt, lag_wt, "fm/lag-fix",
                   f"paused [at={t0 - 7200}]: waiting on no-mistakes review fix round\n", t0 - 7200)
init_nm_db(lag_home / "nm/state.sqlite")
with sqlite3.connect(lag_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('r1', ?)", (str(lag_wt),))
    db.execute("INSERT INTO runs VALUES ('run-lag', 'r1', 'fm/lag-fix', ?, ?, ?, 'fixing', NULL)",
               (lag_head, lag_head, iso(t0 - 7200)))
    db.execute("INSERT INTO step_results VALUES ('s1', 'run-lag', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
               (iso(t0 - 7200), iso(t0 - 5400), iso(t0 - 7200)))

(lag_home / "snapshot_hook.py").write_text(
    "time.sleep(2.1)\nnow_live = int(time.time())\n"
    "with sqlite3.connect(home / 'nm/state.sqlite') as db:\n"
    "    db.execute('UPDATE step_results SET last_activity_at = ? WHERE id = ?',\n"
    "               (dt.datetime.fromtimestamp(now_live, dt.timezone.utc).isoformat(), 's1'))\n"
)
lag_report = run_ledger(lag_home, now_epoch=None)
assert lag_report["complete"] and "lag-worker" not in rows_by_cat(lag_report, "stalled_worker"), lag_report
(lag_home / "snapshot_hook.py").unlink()
with sqlite3.connect(lag_home / "nm/state.sqlite") as db:
    db.execute("UPDATE step_results SET last_activity_at = ? WHERE id = 's1'", (iso(int(time.time()) + 7200),))
skew_report = run_ledger(lag_home, now_epoch=None)
assert skew_report["complete"] and "lag-worker" in rows_by_cat(skew_report, "stalled_worker"), skew_report
print("PASS: live step_results.last_activity_at written during collection clears stall while future skew still trips", flush=True)

# 2. Pinned clock: step_results.last_activity_at, step-log mtime fallback, and shared Git common-dir matching.
now = 1_800_000_000
pool_home = make_home("pooled-store")
primary_checkout = make_repo(pool_home / "projects/demo", "main", now - 10_000)
pool_base = make_repo(pool_home / "pool/demo-base", "main", now - 10_000)
linked_wt = pool_home / "pool/slot-1/demo"
linked_wt.parent.mkdir(parents=True, exist_ok=True)
git(pool_base, "worktree", "add", "-q", "-b", "fm/pooled-task", str(linked_wt), "main")
os.utime(Path(git(linked_wt, "rev-parse", "--absolute-git-dir")) / "logs/HEAD", (now - 7200, now - 7200))
pooled_head = git(linked_wt, "rev-parse", "HEAD")

write_task_fixture(
    pool_home,
    "pooled-worker",
    primary_checkout,
    linked_wt,
    "fm/pooled-task",
    f"paused [at={now - 7200}]: waiting on fix round\n",
    now - 7200,
)
init_nm_db(pool_home / "nm/state.sqlite")
with sqlite3.connect(pool_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('pool-repo', ?)", (str(pool_base),))
    db.execute("INSERT INTO repos VALUES ('primary-repo', ?)", (str(primary_checkout),))
    db.execute("INSERT INTO repos VALUES ('other-repo', ?)", (str(make_repo(pool_home / "other", "fm/pooled-task", now - 9000)),))
    db.execute(
        "INSERT INTO runs VALUES ('run-pool', 'pool-repo', 'fm/pooled-task', ?, ?, ?, 'fixing', NULL)",
        (pooled_head, pooled_head, iso(now - 7200)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sp1', 'run-pool', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 7200), iso(now - 5000), iso(now - 25)),
    )

pooled_fresh = run_ledger(pool_home, now_epoch=now)
assert pooled_fresh["complete"], pooled_fresh
assert "pooled-worker" not in rows_by_cat(pooled_fresh, "stalled_worker"), pooled_fresh

# Uncompleted live step with NULL last_activity_at falls back to <NM_HOME>/logs/<run_id>/<step>.log mtime.
step_log = pool_home / "nm/logs/run-pool/review.log"
step_log.parent.mkdir(parents=True, exist_ok=True)
step_log.write_text("streaming agent output\n")
os.utime(step_log, (now - 30, now - 30))
with sqlite3.connect(pool_home / "nm/state.sqlite") as db:
    db.execute("UPDATE step_results SET last_activity_at = NULL WHERE id = 'sp1'")
log_fresh = run_ledger(pool_home, now_epoch=now)
assert log_fresh["complete"], log_fresh
assert "pooled-worker" not in rows_by_cat(log_fresh, "stalled_worker"), log_fresh

# Aging the pooled step log past the stall limit AND adding a fresh same-branch run
# in primary_checkout (Counterexample 1A!), wrong branch, or wrong repo MUST NOT mask the stall!
os.utime(step_log, (now - 7200, now - 7200))
with sqlite3.connect(pool_home / "nm/state.sqlite") as db:
    db.execute(
        "INSERT INTO runs VALUES ('run-primary-same-branch', 'primary-repo', 'fm/pooled-task', ?, ?, ?, 'fixing', NULL)",
        (pooled_head, pooled_head, iso(now - 20)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sp-prim', 'run-primary-same-branch', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 20), iso(now - 20), iso(now - 20)),
    )
    db.execute(
        "INSERT INTO runs VALUES ('run-wrong-branch', 'pool-repo', 'fm/other-branch', ?, ?, ?, 'fixing', NULL)",
        (pooled_head, pooled_head, iso(now - 10)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sp2', 'run-wrong-branch', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 10), iso(now - 10), iso(now - 5)),
    )
    db.execute(
        "INSERT INTO runs VALUES ('run-wrong-repo', 'other-repo', 'fm/pooled-task', ?, ?, ?, 'fixing', NULL)",
        (pooled_head, pooled_head, iso(now - 10)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sp3', 'run-wrong-repo', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 10), iso(now - 10), iso(now - 5)),
    )
scoped_stall = run_ledger(pool_home, now_epoch=now)
assert scoped_stall["complete"], scoped_stall
stall_row = rows_by_cat(scoped_stall, "stalled_worker")["pooled-worker"]
assert stall_row["overdue"] and stall_row["age_seconds"] == 5000, stall_row
assert f"pipeline step review; step started at {now - 7200}" in stall_row["evidence"], stall_row

# Uncompleted step with NULL last_activity_at also falls back to absolute and relative step_results.log_path.
abs_log = pool_home / "elsewhere/review-abs.log"
abs_log.parent.mkdir(parents=True, exist_ok=True)
abs_log.write_text("streaming agent output\n")
os.utime(abs_log, (now - 30, now - 30))
rel_log = pool_home / "nm/custom/review-rel.log"
rel_log.parent.mkdir(parents=True, exist_ok=True)
rel_log.write_text("streaming agent output\n")
os.utime(rel_log, (now - 30, now - 30))
for log_value in (str(abs_log), "custom/review-rel.log"):
    with sqlite3.connect(pool_home / "nm/state.sqlite") as db:
        db.execute("UPDATE step_results SET log_path = ? WHERE id = 'sp1'", (log_value,))
    log_path_rep = run_ledger(pool_home, now_epoch=now)
    assert log_path_rep["complete"], (log_value, log_path_rep)
    assert "pooled-worker" not in rows_by_cat(log_path_rep, "stalled_worker"), (log_value, log_path_rep)
with sqlite3.connect(pool_home / "nm/state.sqlite") as db:
    db.execute("UPDATE step_results SET log_path = NULL WHERE id = 'sp1'")

# Competing live runs on the same (pool_base, branch) deny exclusive authority and cannot clear stall.
with sqlite3.connect(pool_home / "nm/state.sqlite") as db:
    db.execute(
        "INSERT INTO runs VALUES ('run-pool-competing', 'pool-repo', 'fm/pooled-task', ?, ?, ?, 'running', NULL)",
        (pooled_head, pooled_head, iso(now - 15)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sp-comp', 'run-pool-competing', 'test', 'running', ?, ?, NULL, ?, NULL)",
        (iso(now - 15), iso(now - 15), iso(now - 5)),
    )
competing_rep = run_ledger(pool_home, now_epoch=now)
assert "pooled-worker" in rows_by_cat(competing_rep, "stalled_worker"), competing_rep
print("PASS: pooled Git common-dir root binds exclusively to the owning run without primary-repo or competing-run bleed", flush=True)


# ---------------------------------------------------------------------------
# 2b. Terminal and head-incompatible runs never suppress a genuine stall
#     when current_state.source != "run-step" (Counterexample 1B).
# ---------------------------------------------------------------------------
pane_home = make_home("pane-worker-terminal-run")
pane_primary = make_repo(pane_home / "projects/demo", "main", now - 10_000)
pane_pool = make_repo(pane_home / "pool/demo-base", "main", now - 10_000)
pane_wt = pane_home / "pool/slot-2/demo"
pane_wt.parent.mkdir(parents=True, exist_ok=True)
git(pane_pool, "worktree", "add", "-q", "-b", "fm/pane-task", str(pane_wt), "main")
git_env_old = {
    "GIT_AUTHOR_NAME": "Test",
    "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "Test",
    "GIT_COMMITTER_EMAIL": "test@example.com",
    "GIT_AUTHOR_DATE": f"@{now - 7200} +0000",
    "GIT_COMMITTER_DATE": f"@{now - 7200} +0000",
}
(pane_wt / "local.txt").write_text("worker commit\n")
git(pane_wt, "add", "local.txt", env=git_env_old)
git(pane_wt, "commit", "-q", "-m", "worker commit", env=git_env_old)
os.utime(Path(git(pane_wt, "rev-parse", "--absolute-git-dir")) / "logs/HEAD", (now - 7200, now - 7200))
foreign_sha = "f" * 40

write_task_fixture(
    pane_home,
    "pane-worker",
    pane_primary,
    pane_wt,
    "fm/pane-task",
    f"working [at={now - 7200}]: editing locally\n",
    now - 7200,
    source="pane",
    state="working",
)
init_nm_db(pane_home / "nm/state.sqlite")
with sqlite3.connect(pane_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('r-pool', ?)", (str(pane_pool),))
    db.execute("INSERT INTO repos VALUES ('r-prim', ?)", (str(pane_primary),))
    # Recently completed head-incompatible run under pooled Git root AND primary root,
    # plus a head-incompatible running row under primary root while source == 'pane'.
    db.execute(
        "INSERT INTO runs VALUES ('run-done-pool', 'r-pool', 'fm/pane-task', ?, ?, ?, 'completed', NULL)",
        (foreign_sha, foreign_sha, iso(now - 20)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sd1', 'run-done-pool', 'ci', 'completed', ?, ?, ?, ?, NULL)",
        (iso(now - 20), iso(now - 20), iso(now - 10), iso(now - 10)),
    )
    db.execute(
        "INSERT INTO runs VALUES ('run-incompat-prim', 'r-prim', 'fm/pane-task', ?, ?, ?, 'running', NULL)",
        (foreign_sha, foreign_sha, iso(now - 15)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sd2', 'run-incompat-prim', 'review', 'running', ?, ?, NULL, ?, NULL)",
        (iso(now - 15), iso(now - 15), iso(now - 5)),
    )
pane_rep = run_ledger(pane_home, now_epoch=now)
assert pane_rep["complete"], pane_rep
assert rows_by_cat(pane_rep, "stalled_worker")["pane-worker"]["overdue"], pane_rep
print("PASS: terminal and head-incompatible runs cannot suppress a genuine pane-worker stall", flush=True)


# ---------------------------------------------------------------------------
# 2c. Supported branchless task metadata (`branch: null` in snapshot, branch
#     derived from worktree HEAD `fm/<task-id>`) clears live run false stalls
#     while rejecting other branches (Finding 2).
# ---------------------------------------------------------------------------
branchless_home = make_home("branchless-task")
branchless_wt = make_repo(branchless_home / "wt", "fm/branchless-worker", now - 7200)
branchless_head = git(branchless_wt, "rev-parse", "HEAD")
write_task_fixture(
    branchless_home,
    "branchless-worker",
    branchless_wt,
    branchless_wt,
    None,
    f"paused [at={now - 7200}]: waiting on fix round\n",
    now - 7200,
)
init_nm_db(branchless_home / "nm/state.sqlite")
with sqlite3.connect(branchless_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('rb', ?)", (str(branchless_wt),))
    db.execute(
        "INSERT INTO runs VALUES ('run-bl', 'rb', 'fm/branchless-worker', ?, ?, ?, 'fixing', NULL)",
        (branchless_head, branchless_head, iso(now - 7200)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sbl1', 'run-bl', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 7200), iso(now - 3600), iso(now - 20)),
    )
bl_fresh = run_ledger(branchless_home, now_epoch=now)
assert bl_fresh["complete"], bl_fresh
assert "branchless-worker" not in rows_by_cat(bl_fresh, "stalled_worker"), bl_fresh

with sqlite3.connect(branchless_home / "nm/state.sqlite") as db:
    db.execute("UPDATE step_results SET last_activity_at = ? WHERE id = 'sbl1'", (iso(now - 7200),))
    db.execute(
        "INSERT INTO runs VALUES ('run-bl-other', 'rb', 'fm/other-branch', ?, ?, ?, 'fixing', NULL)",
        (branchless_head, branchless_head, iso(now - 10)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sbl2', 'run-bl-other', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 10), iso(now - 10), iso(now - 5)),
    )
bl_stale = run_ledger(branchless_home, now_epoch=now)
assert "branchless-worker" in rows_by_cat(bl_stale, "stalled_worker"), bl_stale
print("PASS: branchless task metadata derives the worktree branch and rejects other-branch runs", flush=True)


# ---------------------------------------------------------------------------
# 2d. A repository registered at the linked worktree itself is matched before
#     the main worktree root, and parked older runs do not compete.
# ---------------------------------------------------------------------------
wtreg_home = make_home("worktree-registered")
wtreg_base = make_repo(wtreg_home / "pool/demo-base", "main", now - 10_000)
wtreg_wt = wtreg_home / "pool/slot-3/demo"
wtreg_wt.parent.mkdir(parents=True, exist_ok=True)
git(wtreg_base, "worktree", "add", "-q", "-b", "fm/wt-registered", str(wtreg_wt), "main")
os.utime(Path(git(wtreg_wt, "rev-parse", "--absolute-git-dir")) / "logs/HEAD", (now - 7200, now - 7200))
wtreg_head = git(wtreg_wt, "rev-parse", "HEAD")
write_task_fixture(
    wtreg_home,
    "wtreg-worker",
    wtreg_base,
    wtreg_wt,
    "fm/wt-registered",
    f"paused [at={now - 7200}]: waiting on fix round\n",
    now - 7200,
)
init_nm_db(wtreg_home / "nm/state.sqlite")
with sqlite3.connect(wtreg_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('r-wt', ?)", (str(wtreg_wt),))
    db.execute("INSERT INTO repos VALUES ('r-base', ?)", (str(wtreg_base),))
    db.execute(
        "INSERT INTO runs VALUES ('run-wt-parked', 'r-wt', 'fm/wt-registered', ?, ?, ?, 'awaiting_approval', NULL)",
        (wtreg_head, wtreg_head, iso(now - 9000)),
    )
    db.execute(
        "INSERT INTO runs VALUES ('run-wt', 'r-wt', 'fm/wt-registered', ?, ?, ?, 'fixing', NULL)",
        (wtreg_head, wtreg_head, iso(now - 7200)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('swt1', 'run-wt', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 7200), iso(now - 7200), iso(now - 20)),
    )
wtreg_fresh = run_ledger(wtreg_home, now_epoch=now)
assert wtreg_fresh["complete"], wtreg_fresh
assert "wtreg-worker" not in rows_by_cat(wtreg_fresh, "stalled_worker"), wtreg_fresh

with sqlite3.connect(wtreg_home / "nm/state.sqlite") as db:
    db.execute("UPDATE step_results SET last_activity_at = ? WHERE id = 'swt1'", (iso(now - 7200),))
    db.execute(
        "INSERT INTO runs VALUES ('run-base', 'r-base', 'fm/wt-registered', ?, ?, ?, 'fixing', NULL)",
        (wtreg_head, wtreg_head, iso(now - 10)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('swt2', 'run-base', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 10), iso(now - 10), iso(now - 5)),
    )
wtreg_stale = run_ledger(wtreg_home, now_epoch=now)
assert wtreg_stale["complete"], wtreg_stale
assert rows_by_cat(wtreg_stale, "stalled_worker")["wtreg-worker"]["overdue"], wtreg_stale
print("PASS: worktree-registered repository wins over the main worktree root and parked runs do not compete", flush=True)


# ---------------------------------------------------------------------------
# 2e. Finding A, B, and C regressions:
#     - (A) A branchless (or branched) pane worker in a sibling clone ignores
#       same-branch, same-head runs in an independent project clone while
#       honoring runs owned by its own clone.
#     - (B) A linked worktree of an absorbed Git submodule resolves its main
#       worktree through core.worktree without accepting unrelated repos.
#     - (C) Live worktree HEAD branch overrides stale task metadata branch=
#       while keeping pause-mtime suppression when the live-branch run hangs.
# ---------------------------------------------------------------------------
sib_home = make_home("sibling-clone-pane")
sib_origin = make_repo(sib_home / "origin-src", "fm/sib-worker", now - 7200)
sib_project = sib_home / "projects/demo"
sib_wt = sib_home / "pool-clone/demo"
git(sib_home, "clone", "-q", "-b", "fm/sib-worker", str(sib_origin), str(sib_project))
git(sib_home, "clone", "-q", "-b", "fm/sib-worker", str(sib_origin), str(sib_wt))
for repo_copy in (sib_project, sib_wt):
    os.utime(Path(git(repo_copy, "rev-parse", "--absolute-git-dir")) / "logs/HEAD", (now - 7200, now - 7200))
sib_head = git(sib_wt, "rev-parse", "HEAD")

write_task_fixture(
    sib_home,
    "sib-worker",
    sib_project,
    sib_wt,
    None,
    f"working [at={now - 7200}]: working in sibling clone\n",
    now - 7200,
    source="pane",
    state="working",
)
init_nm_db(sib_home / "nm/state.sqlite")
with sqlite3.connect(sib_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('r-proj', ?)", (str(sib_project),))
    db.execute(
        "INSERT INTO runs VALUES ('run-proj-same', 'r-proj', 'fm/sib-worker', ?, ?, ?, 'running', NULL)",
        (sib_head, sib_head, iso(now - 20)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('ssib1', 'run-proj-same', 'review', 'running', ?, ?, NULL, ?, NULL)",
        (iso(now - 20), iso(now - 20), iso(now - 20)),
    )
# Foreign sibling clone (`sib_project`) must NOT clear `sib_wt`'s stall!
sib_foreign = run_ledger(sib_home, now_epoch=now)
assert sib_foreign["complete"], sib_foreign
assert rows_by_cat(sib_foreign, "stalled_worker")["sib-worker"]["age_seconds"] == 7200, sib_foreign

# Registering an actual owning run on `sib_wt` itself clears the stall; aging that owner restores it.
with sqlite3.connect(sib_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('r-wt-own', ?)", (str(sib_wt),))
    db.execute(
        "INSERT INTO runs VALUES ('run-wt-own', 'r-wt-own', 'fm/sib-worker', ?, ?, ?, 'running', NULL)",
        (sib_head, sib_head, iso(now - 15)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('ssib2', 'run-wt-own', 'review', 'running', ?, ?, NULL, ?, NULL)",
        (iso(now - 15), iso(now - 15), iso(now - 15)),
    )
sib_owned = run_ledger(sib_home, now_epoch=now)
assert "sib-worker" not in rows_by_cat(sib_owned, "stalled_worker"), sib_owned

with sqlite3.connect(sib_home / "nm/state.sqlite") as db:
    db.execute("UPDATE runs SET created_at = ? WHERE id = 'run-wt-own'", (iso(now - 7200),))
    db.execute(
        "UPDATE step_results SET started_at = ?, round_started_at = ?, last_activity_at = ? WHERE id = 'ssib2'",
        (iso(now - 7200), iso(now - 7200), iso(now - 7200)),
    )
sib_aged = run_ledger(sib_home, now_epoch=now)
assert rows_by_cat(sib_aged, "stalled_worker")["sib-worker"]["age_seconds"] == 7200, sib_aged

# (B) Absorbed submodule linked worktree (`common` is `.git/modules/deps/sub`, `core.worktree` points at `deps/sub`).
sub_home = make_home("absorbed-submodule")
sub_src = make_repo(sub_home / "sub-src", "main", now - 9000)
super_repo = make_repo(sub_home / "super", "main", now - 9000)
git(
    super_repo,
    "-c", "protocol.file.allow=always",
    "submodule", "add", "-q", str(sub_src), "deps/sub",
    env={
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        "GIT_AUTHOR_DATE": f"@{now - 9000} +0000",
        "GIT_COMMITTER_DATE": f"@{now - 9000} +0000",
    },
)
absorbed_sub = (super_repo / "deps/sub").resolve()
sub_linked_wt = sub_home / "pool-sub/wt"
sub_linked_wt.parent.mkdir(parents=True, exist_ok=True)
git(absorbed_sub, "worktree", "add", "-q", "-b", "fm/sub-task", str(sub_linked_wt), "HEAD")
os.utime(Path(git(sub_linked_wt, "rev-parse", "--absolute-git-dir")) / "logs/HEAD", (now - 7200, now - 7200))
sub_head = git(sub_linked_wt, "rev-parse", "HEAD")

# Also test (C) on the same fixture: metadata records stale branch `fm/stale-branch`
# with a 5s-old pause touch while worktree HEAD is on `fm/sub-task`.
write_task_fixture(
    sub_home,
    "sub-worker",
    super_repo,
    sub_linked_wt,
    "fm/stale-branch",
    f"paused [at={now - 5}]: waiting on absorbed submodule run\n",
    now - 5,
    source="run-step",
    state="working",
)
init_nm_db(sub_home / "nm/state.sqlite")
with sqlite3.connect(sub_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('r-sub', ?)", (str(absorbed_sub),))
    db.execute("INSERT INTO repos VALUES ('r-unrelated-sub', ?)", (str(super_repo),))
    db.execute(
        "INSERT INTO runs VALUES ('run-sub', 'r-sub', 'fm/sub-task', ?, ?, ?, 'fixing', NULL)",
        (sub_head, sub_head, iso(now - 7200)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('ssub1', 'run-sub', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 7200), iso(now - 7200), iso(now - 20)),
    )
sub_fresh = run_ledger(sub_home, now_epoch=now)
assert sub_fresh["complete"], sub_fresh
assert "sub-worker" not in rows_by_cat(sub_fresh, "stalled_worker"), sub_fresh

# Aging `run-sub` while adding a fresh run on `super_repo` (unrelated repo) AND keeping
# the 5s-old standing pause must trip the 7200s stall!
with sqlite3.connect(sub_home / "nm/state.sqlite") as db:
    db.execute("UPDATE step_results SET last_activity_at = ? WHERE id = 'ssub1'", (iso(now - 7200),))
    db.execute(
        "INSERT INTO runs VALUES ('run-super-foreign', 'r-unrelated-sub', 'fm/sub-task', ?, ?, ?, 'fixing', NULL)",
        (sub_head, sub_head, iso(now - 10)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('ssub2', 'run-super-foreign', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 10), iso(now - 10), iso(now - 5)),
    )
sub_hung = run_ledger(sub_home, now_epoch=now)
assert sub_hung["complete"], sub_hung
assert rows_by_cat(sub_hung, "stalled_worker")["sub-worker"]["age_seconds"] == 7200, sub_hung
print("PASS: sibling-clone isolation, absorbed-submodule core.worktree lookup, and live worktree branch precedence hold", flush=True)


# ---------------------------------------------------------------------------
# 2f. Worktree head compatibility outside run-step, detached-HEAD refusal of
#     linked-worktree foreign runs, headless legacy branch= fallback, and no
#     project-root attribution for a missing worktree on a head-aware store.
# ---------------------------------------------------------------------------
hc_home = make_home("head-compat")
hc_wt = make_repo(hc_home / "wt", "fm/hc-task", now - 7200)
hc_head = git(hc_wt, "rev-parse", "HEAD")
hc_parent = git(hc_wt, "rev-parse", "HEAD^")
hc_child = git(hc_wt, "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "child", env=git_env_old)
init_nm_db(hc_home / "nm/state.sqlite")
with sqlite3.connect(hc_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('r-hc', ?)", (str(hc_wt),))


def hc_stalled(head, submitted, source="pane", worktree=hc_wt, run_branch="fm/hc-task"):
    write_task_fixture(hc_home, "hc-worker", hc_wt, worktree, "fm/hc-task",
                       f"working [at={now - 7200}]: editing\n", now - 7200, source=source)
    with sqlite3.connect(hc_home / "nm/state.sqlite") as db:
        db.execute("DELETE FROM runs")
        db.execute("DELETE FROM step_results")
        db.execute("INSERT INTO runs VALUES ('run-hc', 'r-hc', ?, ?, ?, ?, 'running', NULL)",
                   (run_branch, head, submitted, iso(now - 7200)))
        db.execute("INSERT INTO step_results VALUES ('shc', 'run-hc', 'review', 'running', ?, ?, NULL, ?, NULL)",
                   (iso(now - 7200), iso(now - 7200), iso(now - 20)))
    rep = run_ledger(hc_home, now_epoch=now)
    assert rep["complete"] or worktree != hc_wt, rep
    return "hc-worker" in rows_by_cat(rep, "stalled_worker")


assert hc_stalled(hc_parent, hc_parent)
assert not hc_stalled(hc_child, None)
assert not hc_stalled("e" * 40, hc_head)
assert not hc_stalled(hc_parent, hc_parent, source="run-step")

# Detached worker at H with metadata branch=fm/hc-task must NOT borrow another linked
# worktree's fresh run on fm/hc-task at H; re-attaching to an owning branch clears it.
hc_detached = hc_home / "wt-detached"
git(hc_wt, "worktree", "add", "-q", "--detach", str(hc_detached), hc_head)
os.utime(Path(git(hc_detached, "rev-parse", "--absolute-git-dir")) / "logs/HEAD", (now - 7200, now - 7200))
assert hc_stalled(hc_head, hc_head, worktree=hc_detached)
assert not hc_stalled(hc_head, hc_head, worktree=hc_wt)
assert hc_stalled(hc_head, hc_head, worktree=hc_home / "gone")

# Legacy store without runs.head_sha preserves metadata branch= fallback when worktree is absent.
legacy_home = make_home("headless-legacy")
write_task_fixture(legacy_home, "leg-worker", hc_wt, legacy_home / "gone", "fm/hc-task",
                   f"working [at={now - 7200}]: editing\n", now - 7200, source="pane")
with sqlite3.connect(legacy_home / "nm/state.sqlite") as db:
    db.executescript(
        "CREATE TABLE repos (id TEXT, working_path TEXT);"
        "CREATE TABLE runs (id TEXT, repo_id TEXT, branch TEXT, created_at TEXT, status TEXT);"
        "CREATE TABLE step_results (run_id TEXT, step_name TEXT, status TEXT, started_at TEXT, completed_at TEXT, last_activity_at TEXT);"
    )
    db.execute("INSERT INTO repos VALUES ('rl', ?)", (str(hc_wt),))
    db.execute("INSERT INTO runs VALUES ('run-l', 'rl', 'fm/hc-task', ?, 'running')", (iso(now - 7200),))
    db.execute("INSERT INTO step_results VALUES ('run-l', 'review', 'running', ?, NULL, ?)",
               (iso(now - 7200), iso(now - 20)))
leg_rep = run_ledger(legacy_home, now_epoch=now)
assert "leg-worker" not in rows_by_cat(leg_rep, "stalled_worker"), leg_rep
with sqlite3.connect(legacy_home / "nm/state.sqlite") as db:
    db.execute("UPDATE runs SET branch = 'fm/other'")
leg_other = run_ledger(legacy_home, now_epoch=now)
assert "leg-worker" in rows_by_cat(leg_other, "stalled_worker"), leg_other
print("PASS: head compatibility, detached-worktree isolation, headless legacy branch fallback, and missing-worktree isolation hold", flush=True)


# ---------------------------------------------------------------------------
# 2g. Scouts skip pipeline attribution even when sharing a pool root or branch
#     with a live ship run, while the owning pane-sourced ship still clears.
# ---------------------------------------------------------------------------
scout_home = make_home("scout-shared-pool")
scout_pool = make_repo(scout_home / "pool/demo", "fm/shared-branch", now - 7200)
scout_proj = make_repo(scout_home / "projects/demo", "main", now - 7200)
scout_head = git(scout_pool, "rev-parse", "HEAD")
scout_wt = scout_home / "scout-wt"
git(scout_pool, "worktree", "add", "-q", "--detach", str(scout_wt), scout_head)
os.utime(Path(git(scout_wt, "rev-parse", "--absolute-git-dir")) / "logs/HEAD", (now - 7200, now - 7200))
init_nm_db(scout_home / "nm/state.sqlite")
with sqlite3.connect(scout_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('r-pool', ?)", (str(scout_pool),))
    db.execute("INSERT INTO runs VALUES ('run-ship', 'r-pool', 'fm/shared-branch', ?, ?, ?, 'running', NULL)",
               (scout_head, scout_head, iso(now - 7200)))
    db.execute("INSERT INTO step_results VALUES ('ssc1', 'run-ship', 'review', 'running', ?, ?, NULL, ?, NULL)",
               (iso(now - 7200), iso(now - 7200), iso(now - 15)))

for wt_choice, meta_branch in ((scout_pool, None), (scout_pool, "fm/shared-branch"), (scout_wt, "fm/shared-branch")):
    write_task_fixture(scout_home, "scout-worker", scout_proj, wt_choice, meta_branch,
                       f"working [at={now - 7200}]: investigating\n", now - 7200, source="pane", kind="scout")
    sc_rep = run_ledger(scout_home, now_epoch=now)
    assert sc_rep["complete"], sc_rep
    assert rows_by_cat(sc_rep, "stalled_worker")["scout-worker"]["age_seconds"] == 7200, (wt_choice, meta_branch, sc_rep)

# Owning pane-sourced ship on scout_pool still clears from that run and restores when aged.
write_task_fixture(scout_home, "ship-owner", scout_proj, scout_pool, None,
                   f"working [at={now - 7200}]: waiting on pipeline\n", now - 7200, source="pane", kind="ship")
assert "ship-owner" not in rows_by_cat(run_ledger(scout_home, now_epoch=now), "stalled_worker")
with sqlite3.connect(scout_home / "nm/state.sqlite") as db:
    db.execute("UPDATE step_results SET last_activity_at = ? WHERE id = 'ssc1'", (iso(now - 7200),))
assert rows_by_cat(run_ledger(scout_home, now_epoch=now), "stalled_worker")["ship-owner"]["age_seconds"] == 7200
print("PASS: scouts never borrow ship pipeline activity while pane-sourced owning ships retain attribution", flush=True)


# ---------------------------------------------------------------------------
# 3. Bounded `no-mistakes axi status` `active_steps` `last_activity` fallback
#    when current_state.source == "run-step" and local SQLite has no store
#    (including branchless task records).
# ---------------------------------------------------------------------------
axi_home = make_home("axi-fallback")
axi_wt = make_repo(axi_home / "wt", "fm/axi-task", now - 7200)
write_task_fixture(
    axi_home,
    "axi-worker",
    axi_wt,
    axi_wt,
    None,
    f"paused [at={now - 7200}]: waiting on daemon run\n",
    now - 7200,
)

nm_shim = fake / "no-mistakes"
nm_shim.write_text(
    "#!/usr/bin/env python3\n"
    "import os, sys\n"
    "mode = os.environ.get('FAKE_NM_MODE', 'fresh')\n"
    "if sys.argv[1:3] != ['axi', 'status']:\n"
    "    sys.exit(2)\n"
    "if mode == 'error':\n"
    "    print('error: \"daemon socket broken\"')\n"
    "    sys.exit(1)\n"
    "activity = {\n"
    "    'fresh': '\"5s ago: claude producing output\"',\n"
    "    'quiet_recent': '\"quiet 11m0s ago: codex started pid=4242\"',\n"
    "    'quiet_hung': '\"quiet 2h5m ago: claude started pid=4242\"',\n"
    "    'unknown': 'unknown',\n"
    "}[mode]\n"
    "print('run:\\n'\n"
    "      '  id: 01M87WF8CWC922YSP5WMR2ES91\\n'\n"
    "      '  branch: fm/axi-task\\n'\n"
    "      '  status: fixing\\n'\n"
    "      '  active_steps[1]{step,status,active_for,round_active_for,last_activity,agent_pid,round}:\\n'\n"
    "      f'    review,fixing,2h10m,20m0s,{activity},\"4242\",auto-fix 1/3')\n"
)
nm_shim.chmod(0o755)

for active_mode in ("fresh", "quiet_recent"):
    rep = run_ledger(axi_home, now_epoch=now, extra_env={"FAKE_NM_MODE": active_mode})
    assert rep["complete"], (active_mode, rep)
    assert "axi-worker" not in rows_by_cat(rep, "stalled_worker"), (active_mode, rep)

hung_rep_1 = run_ledger(axi_home, now_epoch=now, extra_env={"FAKE_NM_MODE": "quiet_hung"})
hung_rep_2 = run_ledger(axi_home, now_epoch=now + 37, extra_env={"FAKE_NM_MODE": "quiet_hung"})
assert hung_rep_1["complete"] and hung_rep_2["complete"], (hung_rep_1, hung_rep_2)
hung_row_1 = rows_by_cat(hung_rep_1, "stalled_worker")["axi-worker"]
hung_row_2 = rows_by_cat(hung_rep_2, "stalled_worker")["axi-worker"]
assert hung_row_1["overdue"] and "pipeline step review" in hung_row_1["evidence"], hung_row_1
assert hung_row_1["evidence"] == hung_row_2["evidence"], (hung_row_1, hung_row_2)

unknown_rep = run_ledger(axi_home, now_epoch=now, extra_env={"FAKE_NM_MODE": "unknown"})
assert unknown_rep["complete"], unknown_rep
assert "axi-worker" in rows_by_cat(unknown_rep, "stalled_worker"), unknown_rep

err_rep = run_ledger(axi_home, now_epoch=now, extra_env={"FAKE_NM_MODE": "error"})
assert not err_rep["complete"], err_rep
assert "no-mistakes axi status axi-worker" in rows_by_cat(err_rep, "coverage")["ledger degraded"]["evidence"], err_rep
assert "axi-worker" in rows_by_cat(err_rep, "stalled_worker"), err_rep
nm_shim.unlink()
# 3b. WAL sidecar transitions: (c) quiescent read-only sidecar-less store, (d) pre-existing -wal writer,
#     (a) writer starting -wal with fresh activity during git lookup, and (b) writer starting -wal to mark
#     a pane-sourced ship's run completed during git lookup.
axi_db = axi_home / "nm/state.sqlite"
init_nm_db(axi_db)
axi_head = git(axi_wt, "rev-parse", "HEAD")


def reset_sidecarless_wal(run_status, act_epoch):
    with sqlite3.connect(axi_db) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("DELETE FROM step_results")
        db.execute("DELETE FROM runs")
        db.execute("DELETE FROM repos")
        db.execute("INSERT INTO repos VALUES ('r-axi', ?)", (str(axi_wt),))
        db.execute("INSERT INTO runs VALUES ('run-axi', 'r-axi', 'fm/axi-task', ?, ?, ?, ?, NULL)",
                   (axi_head, axi_head, iso(now - 7200), run_status))
        db.execute("INSERT INTO step_results VALUES ('sa1', 'run-axi', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
                   (iso(now - 7200), iso(now - 7200), iso(act_epoch)))
    db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    db.close()
    for side in ("-wal", "-shm"):
        Path(str(axi_db) + side).unlink(missing_ok=True)


# (c) Quiescent sidecar-less WAL store in a read-only directory.
reset_sidecarless_wal("fixing", now - 15)
axi_db.chmod(0o444)
axi_db.parent.chmod(0o555)
try:
    wal_ro = run_ledger(axi_home, now_epoch=now)
finally:
    axi_db.parent.chmod(0o755)
    axi_db.chmod(0o644)
assert wal_ro["complete"] and "axi-worker" not in rows_by_cat(wal_ro, "stalled_worker"), wal_ro

# (d) Writer whose -wal already exists with fresh activity only in -wal.
reset_sidecarless_wal("fixing", now - 7200)
writer_conn = sqlite3.connect(axi_db, isolation_level=None)
writer_conn.execute("PRAGMA wal_autocheckpoint=0")
writer_conn.execute("UPDATE step_results SET last_activity_at = ? WHERE id = 'sa1'", (iso(now - 5),))
assert Path(str(axi_db) + "-wal").exists()
wal_existing = run_ledger(axi_home, now_epoch=now)
writer_conn.close()
assert wal_existing["complete"] and "axi-worker" not in rows_by_cat(wal_existing, "stalled_worker"), wal_existing

# (a) & (b) Concurrent writer starting -wal during the ledger's worktree git lookup.
real_git = shutil.which("git")
git_shim = fake / "git"
git_shim.write_text(
    "#!/usr/bin/env python3\n"
    "import os, subprocess, sys, time\n"
    "sql = os.environ.get('WAL_TRIGGER_SQL')\n"
    "marker = os.environ.get('WAL_TRIGGER_ONCE', '')\n"
    "if sql and '--show-toplevel' in sys.argv and marker and not os.path.exists(marker):\n"
    "    open(marker, 'w').close()\n"
    "    subprocess.Popen([sys.executable, '-c',\n"
    "        'import os, sqlite3, time; c = sqlite3.connect(os.environ[\"WAL_DB\"], isolation_level=None); '\n"
    "        'c.execute(\"PRAGMA wal_autocheckpoint=0\"); c.execute(os.environ[\"WAL_TRIGGER_SQL\"]); '\n"
    "        'open(os.environ[\"WAL_READY\"], \"w\").close(); time.sleep(0.8); c.close()'],\n"
    "        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n"
    "    while not os.path.exists(os.environ['WAL_READY']):\n"
    "        time.sleep(0.005)\n"
    f"os.execv({real_git!r}, [{real_git!r}, *sys.argv[1:]])\n"
)
git_shim.chmod(0o755)

reset_sidecarless_wal("fixing", now - 7200)
once_a, ready_a = axi_home / "once-a", axi_home / "ready-a"
race_a = run_ledger(axi_home, now_epoch=now, extra_env={
    "WAL_DB": str(axi_db), "WAL_TRIGGER_ONCE": str(once_a), "WAL_READY": str(ready_a),
    "WAL_TRIGGER_SQL": f"UPDATE step_results SET last_activity_at = '{iso(now - 5)}' WHERE id = 'sa1'",
})
assert race_a["complete"] and "axi-worker" not in rows_by_cat(race_a, "stalled_worker"), race_a
time.sleep(1.6)

write_task_fixture(axi_home, "axi-worker", axi_wt, axi_wt, None,
                   f"working [at={now - 7200}]: pane ship\n", now - 7200, source="pane")
reset_sidecarless_wal("fixing", now - 10)
once_b, ready_b = axi_home / "once-b", axi_home / "ready-b"
race_b = run_ledger(axi_home, now_epoch=now, extra_env={
    "WAL_DB": str(axi_db), "WAL_TRIGGER_ONCE": str(once_b), "WAL_READY": str(ready_b),
    "WAL_TRIGGER_SQL": "UPDATE runs SET status = 'completed' WHERE id = 'run-axi'",
})
assert race_b["complete"] and rows_by_cat(race_b, "stalled_worker")["axi-worker"]["age_seconds"] == 7200, race_b
git_shim.unlink()
time.sleep(1.6)
print("PASS: bounded axi status fallback and concurrent WAL sidecar transitions hold", flush=True)


# ---------------------------------------------------------------------------
# 4. Pause-declaration non-masking for active, pending/no-step, and corrupt-store
#    run-step tasks (Finding 3), plus FM_*_OVERRIDE isolation proof (Finding 4).
# ---------------------------------------------------------------------------
hung_home = make_home("hung-run-fresh-pause")
hung_wt = make_repo(hung_home / "wt", "fm/hung-task", now - 7200)
hung_head = git(hung_wt, "rev-parse", "HEAD")
write_task_fixture(
    hung_home,
    "hung-worker",
    hung_wt,
    hung_wt,
    "fm/hung-task",
    f"paused [at={now - 10}]: still waiting on no-mistakes run\n",
    now - 10,
    source="run-step",
    state="working",
)
init_nm_db(hung_home / "nm/state.sqlite")
with sqlite3.connect(hung_home / "nm/state.sqlite") as db:
    db.execute("INSERT INTO repos VALUES ('r-hung', ?)", (str(hung_wt),))
    db.execute(
        "INSERT INTO runs VALUES ('run-hung', 'r-hung', 'fm/hung-task', ?, ?, ?, 'fixing', NULL)",
        (hung_head, hung_head, iso(now - 7200)),
    )
    db.execute(
        "INSERT INTO step_results VALUES ('sh1', 'run-hung', 'review', 'fixing', ?, ?, NULL, ?, NULL)",
        (iso(now - 7200), iso(now - 7200), iso(now - 7200)),
    )

hung_pause_rep = run_ledger(hung_home, now_epoch=now)
assert hung_pause_rep["complete"], hung_pause_rep
hung_pause_row = rows_by_cat(hung_pause_rep, "stalled_worker")["hung-worker"]
assert hung_pause_row["overdue"] and hung_pause_row["age_seconds"] == 7200, hung_pause_row

# Finding 3a: 2h-old `pending` run with NO step_results rows yet + standing pause +
# unrelated recent `resolved` event touching .status (mtime = now - 5) MUST STILL TRIP!
status_file = hung_home / "state/hung-worker.status"
status_file.write_text(
    f"paused [at={now - 7200}]: waiting on setup\n"
    f"resolved [at={now - 5}] [key=other-question]: answered unrelated question\n"
)
os.utime(status_file, (now - 5, now - 5))
with sqlite3.connect(hung_home / "nm/state.sqlite") as db:
    db.execute("DELETE FROM step_results WHERE run_id = 'run-hung'")
    db.execute("UPDATE runs SET status = 'pending' WHERE id = 'run-hung'")
pending_rep = run_ledger(hung_home, now_epoch=now)
assert pending_rep["complete"], pending_rep
pending_row = rows_by_cat(pending_rep, "stalled_worker")["hung-worker"]
assert pending_row["overdue"] and pending_row["age_seconds"] == 7200, pending_row

# When the worker actually resumes active work (`working`, not `paused`), worker activity counts.
status_file.write_text(f"paused [at={now - 7200}]: waiting\nworking [at={now - 10}]: inspecting stuck step\n")
os.utime(status_file, (now - 10, now - 10))
resumed_rep = run_ledger(hung_home, now_epoch=now)
assert "hung-worker" not in rows_by_cat(resumed_rep, "stalled_worker"), resumed_rep

# Finding 3b: Corrupt SQLite store with a RECENT standing pause (mtime = now - 5)
# degrades coverage AND still trips stalled_worker from 2h-old commit progress!
status_file.write_text(f"paused [at={now - 5}]: waiting on run\n")
os.utime(status_file, (now - 5, now - 5))
(hung_home / "nm/state.sqlite").write_text("corrupt sqlite bytes\n")
corrupt_rep = run_ledger(hung_home, now_epoch=now)
assert not corrupt_rep["complete"], corrupt_rep
assert "no-mistakes run store hung-worker" in rows_by_cat(corrupt_rep, "coverage")["ledger degraded"]["evidence"], corrupt_rep
corrupt_stall = rows_by_cat(corrupt_rep, "stalled_worker")["hung-worker"]
assert corrupt_stall["overdue"] and corrupt_stall["age_seconds"] == 7200, corrupt_stall

# Finding 4: Verify zero files leaked into any synthetic FM_*_OVERRIDE directory.
for key in OVERRIDE_KEYS:
    leaked = list((isolated_overrides / key.lower()).iterdir())
    assert leaked == [], (key, leaked)
print("PASS: pending/corrupt-store pause non-masking and FM_*_OVERRIDE env isolation hold", flush=True)
PY
