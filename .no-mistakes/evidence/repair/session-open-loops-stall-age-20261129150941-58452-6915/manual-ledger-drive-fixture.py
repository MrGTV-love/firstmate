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
                       source="run-step", state="working"):
    status = home / f"state/{task_id}.status"
    status.write_text(status_text)
    os.utime(status, (status_epoch, status_epoch))
    meta = home / f"state/{task_id}.meta"
    branch_line = f"branch={branch}\n" if branch is not None else ""
    meta.write_text(
        f"kind=ship\nproject={project}\nworktree={worktree}\n{branch_line}"
        "mode=no-mistakes\nbackend=tmux\nspawn_gen=gen-1\n"
    )
    os.utime(meta, (status_epoch, status_epoch))
    snap = {
        "schema": "fm-fleet-home-input.v1",
        "backlog": {"present": True, "records": []},
        "tasks": [
            {
                "id": task_id,
                "kind": "ship",
                "project": str(project),
                "branch": branch,
                "mode": "no-mistakes",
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


