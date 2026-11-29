# Live R4 with proof the slacksecond check ran its pass: Slack calls on Scott's DM counted around it; owner fails every sweep.
set -euo pipefail
WT=$1
. "$WT/tests/fm-slack-watch-helpers.sh"
SC=U0SYNTHSEC1
new_home intake 20
T="$HOME_DIR/transcript.json"; cp "$FIX/second-person/transcript.json" "$T"
bind
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-check.sh" arm --replay "$T" >/dev/null
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T" >/dev/null
edit_replay() { python3 - "$(replay_file)" "$1" <<'PY'
import json, sys
p = sys.argv[1]; s = json.load(open(p)); exec(sys.argv[2]); json.dump(s, open(p, 'w'))
PY
}
theirs() { python3 -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if json.loads(l).get("channel")=="D0SECONDDM1"))' "$FM_STATE_OVERRIDE/slack-watch/attempts.jsonl"; }
chk() { env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP="lab.$1" "$ROOT/bin/fm-slack-check.sh" "$2" --replay "$T" 2>/dev/null || echo "[rc=$?]"; }
python3 "$HELPER" owner-message "$(replay_file)" 2000.000200 "$SC" 'Scott: build status?' '{"channel": "D0SECONDDM1"}'
total=0
for k in 1 2 3; do
  edit_replay "s['failures']['conversations.history'] = {'status': 503}"
  o=$(chk $k check)
  edit_replay "s['failures'].pop('conversations.history', None)"
  b0=$(theirs); s=$(chk $k check-second); b1=$(theirs)
  n=$(printf '%s\n' "$o" | grep -c 'slack: transport failure' || true); total=$((total + n))
  printf 'sweep %s | owner check: [%s] | slacksecond: [%s] | Slack calls on Scott DM during slacksecond: %s | owner state.failure: %s\n' \
    "$k" "$o" "$s" "$((b1 - b0))" "$(jq -r '.failure' "$(state_file)")"
done
echo "owner failure lines printed across 3 failing sweeps: $total"
