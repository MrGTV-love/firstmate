set -u
. "$1/reenter.sh"; FB=$FM_HOME/fakeps; echo $$ > $FM_HOME/fake/primary-pid; echo $$ > $FM_HOME/state/.lock
snap() { echo "pool: $(poolstate | tr '\n' ' ')"; for i in x1 x2; do echo "$i worktree=$(metaget $i worktree) branch=$(metaget $i branch) prior=$(metaget $i prior_worktree) released=$(metaget $i released_worktree)"; done; }
ctl() { ( PATH=$FB:$PATH "$ROOT/bin/fm-control.sh" "$@" 2>&1 | grep -v '^●'; echo "rc=${PIPESTATUS[0]}" ) ; }
W2=$(metaget x2 worktree)
git -C "$PROJ" worktree remove --force "$FM_HOME/work/rep"
git -C "$PROJ" worktree add -q -b fm/x2 "$FM_HOME/work/rep" HEAD; ( cd "$FM_HOME/work/rep" && echo moved > moved.txt && git add moved.txt && git commit -qm "moved work" )
echo "## R3 control: x2 -> disjoint branch copy outside the pool"
snap; ctl x2 reassociate --worktree "$FM_HOME/work/rep" --note "lab: move to disjoint copy"; snap
echo "pool slot 2 is leased to nobody now?"; echo "old slot 2 still exists: $(ls -d $W2 2>/dev/null)"
echo "## R4 reassociate x1 (branch fm/x1) onto x2's old pool slot root (unclaimed) with a real branch"
