export S=/Users/charlesabrooker/tmp/fm-live.yn2DGT W=/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M91CA4BFTF4BR6S08CM2APXA
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999
newhome() { local d; d=$(mktemp -d "$S/lab.XXXXXX"); "$W/bin/fm-lab-home.sh" create "$d" >/dev/null || exit 1; mkdir -p "$d/state"; (cd "$d" && pwd -P); }
start() { # root home seconds
  FM_HOME="$2" perl -e 'setpgrp(0,0); exec @ARGV' "$1/bin/fm-watch-checkpoint.sh" --seconds "$3" >"$2/out.txt" 2>"$2/err.txt" & CP=$!; }
quiesce() { local i=0; while pgrep -f "$1/bin/fm-watch.sh" >/dev/null; do sleep 0.1; i=$((i+1)); [ $i -lt 300 ] || { echo "WATCHER STILL RUNNING"; return 1; }; done; }
show() { local s=$1/state; echo "  lock=$( [ -e $s/.watch.lock ] && echo "present pid=$(cat $s/.watch.lock/pid 2>/dev/null)" || echo absent) steal=$( { [ -e $s/.watch.lock.steal ] || [ -L $s/.watch.lock.steal ]; } && echo present || echo absent) downtime=$(head -1 $s/.watcher-down 2>/dev/null || echo none)"; }
upr() { local i=0; while ! { [ -s $1/state/.watch.lock/pid ] && [ -e $1/state/.last-watcher-beat ]; }; do sleep 0.05; i=$((i+1)); [ $i -lt 600 ] || return 1; done; }
holder() { # home seconds-after-go : live foreign holder of the downtime lock
  FM_STATE_OVERRIDE="$1/state" FM_HOME="$1" bash -c '. "$1"; fm_lock_try_acquire "$2" || exit 1; : > "$3"; while [ ! -e "$4" ]; do sleep 0.05; done; sleep "$5"; fm_lock_release "$2"' _ "$W/bin/fm-wake-lib.sh" "$1/state/.watcher-down.lock" "$1/held" "$1/go" "$2" & HP=$!; local i=0; while [ ! -e $1/held ]; do sleep 0.05; i=$((i+1)); [ $i -lt 200 ] || { echo "holder failed"; return 1; }; done; }
