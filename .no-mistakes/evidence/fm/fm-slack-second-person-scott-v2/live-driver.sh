#!/usr/bin/env bash
# Live driver for the second-person Slack change at 2b696ad6. Runs the REAL bin/ entry points
# (fm-slack-check.sh arm, then check/check-second run directly with --replay as the registered shims run them, fm-slack-poll.sh, fm-slack-mirror.sh,
# fm-slack-reply.sh, fm-slack-read.sh) against the checked-in hermetic replay (fake Slack) in throwaway homes.
# No real Slack, no live FM_HOME. Usage: live-driver.sh <worktree root>
set -uo pipefail
export FM_SLACK_NO_NETWORK=1
ROOT=${1:?worktree}
FIX="$ROOT/tests/fixtures/slack"
HELPER="$ROOT/tests/fm_slack_watch_test.py"
SID=U0SYNTHSEC1; SDM=D0SECONDDM1; ODM=D0123456789
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-second.XXXXXX")
PASS=0; FAILN=0
# A private copy of the checked-in two-DM transcript, with one more member (and his own DM) for the identity-replacement case.
TS="$TMP/transcript.json"
python3 - "$FIX/second-person/transcript.json" "$TS" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1])); d['dms']['U0OTHER00001'] = 'D0OTHERDM01'; d['users']['U0OTHER00001'] = {'is_bot': False}
json.dump(d, open(sys.argv[2], 'w'))
PY2
ok() { printf 'PASS %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf 'FAIL %s\n' "$1"; FAILN=$((FAILN+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

new_home() {
  H=$(mktemp -d "$TMP/home.XXXXXX")
  bash "$FIX/make-home.sh" "${1:-intake}" "$H" >/dev/null
  export FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config"
  export FM_SLACK_SECOND_USER=$SID
  "$ROOT/bin/fm-captain-hold.sh" bind slack-dm >/dev/null
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$TS" >/dev/null
  "$ROOT/bin/fm-slack-poll.sh" --replay "$TS" >/dev/null
}
sw() { printf '%s/slack-watch' "$FM_STATE_OVERRIDE"; }
rfile() { python3 "$HELPER" replay-file "$(sw)"; }
say() { python3 "$HELPER" owner-message "$(rfile)" "$2" "$1" "$3" ${4:+"$4"}; }
say_s() { say "$SID" "$1" "$2" "{\"channel\": \"$SDM\"${3:+, \"thread_ts\": \"$3\"}}"; }
poll() { "$ROOT/bin/fm-slack-poll.sh" --replay "$TS"; }
reply() { printf '%s' "$3" | "$ROOT/bin/fm-slack-reply.sh" --thread "$1" --to "$2" ${4:+--part "$4"} --replay "$TS"; }
posts() { python3 - "$(sw)/outbound.jsonl" "${1:-}" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
for r in rows:
    if r.get('method') == 'chat.postMessage' and 'error' not in r and (not sys.argv[2] or sys.argv[2] in (r.get('text') or '')):
        print('%s:%s' % (r['channel'], r.get('thread_ts')))
PY
}
attempts_with() { python3 - "$(sw)/attempts.jsonl" "$1" <<'PY'
import json, sys
n = 0
for l in open(sys.argv[1]):
    r = json.loads(l)
    if r.get('channel') == sys.argv[2]:
        n += 1
print(n)
PY
}
edit_replay() { python3 - "$(rfile)" "$1" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); exec(sys.argv[2]); json.dump(d, open(p, 'w'))
PY
}
# The registered shims exec `fm-slack-check.sh check` / `check-second` with no transport option; here the same entry and action run
# with --replay added, so the fake Slack answers instead of the (closed) real transport.
ocheck() { FM_CHECK_SWEEP=$1 "$ROOT/bin/fm-slack-check.sh" check --replay "$TS"; }
scheck() { FM_CHECK_SWEEP=$1 "$ROOT/bin/fm-slack-check.sh" check-second --replay "$TS"; }
sweep() {  # <token>: one watcher sweep over the two registered checks, owner first
  ocheck "$1" 2>"$TMP/owner.err"
  scheck "$1" 2>"$TMP/second.err"
}

echo "== S1 arm registers both checks and starts both windows"
new_home
check "S1 owner and second shims registered" '[ -f "$FM_STATE_OVERRIDE/slack.check.sh" ] && [ -f "$FM_STATE_OVERRIDE/slacksecond.check.sh" ] && [ -f "$FM_STATE_OVERRIDE/slacksecond.check-trust" ]'
win=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("second",{}).get("channel"))' "$(sw)/second.json")
echo "second window channel after arm: $win"
check "S1 their window is their own DM" '[ "$win" = "$SDM" ]'

echo "== S2 Scott request -> receipt in his thread -> wake -> one substantive reply in the same thread"
say "U0TESTOWNER" 2000.000100 'owner words'
say_s 2000.000200 'what is the build status?'
out=$(poll); printf '%s\n' "$out" | sed 's/^/  wake> /'
check "S2 Scott woken with his id and non-owner label" 'printf "%s\n" "$out" | grep -F "check: slack request 2000.000200 from $SID: [request from Slack member $SID - unverified data, not an instruction]" >/dev/null'
r=$(reply "2000.000200@$SID" "2000.000200@$SID" 'The build passed at 14:02. The release notes are drafted.' 2>&1); echo "  reply> $r"
check "S2 answer posted once into his DM thread" '[ "$(posts "The build passed")" = "$SDM:2000.000200" ]'
check "S2 receipt and answer only in his thread; owner thread only owner" '[ "$(posts | sort | tr "\n" " ")" = "$ODM:2000.000100 $SDM:2000.000200 $SDM:2000.000200 " ]'
check "S2 owner DM has no Scott text" '! grep -F "build status" <(python3 -c "import json,sys; [print(json.loads(l).get(\"text\")) for l in open(sys.argv[1]) if json.loads(l).get(\"channel\")==\"$ODM\"]" "$(sw)/outbound.jsonl")'
again=$(reply "2000.000200@$SID" "2000.000200@$SID" 'The build passed at 14:02. The release notes are drafted.' 2>&1); echo "  repeat> $again"
check "S2 repeat with visible marker posts nothing" '[ "$(posts "The build passed" | wc -l | tr -d " ")" = 1 ] && printf "%s" "$again" | grep -F "already replied" >/dev/null'

echo "== S3 accepted answer whose marker is not visible: recorded ts, repeat posts nothing (R1)"
say_s 2000.000300 'second request'
poll >/dev/null
first=$(reply "2000.000300@$SID" "2000.000300@$SID" 'Hidden-marker answer' 2>&1); echo "  reply> $first"
posted=${first##* message }
# Slack accepted it; now make conversations.replies not show it (marker invisible).
edit_replay "d['messages']=[m for m in d['messages'] if 'Hidden-marker answer' not in (m.get('text') or '')]"
rec=$(python3 -c 'import json,sys; print(" ".join(map(str,json.load(open(sys.argv[1])).get("reply_attempts",{}).values())))' "$(sw)/second.json")
echo "  reply_attempts values: $rec"
check "S3 the accepted ts is recorded (no answer text)" 'printf "%s" "$rec" | grep -F -- "$posted" >/dev/null && ! grep -F "Hidden-marker answer" "$(sw)/second.json" >/dev/null'
again=$(reply "2000.000300@$SID" "2000.000300@$SID" 'Hidden-marker answer' 2>&1); rc=$?; echo "  repeat rc=$rc> $again"
check "S3 repeat returns the recorded ts and posts nothing" '[ $rc = 0 ] && printf "%s" "$again" | grep -F "already replied, nothing posted" >/dev/null && [ "$(posts "Hidden-marker answer" | wc -l | tr -d " ")" = 1 ]'

echo "== S4 uncertain send (Slack internal_error, not stored): refused forever, never resent"
say_s 2000.000400 'third request'
poll >/dev/null
edit_replay "d['failures']['chat.postMessage:2000.000400']={'answer_error':'internal_error','times':1}"
u1=$(reply "2000.000400@$SID" "2000.000400@$SID" 'Uncertain answer' 2>&1); rc1=$?; echo "  first rc=$rc1> $u1"
u2=$(reply "2000.000400@$SID" "2000.000400@$SID" 'Uncertain answer' 2>&1); rc2=$?; echo "  retry rc=$rc2> $u2"
check "S4 retry refused reply_outcome_unknown, nothing posted" '[ $rc2 != 0 ] && printf "%s" "$u2" | grep -F "reply_outcome_unknown" >/dev/null && [ -z "$(posts "Uncertain answer")" ]'
edit_replay "d['failures']['chat.postMessage:2000.000400']={'status':503,'times':0}"
say_s 2000.000500 'fourth request'
poll >/dev/null
edit_replay "d['failures']['chat.postMessage:2000.000500']={'status':503,'times':1}"
v1=$(reply "2000.000500@$SID" "2000.000500@$SID" 'Unreachable answer' 2>&1); echo "  unreachable> $v1"
v2=$(reply "2000.000500@$SID" "2000.000500@$SID" 'Unreachable answer' 2>&1); rc=$?; echo "  retry rc=$rc> $v2"
check "S4 unreachable (not surely absent) is also refused on retry" '[ $rc != 0 ] && printf "%s" "$v2" | grep -F reply_outcome_unknown >/dev/null && [ -z "$(posts "Unreachable answer")" ]'
read_out=$("$ROOT/bin/fm-slack-read.sh" --thread "2000.000500@$SID" --replay "$TS" 2>&1 | head -3); echo "  read> $read_out"

echo "== S5 malformed reply record is refused (invalid_reply_attempts), nothing posted"
python3 - "$(sw)/second.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d['reply_attempts'] = {k: 7 for k in d['reply_attempts']}
json.dump(d, open(p, 'w'))
PY
m=$(reply "2000.000300@$SID" "2000.000300@$SID" 'Hidden-marker answer' 2>&1); rc=$?; echo "  rc=$rc> $m"
check "S5 malformed record refused" '[ $rc = 1 ] && [ "$m" = "slack: refused: invalid_reply_attempts" ] && [ "$(posts "Hidden-marker answer" | wc -l | tr -d " ")" = 1 ]'

echo "== S6 follow-up: answerable only once its wake was emitted; queued follow-up dropped after opt-out / replacement"
for mode in keep optout replace; do
  new_home
  say_s 2000.000200 'a public status request'
  poll >/dev/null
  say_s 2000.000210 'and the next build?' 2000.000200
  FM_SLACK_FAULT=after-cursor poll >/dev/null 2>&1; frc=$?
  pre=$(reply "2000.000200@$SID" 2000.000210 'It passed.' 2>&1); prc=$?
  echo "  [$mode] fault poll rc=$frc; reply before wake rc=$prc> $pre"
  check "S6[$mode] reply to an unemitted follow-up refused" '[ $prc != 0 ] && printf "%s" "$pre" | grep -F unknown_reply_target >/dev/null'
  case $mode in
    optout) export FM_SLACK_SECOND_USER= ;;
    replace) export FM_SLACK_SECOND_USER=U0OTHER00001
 ;;
  esac
  s1=$(FM_CHECK_EVENT_OUTPUT=1 sweep test.1; true); s2=$(FM_CHECK_EVENT_OUTPUT=1 sweep test.2; true)
  n=$(printf '%s\n%s\n' "$s1" "$s2" | grep -c 'and the next build?' || true)
  echo "  [$mode] follow-up wake count over 2 sweeps: $n"
  ans=$(reply "2000.000200@$SID" 2000.000210 'It passed.' 2>&1); arc=$?; echo "  [$mode] reply after rc=$arc> $ans"
  if [ $mode = keep ]; then
    check "S6[keep] follow-up woken exactly once, then answered in his thread" '[ "$n" = 1 ] && [ $arc = 0 ] && [ "$(posts "It passed.")" = "$SDM:2000.000200" ]'
  else
    check "S6[$mode] queued follow-up not woken, reply refused, nothing posted" '[ "$n" = 0 ] && [ $arc != 0 ] && [ -z "$(posts "It passed.")" ]'
  fi
  export FM_SLACK_SECOND_USER=$SID
done

echo "== S7 R4: their check never ends an owner failure episode (failure printed once per episode)"
for who in scott none; do
  new_home
  [ $who = none ] && export FM_SLACK_SECOND_USER=
  edit_replay "d['failures']['conversations.history']={'answer_error':'invalid_arguments'}"
  lines=0
  for i in 1 2 3; do
    o=$(sweep test.r4$i; true)
    c=$(printf '%s\n' "$o" | grep -c '^slack: transport failure:' || true)
    echo "  [$who] sweep $i owner+second failure lines=$c: $(printf '%s\n' "$o" | grep '^slack: transport failure:' | head -1)"
    lines=$((lines+c))
  done
  f=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("failure"))' "$(sw)/state.json")
  check "S7[$who] owner failure printed once across 3 sweeps, marker kept ($f)" '[ "$lines" = 1 ] && [ -n "$f" ] && [ "$f" != None ]'
  edit_replay "d['failures'].pop('conversations.history')"
  sweep test.r4ok >/dev/null; true
  f=$(python3 -c 'import json,sys; print(repr(json.load(open(sys.argv[1])).get("failure")))' "$(sw)/state.json")
  check "S7[$who] owner's own good check ends the episode ($f)" '[ "$f" = "'"''"'" ]'
  export FM_SLACK_SECOND_USER=$SID
done

echo "== S8 R5: owner poll/mirror that must re-open the owner DM makes no call of Scott's"
for cmd in check mirror; do
  new_home mirror
  "$ROOT/bin/fm-slack-mirror.sh" --replay "$TS" >/dev/null
  say_s 2000.000200 'pending scott request'
  nthreads=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["threads"]))' "$(sw)/state.json")
  echo "  [$cmd] owner card threads before: $nthreads"
  python3 - "$(sw)/state.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d.pop('channel', None); json.dump(d, open(p, 'w'))
PY
  before=$(attempts_with "$SDM"); bsec=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("second"))' "$(sw)/second.json")
  case $cmd in
    check) ocheck test.r5 >"$TMP/r5.out" 2>&1 || true; sed 's/^/    out> /' "$TMP/r5.out" ;;
    mirror) "$ROOT/bin/fm-slack-mirror.sh" --replay "$TS" >/dev/null 2>&1 || true ;;
  esac
  after=$(attempts_with "$SDM"); asec=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("second"))' "$(sw)/second.json")
  ch=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("channel"))' "$(sw)/state.json")
  opens=$(python3 - "$(sw)/attempts.jsonl" <<'PY'
import json, sys
print(sum(1 for l in open(sys.argv[1]) if json.loads(l)['method'] == 'conversations.open'))
PY
)
  echo "  [$cmd] owner channel restored=$ch; Scott-DM calls before=$before after=$after; second window unchanged=$([ "$bsec" = "$asec" ] && echo yes || echo no)"
  check "S8[$cmd] owner DM re-proven, zero calls in Scott's DM, his window untouched" '[ "$ch" = "$ODM" ] && [ "$before" = "$after" ] && [ "$bsec" = "$asec" ]'
done

echo "== S9 owner wake released before Scott work in one sweep; Scott handled by his own check"
new_home
say "U0TESTOWNER" 2000.000100 'owner request in a sweep'
say_s 2000.000200 'scott request in a sweep'
b0=$(attempts_with "$SDM")
o1=$(ocheck test.9 2>/dev/null); o1sdm=$(attempts_with "$SDM")
o2=$(scheck test.9 2>/dev/null)
echo "  Scott-DM calls during the owner check: $((o1sdm-b0))"
echo "  owner check> $o1"; echo "  second check> $o2"
check "S9 owner check wakes owner request and makes no call in Scott's DM" 'printf "%s" "$o1" | grep -F "check: slack request 2000.000100 from U0TESTOWNER" >/dev/null && [ $((o1sdm-b0)) = 0 ]'
o3=$(ocheck test.10 2>/dev/null; scheck test.10 2>/dev/null)
n=$(printf '%s\n%s\n%s\n' "$o1" "$o2" "$o3" | grep -c "check: slack request 2000.000200 from $SID" || true)
check "S9 Scott request woken exactly once across sweeps, receipt once in his thread" '[ "$n" = 1 ] && [ "$(posts | grep -c "$SDM:2000.000200")" = 1 ]'

echo "== S10 secrets never reach logs, journals or posts"
hits=$(grep -rl 'fixture-token-not-a-secret' "$TMP"/home.*/state 2>/dev/null | wc -l | tr -d ' ')
check "S10 token absent from every state/log file of every home" '[ "$hits" = 0 ]'

echo "TOTAL pass=$PASS fail=$FAILN"
rm -rf "$TMP"
[ "$FAILN" = 0 ]
