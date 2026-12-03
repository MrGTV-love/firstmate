set -u
. "$1/reenter.sh"
mkbrief a5; spawn a5 2>&1 | tail -1
W4=$(metaget a4 worktree); W5=$(metaget a5 worktree); echo "a4 slot=$W4"; echo "a5 slot=$W5"
snap() { poolstate | tr '\n' ' '; echo; echo "a5 meta worktree=$(metaget a5 worktree)"; }
echo "## R1 reassociate a5 onto a4's slot root (held by another task) must refuse"
snap; ( "$ROOT/bin/fm-control.sh" a5 reassociate --worktree "$W4" --note "lab: move onto a4 slot" 2>&1 | grep -v '^●' | tail -6; echo "rc=${PIPESTATUS[0]}" ); snap
echo "## R2 reassociate a5 onto a nested copy inside a4's enclosing pool slot must refuse"
git -C "$W4" worktree add -q --detach "$W4/.claude/nested-r2" HEAD 2>&1
snap; ( "$ROOT/bin/fm-control.sh" a5 reassociate --worktree "$W4/.claude/nested-r2" --note "lab: move into nested in a4 slot" 2>&1 | grep -v '^●' | tail -6; echo "rc=${PIPESTATUS[0]}" ); snap
echo "## R3 reassociate a5 onto a fresh disjoint leased slot is accepted and old slot is preserved"
git -C "$PROJ" worktree list | head -3
