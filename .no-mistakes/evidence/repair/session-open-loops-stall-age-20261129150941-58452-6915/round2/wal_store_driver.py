"""Round-2 live driver: real bin/fm-open-loops.sh (base vs target) against no-mistakes stores the real CLI creates.

Only bin/fm-fleet-snapshot.sh (prints $FM_HOME/snapshot.json) and bin/fm-peek.sh are replaced in each lab copy.
Usage: python3 wal_store_driver.py LAB_DIR   (LAB_DIR holds base/bin and target/bin)
"""
import json, os, shutil, sqlite3, subprocess, sys, time
from pathlib import Path

LAB = Path(sys.argv[1])
OVR = ("FM_ROOT_OVERRIDE", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_PROJECTS_OVERRIDE",
       "NO_MISTAKES_GATE", "FM_GATE_REFUSE_BYPASS")
NOW = int(time.time())
OLD = NOW - 7200
BASE_ENV = {k: v for k, v in os.environ.items() if k not in OVR}

for flavor in ("base", "target"):
    b = LAB / flavor / "bin"
    (b / "fm-fleet-snapshot.sh").write_text(
        "#!/usr/bin/env python3\nimport os\nprint(open(os.path.join(os.environ['FM_HOME'], 'snapshot.json')).read())\n")
    (b / "fm-peek.sh").write_text('#!/bin/sh\nprintf "waiting on pipeline run\\n"\n')
    for n in ("fm-fleet-snapshot.sh", "fm-peek.sh"):
        (b / n).chmod(0o755)


def sides(db):
    return [s for s in ("-wal", "-shm") if Path(str(db) + s).exists()]


def make_world(name, kind="ship", source="run-step", meta_branch=True, detached=False, pause_epoch=OLD):
    w = LAB / "worlds" / name
    shutil.rmtree(w, ignore_errors=True)
    home = w / "home"
    for p in ("state", "data", "config", "projects"):
        (home / p).mkdir(parents=True)
    nm = w / "nm"; nm.mkdir()
    fake = w / "fakebin"; fake.mkdir()
    for n in ("ssh", "gh", "gh-axi", "claude", "codex", "dsh", "omp"):
        (fake / n).write_text("#!/bin/sh\nexit 97\n"); (fake / n).chmod(0o755)
    wt = (home / "projects/demo"); wt.mkdir()
    wt = wt.resolve()
    e = dict(BASE_ENV, GIT_AUTHOR_NAME="T", GIT_AUTHOR_EMAIL="t@e", GIT_COMMITTER_NAME="T", GIT_COMMITTER_EMAIL="t@e",
             GIT_AUTHOR_DATE=f"@{OLD} +0000", GIT_COMMITTER_DATE=f"@{OLD} +0000")
    for a in (["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "i"],
              ["checkout", "-q", "-b", "fm/task"]):
        subprocess.run(["git", "-C", str(wt), *a], check=True, env=e)
    if detached:
        subprocess.run(["git", "-C", str(wt), "checkout", "-q", "--detach"], check=True, env=e)
    os.utime(wt / ".git/logs/HEAD", (OLD, OLD))
    tid = f"{name}-task"
    st = home / f"state/{tid}.status"
    st.write_text(f"paused [at={pause_epoch}]: waiting on daemon run\n"); os.utime(st, (pause_epoch, pause_epoch))
    bl = "branch=fm/task\n" if meta_branch else ""
    mode = "scout" if kind == "scout" else "no-mistakes"
    (home / f"state/{tid}.meta").write_text(
        f"kind={kind}\nproject={wt}\nworktree={wt}\n{bl}mode={mode}\nbackend=tmux\nspawn_gen=gen-1\n")
    (home / "snapshot.json").write_text(json.dumps({"schema": "fm-fleet-home-input.v1",
        "backlog": {"present": True, "records": []},
        "tasks": [{"id": tid, "kind": kind, "project": str(wt), "branch": "fm/task" if meta_branch else None,
                   "mode": mode, "backend": "tmux", "spawn_gen": "gen-1",
                   "current_state": {"state": "working", "source": source, "detail": "run active"},
                   "endpoint": {"exists": True, "target": "sess:1", "agent_alive": "alive"}, "pr": {"url": ""},
                   "paths": {"worktree": {"path": str(wt)}}}]}))
    head = subprocess.run(["git", "-C", str(wt), "rev-parse", "HEAD"], capture_output=True, text=True,
                          check=True).stdout.strip()
    return dict(w=w, home=home, nm=nm, fake=fake, wt=wt, tid=tid, head=head)


def cli_create_store(world):
    """The real no-mistakes CLI creates NM_HOME/state.sqlite (WAL mode, no side files left)."""
    env = dict(BASE_ENV, NM_HOME=str(world["nm"]))
    p = subprocess.run(["no-mistakes", "axi", "status"], cwd=str(world["wt"]), env=env, capture_output=True,
                       text=True, timeout=60)
    return p.returncode, (p.stdout + p.stderr).strip().splitlines()[:2]


def insert_run(conn, world, status="fixing", last_activity=None, branch="fm/task"):
    conn.execute("INSERT INTO repos (id, working_path, upstream_url, default_branch, created_at) "
                 "VALUES ('r1', ?, 'file:///dev/null', 'main', ?)", (str(world["wt"]), OLD))
    conn.execute("INSERT INTO runs (id, repo_id, branch, head_sha, base_sha, status, created_at, updated_at) "
                 "VALUES ('run1', 'r1', ?, ?, ?, ?, ?, ?)", (branch, world["head"], world["head"], status, OLD, OLD))
    conn.execute("INSERT INTO step_results (id, run_id, step_name, step_order, status, started_at, "
                 "round_started_at, last_activity_at) VALUES ('s1', 'run1', 'review', 1, 'fixing', ?, ?, ?)",
                 (OLD, OLD, last_activity if last_activity is not None else NOW - 15))


def sweep(world, flavor):
    env = dict(BASE_ENV, PATH=f"{world['fake']}:{os.environ['PATH']}", FM_HOME=str(world["home"]),
               NM_HOME=str(world["nm"]), FM_OPEN_LOOPS_NOW=str(NOW))
    p = subprocess.run([str(LAB / flavor / "bin/fm-open-loops.sh"), "--json"], capture_output=True, text=True,
                       env=env, timeout=300)
    rep = json.loads(p.stdout)
    (world["w"] / f"{flavor}.json").write_text(json.dumps(rep, indent=1))
    cov = [r["evidence"][:110] for r in rep["rows"] if r["category"] == "coverage"]
    stall = [r for r in rep["rows"] if r["category"] == "stalled_worker"]
    return rep["complete"], stall, cov, p.returncode


results = []


def report(name, flavor, world, expect_stall, expect_complete=True, extra=""):
    complete, stall, cov, rc = sweep(world, flavor)
    got = bool(stall)
    ok = (got == expect_stall) and (complete == expect_complete)
    ev = (" evidence=" + repr(stall[0]["evidence"][:140])) if stall else ""
    line = (f"{'PASS' if ok else 'FAIL'} | {name} | {flavor} | rc={rc} complete={complete} "
            f"stalled_worker={'YES age=' + str(stall[0]['age_seconds']) if stall else 'no'}{ev} coverage={cov} "
            f"sides_after={sides(world['nm'] / 'state.sqlite')} | expected stall={expect_stall} complete={expect_complete}"
            f"{extra}")
    print(line, flush=True)
    if flavor == "target":
        results.append(ok)
    return complete, stall, cov


# W1: branchless run-step ship, empty NM_HOME, real CLI on PATH, two sweeps (round-1 failure).
for flavor in ("base", "target"):
    world = make_world(f"w1-{flavor}", meta_branch=False)
    db = world["nm"] / "state.sqlite"
    for n in (1, 2):
        before = db.exists()
        report(f"W1 axi fallback sweep{n} (store_before={before}) stays complete, no run so stall kept", flavor, world,
               expect_stall=True)

# W2 (base expects pre-fix behavior: W2a cannot open the sidecar-less store, W2b never attributes branchless tasks): CLI-created sidecar-less WAL store + live fixing run; run-step ship with and without branch= metadata.
for label, meta_branch in (("W2a branch= metadata", True), ("W2b branchless", False)):
    for flavor in ("base", "target"):
        world = make_world(f"w2{'a' if meta_branch else 'b'}-{flavor}", meta_branch=meta_branch)
        rc, out = cli_create_store(world)
        db = world["nm"] / "state.sqlite"
        conn = sqlite3.connect(db); insert_run(conn, world); conn.commit(); conn.close(); cli_create_store(world)
        hdr = db.read_bytes()[18:20].hex()
        report(f"{label}: sidecar-less WAL store (header={hdr}, sides={sides(db)}) + live fixing run -> no false stall",
               flavor, world, expect_stall=(flavor == "base"),
               expect_complete=(flavor == "target" or not meta_branch))

# W3: hung run (activity 2h old) + fresh paused declaration in sidecar-less store -> genuine stall still raised.
world = make_world("w3-target", pause_epoch=NOW - 60)
cli_create_store(world)
db = world["nm"] / "state.sqlite"
conn = sqlite3.connect(db); insert_run(conn, world, last_activity=OLD); conn.commit(); conn.close(); cli_create_store(world)
report(f"W3 hung run + fresh pause in sidecar-less store (sides={sides(db)}) -> stall kept", "target", world,
       expect_stall=True)

# W4: live writer holds the WAL open; run rows exist only in the -wal file (no checkpoint).
for flavor in ("base", "target"):
    world = make_world(f"w4-{flavor}")
    cli_create_store(world)
    db = world["nm"] / "state.sqlite"
    writer = sqlite3.connect(db, isolation_level=None)
    writer.execute("PRAGMA wal_autocheckpoint=0")
    writer.execute("BEGIN"); insert_run(writer, world); writer.execute("COMMIT")
    imm = sqlite3.connect(db.as_uri() + "?mode=ro&immutable=1", uri=True)
    imm_runs = imm.execute("SELECT count(*) FROM runs").fetchone()[0]; imm.close()
    report(f"W4 live writer, run only in -wal (sides={sides(db)}; immutable control sees runs={imm_runs}) "
           "-> ledger reads WAL, no false stall", flavor, world, expect_stall=False)
    writer.close()

# W5: scout and detached-HEAD ship with a live run in a sidecar-less store -> neither borrows the run.
for label, kw in (("W5a scout", dict(kind="scout", source="pane")), ("W5b detached worktree HEAD", dict(detached=True))):
    world = make_world(label.split()[0].lower() + "-target", **kw)
    cli_create_store(world)
    db = world["nm"] / "state.sqlite"
    conn = sqlite3.connect(db); insert_run(conn, world); conn.commit(); conn.close(); cli_create_store(world)
    report(f"{label} + live run in sidecar-less store -> stall kept", "target", world, expect_stall=True)

# W6: immutable read leaves the store intact and writable by the real CLI afterwards.
world = make_world("w6-target")
cli_create_store(world)
db = world["nm"] / "state.sqlite"
conn = sqlite3.connect(db); insert_run(conn, world); conn.commit(); conn.close(); cli_create_store(world)
before = sorted(p.name for p in world["nm"].iterdir())
report("W6 sweep over sidecar-less store", "target", world, expect_stall=False)
after = sorted(p.name for p in world["nm"].iterdir())
rc, out = cli_create_store(world)
chk = sqlite3.connect(db).execute("PRAGMA integrity_check").fetchone()[0]
ok = before == after and chk == "ok"
print(f"{'PASS' if ok else 'FAIL'} | W6 ledger creates no NM_HOME files ({before == after}); real CLI re-opens store "
      f"rc={rc}; integrity_check={chk}", flush=True)
results.append(ok)

print(f"SUMMARY target scenarios: {sum(results)}/{len(results)} pass", flush=True)
