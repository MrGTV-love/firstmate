#!/usr/bin/env bash
# Adversarial drive of the real Slack decision-plane CLI of one checkout (ROOT) in disposable homes.
# Usage: drive-adversarial.sh <ROOT> <workdir> [OTHER_ROOT]
# OTHER_ROOT, when given, is a second checkout used for the cross-version (upgrade / rollback) section:
# ROOT writes the journal, OTHER_ROOT then works on the same home.
# The Slack network is a checked-in replay transcript (--replay); FM_SLACK_NO_NETWORK closes the real transport.
set -uo pipefail
ROOT=$1; W=$2; OTHER=${3:-}
export FM_SLACK_NO_NETWORK=1
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE SLACK_BOT_TOKEN SLACK_APP_TOKEN SLACK_SIGNING_SECRET FM_SLACK_FAULT
FIX="$ROOT/tests/fixtures/slack"
CAPTAIN="$ROOT/bin/fm-captain-hold.sh"
INTAKE="$FIX/intake/transcript.json"
mkdir -p "$W"
norm() { sed -e "s#$ROOT#<ROOT>#g" -e "s#${OTHER:-@@none@@}#<OTHER>#g" -e "s#$W#<W>#g" -e 's#home\.[A-Za-z0-9]\{6\}#home.X#g'; }
run() {
  local label=$1; shift
  local out rc
  out=$("$@" 2>"$W/stderr"); rc=$?
  printf '## %s\nrc=%s\n--stdout--\n%s\n--stderr--\n%s\n' "$label" "$rc" "$out" "$(cut -c1-400 "$W/stderr")" | norm
}
new_home() {
  HOME_DIR=$(mktemp -d "$W/home.XXXXXX")
  bash "$FIX/make-home.sh" "$1" "$HOME_DIR" >/dev/null
  export FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config"
}
bind() { "$CAPTAIN" bind slack-dm >/dev/null; }
replay_file() { ls "$FM_STATE_OVERRIDE"/slack-watch/replay-state-*.json 2>/dev/null | head -1; }
edit_replay() { python3 - "$(replay_file)" "$@"; }
add_msg() {  # <ts> <text> [thread]
  edit_replay "$1" "$2" "${3:-}" <<'PY'
import json, sys
p, ts, text, thread = sys.argv[1:5]
d = json.load(open(p))
m = {"ts": ts, "user": "U0TESTOWNER", "text": text}
if thread: m["thread_ts"] = thread
d.setdefault("messages", []).append(m)
open(p, "w").write(json.dumps(d))
PY
}
fail_call() {  # <method> <status|clear>
  edit_replay "$1" "$2" <<'PY'
import json, sys
p, method, status = sys.argv[1:4]
d = json.load(open(p))
if status == "clear": d.get("failures", {}).pop(method, None)
else: d.setdefault("failures", {})[method] = {"status": int(status)}
open(p, "w").write(json.dumps(d))
PY
}
pending() { jq -c '[(.pending // [])[] | {kind, thread, state: (.state // null)}]' "$FM_STATE_OVERRIDE/slack-watch/state.json"; }
failed_home() {  # a home whose owner request 2000.000100 could not be acknowledged on 3 polls
  new_home intake; bind
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE" >/dev/null
  add_msg 2000.000100 'please check vernant d7'
  fail_call 'chat.postMessage:2000.000100' 400
  for _ in 1 2 3; do "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE" >/dev/null 2>&1; done
}
BIG=$(python3 -c 'print("9" * 5000)')

echo "# 1. disarm is the hard off switch even when poll settings cannot be parsed"
new_home arming; bind
for broken in 'FM_CHECK_INTERVAL=²' "FM_CHECK_INTERVAL=$BIG" "FM_SLACK_POLL_MAX_ANSWERS=$BIG" 'FM_SLACK_ALLOWED_AUTHORS=oops' 'SLACK_BOT_TOKEN='; do
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" >/dev/null
  run "armed files before [${broken:0:40}]" bash -c 'ls "$FM_STATE_OVERRIDE" | grep -c "check"'
  run "disarm under [${broken:0:40}]" env "$broken" "$ROOT/bin/fm-slack-check.sh" disarm
  run "armed files after [${broken:0:40}]" bash -c 'ls "$FM_STATE_OVERRIDE" | grep -c "check"'
done

echo "# 2. plane off (no bot token) plus over-long numeric settings: exit 0 and the failed request is still listed"
failed_home
run "pending rows" pending
run "poll, plane on, lists failed request" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
run "poll, token empty, cap 5000 digits" env SLACK_BOT_TOKEN= "FM_SLACK_POLL_MAX_ANSWERS=$BIG" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
run "poll, token empty, interval 5000 digits" env SLACK_BOT_TOKEN= "FM_CHECK_INTERVAL=$BIG" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
run "poll, token empty, interval superscript" env SLACK_BOT_TOKEN= 'FM_CHECK_INTERVAL=²' "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
run "poll, plane on, cap 5000 digits is refused, not a crash" env "FM_SLACK_POLL_MAX_ANSWERS=$BIG" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"

echo "# 3. full-width decimal cap is accepted"
new_home typed-reply; bind
run "poll with FM_SLACK_POLL_MAX_ANSWERS=３" env 'FM_SLACK_POLL_MAX_ANSWERS=３' "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"
new_home typed-reply; bind
run "poll with FM_SLACK_POLL_MAX_ANSWERS=² is refused" env 'FM_SLACK_POLL_MAX_ANSWERS=²' "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"

echo "# 4. a bad second journal does not block owner-only resolve; the second-person path still refuses it"
failed_home
SW="$FM_STATE_OVERRIDE/slack-watch"
rm -f "$SW/second.json"; printf '{not json' > "$SW/second.json"
run "resolve owner request, second.json malformed" "$ROOT/bin/fm-slack-check.sh" resolve 2000.000100
run "pending rows after resolve" pending
failed_home
SW="$FM_STATE_OVERRIDE/slack-watch"
rm -f "$SW/second.json"; printf '{}' > "$W/elsewhere.json"; ln -s "$W/elsewhere.json" "$SW/second.json"
run "resolve owner request, second.json is a symlink" "$ROOT/bin/fm-slack-check.sh" resolve 2000.000100
run "pending rows after resolve" pending
run "symlink target untouched" cat "$W/elsewhere.json"
run "second-person poll refuses the symlinked journal" env FM_SLACK_SECOND_USER=U0SYNTHSEC1 "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/second-person/transcript.json"
run "symlink target still untouched" cat "$W/elsewhere.json"
run "resolve of an unknown request is refused" "$ROOT/bin/fm-slack-check.sh" resolve 1234.000001
run "resolve of a malformed request is refused" "$ROOT/bin/fm-slack-check.sh" resolve nope

echo "# 5. request-path crash points: exit 75, then a clean rerun acknowledges and wakes exactly once"
for point in after-stage after-post record-write after-ack after-cursor before-emit; do
  new_home intake; bind
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE" >/dev/null
  add_msg 2000.000100 'please check vernant d7'
  run "request fault $point" env FM_SLACK_FAULT=$point "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
  run "rerun after $point" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
  run "third poll after $point is quiet" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
  run "posts in the request thread after $point" bash -c "jq -rs '[.[]|select(.method==\"chat.postMessage\" and .thread_ts==\"2000.000100\")]|length' \"\$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl\""
done

if [ -n "$OTHER" ]; then
  echo "# 6. cross-version: ROOT writes the journal, OTHER works on the same home"
  new_home mirror; bind
  run "ROOT mirror" "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"
  run "OTHER mirror again posts nothing new" "$OTHER/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"
  ts=$(jq -r 'first(.threads[] | select(.key=="open-a")) | .ts' "$FM_STATE_OVERRIDE/slack-watch/state.json")
  add_msg 900.000099 'go' "$ts"
  run "OTHER poll reads the reply in a ROOT-made thread" "$OTHER/bin/fm-slack-poll.sh" --replay "$FIX/mirror/transcript.json"
  run "card count" jq '.threads | length' "$FM_STATE_OVERRIDE/slack-watch/state.json"
  failed_home
  run "OTHER lists the ROOT-made failed request" "$OTHER/bin/fm-slack-poll.sh" --replay "$INTAKE"
  run "OTHER resolves it" "$OTHER/bin/fm-slack-check.sh" resolve 2000.000100
  run "pending rows" pending
  new_home intake; bind
  export FM_SLACK_SECOND_USER=U0SYNTHSEC1
  ST="$FIX/second-person/transcript.json"
  run "ROOT arm with second" "$ROOT/bin/fm-slack-check.sh" arm --replay "$ST"
  run "ROOT poll with second" "$ROOT/bin/fm-slack-poll.sh" --replay "$ST"
  edit_replay <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["messages"] += [{"ts": "2000.000100", "user": "U0TESTOWNER", "text": "owner words"},
                  {"ts": "2000.000200", "user": "U0SYNTHSEC1", "text": "second words", "channel": "D0SECONDDM1"}]
open(p, "w").write(json.dumps(d))
PY
  run "ROOT poll both requests" "$ROOT/bin/fm-slack-poll.sh" --replay "$ST"
  edit_replay <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["messages"] += [{"ts": "2000.000300", "user": "U0TESTOWNER", "text": "owner again"},
                  {"ts": "2000.000400", "user": "U0SYNTHSEC1", "text": "second again", "channel": "D0SECONDDM1"}]
open(p, "w").write(json.dumps(d))
PY
  run "OTHER poll takes the next two requests from ROOT-made owner and second journals" "$OTHER/bin/fm-slack-poll.sh" --replay "$ST"
  run "OTHER poll again is quiet" "$OTHER/bin/fm-slack-poll.sh" --replay "$ST"
  run "OTHER disarm" "$OTHER/bin/fm-slack-check.sh" disarm
  unset FM_SLACK_SECOND_USER
fi
