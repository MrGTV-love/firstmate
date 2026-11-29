#!/usr/bin/env bash
W=$1; H=$2
rm -rf "$H/data/review-scout" "$H/data/review-none"
run(){ echo "\$ fm-brief.sh $*"; out=$(FM_HOME=$H $W/bin/fm-brief.sh "$@" 2>&1); rc=$?; printf "%s\n" "$out" | sed "s#$H#<FM_HOME>#g" | tail -3; echo "[exit $rc]"; echo; }
run review-scout some-proj --scout --review-of reviewed-work
echo "--- record line in scaffolded brief:"; grep -n "Reviewed task record" "$H/data/review-scout/brief.md" | sed "s#$H#<FM_HOME>#g"; echo
run review-none some-proj --scout --review-of=none
echo "--- record line:"; grep -n "Reviewed task record" "$H/data/review-none/brief.md"; echo
run review-missing some-proj --scout --review-of no-such-task
run review-empty some-proj --scout --review-of empty-work
run review-ship some-proj --mode direct-PR --review-of reviewed-work
run review-slash some-proj --scout --review-of ../elsewhere
echo "--- task dirs in data/ after the refusals:"; ls "$H/data"
