# Repro: cap 1, both sides waiting, the owner's history read fails from the first sweep; Scott's calls are healthy.
# Expected by the intent: Scott is not passed over on two consecutive sweeps because of the owner's failed read.
set -euo pipefail
WT=$1
. "$WT/tests/fm-slack-watch-helpers.sh"
SC=U0SYNTHSEC1
edit_replay() { python3 - "$(replay_file)" "$1" <<'PY'
import json, sys
p = sys.argv[1]; s = json.load(open(p)); exec(sys.argv[2]); json.dump(s, open(p, 'w'))
PY
}
new_home intake 1
T="$HOME_DIR/transcript.json"; cp "$FIX/second-person/transcript.json" "$T"
bind
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-check.sh" arm --replay "$T" >/dev/null
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T" >/dev/null
python3 "$HELPER" owner-message "$(replay_file)" 2000.000100 U0TESTOWNER 'owner request'
python3 "$HELPER" owner-message "$(replay_file)" 2000.000200 "$SC" 'Scott: build status?' '{"channel": "D0SECONDDM1"}'
python3 "$HELPER" owner-message "$(replay_file)" 2000.000201 "$SC" 'Scott: second question' '{"channel": "D0SECONDDM1"}'; for n in 2 3 4 5; do python3 "$HELPER" owner-message "$(replay_file)" 2000.00020$n "$SC" "Scott q$n" '{"channel": "D0SECONDDM1"}'; done
dump() { python3 - "$FM_STATE_OVERRIDE/slack-watch/second.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print('    second.json:', json.dumps({k: d[k] for k in sorted(d) if k not in ('seen', 'outbox', 'pending', 'second', 'reply_attempts', 'followups') and not isinstance(d[k], (list,)) }, sort_keys=True)[:600])
PY
}
for k in 0 1 2 3 4 5 6 7; do
  edit_replay "s['failures']['conversations.history'] = {'status': 503}"
  o=$(env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP="r.$k" "$ROOT/bin/fm-slack-check.sh" check --replay "$T" 2>&1 || true)
  edit_replay "s['failures'].pop('conversations.history', None)"
  echo "sweep $k owner check: [$(printf '%s' "$o" | tr '\n' ' ')]"; dump
  s=$(env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP="r.$k" "$ROOT/bin/fm-slack-check.sh" check-second --replay "$T" 2>&1 || true)
  echo "sweep $k slacksecond: [$(printf '%s' "$s" | grep -o "request 2000.00020[0-9] from $SC" | tr '\n' ' ')]"; dump
done
