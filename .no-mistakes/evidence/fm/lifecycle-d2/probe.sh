# usage: . probe.sh  (needs CODE, FM_HOME, TMUX_TMPDIR exported)
CL=(env -u FM_GUARD_GRACE -u FM_WATCHER_STALE_GRACE -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE FM_SUPERVISION_MODEL=persistent)
age(){ echo $(( $(date +%s) - $(stat -f %m "$FM_HOME/state/.last-watcher-beat") )); }
guard(){ local o; o=$("${CL[@]}" "$@" bash $CODE/bin/fm-guard.sh 2>&1); if [[ $o == *"SUPERVISION IS OFF"* ]]; then echo "ALARM [$(grep -m1 -oE '(last beat|beacon)[^.|]*' <<<"$o" | head -1)]"; elif [ -z "$o" ]; then echo quiet; else echo "other: $(head -3 <<<"$o")"; fi; }
turnend(){ local s=0; printf '{"stop_hook_active":false}' | "${CL[@]}" "$@" bash $CODE/bin/fm-turnend-guard.sh >/dev/null 2>&1 || s=$?; echo "exit $s ($([ $s = 0 ] && echo allows || echo BLOCKS))"; }
inbox(){ "${CL[@]}" "$@" $CODE/bin/fm-inbox.sh ready 2>&1 | python3 -I -c 'import json,sys; c=json.load(sys.stdin)["wake_consumer"]; print("%s:%s" % (c["state"], c["reason"]))'; }
watchdog(){ local o s=0; echo $SESSION > $FM_HOME/state/.lock; rm -f $FM_HOME/state/.watchdog-episode; o=$("${CL[@]}" FM_WATCHDOG_VERIFY_SECS=1 FM_WEDGE_ALARM_CHANNEL=command:true FM_WEDGE_ALARM_EXEC=true "$@" $CODE/bin/fm-watchdog-check.sh 2>&1) || s=$?; rm -f $FM_HOME/state/.lock $FM_HOME/state/.watchdog-episode; echo "exit $s $(grep -m1 '^watchdog:' <<<"$o")"; }
all(){ echo "  pull warning : $(guard "$@")"; echo "  turn-end     : $(turnend "$@")"; echo "  inbox ready  : $(inbox "$@")"; echo "  watchdog     : $(watchdog "$@")"; }
firstline(){ local f=$S/first.$$.$RANDOM p i=0; "${CL[@]}" "$@" > $f 2>&1 & p=$!; while [ $i -lt 150 ] && ! grep -q '^watcher' $f; do sleep 0.1; i=$((i+1)); done; grep -m2 '^watcher' $f || cat $f; kill $p 2>/dev/null; wait $p 2>/dev/null; }
