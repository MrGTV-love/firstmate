#!/usr/bin/env bash
# Slack thread reply & read checks: runs fm_slack_reply_test.py plus CLI boundary checks for REPLY-1, REPLY-2, and REPLY-9.
set -euo pipefail
# shellcheck source=tests/fm-slack-watch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-slack-watch-helpers.sh"

python3 "$ROOT/tests/fm_slack_reply_test.py"

INTAKE="$FIX/intake/transcript.json"
OWNER=U0TESTOWNER
reply_home() {
  new_home intake
  bind
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE" >/dev/null
}
ipoll() { "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"; }
outbound_log() { printf '%s/slack-watch/outbound.jsonl' "$FM_STATE_OVERRIDE"; }
reply_cmd() { local ans=$1; shift; printf '%s' "$ans" | "$ROOT/bin/fm-slack-reply.sh" --replay "$INTAKE" "$@" 2>&1; }
read_cmd() { "$ROOT/bin/fm-slack-read.sh" --replay "$INTAKE" "$@" 2>&1; }

# REPLY-1 & REPLY-2: CLI answer dedup, follow-up read, and refusal boundaries (slack-thread-reply-read-boundary)
reply_home
owner_message 2000.000100 'please check vernant d7'
out=$(ipoll)
assert_contains "$out" 'check: slack request 2000.000100 ' "REPLY-1 wake"
out=$(reply_cmd 'd7 is merged.' --thread 2000.000100 --to 2000.000100)
assert_contains "$out" 'replied: thread 2000.000100 to 2000.000100' "REPLY-1 reply confirmation"
out=$(reply_cmd 'd7 is merged.' --thread 2000.000100 --to 2000.000100)
assert_contains "$out" 'already replied, nothing posted' "REPLY-1 dedup"
assert_eq "$(outbound_count chat.postMessage 2000.000100)" 2 "REPLY-1 single answer post"
for pair in \
  "unknown_request_thread|--thread 2000.000200 --to 2000.000200" \
  "unknown_reply_target|--thread 2000.000100 --to 5000.000100" \
  "invalid_message_ts|--thread 2000.000100 --to nope" \
  "invalid_arguments|--thread 2000.000100 --to 2000.000100 --part 0"; do
  reason=${pair%%|*}
  reply_args=${pair#*|}
  before=$(outbound_count chat.postMessage)
  set +e
  # shellcheck disable=SC2086
  out=$(reply_cmd 'x' $reply_args); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "REPLY-2 [$reason] exited 0"
  assert_contains "$out" "$reason" "REPLY-2 [$reason]"
  assert_eq "$(outbound_count chat.postMessage)" "$before" "REPLY-2 [$reason] posted"
done
set +e
out=$(reply_cmd '   ' --thread 2000.000100 --to 2000.000100); rc=$?
set -e
[ "$rc" -ne 0 ] || fail "REPLY-2 [empty_answer] exited 0"
assert_contains "$out" 'empty_answer' "REPLY-2 [empty_answer]"
printf 'ok - REPLY-1/2\n'

# REPLY-9: read/reply block unauthorized authors and foreign destinations, pass control, and respect unbind
reply_home
owner_message 2000.000100 'valid root'
ipoll >/dev/null
reply_to 2000.000100 5000.000100 'valid follow-up'
reply_to 2000.000100 5000.000200 'stranger' U0STRANGER01
reply_to 2000.000100 5000.000300 'bot msg' "$OWNER" '{"bot_id":"B1"}'
out=$(ipoll)
assert_contains "$out" 'follow-up 5000.000100 to request 2000.000100 ' "REPLY-9 follow-up woken"
for ts in 5000.000200 5000.000300; do
  set +e
  out=$(read_cmd --thread 2000.000100 --message "$ts"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "REPLY-9 read blocked $ts exited 0"
  assert_contains "$out" 'not_an_owner_message' "REPLY-9 read blocked $ts"
done
full=$(read_cmd --thread 2000.000100 --message 5000.000100)
assert_contains "$full" 'valid follow-up' "REPLY-9 valid read"
set_transcript "$INTAKE" "$TMP/other-dm-1.json" messages '[{"ts":"100.000100","user":"U0TESTOWNER","text":"old"}]'
set_transcript "$TMP/other-dm-1.json" "$TMP/other-dm.json" owner_dm '"D0OTHEROWNER1"'
set +e
out=$(printf 'x' | "$ROOT/bin/fm-slack-reply.sh" --replay "$TMP/other-dm.json" --thread 2000.000100 --to 2000.000100 2>&1); rc=$?
set -e
[ "$rc" -ne 0 ] || fail "REPLY-9 foreign DM refusal exited 0"
assert_contains "$out" 'stored_channel_not_owner_dm' "REPLY-9 foreign DM refusal"
"$CAPTAIN" unbind slack-dm >/dev/null
set +e
out=$(read_cmd --thread 2000.000100); rc=$?
set -e
[ "$rc" -ne 0 ] || fail "REPLY-9 unbound read refusal exited 0"
assert_contains "$out" 'source_not_bound' "REPLY-9 unbound read refusal"
printf 'ok - REPLY-9\n'

printf 'ok - all Slack reply checks\n'
