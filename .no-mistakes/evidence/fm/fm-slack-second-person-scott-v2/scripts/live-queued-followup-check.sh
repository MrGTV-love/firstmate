#!/usr/bin/env bash
# Live: the second person's standing check (fm-slack-check.sh check, fm-slack-check.sh check-second) is stopped by the product's
# test-only crash hook FM_SLACK_FAULT=before-emit after it journaled their follow-up and before it printed it, so the line is queued in
# their journal. Then: MODE=optout (setting emptied), replace (another id), keep (control). Each later sweep is the watcher's pair of
# checks (owner check, then check-second, same FM_CHECK_SWEEP). Real shell entry points, replay Slack, disposable temp home.
set -uo pipefail
ROOT=${ROOT:?}; MODE=${1:?optout|replace|keep}
export FM_SLACK_NO_NETWORK=1
FIX="$ROOT/tests/fixtures/slack"; HELPER="$ROOT/tests/fm_slack_watch_test.py"; CAPTAIN="$ROOT/bin/fm-captain-hold.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-queued.XXXXXX"); trap 'rm -rf "$WORK"' EXIT
SECOND=U0SYNTHSEC1; SDM=D0SECONDDM1
HOME_DIR="$WORK/home"; TS="$WORK/transcript.json"
jq '.dms["U0REPLACED1"]="D0REPLACED1" | .users["U0REPLACED1"]={"is_bot": false}' "$FIX/second-person/transcript.json" > "$TS"   # a real replacement member with its own DM
bash "$FIX/make-home.sh" intake "$HOME_DIR" >/dev/null
export FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_SLACK_SECOND_USER=$SECOND
SW="$FM_STATE_OVERRIDE/slack-watch"
"$CAPTAIN" bind slack-dm >/dev/null
"$ROOT/bin/fm-slack-check.sh" arm --replay "$TS" > "$WORK/arm.out" 2>&1; echo "arm rc=$? $(cat "$WORK/arm.out")"
N=0
sweep() {  # [extra env for their check]
  N=$((N+1)); local o s
  o=$(FM_CHECK_SWEEP=live.$N "$ROOT/bin/fm-slack-check.sh" check --replay "$TS" 2>&1); echo "sweep $N owner check rc=$?"; printf '%s\n' "$o" | sed '/^$/d; s/^/  | /'
  s=$(env FM_CHECK_SWEEP=live.$N ${1+"$@"} "$ROOT/bin/fm-slack-check.sh" check-second --replay "$TS" 2>&1); echo "sweep $N their check rc=$? ${*-}"; printf '%s\n' "$s" | sed '/^$/d; s/^/  | /'
  LAST="$o
$s"
}
sweep
RF=$(ls "$SW"/replay-state-*.json | head -1)
say() { python3 "$HELPER" owner-message "$RF" "$2" "$1" "$3" ${4:+"$4"}; }
say $SECOND 2000.000200 'a read-only request' "{\"channel\": \"$SDM\"}"
sweep; sweep
say $SECOND 2000.000250 'QUEUED-FOLLOWUP-TEXT what about the tests?' "{\"channel\": \"$SDM\", \"thread_ts\": \"2000.000200\"}"
sweep FM_SLACK_FAULT=before-emit
queued=$(jq -r '.outbox|map(select(test("QUEUED-FOLLOWUP-TEXT")))|length' "$SW/second.json")
echo "their outbox after the stopped check: $(jq -c '.outbox' "$SW/second.json")"
printed_in_stop=$(printf '%s\n' "$LAST" | grep -c 'QUEUED-FOLLOWUP-TEXT' || true)
case $MODE in optout) export FM_SLACK_SECOND_USER= ;; replace) export FM_SLACK_SECOND_USER=U0REPLACED1 ;; keep) : ;; esac
echo "mode=$MODE FM_SLACK_SECOND_USER=[$FM_SLACK_SECOND_USER]"
woke=0
for _ in 1 2; do sweep; woke=$((woke + $(printf '%s\n' "$LAST" | grep -c 'QUEUED-FOLLOWUP-TEXT' || true))); done
before_reenable=$woke
if [ "$MODE" != keep ]; then export FM_SLACK_SECOND_USER=$SECOND; echo "re-enabled $SECOND"; sweep; woke=$((woke + $(printf '%s\n' "$LAST" | grep -c 'QUEUED-FOLLOWUP-TEXT' || true))); fi
out=$(printf 'The tests passed.' | "$ROOT/bin/fm-slack-reply.sh" --thread 2000.000200@$SECOND --to 2000.000250 --replay "$TS" 2>&1); rrc=$?
echo "reply to the follow-up: rc=$rrc $out"
posted=$(jq -r 'select(.method=="chat.postMessage" and (.error|not) and .text=="The tests passed.") | .channel' "$SW/outbound.jsonl" | wc -l | tr -d ' ')
echo "DMs read during the run: $(jq -r 'select(.method=="conversations.history") | .channel' "$SW/attempts.jsonl" | sort | uniq -c | tr '\n' ' ')"
echo "their outbox at end: $(jq -c '.outbox' "$SW/second.json" 2>/dev/null)"
echo "RESULT mode=$MODE queued=$queued printed_by_stopped_check=$printed_in_stop woken_before_reenable=$before_reenable woken_total=$woke reply_rc=$rrc answer_posts=$posted"
