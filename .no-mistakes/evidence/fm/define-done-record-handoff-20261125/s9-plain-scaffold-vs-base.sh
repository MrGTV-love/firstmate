#!/usr/bin/env bash
# Scaffold the same plain briefs (no --review-of) with the head and the base
# fm-brief.sh into two disposable homes, and diff them after path normalisation.
W=$1 BASE=$2 H=$3 HB=$4
for args in "plain-ship proj --mode direct-PR" "plain-nm proj --mode no-mistakes" "plain-scout proj --scout" "plain-sm --secondmate --no-projects"; do
  set -- $args; id=$1
  FM_SECONDMATE_CHARTER=charter FM_HOME=$H "$W/bin/fm-brief.sh" "$@" >/dev/null 2>&1; a=$?
  FM_SECONDMATE_CHARTER=charter FM_HOME=$HB "$BASE/bin/fm-brief.sh" "$@" >/dev/null 2>&1; b=$?
  echo "=== fm-brief.sh $args : head exit=$a base exit=$b"
  if diff <(sed "s#$H#<HOME>#g; s#$W#<ROOT>#g" "$H/data/$id/brief.md") <(sed "s#$HB#<HOME>#g; s#$BASE#<ROOT>#g" "$HB/data/$id/brief.md"); then
    echo "identical to base after path normalisation ($(wc -l < "$H/data/$id/brief.md") lines)"
  fi
done
