#!/usr/bin/env bash
# Usage: grep-error-and-overlap-driver.sh <code-root> <scratch>
set -u
LIB="$1/bin/fm-task-inbox-lib.sh"; S=$2; mkdir -p "$S/shim"
rec() { printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n%s--\n%s' "$3" "$2" > "$1"; }
fails=0; ok() { echo "PASS: $*"; }; bad() { echo "FAIL: $*"; fails=$((fails+1)); }
# 1. grep that always errors (exit 2) and logs each launch.
printf '#!/bin/sh\necho grep >> "%s/grep-calls"\nexit 2\n' "$S" > "$S/shim/grep"; chmod +x "$S/shim/grep"
call() { local st=$1; shift; PATH="$S/shim:$PATH" FM_STATE_OVERRIDE="$st" bash -c '. "$1"; shift; "$@"' _ "$LIB" "$@"; }
st="$S/gerr/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"
rec "$d/handled/001.msg" $'shared first\nordinary tail\n' ""
rec "$d/handled/002.msg" $'shared first\nfaf tail\n' $'delivery=fire-and-forget\n'
rec "$d/003.msg" $'unhandled steer\n' ""
: > "$S/grep-calls"
o1=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'shared first\nordinary tail\n')
o2=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'shared first\nfaf tail\n' fire-and-forget)
o3=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'unhandled steer\n')
o4=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'shared first\nfaf tail\n')
o5=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'brand new\n')
g=$(wc -l < "$S/grep-calls" | tr -d ' ')
echo "  broken-grep launches: $g ; results: ${o1#$d/} ${o2#$d/} ${o3#$d/} ${o4#$d/} ${o5#$d/}"
[ "$g" -ge 5 ] && [ "$o1" = "$d/handled/001.msg" ] && [ "$o2" = "$d/handled/002.msg" ] && [ "$o3" = "$d/003.msg" ] && [ "$o4" = "$d/004.msg" ] && [ "$o5" = "$d/005.msg" ] \
  && ok "grep exits 2: fallback scans all records; exact handled+unhandled dedup holds; ordinary text vs faf record stays new (004); new text -> 005" || bad "grep-error fallback"
# 2. Concurrent ack with logged overlap: worker sleeps between moves, writes a done marker at the end.
call2() { local st=$1; shift; FM_STATE_OVERRIDE="$st" bash -c '. "$1"; shift; "$@"' _ "$LIB" "$@"; }
st="$S/ack/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"; done_mark="$S/worker-done"
for i in $(seq 1 300); do printf -v f '%03d.msg' "$i"; rec "$d/$f" "ack steer $i"$'\ntail\n' ""; done
( for i in $(seq 1 300); do printf -v f '%03d.msg' "$i"; mv "$d/$f" "$d/handled/$f"; sleep 0.01; done; : > "$done_mark" ) &
wrong=0; overlap=0
for i in 30 90 150 210 280 300 299 5 140 260; do
  a=yes; [ ! -e "$done_mark" ] || a=no
  out=$(call2 "$st" fm_task_inbox_write_idempotent "$st" t1 "ack steer $i"$'\ntail\n')
  b=yes; [ ! -e "$done_mark" ] || b=no
  [ "$a$b" = yesyes ] && overlap=$((overlap+1))
  printf -v want '%03d.msg' "$i"
  echo "  resend $want worker-running before/after=$a/$b moved-so-far=$(ls "$d/handled" | wc -l | tr -d ' ') -> ${out#$d/}"
  [ "${out##*/}" = "$want" ] || wrong=$((wrong+1))
done
wait
new=$(find "$d" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
[ "$wrong" -eq 0 ] && [ "$new" -eq 0 ] && [ "$overlap" -ge 5 ] && ok "concurrent ack: $overlap/10 resends fully overlapped the running mv worker; all returned the original record; 0 new records" || bad "ack wrong=$wrong new=$new overlap=$overlap"
echo "failures=$fails"
