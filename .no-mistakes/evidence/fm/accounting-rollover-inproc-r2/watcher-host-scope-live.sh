#!/usr/bin/env bash
# Drives the real watcher and real accounting owner in a disposable home.
# The only processes signalled are this script's own watcher job and the owner
# published in this script's private state root.
set -u
WT=$1; T=$(cd "$2" && pwd -P)
H=$T/whome2; X=$T/wxdg2; mkdir -p "$H/state" "$X"
D=$X/firstmate/github-accounting
for v in $(env | sed -n 's/^\(FM_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$v"; done
export PATH="$T/fake:$PATH" FM_HOME="$H" XDG_STATE_HOME="$X" FM_GITHUB_ACCOUNTING_HOST_SCOPE=1 PYTHONDONTWRITEBYTECODE=1
export FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=99999999 FM_HEARTBEAT=99999999 FM_HOME_SUMMARY_INTERVAL=99999999 FM_OPEN_LOOPS_INTERVAL=99999999 FM_SECONDMATE_LIVENESS_SECS=99999999 FM_IDLE_REAP_INTERVAL=0 FM_TYPESAFE_HEALTH_INTERVAL=0 FM_LAVISH_AUTO_RETIRE_INTERVAL=0 FM_GITHUB_ACCOUNTING=1
W=
arm() { "$WT/bin/fm-watch.sh" >>"$T/watch2.out" 2>>"$T/watch2.err" & W=$!; }
st() { "$WT/bin/fm-github-accounting.py" status; }
pid() { st | python3 -c 'import json,sys;print(json.load(sys.stdin).get("pid",""))'; }
await_owner() {
  local i=0
  while [ $i -lt 120 ]; do
    jobs -r | grep -q . || { echo "(watcher delivered a wake and exited; re-arming)"; arm; }
    p=$(pid); [ -n "$p" ] && [ "$p" != "${1:-}" ] && return 0
    perl -e 'select(undef,undef,undef,0.5)'; i=$((i+1))
  done
  return 1
}
rc=0
arm
await_owner || rc=1
A=$(pid); echo "watcher started owner: $(st)"; echo "host-scope dir: ${D#"$T"/}"; ls "$D"
perl -e 'sleep 5'; B=$(pid); echo "after 5s same owner pid: $A $B"; [ "$A" = "$B" ] || rc=1
if [ -n "$A" ]; then kill -9 "$A"; fi
await_owner "$A" || rc=1
echo "after SIGKILL of owner, watcher recovered: $(st)"
echo "per-home accounting dir present? $([ -e "$H/state/github-accounting" ] && echo yes || echo no)"; [ ! -e "$H/state/github-accounting" ] || rc=1
if jobs -r | grep -q .; then kill "$W"; wait "$W" 2>/dev/null; fi
"$WT/bin/fm-github-accounting.py" stop
echo "watcher output:"; cat "$T/watch2.out"; head -5 "$T/watch2.err"
echo rc=$rc
