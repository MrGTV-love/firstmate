#!/usr/bin/env bash
# Extra drives of the real Slack decision-plane CLI of one checkout (ROOT) in disposable homes.
# Usage: drive-extra.sh <ROOT> <workdir>
# The Slack network is a checked-in replay transcript (--replay); FM_SLACK_NO_NETWORK closes the real transport.
set -uo pipefail
ROOT=$1; W=$2
export FM_SLACK_NO_NETWORK=1
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE SLACK_BOT_TOKEN SLACK_APP_TOKEN SLACK_SIGNING_SECRET FM_SLACK_FAULT FM_SLACK_SECOND_USER
FIX="$ROOT/tests/fixtures/slack"
CAPTAIN="$ROOT/bin/fm-captain-hold.sh"
INTAKE="$FIX/intake/transcript.json"
mkdir -p "$W"
norm() { sed -e "s#$ROOT#<ROOT>#g" -e "s#$W#<W>#g"; }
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

echo "# 1. which checked-in fixture reaches the after-notice-post crash point on a manual poll"
for dir in "$FIX"/*/; do
  name=$(basename "$dir")
  [ -f "$dir/transcript.json" ] || continue
  new_home "$name" || { echo "skip $name (no home)"; continue; }
  bind 2>/dev/null || true
  FM_SLACK_FAULT=after-notice-post "$ROOT/bin/fm-slack-poll.sh" --replay "$dir/transcript.json" >/dev/null 2>&1; rc=$?
  [ "$rc" = 75 ] || continue
  echo "fixture $name: rc=75"
  run "rerun after after-notice-post [$name]" "$ROOT/bin/fm-slack-poll.sh" --replay "$dir/transcript.json"
  run "third poll is quiet [$name]" "$ROOT/bin/fm-slack-poll.sh" --replay "$dir/transcript.json"
  run "posts [$name]" bash -c "jq -rs '[.[]|select(.method==\"chat.postMessage\")|.text]|join(\" | \")' \"\$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl\""
done
echo "(end of fixture scan)"

echo "# 2. reaction answer: card signals resolve a held call"
new_home reaction-answer; bind
run "poll reaction-answer" "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/reaction-answer/transcript.json"
run "poll again" "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/reaction-answer/transcript.json"
run "state threads" jq -c '[.threads[] | {key, closed: (.closed // null)}]' "$FM_STATE_OVERRIDE/slack-watch/state.json"

echo "# 3. owner resolve with the second person ENABLED and second.json a symlink"
new_home intake; bind
export FM_SLACK_SECOND_USER=U0SYNTHSEC1
"$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE" >/dev/null
python3 - "$FM_STATE_OVERRIDE"/slack-watch/replay-state-*.json <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["messages"].append({"ts": "2000.000100", "user": "U0TESTOWNER", "text": "please check vernant d7"})
d.setdefault("failures", {})["chat.postMessage:2000.000100"] = {"status": 400}
open(p, "w").write(json.dumps(d))
PY
for _ in 1 2 3; do "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE" >/dev/null 2>&1; done
SW="$FM_STATE_OVERRIDE/slack-watch"
run "pending before" jq -c '[.pending[] | {kind, thread, state}]' "$SW/state.json"
[ -e "$SW/second.json" ] && mv "$SW/second.json" "$W/second.json.real"
printf '{}' > "$W/elsewhere.json"; ln -s "$W/elsewhere.json" "$SW/second.json"
run "resolve owner request" "$ROOT/bin/fm-slack-check.sh" resolve 2000.000100
run "pending after" jq -c '[.pending[] | {kind, thread, state}]' "$SW/state.json"
run "symlink target untouched" cat "$W/elsewhere.json"
run "resolve of a second-person key reads the linked journal and is refused" "$ROOT/bin/fm-slack-check.sh" resolve 2000.000200@U0SYNTHSEC1
run "symlink target still untouched" cat "$W/elsewhere.json"
unset FM_SLACK_SECOND_USER
