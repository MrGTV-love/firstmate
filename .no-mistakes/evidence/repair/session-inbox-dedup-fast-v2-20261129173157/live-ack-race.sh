#!/usr/bin/env bash
# Live adversarial race: a concurrent "worker" acknowledges (mv into handled/)
# the only matching unhandled record while fm_task_inbox_write_idempotent scans.
# Usage: <code-root> <scratch-dir> <iterations> <handled-history>
#  A) fire-and-forget resend must return the existing record (root or handled/
#     twin), never allocate a new sequence (dropped dedup).
#  B) ordinary steer with the same text as a fire-and-forget record must
#     allocate a NEW ordinary record, never collapse onto the fire-and-forget one.
set -u
CODE=$1 DIR=$2 ITER=${3:-100} HIST=${4:-400}
. "$CODE/bin/fm-task-inbox-lib.sh"
state="$DIR/state"; inbox="$state/t1.inbox"; mkdir -p "$inbox/handled"
for ((i = 1; i <= HIST; i++)); do
  printf -v f '%s/handled/%04d.msg' "$inbox" "$i"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\nrace text\nold %d\n' "$i" > "$f"
done
dropA=0 okA=0 collapseB=0 okB=0 errs=0
for ((k = 1; k <= ITER; k++)); do
  # A: only one matching record exists, fire-and-forget, about to be acked.
  textA=$'race text\nfaf '"$k"
  recA=$(fm_task_inbox_write "$state" t1 "$textA" fire-and-forget) || { errs=$((errs+1)); continue; }
  d=$(( (k * 7) % 25 ))
  ( perl -e "select(undef,undef,undef,$d/1000)"; mv "$recA" "$inbox/handled/" ) &
  mover=$!
  got=$(fm_task_inbox_write_idempotent "$state" t1 "$textA" fire-and-forget) || errs=$((errs+1))
  wait "$mover"
  if [ "${got##*/}" = "${recA##*/}" ]; then okA=$((okA+1)); else dropA=$((dropA+1)); echo "A drop k=$k want=${recA##*/} got=$got"; fi
  [ ! -e "$inbox/${got##*/}" ] || mv "$inbox/${got##*/}" "$inbox/handled/" 2>/dev/null

  # B: the only same-text record is fire-and-forget; an ordinary steer must not reuse it.
  textB=$'race text\nmixed '"$k"
  recB=$(fm_task_inbox_write "$state" t1 "$textB" fire-and-forget) || { errs=$((errs+1)); continue; }
  ( perl -e "select(undef,undef,undef,$d/1000)"; mv "$recB" "$inbox/handled/" ) &
  mover=$!
  got=$(fm_task_inbox_write_idempotent "$state" t1 "$textB") || errs=$((errs+1))
  wait "$mover"
  if [ "${got##*/}" != "${recB##*/}" ] && [ -f "$got" ] && ! fm_task_inbox_is_fire_and_forget "$got"; then
    okB=$((okB+1))
  else
    collapseB=$((collapseB+1)); echo "B collapse k=$k ff=${recB##*/} got=$got"
  fi
  [ ! -e "$got" ] || mv "$got" "$inbox/handled/" 2>/dev/null
done
echo "A fire-and-forget dedup under concurrent ack: ok=$okA dropped=$dropA"
echo "B ordinary-vs-fire-and-forget under concurrent ack: ok=$okB collapsed=$collapseB"
echo "errors=$errs leftover_tmp=$(find "$inbox" -maxdepth 1 -name '.dedup.*' | wc -l | tr -d ' ')"
