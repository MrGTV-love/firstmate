#!/usr/bin/env bash
# Drive a real fm-watch.sh against a disposable lab home and a private tmux server.
# usage: live-watcher.sh <code-tree> <label> <scenario: fleet|midpass>
TREE=$1 LABEL=$2 SCEN=$3
unset TMUX
eval "$("$TREE/bin/fm-lab-home.sh" env 2>/dev/null)"
ST=$FM_HOME/state
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-live.XXXXXX")
cleanup() { tmux kill-server 2>/dev/null; "$TREE/bin/fm-lab-home.sh" teardown "$FM_HOME" && rm -rf "$FM_HOME" "$W"; }
trap cleanup EXIT
tmux new-session -d -s lab -n idle 'exec sleep 900'
win() { tmux new-window -d -t lab -n "fm-$1" "printf 'pane of $1: waiting at prompt\n'; exec sleep 900"; }
meta() { local id=$1; shift; printf '%s\n' "$@" > "$ST/$id.meta"; }
watch_env() { FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@"; }
ack() {
  local a
  a=$("$TREE/bin/fm-wake-drain.sh" 2>&1 | sed -n 's/.*bin\/fm-wake-drain.sh \(--ack-through [0-9]* --recovery-generation [^ ]*\).*/\1/p' | head -1)
  [ -z "$a" ] || "$TREE/bin/fm-wake-drain.sh" $a >/dev/null 2>&1
}
# run the watcher repeatedly (it exits on each actionable wake) until it stays quiet
until_quiet() {
  local k rc
  for k in $(seq 80); do
    watch_env timeout 60 "$TREE/bin/fm-watch.sh" > "$W/out" 2>>"$W/err"; rc=$?
    [ "$rc" = 124 ] && return 0
    sed "s|$FM_HOME|<home>|g" "$W/out" >> "$W/wakes"
    ack
  done
}

if [ "$SCEN" = fleet ]; then
  for id in alpha beta mate dup shared pause nokind; do win $id; done
  meta alpha window=lab:fm-alpha kind=ship harness=claude
  meta beta window=lab:fm-beta kind=ship harness=claude
  meta mate window=lab:fm-mate kind=secondmate harness=claude
  meta dup window=lab:fm-dup kind=ship kind=secondmate harness=claude
  meta a-first window=lab:fm-shared kind=ship
  meta z-second window=lab:fm-shared kind=secondmate
  meta pause window=lab:fm-pause kind=ship
  meta nokind window=lab:fm-nokind
  echo 'done: shipped the thing' > "$ST/alpha.status"
  echo 'working: step 2' > "$ST/beta.status"
  echo 'working: idle mate' > "$ST/mate.status"
  echo 'working: dup' > "$ST/dup.status"
  echo 'working: shared' > "$ST/a-first.status"
  echo 'paused: waiting on vendor' > "$ST/pause.status"
  echo 'working: nokind' > "$ST/nokind.status"
  for n in $(seq 8); do win "x$n"; meta "x$n" "window=lab:fm-x$n" kind=ship harness=claude backend=tmux; done
  : > "$W/wakes"
  until_quiet
  echo "== [$LABEL] all wake lines: $(wc -l < "$W/wakes")"; cut -c1-60 "$W/wakes" | sed 's/:.*//' | sort | uniq -c
  echo "== [$LABEL] stale wakes the real watcher printed (sorted)"
  grep '^stale' "$W/wakes" | sort -V
  echo "== [$LABEL] stale markers persisted"; ls -a "$ST" | grep '^\.stale-' | sort -V | tr '\n' ' '; echo
  # steady state: count metadata grep/cut processes per poll cycle
  mkdir "$W/shim"
  for c in grep cut; do
    printf '#!/bin/sh\ncase "$*" in *.meta*|*-d=*) echo %s >> "%s/spawn.log";; esac\nexec %s "$@"\n' "$c" "$W" "$(command -v $c)" > "$W/shim/$c"
  done
  printf '#!/bin/sh\n[ "$*" = 1 ] && echo TICK >> "%s/spawn.log"\nexec %s "$@"\n' "$W" "$(command -v sleep)" > "$W/shim/sleep"
  chmod +x "$W/shim"/*
  for try in 1 2 3 4; do
    : > "$W/spawn.log"
    PATH="$W/shim:$PATH" FM_WATCH_HANDLING_SUCCESSOR=1 FM_STALE_ESCALATE_SECS=99999 watch_env timeout 40 "$TREE/bin/fm-watch.sh" >"$W/out" 2>>"$W/err"; rc=$?
    [ "$rc" = 124 ] && break
    echo "  (steady attempt woke: $(head -c 200 "$W/out"))"; ack
  done
  echo "== [$LABEL] steady state: 40s run rc=$rc (124=stayed quiet); 15 windows, 16 records"
  awk '/TICK/{t++;next}{n[$1]++}END{printf "poll cycles=%d  metadata grep=%d  metadata cut=%d  per cycle=%.1f\n",t,n["grep"],n["cut"],(t?(n["grep"]+n["cut"])/t:0)}' "$W/spawn.log"
  echo "== [$LABEL] leftover *.owner.* entries under state:"; find "$ST" -name '*.owner.*' | sed "s|$FM_HOME|<home>|g"
else
  # midpass: mutate records while a single running watcher is mid-pass / asleep
  for id in one two three; do win $id; done
  meta one window=lab:fm-one kind=ship
  meta two window=lab:fm-two kind=secondmate
  meta three window=lab:fm-three kind=secondmate
  echo 'working: one' > "$ST/one.status"
  for id in two three renamed; do echo "working: $id" > "$ST/$id.status"; done
  : > "$W/wakes"; until_quiet
  echo "== [$LABEL] baseline wakes (two/three are secondmates, so exempt)"; grep '^stale' "$W/wakes"
  # A: change a record while the same watcher process is sleeping between polls
  FM_WATCH_HANDLING_SUCCESSOR=1 FM_STALE_ESCALATE_SECS=99999 watch_env timeout 40 "$TREE/bin/fm-watch.sh" > "$W/out" 2>>"$W/err" & p=$!
  sleep 6
  echo "  (watcher alive after 6s quiet: $(kill -0 $p 2>/dev/null && echo yes || echo no))"
  meta two window=lab:fm-two kind=ship
  wait $p; echo "== [$LABEL] A: two.meta flipped secondmate->ship between polls: rc=$? output: $(cat "$W/out")"
  ack
  # B: rename the record of a later window from inside the pass, while an earlier window is being captured
  mkdir "$W/shim"
  cat > "$W/shim/tmux" <<SH
#!/bin/sh
case "\$*" in *capture-pane*) echo "\$*" | sed "s/.*-t \\([^ ]*\\).*/capture \\1/" >> "$W/captures";; esac
case "\$*" in *capture-pane*lab:fm-one*) if [ -e "$W/arm" ]; then rm -f "$W/arm"; printf 'window=lab:fm-three\nkind=ship\n' > "$ST/renamed.meta"; rm -f "$ST/three.meta"; echo swapped >> "$W/swapped"; echo "--- records swapped ---" >> "$W/captures"; fi;; esac
exec $(command -v tmux) "\$@"
SH
  chmod +x "$W/shim/tmux"
  # records sort one, three, two: "one" is visited first in the pass
  : > "$W/arm"
  PATH="$W/shim:$PATH" FM_WATCH_HANDLING_SUCCESSOR=1 FM_STALE_ESCALATE_SECS=99999 watch_env timeout 40 "$TREE/bin/fm-watch.sh" > "$W/out" 2>>"$W/err"; rc=$?
  echo "== [$LABEL] B: three.meta replaced by renamed.meta mid-pass (hook fired: $(cat "$W/swapped" 2>/dev/null)): rc=$rc output: $(cat "$W/out")"
  echo "== [$LABEL] pane captures in order during B:"; head -12 "$W/captures"
  ack
  for i in 1 2; do FM_WATCH_HANDLING_SUCCESSOR=1 FM_STALE_ESCALATE_SECS=99999 watch_env timeout 60 "$TREE/bin/fm-watch.sh" >> "$W/more" 2>>"$W/err"; ack; done
  echo "== [$LABEL] follow-up wakes: $(cat "$W/more" 2>/dev/null)"
fi
echo "== [$LABEL] watcher stderr (tail):"; tail -5 "$W/err" | sed "s|$FM_HOME|<home>|g"
