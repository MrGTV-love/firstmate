"""Build the disposable relaunch lab: one in-flight task and a resume route that
starts a detached, real Claude Main from inside the keeper tick's process tree."""
import os
import sys

home, root = sys.argv[1], sys.argv[2]


def write(rel, text, mode=0o644):
    path = os.path.join(home, rel)
    with open(path, "w") as stream:
        stream.write(text)
    os.chmod(path, mode)


write("data/backlog.md", "## In flight\n- [ ] lab2-task - Lab obligation (repo: demo) (kind: ship)\n\n## Queued\n\n## Done\n")
write("state/lab2-task.meta", f"window=fleet:fm-lab2-task\nworktree={home}/projects\nproject={home}/projects\nharness=claude\nkind=ship\nmode=local-only\n")
write("config/backlog-backend", "manual\n")
write("config/wedge-alarm", f"command:cat >> {home}/alarm.txt; echo >> {home}/alarm.txt\n")
write("hold-main.sh", f"""#!/usr/bin/env bash
# the relaunched Main: take the session lock and keep a real watcher alive
export FM_HOME={home}
{root}/bin/fm-lock.sh > {home}/lock.out 2>&1
end=$((SECONDS+560))
while [ $SECONDS -lt $end ]; do
  FM_HEARTBEAT=99999999 FM_CHECK_INTERVAL=99999999 perl -e 'alarm shift; exec @ARGV' $((end-SECONDS)) {root}/bin/fm-watch.sh >> {home}/relaunched-watch.log 2>&1
  sleep 1
done
""", 0o755)
write("resume.sh", f"""#!/usr/bin/env bash
# the captain's resume route: a detached process in the tick's own process tree
echo "$(date +%T) resume ran reason=$FM_WATCHDOG_REASON" >> {home}/resume.log
if [ -s {home}/relaunched.pid ] && ps -p "$(cat {home}/relaunched.pid)" >/dev/null; then exit 0; fi
cd {home}
nohup /Users/charlesabrooker/.local/bin/claude -p 'Run exactly one Bash command with a 600000 ms timeout: {home}/hold-main.sh . Then reply done.' --model haiku --allowedTools 'Bash({home}/hold-main.sh)' > {home}/relaunched-claude.log 2>&1 </dev/null &
echo $! > {home}/relaunched.pid
""", 0o755)
write("config/watchdog-resume", f"{home}/resume.sh\n")
