# Real watcher at FM_POLL=300, forced stall (SIGSTOP), real elapsed time.
export S=$1 CODE=$2
eval "$($CODE/bin/fm-lab-home.sh env 2>$S/lab.$$.err)"
export FM_HOME TMUX_TMPDIR
unset TMUX
. $S/probe.sh
export FM_POLL=300 FM_ARM_ATTACH_POLL=0.5
tmux -L default new-session -d -s firstmate -n fm-task 'sleep 3000'
printf 'window=firstmate:fm-task\nkind=ship\n' > $FM_HOME/state/task.meta
bash -c 'exec -a claude /bin/sleep 900' >/dev/null 2>&1 & SESSION=$!
"${CL[@]}" $CODE/bin/fm-watch-arm.sh > $S/arm.$$ 2>&1 & ARM=$!
for i in $(seq 300); do grep -q '^watcher: ' $S/arm.$$ && break; sleep 0.2; done
echo "first arm: $(grep -m1 '^watcher' $S/arm.$$ || cat $S/arm.$$)"
sleep 8
W=$(cat $FM_HOME/state/.watch.lock/pid); kill -STOP $W
echo "forced stall: SIGSTOP real watcher pid=$W at beacon age $(age)s"
probe_all(){ echo "== $1 (beacon age $(age)s, FM_POLL=300)"; all; echo "  second arm   : $(firstline $CODE/bin/fm-watch-arm.sh)"; echo "  second watch : $(firstline $CODE/bin/fm-watch.sh)"; }
probe_all "just stalled"
until [ $(age) -ge 325 ]; do sleep 5; done
probe_all "stalled past the old flat 300s"
until [ $(age) -ge 366 ]; do sleep 2; done
probe_all "stalled past the poll-derived 360s grace"
echo "== FM_GUARD_GRACE override"
echo "  FM_GUARD_GRACE=600 turn-end: $(turnend FM_GUARD_GRACE=600)  pull warning: $(guard FM_GUARD_GRACE=600)"
kill -CONT $W; kill -KILL $W; wait $ARM 2>/dev/null
touch $FM_HOME/state/.last-watcher-beat
echo "== owner killed, beacon fresh (age $(age)s)"; all
python3 -I -c 'import os,sys,time; t=time.time()-330; os.utime(sys.argv[1],(t,t))' $FM_HOME/state/.last-watcher-beat
echo "== owner killed, beacon age $(age)s"; all
kill $SESSION 2>/dev/null
tmux -L default kill-server 2>/dev/null
$CODE/bin/fm-lab-home.sh teardown "$FM_HOME" >/dev/null 2>&1; echo "teardown exit $?"; rm -rf "$FM_HOME"
