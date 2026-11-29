set -euo pipefail
WT=$1
. "$WT/tests/fm-slack-watch-helpers.sh"
SC=U0SYNTHSEC1
new_home intake 20
T="$HOME_DIR/transcript.json"; cp "$FIX/second-person/transcript.json" "$T"
bind
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-check.sh" arm --replay "$T"
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T"
jq -c 'del(.seen)|keys' "$FM_STATE_OVERRIDE/slack-watch/state.json"
jq -r '.channel' "$FM_STATE_OVERRIDE/slack-watch/state.json"
ls "$FM_STATE_OVERRIDE"
python3 - "$FM_STATE_OVERRIDE/slack-watch/state.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d.pop('channel', None); json.dump(d, open(p, 'w'))
PY
set +e
env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP=lab.1 "$ROOT/bin/fm-slack-check.sh" check --replay "$T"; echo "rc=$?"
set -e
jq -r '.channel' "$FM_STATE_OVERRIDE/slack-watch/state.json"
tail -3 "$FM_STATE_OVERRIDE/slack-watch/attempts.jsonl"
