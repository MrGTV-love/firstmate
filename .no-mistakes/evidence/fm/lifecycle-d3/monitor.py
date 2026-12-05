import json, os, sys, time, subprocess
home, seconds = sys.argv[1], int(sys.argv[2])
state = os.path.join(home, "state"); seen = None; end = time.time() + seconds
while time.time() < end:
    try:
        st = os.stat(os.path.join(state, "open-loops.json"))
        if st.st_mtime != seen:
            seen = st.st_mtime
            d = json.load(open(os.path.join(state, "open-loops.json")))
            rows = {r["subject"]: r for r in d["rows"] if r["category"] == "missing_worker"}
            main = open(os.path.join(state, ".lock")).read().split()[0]
            mainalive = subprocess.run(["ps", "-p", main], capture_output=True).returncode == 0
            watcher = os.path.exists(os.path.join(state, ".watch.lock"))
            r2 = rows.get("lab-task-2", {})
            print("%s ledger published generated_epoch=%s overdue=%d missing_worker=%d lab-task-1(live claude)=%s lab-task-2.age_seconds=%s main_pid=%s main_alive=%s watcher_lock=%s load=%.0f" % (
                time.strftime("%T"), d.get("generated_epoch"), sum(1 for r in d["rows"] if r.get("overdue")), len(rows),
                "listed-missing" if "lab-task-1" in rows else "not-missing", r2.get("age_seconds"), main, mainalive, watcher, os.getloadavg()[0]), flush=True)
    except FileNotFoundError:
        pass
    time.sleep(1)
