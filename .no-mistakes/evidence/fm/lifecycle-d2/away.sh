# Real away daemon + real one-shot watcher; observe the gap between cycles.
export S=$1 CODE=$2
eval "$($CODE/bin/fm-lab-home.sh env 2>$S/lab.$$.err)"
export FM_HOME TMUX_TMPDIR
unset TMUX
. $S/probe.sh
export FM_POLL=${3:-15}
tmux -L default new-session -d -s firstmate -n fm-task 'sleep 3000'
tmux -L default new-window -d -t firstmate -n super 'sleep 3000'
printf 'window=firstmate:fm-task\nkind=ship\n' > $FM_HOME/state/task.meta
bash -c 'exec -a claude /bin/sleep 900' >/dev/null 2>&1 & SESSION=$!
printf 'away\n' > $FM_HOME/state/.afk
"${CL[@]}" FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET=firstmate:super $CODE/bin/fm-supervise-daemon.sh > $S/daemon.$$ 2>&1 &
for i in $(seq 200); do [ -s $FM_HOME/state/.watch.lock/pid ] && [ -s $FM_HOME/state/.supervise-daemon.lock/pid ] && [ -e $FM_HOME/state/.last-watcher-beat ] && break; sleep 0.2; done
sleep 5
D=$(cat $FM_HOME/state/.supervise-daemon.lock/pid); W=$(cat $FM_HOME/state/.watch.lock/pid)
echo "daemon pid=$D one-shot watcher pid=$W FM_POLL=$FM_POLL"
kill -STOP $D
# make the one-shot watcher finish its cycle the way it really does: an actionable status
echo "needs-decision: pick one" > $FM_HOME/state/task.status
for i in $(seq 2000); do kill -0 $W 2>/dev/null && [ "$(ps -o stat= -p $W | cut -c1)" != Z ] || break; sleep 0.2; done
echo "watcher exited; watch lock pid file: $(cat $FM_HOME/state/.watch.lock/pid 2>/dev/null || echo '(unheld)'); daemon alive: $(kill -0 $D && echo yes); .afk present; beacon age $(age)s"
setage(){ python3 -I -c 'import os,sys,time; t=time.time()-int(sys.argv[2]); os.utime(sys.argv[1],(t,t))' $FM_HOME/state/.last-watcher-beat $1; }
[ ! -s $FM_HOME/state/.watch.lock/pid ] || echo "INVALID RUN: watch lock still held"
echo "== A. between cycles: live daemon, unheld lock, fresh beacon"; all
if [ "$FM_POLL" = 300 ]; then
  setage 330; echo "== B. live daemon, beacon 330s (inside 360s grace)"; all
  setage 365; echo "== C. live daemon, beacon 365s (past 360s grace)"; all
else
  setage 4000; echo "== B. live daemon, beacon 4000s"; all
fi
setage 1
mv $FM_HOME/state/.afk $S/afk.$$; echo "== D. away flag removed, fresh beacon"; all; mv $S/afk.$$ $FM_HOME/state/.afk
kill -KILL $D; wait $D 2>/dev/null; setage 1
echo "== E. daemon killed, .afk left behind, fresh beacon"; all
kill $SESSION; wait $SESSION 2>/dev/null
tmux -L default kill-server 2>/dev/null
$CODE/bin/fm-lab-home.sh teardown "$FM_HOME" >/dev/null 2>&1; echo "teardown exit $?"; rm -rf "$FM_HOME"
