#!/usr/bin/env bash
# A second-person poll with a normal second.json, and with second.json replaced by a symlink.
# Usage: drive-second-symlink.sh <ROOT> <workdir>
# The Slack network is a checked-in replay transcript (--replay); FM_SLACK_NO_NETWORK closes the real transport.
set -uo pipefail
T=$1; W=$2
export FM_SLACK_NO_NETWORK=1
unset NO_MISTAKES_GATE SLACK_BOT_TOKEN
ST=$T/tests/fixtures/slack/second-person/transcript.json
for mode in plain symlink; do
  H=$W/$mode
  bash "$T/tests/fixtures/slack/make-home.sh" intake "$H" >/dev/null
  export FM_HOME=$H FM_STATE_OVERRIDE=$H/state FM_DATA_OVERRIDE=$H/data FM_CONFIG_OVERRIDE=$H/config FM_SLACK_SECOND_USER=U0SYNTHSEC1
  "$T/bin/fm-captain-hold.sh" bind slack-dm >/dev/null
  "$T/bin/fm-slack-check.sh" arm --replay "$ST" >/dev/null
  "$T/bin/fm-slack-poll.sh" --replay "$ST" >/dev/null
  S=$H/state/slack-watch
  if [ "$mode" = symlink ]; then
    mv "$S/second.json" "$W/second.json.real"
    printf '{}' > "$W/else.json"
    ln -s "$W/else.json" "$S/second.json"
  fi
  python3 - "$S"/replay-state-*.json <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["messages"] += [{"ts": "2000.000100", "user": "U0TESTOWNER", "text": "owner words"},
                  {"ts": "2000.000200", "user": "U0SYNTHSEC1", "text": "second words", "channel": "D0SECONDDM1"}]
open(p, "w").write(json.dumps(d))
PY
  echo "== $mode"
  "$T/bin/fm-slack-poll.sh" --replay "$ST"; echo "rc=$?"
  [ -L "$S/second.json" ] && echo "second.json: still a symlink" || echo "second.json: regular file"
  [ -f "$W/else.json" ] && echo "symlink target content: $(cat "$W/else.json")"
  jq -c '{failure}' "$S/state.json"
  echo "ack posts went to: $(jq -rs '[.[]|select(.method=="chat.postMessage")|.channel]|join(" ")' "$S/outbound.jsonl")"
done 2>&1 | sed "s#$W#<W>#g"
