#!/usr/bin/env bash
# usage: drive.sh <label> <repo-root> <scratch>
label=$1 ROOT=$2 S=$3/$1
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE
export PATH_ORIG=$PATH
new() { H=$S/$1; mkdir -p "$H/state" "$H/data" "$H/config"; export FM_HOME=$H FM_STATE_OVERRIDE=$H/state FM_ROOT_OVERRIDE=$ROOT; echo; echo "=== [$label] $2"; }
append() { bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append signal "$2" "$3"' _ "$ROOT" "$1" "$2" 2>&1 | sed "s|$S|\$LAB|g"; local rc=${PIPESTATUS[0]}; echo "\$ fm_wake_append signal $1 -> exit $rc"; }
drain() { echo "\$ fm-wake-drain.sh $*"; "$ROOT/bin/fm-wake-drain.sh" "$@" 2>&1 | grep -E 'task-|WAKE_ACK|ack|rror|refus' | sed "s|$S|\$LAB|g"; echo "  (exit ${PIPESTATUS[0]})"; }
show() { echo "counter=[$(cat "$FM_HOME/state/.wake-queue.seq" 2>&1 | sed "s|$S|\$LAB|g")]"; echo "queue (seq key):"; awk -F'\t' '{print "   "$2" "$4}' "$FM_HOME/state/.wake-queue" 2>/dev/null; }
ackcmd() { "$ROOT/bin/fm-wake-drain.sh" 2>&1 | grep WAKE_ACK_REQUIRED | head -1; }

new happy "normal append, drain, ack"
append task-a one; append task-b two; show
echo "scratch counter files left: $(ls -a $FM_HOME/state | grep -c 'seq\.tmp')"
line=$(ackcmd); echo "$line" | sed "s|$S|\$LAB|g"
gen=$(echo "$line" | sed -n 's/.*--recovery-generation \([^ ]*\).*/\1/p')
drain --ack-through 2 ${gen:+--recovery-generation $gen}; show

new torn "counter left empty by an interrupted write; main holds a printed cutoff"
append task-a "shown to main"
line=$(ackcmd); echo "$line" | sed "s|$S|\$LAB|g"
gen=$(echo "$line" | sed -n 's/.*--recovery-generation \([^ ]*\).*/\1/p')
: > "$FM_HOME/state/.wake-queue.seq"; echo "(counter truncated to empty)"
append task-b "NEVER shown to main"; show
drain --ack-through 1 ${gen:+--recovery-generation $gen}; show
if grep -q task-b "$FM_HOME/state/.wake-queue" 2>/dev/null; then echo "RESULT: unseen row task-b still queued"; else echo "RESULT: task-b is not in the queue"; fi
echo "--- recovery: write highest seq ever issued, then retry"
echo 1 > "$FM_HOME/state/.wake-queue.seq"; append task-b "retried"; show; drain

for bad in garbage unreadable dangling directory; do
  new "bad-$bad" "existing counter is $bad"
  append task-a one
  c=$FM_HOME/state/.wake-queue.seq
  case $bad in
    garbage) echo '7x' > "$c" ;;
    unreadable) chmod 000 "$c" ;;
    dangling) rm "$c"; ln -s "$H/nowhere/x" "$c" ;;
    directory) rm "$c"; mkdir "$c" ;;
  esac
  append task-b two
  echo "queue rows: $(wc -l < $FM_HOME/state/.wake-queue | tr -d ' ')"
  [ $bad = unreadable ] && chmod 600 "$c"
done

new killed "producer SIGKILLed after writing temp file, before rename"
append task-a one
mkdir -p $H/fake; printf '#!/bin/sh\ncase "$*" in *wake-queue.seq*) kill -9 $PPID; exit 1;; esac\nexec /bin/mv "$@"\n' > $H/fake/mv; chmod +x $H/fake/mv
PATH=$H/fake:$PATH_ORIG append task-b killed
show
append task-c after-crash; show

new stale "counter older than queued rows (what a power loss can leave)"
append task-a one; append task-b two; append task-c three
echo 1 > "$FM_HOME/state/.wake-queue.seq"; echo "(counter rolled back to 1)"
append task-d four; show
