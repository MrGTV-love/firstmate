# Adversarial reverse of T1: cap 1, both sides waiting from sweep 0; conversations.history fails (503) only while the slacksecond check runs (owner check healthy).
# Expected by the intent: the owner is never passed over on two consecutive sweeps because of Scott's failed read; owner wake stays first.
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
for n in 1 2 3 4 5 6; do python3 "$HELPER" owner-message "$(replay_file)" 2000.00010$n U0TESTOWNER "owner request $n"; done
for n in 0 1 2 3 4 5; do python3 "$HELPER" owner-message "$(replay_file)" 2000.00020$n "$SC" "Scott q$n" '{"channel": "D0SECONDDM1"}'; done
for k in 0 1 2 3 4 5 6 7; do
  o=$(env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP="v.$k" "$ROOT/bin/fm-slack-check.sh" check --replay "$T" 2>&1 || true)
  edit_replay "s['failures']['conversations.history'] = {'status': 503}"
  s=$(env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP="v.$k" "$ROOT/bin/fm-slack-check.sh" check-second --replay "$T" 2>&1 || true)
  edit_replay "s['failures'].pop('conversations.history', None)"
  echo "sweep $k owner check: [$(printf '%s' "$o" | grep -o 'request 2000.00010[0-9] from U0TESTOWNER\|transport failure: [a-z_]*' | tr '\n' ' ')] slacksecond: [$(printf '%s' "$s" | grep -o "request 2000.00020[0-9] from $SC\|transport failure: [a-z_]*\|slack[a-z]*: [a-z ]*failure[^ ]*" | tr '\n' ' ')]"
done
