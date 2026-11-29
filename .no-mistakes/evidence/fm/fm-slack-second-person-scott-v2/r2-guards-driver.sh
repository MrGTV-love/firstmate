#!/usr/bin/env bash
# Round-2 real-entry guard driver (fake Slack replay, throwaway homes). Drives bin/fm-captain-hold.sh, fm-slack-check.sh arm/check/check-second,
# fm-slack-poll.sh as the registered shims run them (with --replay). Cases: G1 unbind before their check, G2 their DM swapped after arm,
# G3 legacy `clear` mark on an attempted receipt. Usage: r2-guards-driver.sh <worktree root>
set -uo pipefail
export FM_SLACK_NO_NETWORK=1
ROOT=${1:?worktree}; FIX="$ROOT/tests/fixtures/slack"; HELPER="$ROOT/tests/fm_slack_watch_test.py"; TS="$FIX/second-person/transcript.json"
SID=U0SYNTHSEC1; SDM=D0SECONDDM1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-r2-guards.XXXXXX"); PASS=0; FAILN=0
ok() { printf 'PASS %s\n' "$1"; PASS=$((PASS+1)); }; bad() { printf 'FAIL %s\n' "$1"; FAILN=$((FAILN+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
new_home() {
  H=$(mktemp -d "$TMP/home.XXXXXX"); bash "$FIX/make-home.sh" intake "$H" >/dev/null
  export FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" FM_SLACK_SECOND_USER=$SID
  "$ROOT/bin/fm-captain-hold.sh" bind slack-dm >/dev/null
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$TS" >/dev/null
  "$ROOT/bin/fm-slack-poll.sh" --replay "$TS" >/dev/null
}
sw() { printf '%s/slack-watch' "$FM_STATE_OVERRIDE"; }
rfile() { python3 "$HELPER" replay-file "$(sw)"; }
say_s() { python3 "$HELPER" owner-message "$(rfile)" "$1" "$SID" "$2" "{\"channel\": \"${3:-$SDM}\"}"; }
edit_replay() { python3 - "$(rfile)" "$1" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); exec(sys.argv[2]); json.dump(d, open(p, 'w'))
PY
}
posts_to() { python3 - "$(sw)/outbound.jsonl" "$1" <<'PY'
import json, sys
print(sum(1 for l in open(sys.argv[1]) if (r := json.loads(l)).get('method') == 'chat.postMessage' and 'error' not in r and r.get('thread_ts') == sys.argv[2]))
PY
}
calls_in() { python3 - "$(sw)/outbound.jsonl" "$1" <<'PY'
import json, sys
print(sum(1 for l in open(sys.argv[1]) if json.loads(l).get('channel') in sys.argv[2].split(',')))
PY
}
scheck() { FM_CHECK_SWEEP=$1 "$ROOT/bin/fm-slack-check.sh" check-second --replay "$TS" 2>&1; }
ocheck() { FM_CHECK_SWEEP=$1 "$ROOT/bin/fm-slack-check.sh" check --replay "$TS" 2>&1; }

echo "== G1 unbind: their request is neither acknowledged nor woken, and no call is made in their DM, while the source is unbound"
new_home; say_s 2100.000200 'request while unbound'
"$ROOT/bin/fm-captain-hold.sh" unbind slack-dm >/dev/null 2>&1; echo "  unbind rc=$?"
before=$(calls_in "$SDM"); o=$(ocheck g1.1); s=$(scheck g1.1); after=$(calls_in "$SDM")
echo "  owner check> ${o//$'\n'/|}"; echo "  second check> ${s//$'\n'/|}"; echo "  calls in their DM before=$before after=$after receipts=$(posts_to 2100.000200)"
check "G1 no receipt, no wake, no call in their DM while unbound" '[ "$(posts_to 2100.000200)" = 0 ] && ! printf "%s" "$s$o" | grep -q "2100.000200" && [ "$before" = "$after" ]'

echo "== G2 their DM is swapped after arm (conversations.open now answers another channel): fails closed, nothing posted in either DM"
# Their DM mapping lives in the --replay transcript; a private copy for G2 alone is swapped after arm.
TS_ORIG=$TS; TS="$TMP/transcript-g2.json"; cp "$TS_ORIG" "$TS"
new_home; say_s 2200.000200 'request before the swap'
python3 - "$TS" "$SID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1])); d['dms'][sys.argv[2]] = 'D0SWAPPED01'; json.dump(d, open(sys.argv[1], 'w'))
PY2
say_s 2200.000300 'request in the swapped DM' D0SWAPPED01
o=$(ocheck g2.1); s=$(scheck g2.1); s2=$(scheck g2.2)
echo "  second check 1> ${s//$'\n'/|}"; echo "  second check 2> ${s2//$'\n'/|}"
echo "  receipts old-thread=$(posts_to 2200.000200) swapped-thread=$(posts_to 2200.000300); posts into D0SWAPPED01 total=$(python3 -c "import json,sys;print(sum(1 for l in open(sys.argv[1]) if (r:=json.loads(l)).get('method')=='chat.postMessage' and r.get('channel')=='D0SWAPPED01'))" "$(sw)/outbound.jsonl")"
check "G2 no receipt and no wake in either DM after the swap" '[ "$(posts_to 2200.000200)" = 0 ] && [ "$(posts_to 2200.000300)" = 0 ] && ! printf "%s" "$s$s2" | grep -q "check: slack request 2200"'
TS=$TS_ORIG

echo "== G3 legacy clear mark on an attempted receipt of theirs never lets it be posted again"
new_home; say_s 2300.000200 'request whose receipt answer is lost'
edit_replay "d.setdefault('failures', {})['chat.postMessage:2300.000200'] = {'answer_error': 'internal_error', 'applied': True, 'times': 1}"
ocheck g3.1 >/dev/null; s1=$(scheck g3.1); echo "  first second check> ${s1//$'\n'/|}  receipts=$(posts_to 2300.000200)"
python3 - "$(sw)/second.json" <<'PY'
import json, sys
p = sys.argv[1]; j = json.load(open(p))
rows = [r for r in j.get('pending', []) if isinstance(r, dict) and r.get('thread') == '2300.000200']
print('  row before edit: attempted=%r ack_unknown=%r' % (rows[0].get('attempted'), rows[0].get('ack_unknown')) if rows else '  NO ROW')
for r in rows: r['clear'] = True
json.dump(j, open(p, 'w'))
PY
w=0; for n in 2 3; do ocheck g3.$n >/dev/null; s=$(scheck g3.$n); echo "  second check $n> ${s//$'\n'/|}"; w=$((w + $(printf '%s\n' "$s" | grep -c "check: slack request 2300.000200 from $SID"))); done
echo "  receipts in thread=$(posts_to 2300.000200) wakes=$w"
check "G3 exactly one receipt in Slack, request woken once" '[ "$(posts_to 2300.000200)" = 1 ] && [ "$w" = 1 ]'

echo "== G4 secrets: the fixture token never reaches any state/log file"
# The token's own input file (<home>/.env, written by make-home.sh) is excluded; every other file of every home is scanned.
files=$(grep -rl 'fixture-token-not-a-secret' "$TMP"/home.* 2>/dev/null | grep -v '/\.env$'); leak=$(printf '%s' "$files" | grep -c . || true)
echo "  files holding the token, other than each home's .env: $leak ${files//$'\n'/ }"
check "G4 token absent from state and logs" '[ "$leak" = 0 ]'
rm -rf "$TMP"
echo "TOTAL pass=$PASS fail=$FAILN"
[ $FAILN = 0 ]
