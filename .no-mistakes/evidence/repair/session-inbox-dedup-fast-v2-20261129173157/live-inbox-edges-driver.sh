#!/usr/bin/env bash
# Live edge checks against bin/fm-task-inbox-lib.sh public functions.
# Usage: edges.sh <code-root> <work-dir>
set -u
ROOT=$1 W=$2
rm -rf "$W"; mkdir -p "$W"
export FM_STATE_OVERRIDE="$W/state"; mkdir -p "$FM_STATE_OVERRIDE"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-task-inbox-lib.sh"
S=$FM_STATE_OVERRIDE
ok() { printf 'PASS %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; FAILS=$((FAILS + 1)); }
FAILS=0
D="$S/t1.inbox"

echo "== 1. delivery-mode guard =="
a=$(fm_task_inbox_write_idempotent "$S" t1 "same body" fire-and-forget)
b=$(fm_task_inbox_write_idempotent "$S" t1 "same body")
c=$(fm_task_inbox_write_idempotent "$S" t1 "same body" fire-and-forget)
d=$(fm_task_inbox_write_idempotent "$S" t1 "same body")
echo "  faf=${a##*/} ordinary=${b##*/} faf-again=${c##*/} ordinary-again=${d##*/}"
[ "$a" != "$b" ] && ok "ordinary steer does not collapse onto fire-and-forget record" || bad "mode collapse"
[ "$a" = "$c" ] && ok "fire-and-forget resend dedups onto its own record" || bad "faf no dedup"
[ "$b" = "$d" ] && ok "ordinary resend dedups onto ordinary record" || bad "ordinary no dedup"

echo "== 2. exact bytes, not first line =="
e=$(fm_task_inbox_write_idempotent "$S" t1 $'line one\nline two')
f=$(fm_task_inbox_write_idempotent "$S" t1 $'line one\nline TWO')
g=$(fm_task_inbox_write_idempotent "$S" t1 $'line one\nline two\n')
h=$(fm_task_inbox_write_idempotent "$S" t1 $'line one\nline two')
echo "  e=${e##*/} f=${f##*/} g=${g##*/} h=${h##*/}"
[ "$e" != "$f" ] && [ "$e" != "$g" ] && [ "$f" != "$g" ] && [ "$e" = "$h" ] \
  && ok "same first line, different tail or trailing newline => new record; exact repeat => same" || bad "byte parity"
i=$(fm_task_inbox_write_idempotent "$S" t1 "")
j=$(fm_task_inbox_write_idempotent "$S" t1 "")
k=$(fm_task_inbox_write_idempotent "$S" t1 $'\nonly second line')
echo "  empty=${i##*/} empty-again=${j##*/} leading-newline=${k##*/}"
[ "$i" = "$j" ] && [ "$i" != "$k" ] && ok "empty text (fallback path) dedups exactly" || bad "empty fallback"

echo "== 3. acknowledged record in handled/ still dedups =="
mv "$e" "$D/handled/"
l=$(fm_task_inbox_write_idempotent "$S" t1 $'line one\nline two')
echo "  -> ${l#"$D"/}"
[ "$l" = "$D/handled/${e##*/}" ] && ok "dedup returns handled/ path after ack" || bad "handled dedup"

echo "== 4. NUL-byte body =="
n=$(fm_task_inbox_write "$S" t1 x)
printf 'schema=fm-task-inbox.v1\nat=2026-11-30T00:00:00Z\n--\nab\0cd' > "$n"
fm_task_inbox_body "$n" | od -c | head -2 | sed 's/^/  /'
[ "$(fm_task_inbox_body "$n" | od -An -c | tr -d ' \n')" = 'ab\0cd' ] && ok "external fm_task_inbox_body keeps NUL bytes via cat fallback" || bad "nul body"
m=$(fm_task_inbox_write_idempotent "$S" t1 "ab")
[ "$m" != "$n" ] && ok "idempotent dedup skips NUL record (no false match on 'ab')" || bad "nul false match"

echo "== 5. is_fire_and_forget handled/ twin =="
p=$(fm_task_inbox_write "$S" t1 "twin" fire-and-forget)
mv "$p" "$D/handled/"
rc=0; fm_task_inbox_is_fire_and_forget "$p" || rc=$?
[ "$rc" = 0 ] && ok "moved record read through handled/ twin (rc 0)" || bad "twin rc=$rc"
rc=0; fm_task_inbox_is_fire_and_forget "$D/9999.msg" || rc=$?
[ "$rc" = 2 ] && ok "neither path opens => rc 2" || bad "missing rc=$rc"
rc=0; fm_task_inbox_is_fire_and_forget "$b" || rc=$?
[ "$rc" = 1 ] && ok "ordinary record => rc 1" || bad "ordinary rc=$rc"

echo "== 6. next_seq stem parsing =="
X="$W/seq"; mkdir -p "$X/handled"
: > "$X/0099.msg"; : > "$X/handled/0100.msg"; : > "$X/foo.msg"; : > "$X/12a.msg"; : > "$X/handled/0008.msg"
s=$(fm_task_inbox_next_seq "$X")
echo "  next_seq=$s"
[ "$s" = 101 ] && ok "leading zeros read as base 10 (0008, 0099), non-numeric skipped, max across handled/" || bad "next_seq=$s"

echo "== 7. live ack race: worker moves records to handled/ while resends run =="
R="$S/race.inbox"
body=$'race body\nsecond'
first=$(fm_task_inbox_write_idempotent "$S" race "$body" fire-and-forget)
for z in $(seq 1 40); do fm_task_inbox_write "$S" race "filler $z" >/dev/null; done
( while [ ! -e "$W/stop" ]; do
    for q in "$R"/*.msg; do [ -e "$q" ] && mv "$q" "$R/handled/" 2>/dev/null; done
  done ) &
mover=$!
dups=0
for z in $(seq 1 60); do
  # re-queue the record as unhandled; the concurrent worker acks it again mid-scan
  [ -e "$R/handled/${first##*/}" ] && mv "$R/handled/${first##*/}" "$R/" 2>/dev/null
  got=$(fm_task_inbox_write_idempotent "$S" race "$body" fire-and-forget)
  [ "${got##*/}" = "${first##*/}" ] || dups=$((dups + 1))
  got=$(fm_task_inbox_write_idempotent "$S" race "$body")
  [ "${got##*/}" != "${first##*/}" ] || dups=$((dups + 100))
done
touch "$W/stop"; wait "$mover"
total=$(find "$R" -name '*.msg' | wc -l | tr -d ' ')
echo "  records=$total (expect 42: 1 faf + 40 filler + 1 ordinary + 0 dup) mismatches=$dups"
[ "$dups" = 0 ] && [ "$total" = 42 ] && ok "no duplicate or collapsed record under 120 racing resends" || bad "race dups=$dups total=$total"
echo "FAILS=$FAILS"
