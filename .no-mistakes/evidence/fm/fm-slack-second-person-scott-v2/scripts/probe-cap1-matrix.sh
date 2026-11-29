# Probe: does a healthy Scott request get woken by the slacksecond check while the owner's history read fails every sweep? (cap and owner load vary)
set -euo pipefail
WT=$1
. "$WT/tests/fm-slack-watch-helpers.sh"
SC=U0SYNTHSEC1
edit_replay() { python3 - "$(replay_file)" "$1" <<'PY'
import json, sys
p = sys.argv[1]; s = json.load(open(p)); exec(sys.argv[2]); json.dump(s, open(p, 'w'))
PY
}
run() {  # <cap> <owner-fails yes|no> <owner-waiting yes|no> <healthy-first-sweep yes|no>
  new_home intake "$1"
  T="$HOME_DIR/transcript.json"; cp "$FIX/second-person/transcript.json" "$T"
  bind
  env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-check.sh" arm --replay "$T" >/dev/null
  env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T" >/dev/null
  python3 "$HELPER" owner-message "$(replay_file)" 2000.000200 "$SC" 'Scott: build status?' '{"channel": "D0SECONDDM1"}'
  [ "$3" = yes ] && python3 "$HELPER" owner-message "$(replay_file)" 2000.000100 U0TESTOWNER 'owner request'
  local line='' k o s
  for k in 0 1 2 3 4 5; do
    if [ "$2" = yes ] && { [ "$4" = no ] || [ "$k" -ge 1 ]; }; then edit_replay "s['failures']['conversations.history'] = {'status': 503}"; fi
    o=$(env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP="p.$k" "$ROOT/bin/fm-slack-check.sh" check --replay "$T" 2>/dev/null || true)
    edit_replay "s['failures'].pop('conversations.history', None)"
    s=$(env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP="p.$k" "$ROOT/bin/fm-slack-check.sh" check-second --replay "$T" 2>/dev/null || true)
    line="$line [turn=$(jq -c "{turn:(.turn // .cap_turn), cap:.cap}" "$FM_STATE_OVERRIDE/slack-watch/second.json" 2>/dev/null)] s$k:$(printf '%s' "$s" | grep -c "request 2000.000200 from $SC" || true)/o$(printf '%s' "$o" | grep -c 'request 2000.000100' || true)"
  done
  printf 'cap=%-2s owner_fails=%-3s owner_waiting=%-3s healthy_first=%-3s | per sweep Scott-woken/owner-woken:%s\n' "$1" "$2" "$3" "$4" "$line"
}
run 1 yes yes no
run 1 yes no no
run 1 no no no
run 20 yes yes no
run 20 yes no no
run 20 no no no
