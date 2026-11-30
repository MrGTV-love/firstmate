#!/usr/bin/env bash
# Adversarial live checks of bin/fm-task-inbox-lib.sh from <code-root>.
# Usage: adversarial-lib-driver.sh <code-root> <scratch>
set -u
LIB="$1/bin/fm-task-inbox-lib.sh"; S=$2; mkdir -p "$S"
call() { local st=$1; shift; FM_STATE_OVERRIDE="$st" bash -c '. "$1"; shift; "$@"' _ "$LIB" "$@"; }
rec() { printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n%s--\n%s' "$3" "$2" > "$1"; }
fails=0; ok() { echo "PASS: $*"; }; bad() { echo "FAIL: $*"; fails=$((fails+1)); }

# A. Concurrent worker ack: a background worker moves 400 unhandled root
# records into handled/ (no .seq.lock) while resends of their bodies run.
st="$S/ack/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"
for i in $(seq 1 400); do printf -v f '%s/%03d.msg' "$d" "$i"; rec "$f" "ack steer $i"$'\nsame tail\n' ""; done
( for i in $(seq 1 400); do printf -v f '%03d.msg' "$i"; mv "$d/$f" "$d/handled/$f"; done ) & wp=$!
new=0; wrong=0
for i in 50 120 200 260 330 399 400 1 75 310; do
  out=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 "ack steer $i"$'\nsame tail\n')
  printf -v want '%03d.msg' "$i"
  [ "${out##*/}" = "$want" ] || { wrong=$((wrong+1)); echo "  got $out for $i"; }
done
wait $wp
new=$(find "$d" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
[ "$wrong" -eq 0 ] && [ "$new" -eq 0 ] && ok "A concurrent ack: 10 resends during a 400-record mv into handled/ all returned the original record; 0 new records" || bad "A concurrent ack: wrong=$wrong new=$new"

# B. Mode guard: ordinary steer with the same bytes as a fire-and-forget record must NOT collapse; and vice versa.
st="$S/mode/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"
rec "$d/handled/001.msg" "shared body"$'\n' $'delivery=fire-and-forget\n'
rec "$d/handled/002.msg" "plain body"$'\n' ""
o1=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 "shared body"$'\n')
o2=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 "shared body"$'\n' fire-and-forget)
o3=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 "plain body"$'\n' fire-and-forget)
o4=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 "plain body"$'\n')
[ "${o1##*/}" = 003.msg ] && [ "${o2}" = "$d/handled/001.msg" ] && [ "${o3##*/}" = 004.msg ] && [ "$o4" = "$d/handled/002.msg" ] \
  && ok "B mode guard: ordinary vs fire-and-forget never collapse (got ${o1##*/} ${o2##*/} ${o3##*/} ${o4##*/})" || bad "B mode guard: $o1 | $o2 | $o3 | $o4"

# C. Body in a record with a body 'delivery=fire-and-forget' line (after --) is ordinary.
st="$S/bodymode/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"
rec "$d/handled/001.msg" $'x\ndelivery=fire-and-forget\n' ""
o=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'x\ndelivery=fire-and-forget\n')
[ "$o" = "$d/handled/001.msg" ] && ok "C body-line delivery= is not a header: ordinary resend dedups to handled/001.msg" || bad "C got $o"

# D. Newline in state path; regex/option-like first line; leading blank line (empty first line fallback).
st="$S/nl"$'\n'"path/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"
rec "$d/handled/001.msg" $'-e .*[a]$ \\x\nrest\n' ""
rec "$d/handled/002.msg" $'\nafter blank\n' ""
o1=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'-e .*[a]$ \\x\nrest\n')
o2=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'\nafter blank\n')
o3=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'-e .*[a]$ \\x\nrest')
[ "$o1" = "$d/handled/001.msg" ] && [ "$o2" = "$d/handled/002.msg" ] && [ "${o3##*/}" = 003.msg ] \
  && ok "D newline state path + option/regex first line + leading blank line: exact dedup; one-byte-shorter text is new (003.msg)" || bad "D: [$o1] [$o2] [$o3]"

# E. NUL byte: external body reader keeps exact bytes; idempotent write never collapses onto NUL record.
st="$S/nul/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"
printf 'schema=fm-task-inbox.v1\nat=x\n--\nhas\0nul\n' > "$d/handled/001.msg"
hex=$(call "$st" fm_task_inbox_body "$d/handled/001.msg" | od -An -tx1 | tr -d ' \n')
o=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 "has")
[ "$hex" = 686173006e756c0a ] && [ "${o##*/}" = 002.msg ] && ok "E NUL record: fm_task_inbox_body returns exact bytes ($hex); dedup skips it and writes 002.msg" || bad "E hex=$hex o=$o"

# F. Unreadable root placeholder (chmod 000) with a readable handled/ twin.
st="$S/perm/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"
rec "$d/001.msg" $'faf body\n' $'delivery=fire-and-forget\n'; cp "$d/001.msg" "$d/handled/001.msg"; chmod 000 "$d/001.msg"
call "$st" fm_task_inbox_is_fire_and_forget "$d/001.msg"; frc=$?
o1=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'faf body\n' fire-and-forget)
o2=$(call "$st" fm_task_inbox_write_idempotent "$st" t1 $'faf body\n')
chmod 600 "$d/001.msg"
[ "$frc" -eq 0 ] && [ "$o1" = "$d/handled/001.msg" ] && [ "${o2##*/}" = 002.msg ] \
  && ok "F unreadable root + handled twin: mode reader rc=0 via twin; faf resend dedups to handled/001.msg; ordinary steer stays new (002.msg)" || bad "F frc=$frc o1=$o1 o2=$o2"
st="$S/perm2/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"; rec "$d/001.msg" "x" ""; chmod 000 "$d/001.msg"
call "$st" fm_task_inbox_is_fire_and_forget "$d/001.msg"; frc=$?; chmod 600 "$d/001.msg"
[ "$frc" -eq 2 ] && ok "F2 neither path opens: fm_task_inbox_is_fire_and_forget returns 2" || bad "F2 rc=$frc"

# G. next_seq: odd names ignored, 10# octal-safe parse, max over root+handled.
st="$S/seq/state"; d="$st/t1.inbox"; mkdir -p "$d/handled"
for n in 008 0009 abc 12x; do : > "$d/$n.msg"; done; : > "$d/handled/0099.msg"; mkdir "$d/handled/5000.msg"
o=$(call "$st" fm_task_inbox_write "$st" t1 "z")
echo "  next record after 008,0009,abc,12x + handled/0099 (+dir handled/5000.msg): ${o##*/}"
echo "failures=$fails"
