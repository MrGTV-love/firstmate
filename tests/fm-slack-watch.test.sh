#!/usr/bin/env bash
# Slack decision plane core suite: runs Python unit/invariant suites plus shell entrypoint contract checks.
set -euo pipefail
# shellcheck source=tests/fm-slack-watch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-slack-watch-helpers.sh"

python3 "$ROOT/tests/fm_slack_protocol_test.py"
python3 "$ROOT/tests/fm_slack_journal_test.py"
python3 "$ROOT/tests/fm_slack_watch_test.py"

# HELPERS: assertion grep handles payloads larger than pipe buffers without failing under pipefail
big=$(python3 -c 'print("MATCH-AT-THE-START"); print("\n".join(["x" * 49] * 20000))')
assert_contains "$big" 'MATCH-AT-THE-START' "HELPERS large pipe assert_contains"
set +e; ( assert_not_contains "$big" 'MATCH-AT-THE-START' "HELPERS" ) >/dev/null 2>&1; rc=$?; set -e
[ "$rc" -ne 0 ] || fail "HELPERS assert_not_contains false pass"
printf 'ok - HELPERS\n'

# DOD-01 & DOD-03: mirror threads and typed reply close a held call via CLI entrypoints
new_home mirror
bind
mirror mirror >/dev/null
assert_eq "$(thread_count)" 4 "DOD-01 first mirror threads"
close_terminal between
mirror mirror >/dev/null
assert_eq "$(thread_count)" 4 "DOD-01 second mirror threads"
new_home typed-reply
bind
out=$(poll typed-reply)
assert_eq "$(closed_count "$out")" 1 "DOD-03 close count"
assert_contains "$out" 'closed: typed-call' "DOD-03 closed task"
assert_closed typed-call 1 "DOD-03 open predicate"
printf 'ok - DOD-01/03\n'

# DOD-17 & S2: arm/disarm registration, registered gate, and CLI config validation
new_home arming
set +e
out=$("$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" 2>&1); rc=$?
set -e
[ "$rc" -ne 0 ] || fail "DOD-17 unbound arm exited 0"
assert_contains "$out" 'source_not_bound' "DOD-17 unbound arm refusal"
bind
"$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" >/dev/null
armed || fail "DOD-17 arm did not register"
if fm_slack_registered_allowed "DOD-17 [token empty]"; then
  assert_eq "$(SLACK_BOT_TOKEN='' "$FM_STATE_OVERRIDE/slack.check.sh" 2>&1)" "" "DOD-17 empty token silent"
fi
"$ROOT/bin/fm-slack-check.sh" disarm >/dev/null
! armed || fail "DOD-17 disarm left shim"
new_home config
base_env=(SLACK_BOT_TOKEN=fixture FM_SLACK_DM_USER=U0TESTOWNER FM_SLACK_ALLOWED_AUTHORS=U0TESTOWNER)
assert_contains "$(env "${base_env[@]}" FM_SLACK_ALLOWED_AUTHORS=oops "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/config/unset.json" 2>&1 || true)" 'slack: refused: allowlist_unparseable' "S2 allowlist refusal"
assert_contains "$(env "${base_env[@]}" FM_SLACK_DM_USER=bad "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/config/unset.json" 2>&1 || true)" 'slack: refused: missing_or_invalid_FM_SLACK_DM_USER' "S2 DM refusal"
assert_contains "$(env "${base_env[@]}" FM_SLACK_POLL_MAX_ANSWERS=0 "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/config/unset.json" 2>&1 || true)" 'slack: refused: invalid_FM_SLACK_POLL_MAX_ANSWERS_1_to_200' "S2 cap refusal"
assert_eq "$(env SLACK_BOT_TOKEN='' FM_SLACK_DM_USER=U0TESTOWNER FM_SLACK_ALLOWED_AUTHORS=U0TESTOWNER "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/config/unset.json")" "" "S2 off check silent"
printf 'ok - DOD-17/S2\n'

# SECOND-1: second person CLI intake routes ack to their own DM with distinct label
SECOND_TS="$FIX/second-person/transcript.json"
SECOND_ID=U0SYNTHSEC1
new_home intake
bind
FM_SLACK_SECOND_USER="$SECOND_ID" "$ROOT/bin/fm-slack-check.sh" arm --replay "$SECOND_TS" >/dev/null
FM_SLACK_SECOND_USER="$SECOND_ID" "$ROOT/bin/fm-slack-poll.sh" --replay "$SECOND_TS" >/dev/null
owner_message 2000.000100 'owner words'
owner_message 2000.000200 'second words' "$SECOND_ID" '{"channel": "D0SECONDDM1"}'
out=$(FM_SLACK_SECOND_USER="$SECOND_ID" "$ROOT/bin/fm-slack-poll.sh" --replay "$SECOND_TS")
assert_contains "$out" "^check: slack request 2000.000200 from $SECOND_ID: \[request from Slack member $SECOND_ID" "SECOND-1 label"
assert_eq "$(outbound_targets "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" chat.postMessage)" '@D0123456789 @D0SECONDDM1' "SECOND-1 DM routing"
printf 'ok - SECOND-1\n'

printf 'ok - Slack watch core checks\n'
