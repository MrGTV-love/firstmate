#!/usr/bin/env bash
# Slack decision plane shell intake, resolve, and unbind lock boundary checks.
set -euo pipefail
# shellcheck source=tests/fm-slack-watch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-slack-watch-helpers.sh"

INTAKE="$FIX/intake/transcript.json"
intake_home() {
  new_home intake
  bind
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE" >/dev/null
}
ipoll() { "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"; }
icheck() { "$ROOT/bin/fm-slack-check.sh" check --replay "$INTAKE"; }
outbound_log() { printf '%s/slack-watch/outbound.jsonl' "$FM_STATE_OVERRIDE"; }

# INTAKE-1: arm sets cursor, poll/check acknowledge and wake once, mirror ignores requests
intake_home
assert_eq "$(ipoll)" "" "INTAKE-1 idle poll after arm"
owner_message 2000.000100 'please check vernant d7'
out=$("$ROOT/bin/fm-slack-mirror.sh" --replay "$INTAKE")
assert_eq "$out" "" "INTAKE-1 mirror output"
assert_eq "$(outbound_count chat.postMessage)" 0 "INTAKE-1 mirror posted"
out=$(icheck)
assert_contains "$out" 'check: slack request 2000.000100 from U0TESTOWNER: ' "INTAKE-1 check wake"
assert_contains "$out" 'please check vernant d7' "INTAKE-1 check wake text"
assert_eq "$(outbound_count chat.postMessage 2000.000100)" 1 "INTAKE-1 check ack"
assert_eq "$(icheck)" "" "INTAKE-1 repeat check silent"
printf 'ok - INTAKE-1\n'

# INTAKE-3 (slack-request-resolve-failed-only): failed request closes only via resolve <ts>
intake_home
owner_message 2000.000100 'fails permanently'
owner_message 2000.000200 'waiting behind head'
fail_call 'chat.postMessage:2000.000100' 400
for _ in 1 2; do ipoll >/dev/null 2>&1 && fail "INTAKE-3 expected post failure" || true; done
out=$(ipoll)
assert_contains "$out" 'slack: request 2000.000100 not acknowledged (failed, owner Main)' "INTAKE-3 failed listing"
assert_contains "$out" 'waiting behind head' "INTAKE-3 tail delivered after head release"
calls_before=$(wc -l < "$(outbound_log)" | tr -d ' ')
state_before=$(shasum -a 256 < "$(state_file)")
for bad in 2000.000999 2000.000200 not-a-ts '2000.000100 2000.000200' ''; do
  set +e
  # shellcheck disable=SC2086
  out=$("$ROOT/bin/fm-slack-check.sh" resolve $bad 2>"$TMP/resolve.err"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "INTAKE-3 resolve accepted [$bad]"
  assert_eq "$out" "" "INTAKE-3 resolve refused stdout [$bad]"
  assert_eq "$(wc -l < "$TMP/resolve.err" | tr -d ' ')" 1 "INTAKE-3 resolve stderr line count [$bad]"
  assert_eq "$(shasum -a 256 < "$(state_file)")" "$state_before" "INTAKE-3 resolve refused touched state [$bad]"
done
assert_eq "$("$ROOT/bin/fm-slack-check.sh" resolve 2000.000100)" 'resolved: slack request 2000.000100' "INTAKE-3 resolve succeeded"
assert_eq "$(wc -l < "$(outbound_log)" | tr -d ' ')" "$calls_before" "INTAKE-3 resolve called Slack"
assert_eq "$(pending_count)" 0 "INTAKE-3 pending rows left after resolve"
printf 'ok - INTAKE-3\n'

# INTAKE-6 (slack-dm-unbind-refuses-an-unreadable-folder): unbind waits on binding flock with no override and refuses chmod 000
holder() {
  rm -f "$TMP/holder.out" "$TMP/holder.release"
  perl -e 'use Fcntl qw(:flock); open(my $d, "<", $ARGV[0]) or die; flock($d, LOCK_SH) or die; $| = 1; print "held\n"; select(undef, undef, undef, 0.05) until -e $ARGV[1] or !-d $ARGV[2]' \
    "$FM_STATE_OVERRIDE/decision-bindings" "$TMP/holder.release" "$TMP" > "$TMP/holder.out" &
  holder_pid=$!
  until [ -s "$TMP/holder.out" ]; do
    kill -0 "$holder_pid" 2>/dev/null || fail "INTAKE-6 binding lock holder exited before locking"
    sleep 0.1
  done
}
intake_home
holder
FM_BINDING_UNBIND_WAIT=0 "$CAPTAIN" unbind slack-dm > "$TMP/unbind.out" 2>&1 &
unbind_pid=$!
sleep 1
kill -0 "$unbind_pid" 2>/dev/null || fail "INTAKE-6 [unbind no override] shortened unbind wait"
: > "$TMP/holder.release"
wait "$holder_pid" || true
wait "$unbind_pid" || fail "INTAKE-6 [unbind wait] failed after holder exited"
assert_contains "$(cat "$TMP/unbind.out")" 'unbound: slack-dm' "INTAKE-6 [unbind wait] output"
"$CAPTAIN" binding slack-dm >/dev/null 2>&1 && fail "INTAKE-6 [unbind wait] binding remained"
REAL_PERL=$(command -v perl)
intake_home
holder
rm -f "$TMP/clock.log"
PATH="$FIX/fake-clock:$PATH" FM_REAL_PERL="$REAL_PERL" FM_FAKE_CLOCK_LOG="$TMP/clock.log" "$CAPTAIN" unbind slack-dm > "$TMP/unbind.out" 2> "$TMP/unbind.err" &
unbind_pid=$!
waits=600
until grep -q 'unbind is slow' "$TMP/clock.log" 2>/dev/null || ! kill -0 "$unbind_pid" 2>/dev/null; do
  waits=$((waits - 1))
  if [ "$waits" -le 0 ]; then
    : > "$TMP/holder.release"
    fail "INTAKE-6 [unbind slow] no alarm while the binding lock was held"
  fi
  sleep 0.1
done
: > "$TMP/holder.release"
wait "$holder_pid" || true
wait "$unbind_pid" || fail "INTAKE-6 [unbind slow] failed"
assert_eq "$(grep -c 'unbind is slow' "$TMP/unbind.err" || true)" 1 "INTAKE-6 [unbind slow] single alarm"
slow_vt=$(awk -F'\t' '$2 ~ /unbind is slow/ {sub(/^vt=/, "", $1); print $1; exit}' "$TMP/clock.log")
awk -v v="${slow_vt:-0}" 'BEGIN { exit !(v + 0 >= 59.9 && v + 0 <= 60.1) }' || fail "INTAKE-6 [unbind slow] alarm at ${slow_vt:-unset}"
intake_home
if [ "$(id -u)" = 0 ]; then
  printf 'skip - INTAKE-6 [unbind inaccessible state] root can read mode 000\n'
else
  set +e
  chmod 000 "$FM_STATE_OVERRIDE"
  "$CAPTAIN" unbind slack-dm > "$TMP/unbind.out" 2>&1; rc=$?
  chmod 700 "$FM_STATE_OVERRIDE"
  set -e
  [ "$rc" -ne 0 ] || fail "INTAKE-6 [unbind inaccessible state] succeeded on mode 000"
  assert_not_contains "$(cat "$TMP/unbind.out")" 'unbound: slack-dm' "INTAKE-6 [unbind inaccessible state] printed unbound"
  "$CAPTAIN" binding slack-dm >/dev/null 2>&1 || fail "INTAKE-6 [unbind inaccessible state] removed binding"
fi
printf 'ok - INTAKE-6\n'

# INTAKE-11: file-only allowlist works with process keys unset
unset FM_SLACK_ALLOWED_AUTHORS FM_SLACK_DM_USER SLACK_BOT_TOKEN
new_home intake 20 U0OTHERALLOWED
bind
"$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE" >/dev/null
owner_message 2000.000100 'excluded owner'
assert_eq "$(icheck)" "" "INTAKE-11 excluded file allowlist woke"
new_home intake 20 U0TESTOWNER
bind
"$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE" >/dev/null
owner_message 2000.000100 'included owner'
assert_contains "$(icheck)" 'included owner' "INTAKE-11 included file allowlist"
printf 'ok - INTAKE-11\n'

printf 'ok - all Slack watch checks\n'
