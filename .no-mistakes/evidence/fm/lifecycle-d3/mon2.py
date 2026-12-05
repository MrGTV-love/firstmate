import os, subprocess, sys, time
home, seconds = sys.argv[1], int(sys.argv[2]); end = time.time() + seconds; seen = 0
while time.time() < end:
    try: lines = open(os.path.join(home, "state/.keeper.log")).read().splitlines()
    except FileNotFoundError: lines = []
    for line in lines[seen:]:
        try:
            pid = int(open(os.path.join(home, "relaunched.pid")).read()); alive = subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode == 0
        except Exception: pid, alive = None, None
        print(time.strftime("%T"), "|", line, "| relaunched_pid=%s alive=%s" % (pid, alive), flush=True)
    seen = len(lines)
    time.sleep(2)
