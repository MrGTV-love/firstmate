set -u
. "$1/lab.sh"
trap 'lab_down; echo "lab removed"' EXIT
echo "## HEAD $(git -C "$ROOT" rev-parse --short HEAD)  treehouse $(treehouse --version)"
mkbrief t1
echo "## S1 spawn (real fm-spawn.sh, real tmux, real treehouse)"; spawn t1 > /tmp/r9-sp.log 2>&1; echo "spawn rc=$?"; grep '^spawned' /tmp/r9-sp.log
echo "pool state:"; poolstate
W=$(metaget t1 worktree)
echo "retired sidecars:"; find "$FM_HOME" "$TREEHOUSE_ROOT" \( -name '.fm-slot-owner' -o -name 'acquisition-pane.tsv' -o -name '*.teardown-return-pending' \) | grep . || echo "(none)"
S=$(ls "$TREEHOUSE_ROOT"/.treehouse/*/treehouse-state.json)
echo "## S2 classify-pool is read-only"
snap() { { shasum "$S"; ls -laR "$FM_HOME/state" "$FM_HOME/data" | shasum; } | tr '\n' ' '; }
a=$(snap); custody classify-pool --home "$FM_HOME" --format table; custody classify-pool --home "$FM_HOME" --format heartbeat; b=$(snap)
[ "$a" = "$b" ] && echo "pool state, state/ and data/ unchanged" || echo CHANGED
echo "## S3 teardown of unlanded ship work"
( cd "$W" && { git symbolic-ref -q HEAD >/dev/null || git checkout -qb fm/t1; } && git branch --show-current && echo feat > feature.txt && git add feature.txt && git commit -qm feature )
H=$(git -C "$W" rev-parse HEAD)
"$ROOT/bin/fm-teardown.sh" t1 > /tmp/r9-td.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r9-td.log | grep -i "REFUSED\|unlanded\|merge" | head -6 | cut -c1-300
echo "record kept: $(ls "$FM_HOME/state/t1.meta")  HEAD intact: $([ "$(git -C "$W" rev-parse HEAD)" = "$H" ] && echo yes)"; poolstate
echo "## S4 after local merge, teardown completes and releases the lease"
"$ROOT/bin/fm-merge-local.sh" t1 > /tmp/r9-ml.log 2>&1; echo "merge-local rc=$?"; grep -v "^●" /tmp/r9-ml.log | tail -12 | cut -c1-400
"$ROOT/bin/fm-teardown.sh" t1 > /tmp/r9-td.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r9-td.log | grep -i "REFUSED\|complete\|return" | tail -5 | cut -c1-300
echo "record present: $([ -e "$FM_HOME/state/t1.meta" ] && echo yes || echo no)  main has commit: $(git -C "$PROJ" merge-base --is-ancestor $H main && echo yes)"
poolstate
