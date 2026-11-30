"""Branchless run-step ship, empty NM_HOME, real no-mistakes CLI on PATH; two ledger sweeps per flavor."""
import json, os, shutil, subprocess, sys, time
from pathlib import Path
LAB, flavor = Path(sys.argv[1]), sys.argv[2]
OVR = ("FM_ROOT_OVERRIDE", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_PROJECTS_OVERRIDE")
W = LAB / f"axiworld-{flavor}"; shutil.rmtree(W, ignore_errors=True)
home = W / "home"
for p in ("state", "data", "config", "projects"): (home / p).mkdir(parents=True)
nm = W / "nm"; nm.mkdir(); fake = W / "fakebin"; fake.mkdir()
for n in ("ssh", "gh", "gh-axi", "claude", "codex", "dsh", "omp"):
    (fake / n).write_text("#!/bin/sh\nexit 97\n"); (fake / n).chmod(0o755)
NOW = int(time.time()); OLD = NOW - 7200
wt = home / "projects/demo"; wt.mkdir()
e = {k: v for k, v in os.environ.items() if k not in OVR}
e.update(GIT_AUTHOR_NAME="T", GIT_AUTHOR_EMAIL="t@e", GIT_COMMITTER_NAME="T", GIT_COMMITTER_EMAIL="t@e",
         GIT_AUTHOR_DATE=f"@{OLD} +0000", GIT_COMMITTER_DATE=f"@{OLD} +0000")
for a in (["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "i"], ["checkout", "-q", "-b", "fm/axi-task"]):
    subprocess.run(["git", "-C", str(wt), *a], check=True, env=e)
os.utime(wt / ".git/logs/HEAD", (OLD, OLD))
st = home / "state/axi-task.status"; st.write_text(f"paused [at={OLD}]: waiting on daemon run\n"); os.utime(st, (OLD, OLD))
(home / "state/axi-task.meta").write_text(f"kind=ship\nproject={wt}\nworktree={wt}\nmode=no-mistakes\nbackend=tmux\nspawn_gen=gen-1\n")
(home / "snapshot.json").write_text(json.dumps({"schema": "fm-fleet-home-input.v1", "backlog": {"present": True, "records": []},
    "tasks": [{"id": "axi-task", "kind": "ship", "project": str(wt), "branch": None, "mode": "no-mistakes", "backend": "tmux",
               "spawn_gen": "gen-1", "current_state": {"state": "working", "source": "run-step", "detail": "run active"},
               "endpoint": {"exists": True, "target": "sess:1", "agent_alive": "alive"}, "pr": {"url": ""},
               "paths": {"worktree": {"path": str(wt)}}}]}))
env = {k: v for k, v in os.environ.items() if k not in OVR}
env.update(PATH=f"{fake}:{os.environ['PATH']}", FM_HOME=str(home), NM_HOME=str(nm), FM_OPEN_LOOPS_NOW=str(NOW))
for sweep in (1, 2):
    before = (nm / "state.sqlite").exists()
    p = subprocess.run([str(LAB / flavor / "bin/fm-open-loops.sh"), "--json"], capture_output=True, text=True, env=env)
    rep = json.loads(p.stdout)
    cov = [r["evidence"][:120] for r in rep["rows"] if r["category"] == "coverage"]
    stall = [r["age_seconds"] for r in rep["rows"] if r["category"] == "stalled_worker"]
    print(f"{flavor} sweep{sweep}: rc={p.returncode} store_before={before} store_after={(nm / 'state.sqlite').exists()}"
          f" complete={rep['complete']} stalled_worker_age={stall} coverage={cov}")
