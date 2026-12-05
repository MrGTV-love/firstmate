import json, os, sys, time, subprocess
home, seconds, out = sys.argv[1], int(sys.argv[2]), open(sys.argv[3], "a")
state = os.path.join(home, "state"); seen = None; loglen = 0; end = time.time() + seconds
def emit(s): print(time.strftime("%T"), s, file=out, flush=True)
def alive(path):
    try: pid = open(path).read().split()[0]
    except Exception: return None
    return pid, subprocess.run(["ps", "-p", pid], capture_output=True).returncode == 0
while time.time() < end and not os.path.exists(os.path.join(home, "stop-monitor")):
    try:
        st = os.stat(os.path.join(state, "open-loops.json"))
        if st.st_mtime != seen:
            seen = st.st_mtime
            d = json.load(open(os.path.join(state, "open-loops.json")))
            rows = {r["subject"]: r for r in d["rows"] if r["category"] == "missing_worker"}
            emit("ledger published generated_epoch=%s overdue=%d missing_worker=%d lab-task-1(live tmux window)=%s lab-task-2.age_seconds=%s lock(pid,alive)=%s watcher_lock=%s load=%.0f" % (
                d.get("generated_epoch"), sum(1 for r in d["rows"] if r.get("overdue")), len(rows),
                "listed-missing" if "lab-task-1" in rows else "not-missing", rows.get("lab-task-2", {}).get("age_seconds"),
                alive(os.path.join(state, ".lock")), os.path.exists(os.path.join(state, ".watch.lock")), os.getloadavg()[0]))
    except (FileNotFoundError, ValueError):
        pass
    try:
        lines = open(os.path.join(state, ".keeper.log")).read().splitlines()
    except FileNotFoundError:
        lines = []
    for line in lines[loglen:]:
        emit("keeper.log | %s | relaunched(pid,alive)=%s" % (line, alive(os.path.join(home, "relaunched.pid"))))
    loglen = len(lines)
    time.sleep(1)
