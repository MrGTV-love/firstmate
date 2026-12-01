#!/usr/bin/env python3
"""Driver: pipeline admission through the real CLI (bin/fm-cpu-pass.sh pipeline-start).

Host facts come through the product's AdmissionTelemetry seam: a JSON
FixtureTelemetry file in a throwaway folder. HOME, FM_HOME and the pool
directory are all throwaway. Run from the worktree root.
"""
import json, os, shutil, subprocess, sys, tempfile, time
from pathlib import Path

GIB = 2**30
root = Path(tempfile.mkdtemp(prefix="fm-lab-admission-", dir="/tmp"))
cli = ["bash", str(Path.cwd() / "bin" / "fm-cpu-pass.sh")]
base = {k: v for k, v in os.environ.items() if k not in ("FM_CPU_PASS_HELD", "FM_CPU_PASS_TOKENS")}
base.update(FM_DURATION_FILE="off")


def case(name, cores=18, running=0, activated=True, unreadable=None, fixture=True):
    folder = root / name
    (folder / "fmhome" / "state").mkdir(parents=True)
    (folder / "pool").mkdir()
    now = int(time.time())
    if activated:
        (folder / "pool" / "gate-activation.json").write_text(json.dumps({"activated_at": now - 900, "gate_sha256": "0" * 64}))
    runs = [{"id": f"run-{i}", "repo_id": "repo", "branch": f"fm/b-{i}", "status": "running", "counted": True, "created_at": now - 500} for i in range(running)]
    steps = {f"run-{i}": {"step_name": "review", "status": "running", "agent_pid": None, "round_started_at": now - 500} for i in range(running)}
    cfg = {
        "now": time.time(), "real_sleep": True, "include_live_processes": True, "fm_home": str(folder / "fmhome"),
        "run_state": {"runs": runs, "open_steps": steps, "invocations": [], "repos": {}, "calibration_peaks": [], "active_term_bytes": None, "agent_timeout_secs": 1800.0},
        "host": {"avail_bytes": 40 * GIB, "total_bytes": 128 * GIB, "pressure_level": 1, "cpu_count": cores, "processes": [], "run_rss": {}, "defer_reasons": []},
    }
    if unreadable:
        cfg["unreadable_error"] = unreadable
    fx = folder / "telemetry.json"
    fx.write_text(json.dumps(cfg))
    env = dict(base, FM_CPU_POOL_DIR=str(folder / "pool"), FM_HOME=str(folder / "fmhome"), HOME=str(folder))
    if fixture:
        env.update(FM_CPU_PASS_ALLOW_TEST_FIXTURE="1", FM_CPU_PASS_TEST_CPUS=str(cores), FM_PIPELINE_ADMISSION_FIXTURE=str(fx))
    return folder, fx, env


def clean(text):
    return text.replace(str(root), "<tmp>").strip()


def show(title, argv):
    print(f"\n## {title}\n$ fm-cpu-pass.sh {' '.join(argv)}".replace(str(root), "<tmp>"))


ok = True

# 1. empty host: a fresh start is admitted and the command runs
folder, fx, env = case("admit")
marker = folder / "ran"
argv = ["pipeline-start", "--", "touch", str(marker)]
show("1. no counted runs: the start is admitted", argv)
r = subprocess.run(cli + argv, env=env, cwd=folder, capture_output=True, text=True, timeout=120)
print(clean(r.stderr)); print(f"rc={r.returncode} command_ran={marker.exists()}")
ok &= r.returncode == 0 and marker.exists()

# 2. host at its limit: the start waits, runs nothing, then is admitted when a run ends
folder, fx, env = case("hold", cores=9, running=3)
marker = folder / "ran"
argv = ["pipeline-start", "--", "touch", str(marker)]
show("2. 9 cores, 3 counted runs (limit 3): the start waits, then goes when one run ends", argv)
err = open(folder / "stderr", "w")
p = subprocess.Popen(cli + argv, env=env, cwd=folder, stdout=subprocess.DEVNULL, stderr=err)
time.sleep(6)
held = p.poll() is None and not marker.exists()
waiters = len(list((folder / "pool").glob("pipeline-waiter-*.lock")))
print(f"after 6s: still_waiting={p.poll() is None} command_ran={marker.exists()} waiter_files={waiters}")
d = json.loads(fx.read_text()); d["run_state"]["runs"].pop()
tmp = fx.with_suffix(".tmp"); tmp.write_text(json.dumps(d)); tmp.replace(fx)
print("-> one counted run removed from the fixture")
try:
    rc = p.wait(timeout=120)
except subprocess.TimeoutExpired:
    p.kill(); rc = "TIMEOUT"
err.close()
print(clean((folder / "stderr").read_text())); print(f"rc={rc} command_ran={marker.exists()}")
ok &= held and rc == 0 and marker.exists()

# 3. unreadable run source: refuse, run nothing
folder, fx, env = case("unreadable", unreadable="state database is missing")
marker = folder / "ran"
argv = ["pipeline-start", "--", "touch", str(marker)]
show("3. run source unreadable (fixture): refused, nothing runs", argv)
r = subprocess.run(cli + argv, env=env, cwd=folder, capture_output=True, text=True, timeout=120)
print(clean(r.stderr)); print(f"rc={r.returncode} command_ran={marker.exists()}")
ok &= r.returncode == 125 and not marker.exists()

# 4. LiveHostTelemetry (no fixture) with an empty throwaway HOME: no state database
folder, fx, env = case("live-missing-db", fixture=False)
marker = folder / "ran"
argv = ["pipeline-start", "--", "touch", str(marker)]
show("4. live telemetry, throwaway HOME with no ~/.no-mistakes/state.sqlite: refused, nothing runs", argv)
r = subprocess.run(cli + argv, env=env, cwd=folder, capture_output=True, text=True, timeout=120)
print(clean(r.stderr)); print(f"rc={r.returncode} command_ran={marker.exists()}")
ok &= r.returncode != 0 and not marker.exists()

# 5. fixture path is ignored without the explicit allow switch
folder, fx, env = case("fixture-not-allowed")
env.pop("FM_CPU_PASS_ALLOW_TEST_FIXTURE")
marker = folder / "ran"
argv = ["pipeline-start", "--", "touch", str(marker)]
show("5. fixture named but FM_CPU_PASS_ALLOW_TEST_FIXTURE unset: live telemetry is used (refused, no DB)", argv)
r = subprocess.run(cli + argv, env=env, cwd=folder, capture_output=True, text=True, timeout=120)
print(clean(r.stderr)); print(f"rc={r.returncode} command_ran={marker.exists()}")
ok &= r.returncode != 0 and not marker.exists()

# 6. bad priority class
folder, fx, env = case("bad-priority")
argv = ["pipeline-start", "--priority", "vip", "--", "echo", "SHOULD-NOT-RUN"]
show("6. unknown priority class is a usage error", argv)
r = subprocess.run(cli + argv, env=env, cwd=folder, capture_output=True, text=True, timeout=120)
print(clean(r.stderr).splitlines()[-1]); print(f"rc={r.returncode} stdout={r.stdout.strip()!r}")
ok &= r.returncode != 0 and "SHOULD-NOT-RUN" not in r.stdout

shutil.rmtree(root, ignore_errors=True)
print("\nALL EXPECTATIONS MET" if ok else "\nSOME EXPECTATION FAILED")
sys.exit(0 if ok else 1)
