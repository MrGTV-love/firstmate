# Independent manual drive of bin/fm-open-loops.sh against disposable homes.
# argv: <repo root> <world dir>; fixture.py (copied from the test prelude) is exec'd first.
import sys, pathlib
exec(compile(pathlib.Path(__file__).with_name("fixture.py").read_text(), "fixture.py", "exec"))

now = int(time.time()) - 10
out = []


def log(msg):
    out.append(msg)
    print(msg, flush=True)


def setup(name, run_status="running", activity=None, repo_path=None, run_branch=None,
          status_text=None, state="working", extra_runs=()):
    home = make_home(name)
    wt = make_repo(home / "wt", "fm/drive", now - 7200)
    head = git(wt, "rev-parse", "HEAD")
    write_task_fixture(home, "drive-worker", wt, wt, "fm/drive",
                       status_text or f"paused [at={now - 7200}]: waiting on no-mistakes pipeline\n",
                       now - 7200, state=state)
    db_path = home / "nm/state.sqlite"
    init_nm_db(db_path)
    with sqlite3.connect(db_path) as db:
        db.execute("INSERT INTO repos VALUES ('r1', ?)", (str(repo_path or wt),))
        db.execute("INSERT INTO runs VALUES ('run-1','r1',?,?,?,?,?,NULL)",
                   (run_branch or "fm/drive", head, head, iso(now - 7200), run_status))
        db.execute("INSERT INTO step_results VALUES ('s1','run-1','review','running',?,?,NULL,?,NULL)",
                   (iso(now - 7200), iso(now - 7200), iso(activity if activity is not None else now - 30)))
        for rid, status, created in extra_runs:
            db.execute("INSERT INTO runs VALUES (?,'r1','fm/drive',?,?,?,?,NULL)",
                       (rid, head, head, iso(created), status))
    return home


def stall(home, label, **kw):
    rep = run_ledger(home, now_epoch=now, **kw)
    row = rows_by_cat(rep, "stalled_worker").get("drive-worker")
    log(f"[{label}] complete={rep['complete']} stalled_worker="
        + ("none" if row is None else f"overdue={row['overdue']} age={row['age_seconds']} evidence={row['evidence']!r}"))
    return row


results = {}
# A. Reported bug: 2h-old pause declaration, live running run with activity 30s ago.
results["A"] = stall(setup("A-live"), "A live run, old pause") is None
# B. Same pause, but the run's last activity is 2h old (genuinely hung) -> must stall.
r = stall(setup("B-hung", activity=now - 7200), "B hung run, old pause")
results["B"] = r is not None and r["overdue"]
# C. Terminal run with fresh activity must not clear the stall.
r = stall(setup("C-terminal", run_status="completed"), "C terminal run fresh activity")
results["C"] = r is not None and r["overdue"]
# D. Foreign repo with the same branch name must not clear the stall.
r = stall(setup("D-foreign", repo_path="/nonexistent/other-repo"), "D foreign repo same branch")
results["D"] = r is not None and r["overdue"]
# E. Different branch in the same repo must not clear the stall.
r = stall(setup("E-branch", run_branch="fm/other"), "E other branch same repo")
results["E"] = r is not None and r["overdue"]
# F. Older parked awaiting_approval run does not compete with the newest live run (R1b).
results["F"] = stall(setup("F-parked", extra_runs=[("run-0", "awaiting_approval", now - 9000)]),
                     "F parked awaiting_approval older run") is None
# G. A second live running run on the same branch competes -> no exclusive authority -> stall.
r = stall(setup("G-compete", activity=now - 30, extra_runs=[("run-2", "running", now - 7000)]),
          "G competing live run")
results["G"] = r is not None and r["overdue"]
# H. Fresh pause re-declaration (mtime now) cannot mask a hung run (item 4).
h = setup("H-fresh-pause", activity=now - 7200)
st = h / "state/drive-worker.status"
os.utime(st, (now - 5, now - 5))
r = stall(h, "H fresh pause touch, hung run")
results["H"] = r is not None and r["overdue"]

log("RESULTS " + json.dumps(results))
(world / "drive-transcript.txt").write_text("\n".join(out) + "\n")
assert all(results.values()), results
