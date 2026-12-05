set -u
export XDG_RUNTIME_DIR=/run/user/$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus
H=/home/lab/labhome; rm -rf $H; mkdir -p $H/state $H/config $H/data
cd /opt/fm; git init -q . 2>/dev/null
printf '## In flight\n- [ ] lab-task - Lab (repo: demo) (kind: ship)\n\n## Queued\n\n## Done\n' > $H/data/backlog.md
echo manual > $H/config/backlog-backend
printf 'window=fleet:fm-lab-task\nworktree=/opt/fm\nproject=/opt/fm\nharness=claude\nkind=ship\nmode=local-only\n' > $H/state/lab-task.meta
cat > $H/mainproc.sh <<EOS
#!/usr/bin/env bash
export FM_HOME=$H
/opt/fm/bin/fm-lock.sh > $H/lock.out 2>&1
end=\$((SECONDS+400))
while [ \$SECONDS -lt \$end ]; do FM_HEARTBEAT=99999999 FM_CHECK_INTERVAL=99999999 timeout \$((end-SECONDS)) /opt/fm/bin/fm-watch.sh >> $H/watch.log 2>&1; sleep 1; done
EOS
cat > $H/resume.sh <<EOS
#!/usr/bin/env bash
echo "\$(date +%T) resume reason=\$FM_WATCHDOG_REASON" >> $H/resume.log
if [ -s $H/main.pid ] && kill -0 \$(cat $H/main.pid) 2>/dev/null; then exit 0; fi
nohup setsid /bin/bash $H/mainproc.sh > /dev/null 2>&1 < /dev/null &
echo \$! > $H/main.pid
EOS
chmod +x $H/*.sh; echo "$H/resume.sh" > $H/config/watchdog-resume
export FM_HOME=$H
/opt/fm/bin/fm-keeper-install.sh install --interval 30
for i in $(seq 1 9); do
  sleep 20
  p=$(cat $H/main.pid 2>/dev/null); a=dead; [ -n "$p" ] && kill -0 $p 2>/dev/null && a=alive
  g=$(python3 -c "import json;d=json.load(open('$H/state/open-loops.json'));print(d['generated_epoch'])" 2>/dev/null)
  echo -n "ledger_epoch=$g "
  echo "$(date +%T) relaunched_main_pid=${p:-none} $a | $(tail -1 $H/state/.keeper.log 2>/dev/null)"
done
echo "--- resume.log"; cat $H/resume.log
echo "--- watchdog.log"; cat $H/state/.watchdog.log
echo "--- journal (left-over lines)"; journalctl --user -u 'firstmate-keeper-*' --no-pager 2>/dev/null | grep -c 'left-over' 
/opt/fm/bin/fm-keeper-install.sh status
/opt/fm/bin/fm-keeper-install.sh uninstall
