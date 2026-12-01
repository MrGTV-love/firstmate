#!/usr/bin/env bash
# Second-round drives of the real Slack decision-plane CLI of one checkout (ROOT) in disposable homes.
# Usage: drive-round2.sh <ROOT> <workdir>
# The Slack network is a checked-in replay transcript (--replay); FM_SLACK_NO_NETWORK closes the real transport.
set -uo pipefail
ROOT=$1; W=$2
export FM_SLACK_NO_NETWORK=1
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE SLACK_BOT_TOKEN SLACK_APP_TOKEN SLACK_SIGNING_SECRET FM_SLACK_FAULT FM_SLACK_SECOND_USER FM_CHECK_INTERVAL FM_SLACK_POLL_MAX_ANSWERS
FIX="$ROOT/tests/fixtures/slack"
CAPTAIN="$ROOT/bin/fm-captain-hold.sh"
INTAKE="$FIX/intake/transcript.json"
mkdir -p "$W"
norm() { sed -e "s#$ROOT#<ROOT>#g" -e "s#$W#<W>#g" -e 's#home\.[A-Za-z0-9]\{6\}#home.X#g'; }
run() {
  local label=$1; shift
  local out rc
  out=$("$@" 2>"$W/stderr"); rc=$?
  printf '## %s\nrc=%s\n--stdout--\n%s\n--stderr--\n%s\n' "$label" "$rc" "$out" "$(cut -c1-400 "$W/stderr")" | norm
}
new_home() {
  HOME_DIR=$(mktemp -d "$W/home.XXXXXX")
  bash "$FIX/make-home.sh" "$1" "$HOME_DIR" >/dev/null 2>&1 || return 1
  export FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config"
}
bind() { "$CAPTAIN" bind slack-dm >/dev/null; }
failed_owner_request() {  # leaves one failed owner request 2000.000100 in the current home
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE" >/dev/null
  python3 - "$FM_STATE_OVERRIDE"/slack-watch/replay-state-*.json <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["messages"].append({"ts": "2000.000100", "user": "U0TESTOWNER", "text": "please check vernant d7"})
d.setdefault("failures", {})["chat.postMessage:2000.000100"] = {"status": 400}
open(p, "w").write(json.dumps(d))
PY
  for _ in 1 2 3; do "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE" >/dev/null 2>&1; done
}
LONG=$(python3 -c 'print("9" * 5000)')

echo "# 1. plane off (no bot token) with a 5000-digit number setting still lists the failed request"
new_home intake; bind; failed_owner_request
SW="$FM_STATE_OVERRIDE/slack-watch"
run "pending before" jq -c '[.pending[] | {kind, thread, state}]' "$SW/state.json"
sed -i '' '/^SLACK_BOT_TOKEN=/d;/^FM_SLACK_POLL_MAX_ANSWERS=/d' "$FM_HOME/.env"
run "off poll, plain settings" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
run "off poll, 5000-digit cap" env FM_SLACK_POLL_MAX_ANSWERS="$LONG" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
run "off poll, 5000-digit interval" env FM_CHECK_INTERVAL="$LONG" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
run "off check, 5000-digit cap" env FM_SLACK_POLL_MAX_ANSWERS="$LONG" "$ROOT/bin/fm-slack-check.sh" check --replay "$INTAKE"

echo "# 2. plane on: number settings in other spellings"
for cap in '３' "$LONG" '²' '0' '-1' '2.5'; do
  new_home typed-reply; bind
  sed -i '' '/^FM_SLACK_POLL_MAX_ANSWERS=/d' "$FM_HOME/.env"
  label=$cap; [ ${#cap} -gt 10 ] && label='5000 digits'
  run "poll typed-reply with cap [$label]" env FM_SLACK_POLL_MAX_ANSWERS="$cap" "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"
  run "call open after cap [$label] (rc 1 = closed)" "$CAPTAIN" open typed-call
done

echo "# 3. disarm with a bad poll interval still removes both standing checks"
for interval in '²' "$LONG" 'abc'; do
  new_home arming; bind
  label=$interval; [ ${#interval} -gt 10 ] && label='5000 digits'
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" >/dev/null 2>&1
  run "check files after arm" bash -c 'cd "$FM_STATE_OVERRIDE" && ls | grep -c check'
  run "disarm with interval [$label]" env FM_CHECK_INTERVAL="$interval" "$ROOT/bin/fm-slack-check.sh" disarm
  run "check files after disarm [$label]" bash -c 'cd "$FM_STATE_OVERRIDE" && ls | grep -c check'
done

echo "# 4. owner resolve with the second person DISABLED and second.json a symlink"
new_home intake; bind; failed_owner_request
SW="$FM_STATE_OVERRIDE/slack-watch"
run "pending before" jq -c '[.pending[] | {kind, thread, state}]' "$SW/state.json"
[ -e "$SW/second.json" ] && mv "$SW/second.json" "$W/second.json.real"
printf '{}' > "$W/elsewhere.json"; ln -s "$W/elsewhere.json" "$SW/second.json"
run "resolve owner request" "$ROOT/bin/fm-slack-check.sh" resolve 2000.000100
run "pending after" jq -c '[.pending[] | {kind, thread, state}]' "$SW/state.json"
run "second.json is still a symlink" test -L "$SW/second.json"
run "symlink target untouched" cat "$W/elsewhere.json"

echo "# 5. owner resolve with second.json holding broken JSON"
new_home intake; bind; failed_owner_request
SW="$FM_STATE_OVERRIDE/slack-watch"
printf '{not json' > "$SW/second.json"
run "resolve owner request" "$ROOT/bin/fm-slack-check.sh" resolve 2000.000100
run "pending after" jq -c '[.pending[] | {kind, thread, state}]' "$SW/state.json"
run "broken file untouched" cat "$SW/second.json"

echo "# 6. FM_HOME is a symlink and FM_STATE_OVERRIDE is unset"
new_home typed-reply
REAL=$HOME_DIR; LINK="$W/link-home"; rm -f "$LINK"; ln -s "$REAL" "$LINK"
unset FM_STATE_OVERRIDE
export FM_HOME="$LINK" FM_DATA_OVERRIDE="$LINK/data" FM_CONFIG_OVERRIDE="$LINK/config"
"$CAPTAIN" bind slack-dm >/dev/null
run "arm through link" "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/typed-reply/transcript.json"
run "poll through link" "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"
run "held call now closed (open rc 1)" "$CAPTAIN" open typed-call
run "journal sits in the real home" bash -c "ls '$REAL/state/slack-watch' | grep -c '^state.json$'"
run "home paths named by the standing checks" bash -c "grep -rhoE '(<W>|$W)/[A-Za-z0-9./_-]*' '$REAL/state' --include='*check*' 2>/dev/null | sed -E 's#(home\.[A-Za-z0-9]{6}|link-home).*#\1#' | sort | uniq -c | sed 's/^ *//'"
run "disarm through link" "$ROOT/bin/fm-slack-check.sh" disarm

echo "# 7. mirror with FM_SLACK_FAULT=after-post set: that point is on the request path, so mirror is not stopped and posts one card per call"
new_home mirror; bind
run "mirror with fault after-post" env FM_SLACK_FAULT=after-post "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"
run "mirror rerun" "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"
run "mirror third run" "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"
run "threads in journal" jq -c '[.threads[] | .key] | length' "$FM_STATE_OVERRIDE/slack-watch/state.json"
run "card posts sent" bash -c "jq -rs '[.[]|select(.method==\"chat.postMessage\")]|length' \"\$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl\""
