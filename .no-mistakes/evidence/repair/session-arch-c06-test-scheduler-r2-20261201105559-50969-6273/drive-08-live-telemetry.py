#!/usr/bin/env python3
"""Driver: LiveHostTelemetry (no fixture switch) against a throwaway SQLite run store.

HOME is a throwaway folder holding .no-mistakes/state.sqlite with the columns the
admission owner reads. Memory and process facts are the real host readings.
Also proves the store is opened read-only (file bytes unchanged). Run from the worktree root.
"""
import hashlib, os, shutil, sqlite3, subprocess, sys, tempfile, time
from pathlib import Path

root = Path(tempfile.mkdtemp(prefix="fm-lab-live-", dir="/tmp"))
cli = ["bash", str(Path.cwd() / "bin" / "fm-cpu-pass.sh")]
drop = ("FM_CPU_PASS_HELD", "FM_CPU_PASS_TOKENS", "FM_CPU_PASS_ALLOW_TEST_FIXTURE", "FM_PIPELINE_ADMISSION_FIXTURE", "FM_CPU_PASS_TEST_CPUS")
base = {k: v for k, v in os.environ.items() if k not in drop}
base.update(FM_DURATION_FILE="off")


def case(name, running):
    folder = root / name
    (folder / "fmhome" / "state").mkdir(parents=True)
    (folder / "pool").mkdir()
    (folder / ".no-mistakes").mkdir()
    db = folder / ".no-mistakes" / "state.sqlite"
    with sqlite3.connect(db) as c:
        c.execute("CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER, awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT, intent TEXT, created_at INTEGER DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)), launch_nonce TEXT, head_sha TEXT, submitted_head_sha TEXT)")
        c.execute("CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL, step_order INTEGER NOT NULL, status TEXT NOT NULL, agent_pid INTEGER, round_started_at INTEGER)")
        c.execute("CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)")
        c.execute("CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, purpose TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER, exit_status TEXT, session_key TEXT, agent TEXT DEFAULT 'claude')")
        c.execute("INSERT INTO repos VALUES ('repo', ?)", (str(folder),))
        now = int(time.time())
        for i in range(running):
            c.execute("INSERT INTO runs (id, status, repo_id, branch, created_at) VALUES (?, 'running', 'repo', ?, ?)", (f"run-{i}", f"fm/b-{i}", now - 500))
            c.execute("INSERT INTO step_results VALUES (?, ?, 'review', 1, 'running', NULL, ?)", (f"s-{i}", f"run-{i}", now - 500))
    env = dict(base, FM_CPU_POOL_DIR=str(folder / "pool"), FM_HOME=str(folder / "fmhome"), HOME=str(folder))
    return folder, db, env


def clean(t):
    return t.replace(str(root), "<tmp>").strip()


def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()[:16]


ok = True
size = int(subprocess.run(cli + ["size"], env=base, capture_output=True, text=True).stdout.strip())
print(f"host pool size (cpu count): {size}")

folder, db, env = case("empty", 0)
marker = folder / "ran"; before = digest(db)
print("\n## 1. live telemetry, throwaway run store with zero runs: admitted\n$ fm-cpu-pass.sh pipeline-start -- touch <tmp>/empty/ran")
r = subprocess.run(cli + ["pipeline-start", "--", "touch", str(marker)], env=env, cwd=folder, capture_output=True, text=True, timeout=180)
print(clean(r.stderr)); print(f"rc={r.returncode} command_ran={marker.exists()} store_bytes_unchanged={digest(db) == before}")
ok &= r.returncode == 0 and marker.exists() and digest(db) == before

many = size  # far above any fallback limit or memory fit for this host
folder, db, env = case("busy", many)
marker = folder / "ran"
print(f"\n## 2. live telemetry, {many} running runs in the store: the start waits; it goes when the runs end\n$ fm-cpu-pass.sh pipeline-start -- touch <tmp>/busy/ran")
err = open(folder / "stderr", "w")
p = subprocess.Popen(cli + ["pipeline-start", "--", "touch", str(marker)], env=env, cwd=folder, stdout=subprocess.DEVNULL, stderr=err)
time.sleep(8)
held = p.poll() is None and not marker.exists()
print(f"after 8s: still_waiting={p.poll() is None} command_ran={marker.exists()}")
with sqlite3.connect(db) as c:
    c.execute("UPDATE runs SET status='completed'")
    c.execute("UPDATE step_results SET status='completed'")
print("-> every run marked completed in the store")
try:
    rc = p.wait(timeout=180)
except subprocess.TimeoutExpired:
    p.kill(); rc = "TIMEOUT"
err.close()
lines = clean((folder / "stderr").read_text()).splitlines()
print("\n".join(lines[:2] + (["..."] if len(lines) > 3 else []) + lines[-1:])); print(f"rc={rc} command_ran={marker.exists()}")
ok &= held and rc == 0 and marker.exists()

folder, db, env = case("garbage", 0)
db.write_bytes(b"this is not a sqlite database\n" * 50)
marker = folder / "ran"
print("\n## 3. live telemetry, garbage store file: refused, nothing runs\n$ fm-cpu-pass.sh pipeline-start -- touch <tmp>/garbage/ran")
r = subprocess.run(cli + ["pipeline-start", "--", "touch", str(marker)], env=env, cwd=folder, capture_output=True, text=True, timeout=180)
print(clean(r.stderr)); print(f"rc={r.returncode} command_ran={marker.exists()}")
ok &= r.returncode == 125 and not marker.exists()

shutil.rmtree(root, ignore_errors=True)
print("\nALL EXPECTATIONS MET" if ok else "\nSOME EXPECTATION FAILED")
sys.exit(0 if ok else 1)
