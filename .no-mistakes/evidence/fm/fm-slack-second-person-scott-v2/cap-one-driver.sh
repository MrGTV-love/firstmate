#!/usr/bin/env bash
# Cap-one fairness at the real entry (fm-slack-check.sh check / check-second with --replay, as the registered shims run them), fake Slack only.
# Cap 1 (make-home.sh intake <home> 1). Eight requests on each side up front, so both sides wait at every sweep. In sweeps 1..5 ONE side's
# conversations.history read fails (Slack 503 -> unreachable) during that side's own check only. Fairness: the OTHER, healthy side is never
# passed over on two consecutive sweeps, and no sweep takes in more than the cap. Usage: cap-one-driver.sh <worktree root>
set -uo pipefail
export FM_SLACK_NO_NETWORK=1
ROOT=${1:?worktree}
FIX="$ROOT/tests/fixtures/slack"; TS="$FIX/second-person/transcript.json"; HELPER="$ROOT/tests/fm_slack_watch_test.py"
SID=U0SYNTHSEC1; SDM=D0SECONDDM1; ODM=D0123456789
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-capone.XXXXXX")
fails=0
taken() { python3 - "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" "$1" <<'PY'
import json, sys
print(sum(1 for l in open(sys.argv[1]) if (r := json.loads(l)).get('method') == 'chat.postMessage' and 'error' not in r and r.get('channel') == sys.argv[2]
          and str(r.get('thread_ts', '')).startswith('5')))
PY
}
fail_rule() { python3 - "$(python3 "$HELPER" replay-file "$FM_STATE_OVERRIDE/slack-watch")" "$1" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
if sys.argv[2] == 'on':
    d['failures']['conversations.history'] = {'status': 503}
else:
    d['failures'].pop('conversations.history', None)
json.dump(d, open(p, 'w'))
PY
}
for failing in owner second; do
  H=$(mktemp -d "$TMP/home.XXXXXX"); bash "$FIX/make-home.sh" intake "$H" 1 >/dev/null
  export FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" FM_SLACK_SECOND_USER=$SID
  "$ROOT/bin/fm-captain-hold.sh" bind slack-dm >/dev/null
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$TS" >/dev/null
  "$ROOT/bin/fm-slack-poll.sh" --replay "$TS" >/dev/null
  rf=$(python3 "$HELPER" replay-file "$H/state/slack-watch")
  for n in 1 2 3 4 5 6 7 8; do
    python3 "$HELPER" owner-message "$rf" "50$n.000100" U0TESTOWNER "owner request $n"
    python3 "$HELPER" owner-message "$rf" "50$n.000200" "$SID" "their request $n" '{"channel": "D0SECONDDM1"}'
  done
  seq_line=""; o_prev=0; s_prev=0; prev_got=""
  for k in 0 1 2 3 4 5 6; do
    [ $k -ge 1 ] && [ $k -le 5 ] && [ $failing = owner ] && fail_rule on
    o_out=$(FM_CHECK_SWEEP=cap.$failing.$k "$ROOT/bin/fm-slack-check.sh" check --replay "$TS" 2>&1)
    fail_rule off
    [ $k -ge 1 ] && [ $k -le 5 ] && [ $failing = second ] && fail_rule on
    s_out=$(FM_CHECK_SWEEP=cap.$failing.$k "$ROOT/bin/fm-slack-check.sh" check-second --replay "$TS" 2>&1)
    fail_rule off
    o_now=$(taken "$ODM"); s_now=$(taken "$SDM")
    got=""; [ $((o_now-o_prev)) -gt 0 ] && got="${got}O"; [ $((s_now-s_prev)) -gt 0 ] && got="${got}S"
    [ -z "$got" ] && got="-"
    total=$(( (o_now-o_prev) + (s_now-s_prev) ))
    note=$(printf '%s\n%s\n' "$o_out" "$s_out" | grep -o 'transport failure: [a-z_]*\|second person window failure: [a-z_]*' | sort -u | tr '\n' ',')
    echo "  [$failing fails] sweep $k: taken in=$got (owner +$((o_now-o_prev)), second +$((s_now-s_prev))) notices=[$note]"
    [ $total -le 1 ] || { echo "  FAIL over the cap of 1 at sweep $k"; fails=$((fails+1)); }
    if [ $k -ge 1 ] && [ -n "$prev_got" ]; then
      healthy=$([ $failing = owner ] && echo S || echo O)
      case "$prev_got$got" in *"$healthy"*) ;; *) echo "  FAIL healthy side $healthy passed over on sweeps $((k-1)) and $k"; fails=$((fails+1)) ;; esac
    fi
    prev_got=$got; o_prev=$o_now; s_prev=$s_now; seq_line="$seq_line $got"
  done
  echo "[$failing fails] sequence:$seq_line"
done
rm -rf "$TMP"
echo "cap-one fails=$fails"
[ $fails = 0 ]
