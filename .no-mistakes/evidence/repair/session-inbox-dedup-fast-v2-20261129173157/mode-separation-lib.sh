#!/usr/bin/env bash
# Live lib check: fm_task_inbox_write_idempotent with byte-identical text in
# both delivery modes, both orders, inside a state dir whose path contains a
# newline, behind 1600 handled records sharing the text's first line, plus an
# empty-text call. Usage: mode-separation-lib.sh <code-root>
set -u
ROOT=$1
base=$(mktemp -d "${TMPDIR:-/tmp}/fm-mode.XXXXXX")
trap 'rm -rf "$base"' EXIT
fails=0
check() { if [ "$1" = "$2" ]; then echo "  ok   $3"; else echo "  FAIL $3 (got [$1] want [$2])"; fails=$((fails+1)); fi; }
run() {  # <state> <fn> args...
  local st=$1; shift
  FM_STATE_OVERRIDE="$st" bash -c '. "$1"; fn=$2; shift 2; "$fn" "$@"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$@"
}
text=$'same payload line\nsecond line'
for order in "faf-first" "ordinary-first"; do
  st="$base/state with
newline $order"
  mkdir -p "$st/t1.inbox/handled"
  for ((i = 1; i <= 1600; i++)); do
    printf -v f '%s/t1.inbox/handled/%04d.msg' "$st" "$i"
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\nsame payload line\nold tail %d\n' "$i" > "$f"
  done
  echo "== order=$order (state path contains a newline, 1600 handled records share the first line)"
  if [ "$order" = faf-first ]; then m1=fire-and-forget; m2=""; else m1=""; m2=fire-and-forget; fi
  a=$(run "$st" fm_task_inbox_write_idempotent "$st" t1 "$text" $m1)
  b=$(run "$st" fm_task_inbox_write_idempotent "$st" t1 "$text" $m2)
  check "$([ "$a" != "$b" ] && echo distinct)" distinct "same text in other mode gets its own record (${a##*/} vs ${b##*/})"
  check "$(run "$st" fm_task_inbox_write_idempotent "$st" t1 "$text" $m1)" "$a" "repeat of first mode returns ${a##*/}"
  check "$(run "$st" fm_task_inbox_write_idempotent "$st" t1 "$text" $m2)" "$b" "repeat of second mode returns ${b##*/}"
  mv "$a" "$st/t1.inbox/handled/"
  check "$(run "$st" fm_task_inbox_write_idempotent "$st" t1 "$text" $m1)" "$st/t1.inbox/handled/${a##*/}" "repeat after ack returns handled/${a##*/}"
  check "$(run "$st" fm_task_inbox_body "$b")" "$text" "body bytes of ${b##*/} match exactly"
  e1=$(run "$st" fm_task_inbox_write_idempotent "$st" t1 "")
  e2=$(run "$st" fm_task_inbox_write_idempotent "$st" t1 "")
  check "$e2" "$e1" "empty text dedups onto ${e1##*/} (empty-first-line fallback)"
  check "$(ls -A "$st/t1.inbox" | grep -c '^\.dedup\.')" 0 "no .dedup scratch files left"
done
echo "failures=$fails"
[ "$fails" -eq 0 ]
