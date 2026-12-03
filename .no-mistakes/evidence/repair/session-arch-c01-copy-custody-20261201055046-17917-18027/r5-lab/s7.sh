set -u
. "$1/lab.sh"
echo "$FM_HOME" > /tmp/r5-labhome; echo "$TMUX_TMPDIR" > /tmp/r5-tmuxdir
echo "## HEAD $(git -C "$ROOT" rev-parse --short HEAD)"
for i in parked nest; do mkbrief $i; spawn $i 2>&1 | tail -1; done
WP=$(metaget parked worktree); N="$WP/.claude/worktrees/nest"
git -C "$PROJ" worktree add -q -b fm/nest-v2 "$N" main
( cd "$N" && echo unlanded > later.txt && git add later.txt && git commit -qm "unlanded local work" )
# Shared-root state: nest's record names a ship copy nested in the slot leased to task parked.
sed -i.bak "s|^worktree=.*|worktree=$N|; s|^branch=.*|branch=fm/nest-v2|" "$FM_HOME/state/nest.meta"; rm "$FM_HOME/state/nest.meta.bak"
echo "pool: $(poolstate | tr '\n' ' ')"; echo "nest record: worktree=$(metaget nest worktree) mode=$(metaget nest mode) kind=$(metaget nest kind)"
echo "unlanded commit: $(git -C "$N" log --oneline -1)  on main? $(git -C "$PROJ" merge-base --is-ancestor "$(git -C "$N" rev-parse HEAD)" main && echo yes || echo NO)"
echo "## teardown nest (ship with an unlanded commit; must refuse)"
"$ROOT/bin/fm-teardown.sh" nest > /tmp/r5-td3.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r5-td3.log | tail -8
echo "nest record present? $(ls "$FM_HOME/state/nest.meta" 2>/dev/null || echo NO-RETIRED)"
echo "nest copy present? $(ls -d "$N" 2>/dev/null || echo gone)"; echo "pool: $(poolstate | tr '\n' ' ')"
