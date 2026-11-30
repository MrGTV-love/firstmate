#!/usr/bin/env bash
# Adversarial live race: reuses the work dir built by ab-remote-send.sh (lab
# homes, fake ssh, 1600+ handled records). For each round a fresh
# fire-and-forget id is sent, then the same id is resent while a "worker"
# acknowledges (mv into handled/) the unhandled record at a varied delay.
# Also sends an ordinary steer whose text equals a fire-and-forget payload to
# show it is never collapsed onto the fire-and-forget record.
# Usage: race-remote-send.sh <code-root> <work-dir> <rounds>
set -u
ROOT=$1; W=$2; R=$3
fb="$W/fakebin"; home="$W/home"; rhome="$W/rhome"
inbox="$rhome/state/parent-route/rsm.inbox"
send() {
  env -u HERDR_ENV -u HERDR_SESSION -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HERDR_CLIENT_SESSION -u FM_HERDR_RUNTIME \
    -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$fb/fake-ssh" FM_REMOTE_CODE_ROOT="$ROOT" \
    FM_TEST_NO_HERDR_SOCK="$W/no-herdr.sock" FM_TEST_HERDR_BIN="$fb/herdr" \
    "$ROOT/bin/fm-send.sh" "$@"
}
fails=0
for ((k = 1; k <= R; k++)); do
  id=$(printf 'feed%012x' "$k")
  send rsm --fire-and-forget "$id" "race round $k" > /dev/null 2>"$W/race.err" || { echo "round $k first send rc!=0: $(tail -1 "$W/race.err")"; fails=$((fails+1)); continue; }
  rec=$(grep -l "delivery=$id" "$inbox"/*.msg | head -1)
  delay=$(perl -e "printf '%.2f', ($k - 1) * 0.6")
  ( sleep "$delay"; mv "$rec" "$inbox/handled/" ) &
  mvpid=$!
  rc=0; out=$(send rsm --fire-and-forget "$id" "race round $k" 2>"$W/race.err") || rc=$?
  wait "$mvpid"
  n=$(grep -l "delivery=$id" "$inbox"/*.msg "$inbox"/handled/*.msg 2>/dev/null | wc -l | tr -d ' ')
  verdict=ok; [ "$rc" -eq 0 ] && [ "$n" -eq 1 ] || { verdict=FAIL; fails=$((fails+1)); }
  printf 'round %d  ack-delay=%ss  resend rc=%d  records-with-id=%d  %s\n' "$k" "$delay" "$rc" "$n" "$verdict"
done
# Ordinary steer whose visible text equals an existing fire-and-forget payload.
before=$(ls "$inbox"/*.msg "$inbox"/handled/*.msg | wc -l | tr -d ' ')
send rsm "race round 1" > /dev/null 2>"$W/ord.err"; rc=$?
after=$(ls "$inbox"/*.msg "$inbox"/handled/*.msg | wc -l | tr -d ' ')
new=$(ls "$inbox"/*.msg | tail -1)
mode=$(grep -q '^delivery=fire-and-forget$' "$new" && echo faf || echo ordinary)
printf 'ordinary steer "race round 1": rc=%d records %s -> %s  newest=%s delivery=%s\n' "$rc" "$before" "$after" "${new##*/}" "$mode"
[ "$rc" -eq 0 ] && [ "$after" -eq $((before+1)) ] && [ "$mode" = ordinary ] || fails=$((fails+1))
echo "leftover temp/lock files: $(find "$inbox" -maxdepth 1 \( -name '.dedup.*' -o -name '.staging.*' -o -name '.seq.lock*' \) | wc -l | tr -d ' ')"
echo "failures=$fails"
[ "$fails" -eq 0 ]
