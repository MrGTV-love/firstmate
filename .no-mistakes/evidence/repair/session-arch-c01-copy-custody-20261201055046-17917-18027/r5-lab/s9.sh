set -u
. "$1/reenter.sh"
mkbrief nest2; "$ROOT/bin/fm-spawn.sh" nest2 "$PROJ" --mode local-only --yolo off --harness 'sleep 900; true' 2>&1 | tail -1
WP=$(metaget parked worktree); N="$WP/.claude/worktrees/nest2"
git -C "$PROJ" worktree add -q -b fm/nest2-v2 "$N" main
echo "uncommitted edit" >> "$N/README.md"
sed -i.bak "s|^worktree=.*|worktree=$N|; s|^branch=.*|branch=fm/nest2-v2|" "$FM_HOME/state/nest2.meta"; rm "$FM_HOME/state/nest2.meta.bak"
echo "nest2 record: worktree=$(metaget nest2 worktree)"; echo "git status in copy:"; git -C "$N" status --short
echo "## teardown nest2 (uncommitted tracked edit; must refuse)"
"$ROOT/bin/fm-teardown.sh" nest2 > /tmp/r5-td5.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r5-td5.log | tail -6
echo "nest2 record present? $(ls "$FM_HOME/state/nest2.meta" 2>/dev/null || echo NO-RETIRED)"
echo "git status after:"; git -C "$N" status --short
