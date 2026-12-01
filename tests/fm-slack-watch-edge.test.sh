#!/usr/bin/env bash
# Slack decision plane shell boundary checks (disarm, .env isolation, credential strip, retarget guards).
set -euo pipefail
# shellcheck source=tests/fm-slack-watch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-slack-watch-helpers.sh"

# X3: disarm is the hard off switch whatever the configuration and refuses symlinks
new_home arming
bind
for broken in 'SLACK_BOT_TOKEN=' 'FM_SLACK_ALLOWED_AUTHORS=oops'; do
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" >/dev/null
  armed || fail "X3 arm did not register"
  out=$(env "$broken" "$ROOT/bin/fm-slack-check.sh" disarm)
  assert_contains "$out" 'disarmed:' "X3 disarm under [$broken]"
  ! armed || fail "X3 disarm under [$broken] left the check registered"
done
"$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" >/dev/null
rm -f "$FM_STATE_OVERRIDE/slack.check.sh"
ln -s "$FM_HOME/data" "$FM_STATE_OVERRIDE/slack.check.sh"
set +e
out=$("$ROOT/bin/fm-slack-check.sh" disarm 2>&1); rc=$?
set -e
[ "$rc" -ne 0 ] || fail "X3 disarm reported success for an unsafe check"
assert_contains "$out" 'slack: refused' "X3 disarm names the refusal"
rm -f "$FM_STATE_OVERRIDE/slack.check.sh"
printf 'ok - X3\n'

# X8: crash injection comes from the process environment, never from .env
new_home typed-reply
bind
printf 'FM_SLACK_FAULT=after-delivery\n' >> "$FM_HOME/.env"
out=$(poll typed-reply)
assert_contains "$out" 'closed: typed-call' "X8 poll ignored .env fault"
printf 'ok - X8\n'

# X16: prepare is not a public command
new_home typed-reply
set +e
out=$(python3 "$ROOT/bin/fm_slack_watch.py" prepare --replay "$FIX/typed-reply/transcript.json" 2>&1); rc=$?
set -e
assert_eq "$rc" 2 "X16 prepare is not a command"
assert_contains "$out" 'unknown command' "X16 prepare refusal"
printf 'ok - X16\n'

# X17: no local child process inherits SLACK_* credentials
new_home typed-reply
bind
SHIM_FIXTURE=typed-reply
rm -f "$TMP/env.log" "$TMP/sec.log"
shim_poll FM_SHIM_ENVLOG="$TMP/env.log" FM_SHIM_SECRETLOG="$TMP/sec.log" SLACK_SIGNING_SECRET=fixture-signing-not-a-secret \
  SLACK_APP_TOKEN=fixture-app-not-a-secret >/dev/null
[ -s "$TMP/env.log" ] && [ -s "$TMP/sec.log" ] || fail "X17 no local child ran"
assert_eq "$(sort -u "$TMP/env.log")" unset "X17 child inherited bot token"
assert_eq "$(sort -u "$TMP/sec.log")" 'unset/unset' "X17 child inherited app/signing secret"
new_home mirror
bind
rm -f "$TMP/env.log" "$TMP/sec.log"
env FM_SHIM_ENVLOG="$TMP/env.log" FM_SHIM_SECRETLOG="$TMP/sec.log" SLACK_SIGNING_SECRET=fixture-signing-not-a-secret \
  SLACK_APP_TOKEN=fixture-app-not-a-secret "$SHIM/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json" >/dev/null
[ -s "$TMP/env.log" ] && [ -s "$TMP/sec.log" ] || fail "X17 no mirror child ran"
assert_eq "$(sort -u "$TMP/env.log")" unset "X17 mirror child inherited bot token"
assert_eq "$(sort -u "$TMP/sec.log")" 'unset/unset' "X17 mirror child inherited app/signing secret"
printf 'ok - X17\n'

# X26 (slack-dm-retarget-pending-work): explicit retarget moves clean DM and refuses pending work
new_home mirror
bind
mirror mirror >/dev/null
set_transcript "$FIX/mirror/transcript.json" "$TMP/moved.json" owner_dm '"D0NEWOWNER01"'
set +e
out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/moved.json" 2>&1); rc=$?
set -e
[ "$rc" -ne 0 ] || fail "X26 poll without retarget exited 0"
assert_contains "$out" 'dm_user_changed' "X26 poll without retarget"
out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$FIX/mirror/transcript.json" 2>&1)
assert_contains "$out" 'retargeted:' "X26 retarget confirmed"
before=$(cat "$(state_file)")
out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$FIX/mirror/transcript.json" 2>&1)
assert_contains "$out" 'unchanged:' "X26 unchanged retarget"
assert_eq "$(cat "$(state_file)")" "$before" "X26 unchanged retarget touched state"
new_home mirror
bind
mirror mirror >/dev/null
ts=$(thread_field open-a ts)
reply_to "$ts" 900.000099 'go'
FM_SHIM_ANSWERS_FAIL="$TMP/fail"
: > "$FM_SHIM_ANSWERS_FAIL"
env FM_SHIM_ANSWERS_FAIL="$FM_SHIM_ANSWERS_FAIL" "$SHIM/fm-slack-poll.sh" --replay "$FIX/mirror/transcript.json" >/dev/null 2>&1 || true
rm -f "$FM_SHIM_ANSWERS_FAIL"
assert_eq "$(pending_count)" 1 "X26 staged pending row"
set +e
out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$TMP/moved.json" 2>&1); rc=$?
set -e
[ "$rc" -ne 0 ] || fail "X26 retarget moved while pending work remained"
assert_contains "$out" 'dm_user_changed_with_pending_work' "X26 pending-work refusal"
assert_eq "$(pending_count)" 1 "X26 refused retarget altered journal"
new_home config
set +e
out=$("$ROOT/bin/fm-slack-check.sh" retarget 2>&1); rc=$?
set -e
[ "$rc" -ne 0 ] || fail "X26 unconfigured retarget exited 0"
assert_contains "$out" 'slack: refused: unconfigured' "X26 unconfigured retarget"
printf 'ok - X26\n'

printf 'ok - Slack watch edge checks\n'
