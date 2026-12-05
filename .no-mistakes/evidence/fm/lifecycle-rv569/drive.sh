#!/usr/bin/env bash
# Live driver: real fm_wake_append / fm-wake-drain.sh / fm-watch.sh in disposable lab homes.
# usage: drive.sh <target-root> <base-root>
set -u
T=$1 B=$2
LABS=()
newlab() { H=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); rmdir "$H"; H=$("$T/bin/fm-lab-home.sh" create "$H"); LABS+=("$H"); S=$H/state; export FM_HOME=$H; }
cleanup() { for h in "${LABS[@]}"; do chmod -R u+rw "$h" 2>/dev/null; "$T/bin/fm-lab-home.sh" teardown "$h" >/dev/null 2>&1 && rm -rf "$h"; done; }
trap cleanup EXIT
add() { bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append check "$2" "$3"' _ "$1" "$2" "$3" 2>&1 | sed "s|$H|\$LAB|g"; local rc=${PIPESTATUS[0]}; echo "  append $2 -> rc=$rc"; return "$rc"; }
state() { echo "  counter=[$(cat "$S/.wake-queue.seq" 2>/dev/null)]  queue (seq key):"; awk -F '\t' '{print "    "$2" "$4}' "$S/.wake-queue" 2>/dev/null; }
drain() { OUT=$("$1/bin/fm-wake-drain.sh" 2>&1); echo "  shown to main:"; printf '%s\n' "$OUT" | awk -F '\t' 'NF==5{print "    "$2" "$4}'; ACK=$(printf '%s\n' "$OUT" | sed -n 's/.*WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p'); echo "  printed ack: $ACK"; }
ack() { [ -n "$ACK" ] || { echo "  DRIVER ERROR: no ack command captured"; return 1; }; "$1/bin/fm-wake-drain.sh" $ACK >/dev/null 2>&1; echo "  ran ack -> rc=$?"; }

for label in BASE TARGET; do
  R=$B; [ $label = TARGET ] && R=$T
  echo "=== S1 [$label] counter left empty (torn write) after wake 1 was shown; then a new wake and the old ack ==="
  newlab; add "$R" wake-one first; drain "$R"; : > "$S/.wake-queue.seq"; echo "  (counter truncated)"
  add "$R" wake-two second; state; ack "$R"; echo "  after ack:"; state
  if [ $label = TARGET ]; then
    echo "  -- operator follows the error text: write highest seq ever issued, retry --"
    newlab; add "$R" wake-one first; drain "$R"; : > "$S/.wake-queue.seq"; add "$R" wake-two second
    echo 1 > "$S/.wake-queue.seq"; add "$R" wake-two second; state; ack "$R"; echo "  after old ack (wake-two must remain):"; state; drain "$R"
  fi
done

echo "=== S2 [TARGET] unreadable counter shapes must fail the append and change nothing ==="
for shape in garbage negative mode000 dangling-symlink directory; do
  newlab; add "$T" wake-one first >/dev/null
  case $shape in
    garbage) echo 'x7' > "$S/.wake-queue.seq";;
    negative) echo '-3' > "$S/.wake-queue.seq";;
    mode000) chmod 000 "$S/.wake-queue.seq";;
    dangling-symlink) rm "$S/.wake-queue.seq"; ln -s "$S/nowhere" "$S/.wake-queue.seq";;
    directory) rm "$S/.wake-queue.seq"; mkdir "$S/.wake-queue.seq";;
  esac
  echo " - $shape"; add "$T" wake-two second
  echo "  queue rows=$(wc -l < "$S/.wake-queue" | tr -d ' ') leftover-tmp=$(find "$S" -name '.wake-queue.seq.tmp.*' | wc -l | tr -d ' ')"
done

echo "=== S3 counter older than queued rows (lost counter update) ==="
for label in BASE TARGET; do R=$B; [ $label = TARGET ] && R=$T
  echo " - $label"; newlab; add "$R" a 1; add "$R" b 2; drain "$R"; echo 0 > "$S/.wake-queue.seq"; add "$R" c 3; ack "$R"; echo "  after ack of the shown rows:"; state
done

echo "=== S4 producer dies / write step fails while replacing the counter ==="
for label in BASE TARGET; do
  [ $label = BASE ] && continue
  for fault in kill-before-rename mv-fails mktemp-fails; do
    newlab; add "$T" a 1 >/dev/null; add "$T" b 2 >/dev/null; shim=$H/shim; mkdir "$shim"
    case $fault in
      kill-before-rename) printf '#!/bin/sh\ncase "$*" in *.wake-queue.seq) kill -9 $PPID; exit 1;; esac\nexec /bin/mv "$@"\n' > "$shim/mv";;
      mv-fails) printf '#!/bin/sh\ncase "$*" in *.wake-queue.seq) exit 1;; esac\nexec /bin/mv "$@"\n' > "$shim/mv";;
      mktemp-fails) printf '#!/bin/sh\ncase "$*" in *.wake-queue.seq.tmp.*) exit 1;; esac\nexec %s "$@"\n' "$(command -v mktemp)" > "$shim/mktemp";;
    esac
    chmod +x "$shim"/*; echo " - $fault"
    PATH="$shim:$PATH" add "$T" c 3
    echo "  after fault:"; state
    add "$T" d 4; state
    echo "  leftover-tmp=$(find "$S" -name '.wake-queue.seq.tmp.*' | wc -l | tr -d ' ')"
  done
done

echo "=== S5 [TARGET] 40 concurrent appends while a reader polls the counter ==="
newlab; add "$T" seed 0 >/dev/null
( bad=0; n=0; while [ ! -e "$H/stop" ]; do v=$(cat "$S/.wake-queue.seq" 2>/dev/null); n=$((n+1)); case $v in ''|*[!0-9]*) bad=$((bad+1));; esac; done; echo "  reader polls=$n empty-or-nonnumeric=$bad" > "$H/reader" ) &
reader=$!
pids=(); for i in $(seq 40); do add "$T" "k$i" p >/dev/null & pids+=($!); done
fails=0; for p in "${pids[@]}"; do wait "$p" || fails=$((fails+1)); done
touch "$H/stop"; wait $reader; cat "$H/reader"
echo "  failed=$fails rows=$(wc -l < "$S/.wake-queue" | tr -d ' ') unique-seqs=$(cut -f2 "$S/.wake-queue" | sort -u | wc -l | tr -d ' ') max=$(cut -f2 "$S/.wake-queue" | sort -n | tail -1) counter=$(cat "$S/.wake-queue.seq")"

echo "=== S6 [TARGET] real watcher -> queue -> drain, including a broken counter ==="
newlab
printf 'window=none:fm-demo\nkind=ship\n' > "$S/demo.meta"
echo 'needs-decision: pick a database' >> "$S/demo.status"
: > "$S/.wake-queue.seq"
echo " - watcher with empty counter"
FM_POLL=1 FM_SIGNAL_GRACE=0 timeout 25 "$T/bin/fm-watch.sh" 2>&1 | sed "s|$H|\$LAB|g" | tail -8; echo "  watcher rc=${PIPESTATUS[0]}"; state
echo 0 > "$S/.wake-queue.seq"; echo " - counter repaired, watcher restarted"
FM_POLL=1 FM_SIGNAL_GRACE=0 timeout 25 "$T/bin/fm-watch.sh" 2>&1 | sed "s|$H|\$LAB|g" | tail -8; echo "  watcher rc=${PIPESTATUS[0]}"; state
drain "$T"
