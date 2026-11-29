#!/usr/bin/env bash
# Live: cap 1 (FM_SLACK_POLL_MAX_ANSWERS=1), both sides waiting. Each sweep is the watcher's pair of standing checks (fm-slack-check.sh check, then
# check-second, one FM_CHECK_SWEEP). The fake Slack (replay) fails the owner's conversations.history with a 503 only while the owner's check runs.
# VARIANT=theirfail: a clean first sweep (8+8), then their conversations.history fails (503) only while their check runs.
# VARIANT=first: failure from the first contested sweep (4+4 requests). VARIANT=later: a clean first sweep (8+8), then failures. VARIANT=control: no failure.
set -uo pipefail
ROOT=${ROOT:?}; VARIANT=${1:?first|later|control}
export FM_SLACK_NO_NETWORK=1 FM_SLACK_POLL_MAX_ANSWERS=1
FIX="$ROOT/tests/fixtures/slack"; HELPER="$ROOT/tests/fm_slack_watch_test.py"; CAPTAIN="$ROOT/bin/fm-captain-hold.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-cap1.XXXXXX"); trap 'rm -rf "$WORK"' EXIT
SECOND=U0SYNTHSEC1; OWNER=U0TESTOWNER; SDM=D0SECONDDM1
HOME_DIR="$WORK/home"; TS="$WORK/transcript.json"; cp "$FIX/second-person/transcript.json" "$TS"
bash "$FIX/make-home.sh" intake "$HOME_DIR" 1 >/dev/null
export FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_SLACK_SECOND_USER=$SECOND
SW="$FM_STATE_OVERRIDE/slack-watch"
"$CAPTAIN" bind slack-dm >/dev/null
"$ROOT/bin/fm-slack-check.sh" arm --replay "$TS" >/dev/null 2>&1
"$ROOT/bin/fm-slack-poll.sh" --replay "$TS" >/dev/null 2>&1
RF=$(ls "$SW"/replay-state-*.json | head -1)
n=0
add() { local who=$1 count=$2 i; for i in $(seq 1 "$count"); do n=$((n+1)); if [ "$who" = owner ]; then python3 "$HELPER" owner-message "$RF" "$((5000+n)).000100" $OWNER "owner request $n"; else python3 "$HELPER" owner-message "$RF" "$((5000+n)).000200" $SECOND "their request $n" "{\"channel\": \"$SDM\"}"; fi; done; }
failure() { python3 - "$RF" "$1" <<'PY'
import json, sys
p, on = sys.argv[1], sys.argv[2] == 'on'; d = json.load(open(p)); f = d.setdefault('failures', {})
f.update({'conversations.history': {'status': 503}}) if on else f.pop('conversations.history', None); json.dump(d, open(p, 'w'))
PY
}
row=""; orow=""
for k in 0 1 2 3 4 5; do
  if [ $k = 0 ]; then case $VARIANT in first) add owner 4; add second 4 ;; *) add owner 8; add second 8 ;; esac; fi
  fail=no; { [ "$VARIANT" = first ] || { [ "$VARIANT" = later ] && [ $k -ge 1 ]; }; } && fail=yes
  [ $fail = yes ] && failure on
  o=$(FM_CHECK_SWEEP=cap1.$k "$ROOT/bin/fm-slack-check.sh" check --replay "$TS" 2>&1); r1=$?
  [ $fail = yes ] && failure off
  tfail=no; [ "$VARIANT" = theirfail ] && [ $k -ge 1 ] && tfail=yes
  [ $tfail = yes ] && failure on
  s=$(FM_CHECK_SWEEP=cap1.$k "$ROOT/bin/fm-slack-check.sh" check-second --replay "$TS" 2>&1); r2=$?
  [ $tfail = yes ] && failure off
  both="$o
$s"
  ow=$(printf '%s\n' "$both" | grep -c "^check: slack request [0-9.]* from $OWNER" || true)
  sw=$(printf '%s\n' "$both" | grep -c "^check: slack request [0-9.]* from $SECOND" || true)
  tf=$(printf '%s\n' "$both" | grep -c 'transport failure' || true)
  turn=$(jq -r '.turn // "-"' "$SW/second.json")
  printf 'sweep %d owner_history_503=%s their_history_503=%s rc=%s/%s owner_woken=%s second_woken=%s transport_failure_lines=%s turn_after=%s\n' $k $fail $tfail $r1 $r2 $ow $sw $tf "$turn"
  row="$row $sw"; orow="$orow $ow"
done
set -- $row; prev=; over=0; total=0; maxwake=0
for w in "$@"; do total=$((total+w)); [ -n "$prev" ] && [ "$prev" = 0 ] && [ "$w" = 0 ] && over=$((over+1)); prev=$w; done
count_over() { local prev= over=0 w; for w in "$@"; do [ -n "$prev" ] && [ "$prev" = 0 ] && [ "$w" = 0 ] && over=$((over+1)); prev=$w; done; echo $over; }
case $VARIANT in
  first|later) echo "RESULT variant=$VARIANT (owner's own read fails: the metric is the healthy second person) second_woken_per_sweep=[$row ] two_consecutive_sweeps_without_second=$(count_over $row)" ;;
  theirfail) echo "RESULT variant=$VARIANT (their own read fails: the metric is the healthy owner) owner_woken_per_sweep=[$orow ] two_consecutive_sweeps_without_owner=$(count_over $orow)" ;;
  control) echo "RESULT variant=$VARIANT second_woken_per_sweep=[$row ] owner_woken_per_sweep=[$orow ] without_second=$(count_over $row) without_owner=$(count_over $orow)" ;;
esac
