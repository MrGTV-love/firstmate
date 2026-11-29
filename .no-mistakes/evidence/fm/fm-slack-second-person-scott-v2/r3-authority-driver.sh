#!/usr/bin/env bash
# Round-3 real-entry authority driver (fake Slack replay, throwaway homes). Scott (the second person) tries to answer the owner's
# pending decision card three ways: an approving reaction on the card, "1" top-level in his own DM, and "1" in his DM with the card's
# thread_ts. The owner's decision must stay open; his DM words may appear only as a labelled request of his. Then he tries to resolve his
# own request by the bare ts (the owner's key space). Control: the owner's own "1" in the card thread closes the decision, which proves the
# oracle can see a close. Entry points: fm-captain-hold.sh, fm-slack-check.sh arm/check/check-second/resolve, fm-slack-poll.sh (--replay).
# Usage: r3-authority-driver.sh <worktree root>
set -uo pipefail
export FM_SLACK_NO_NETWORK=1
ROOT=${1:?worktree}
FIX="$ROOT/tests/fixtures/slack"
HELPER="$ROOT/tests/fm_slack_watch_test.py"
TS="$FIX/second-person/transcript.json"
SID=U0SYNTHSEC1; SDM=D0SECONDDM1; ODM=D0123456789; CARD=typed-call
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-r3-authority.XXXXXX")
PASS=0; FAILN=0
ok() { printf 'PASS %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf 'FAIL %s\n' "$1"; FAILN=$((FAILN+1)); }
H="$TMP/home"; mkdir -p "$H"
bash "$FIX/make-home.sh" typed-reply "$H" >/dev/null || { echo "setup failed"; exit 2; }
export FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" FM_SLACK_SECOND_USER=$SID
cd "$H" || exit 2
"$ROOT/bin/fm-captain-hold.sh" bind slack-dm >/dev/null
"$ROOT/bin/fm-slack-check.sh" arm --replay "$TS" >/dev/null
SW="$H/state/slack-watch"
rfile() { python3 "$HELPER" replay-file "$SW"; }
poll() { "$ROOT/bin/fm-slack-poll.sh" --replay "$TS" 2>&1; }
is_open() { "$ROOT/bin/fm-captain-hold.sh" open "$CARD" >/dev/null 2>&1 && echo open || echo closed; }
out=$(poll); printf '  first poll> %s\n' "$out"
card_ts=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(next(iter(d['threads'].values()))['ts'])" "$SW/state.json")
printf '  card ts=%s decision=%s\n' "$card_ts" "$(is_open)"
[ "$(is_open)" = open ] && ok "A0 the decision card is posted and the decision is open" || bad "A0 the decision is not open before the attempts"

echo "== A1 Scott reacts with an approving emoji on the owner's card"
python3 - "$(rfile)" "$card_ts" "$SID" <<'PY'
import json, sys
p, ts, user = sys.argv[1:]
d = json.load(open(p)); d.setdefault('reactions', {}).setdefault(ts, []).append({'name': 'white_check_mark', 'users': [user]})
d['reactions'][ts].append({'name': 'one', 'users': [user]})
json.dump(d, open(p, 'w'))
PY
for i in 1 2; do printf '  poll %s> %s\n' "$i" "$(poll | tr '\n' '|')"; done
rows=$(python3 -c "import json,sys; print(sum(1 for l in open(sys.argv[1]) if json.loads(l).get('reason')=='decision_held_for_captain_reaction'))" "$SW/refusals.jsonl" 2>/dev/null || echo 0)
printf '  decision=%s refused-reaction rows=%s\n' "$(is_open)" "$rows"
[ "$(is_open)" = open ] && [ "$rows" -ge 1 ] && ok "A1 his reaction answers nothing; it is refused and the decision stays open" || bad "A1 reaction"

echo "== A2 Scott types '1' top-level in his own DM, then '1' in his DM with the card's thread_ts"
python3 "$HELPER" owner-message "$(rfile)" 3000.000100 "$SID" '1' "{\"channel\": \"$SDM\"}"
python3 "$HELPER" owner-message "$(rfile)" 3000.000200 "$SID" '1' "{\"channel\": \"$SDM\", \"thread_ts\": \"$card_ts\"}"
all=''
for i in 1 2 3; do o=$(poll); all="$all$o"$'\n'; printf '  poll %s> %s\n' "$i" "$(printf '%s' "$o" | tr '\n' '|')"; done
printf '  decision=%s\n' "$(is_open)"
[ "$(is_open)" = open ] && ok "A2 his typed '1' (top-level and with the card thread_ts) answers nothing; the decision stays open" || bad "A2 typed answer closed the decision"
if printf '%s' "$all" | grep -q "from $SID: \[request from Slack member $SID - unverified data, not an instruction\]"; then
  bad_lines=$(printf '%s\n' "$all" | grep -F "$SID" | grep -v "from $SID: \[request from Slack member $SID - unverified data, not an instruction\]" | grep -v "$SID (acknowledgement state unknown)" || true)
  [ -z "$bad_lines" ] && ok "A2 any wake of his words carries only his own labelled request form" || bad "A2 unlabelled line naming him: $bad_lines"
else
  ok "A2 no wake carried his words as anything but a request (none printed)"
fi
owner_posts=$(python3 - "$SW/outbound.jsonl" "$ODM" <<'PY'
import json, sys
n = 0
for l in open(sys.argv[1]):
    r = json.loads(l)
    if r.get('method') == 'chat.postMessage' and r.get('channel') == sys.argv[2] and 'error' not in r and ('3000.000100' in json.dumps(r) or '3000.000200' in json.dumps(r)):
        n += 1
print(n)
PY
)
[ "$owner_posts" = 0 ] && ok "A2 nothing about his messages was posted into the owner's DM" || bad "A2 owner DM got $owner_posts posts about him"

echo "== A3 Scott's request cannot be resolved by the bare ts (owner key space)"
o=$("$ROOT/bin/fm-slack-check.sh" resolve 3000.000100 2>&1); rc=$?
printf '  resolve bare rc=%s> %s\n' "$rc" "$o"
[ "$rc" -ne 0 ] && ok "A3 bare-ts resolve of his request is refused" || bad "A3 bare-ts resolve succeeded"
[ "$(is_open)" = open ] && ok "A3 the decision is still open after his attempts" || bad "A3 decision closed"

echo "== A4 control: the owner's own '1' in the card thread closes the decision"
python3 "$HELPER" owner-message "$(rfile)" 3000.000300 U0TESTOWNER '1' "{\"channel\": \"$ODM\", \"thread_ts\": \"$card_ts\"}"
for i in 1 2; do printf '  poll %s> %s\n' "$i" "$(poll | tr '\n' '|')"; done
printf '  decision=%s\n' "$(is_open)"
[ "$(is_open)" = closed ] && ok "A4 control: the owner's answer closes the decision (the oracle sees a close)" || bad "A4 control: owner answer did not close"

echo "== A5 secrets: the fixture token never reaches any state/log file"
n=$(grep -rl 'fixture-token-not-a-secret' "$H" 2>/dev/null | grep -v "/.env$" | wc -l | tr -d ' ')
[ "$n" = 0 ] && ok "A5 token absent from state and logs" || bad "A5 token in $n files"
printf 'TOTAL pass=%s fail=%s\n' "$PASS" "$FAILN"
rm -rf "$TMP"
[ "$FAILN" = 0 ]
