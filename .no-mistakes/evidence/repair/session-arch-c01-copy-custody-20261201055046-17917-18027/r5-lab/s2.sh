set -u
. "$1/reenter.sh"
WT=$(metaget t1 worktree); S=$(ls "$TREEHOUSE_ROOT"/.treehouse/*/treehouse-state.json)
echo "## S2 classify-pool: reports LIVE, writes nothing to the pool state"
h1=$(shasum "$S"|cut -c1-12); custody classify-pool --home "$FM_HOME"; echo "rc=$?"; echo "state hash before=$h1 after=$(shasum "$S"|cut -c1-12)"
echo "## S3 teardown refuses unlanded work"
( cd "$WT" && git checkout -q fm/t1 2>/dev/null || git checkout -qb fm/t1; echo feature > feature.txt; git add feature.txt; git commit -qm "feature work"; echo secret > keep.local )
git -C "$WT" log --oneline | head -2
"$ROOT/bin/fm-teardown.sh" t1 > /tmp/r5-td1.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r5-td1.log | tail -14
echo "after refusal: meta=$(ls "$FM_HOME/state/t1.meta")"; poolstate; git -C "$WT" log --oneline | head -1; ls "$WT"
echo "## S4 land (local-only merge) then teardown releases the slot"
rm "$WT/keep.local"
"$ROOT/bin/fm-merge-local.sh" t1 > /tmp/r5-merge.log 2>&1; echo "merge rc=$?"; grep -v '^●' /tmp/r5-merge.log | tail -5
git -C "$PROJ" log --oneline main | head -2
"$ROOT/bin/fm-teardown.sh" t1 > /tmp/r5-td2.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r5-td2.log | tail -14
echo "after landed teardown: meta present? $(ls "$FM_HOME/state/t1.meta" 2>/dev/null || echo no)"; poolstate
