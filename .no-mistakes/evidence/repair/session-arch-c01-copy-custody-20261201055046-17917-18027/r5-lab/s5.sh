set -u
. "$1/lab.sh"
echo "$FM_HOME" > /tmp/r5-labhome; echo "$TMUX_TMPDIR" > /tmp/r5-tmuxdir
# Session-lock oracle only: a fake ps reports this shell as a harness so it owns the lab home lock like a main Firstmate. Everything else is real.
FB=$FM_HOME/fakeps; mkdir -p $FB $FM_HOME/fake; echo $$ > $FM_HOME/fake/primary-pid
cat > $FB/ps <<'SH'
#!/usr/bin/env bash
primary=$(cat "$FM_HOME/fake/primary-pid")
case "$*" in
  "-o comm= -p $primary"|"-o args= -p $primary") printf 'omp\n' ;;
  "-o ppid= -p $primary") printf '1\n' ;;
  '-o comm= -p '*|'-o args= -p '*) printf 'bash\n' ;;
  '-o ppid= -p '*) printf '%s\n' "$primary" ;;
  *) /bin/ps "$@" ;;
esac
SH
chmod +x $FB/ps; echo $$ > $FM_HOME/state/.lock
snap() { echo "pool: $(poolstate | tr '\n' ' ')"; for i in x1 x2; do echo "$i worktree=$(metaget $i worktree) branch=$(metaget $i branch)"; done; }
ctl() { ( PATH=$FB:$PATH "$ROOT/bin/fm-control.sh" "$@" 2>&1 | grep -v '^●'; echo "rc=${PIPESTATUS[0]}" ) ; }
for i in x1 x2; do mkbrief $i; spawn $i 2>&1 | tail -1; done
W1=$(metaget x1 worktree); W2=$(metaget x2 worktree)
echo "## R1 reassociate x2 onto x1's slot root must refuse and change nothing"
snap > /tmp/r5-b1; ctl x2 reassociate --worktree "$W1" --note "lab: onto x1 root"; snap > /tmp/r5-a1; diff /tmp/r5-b1 /tmp/r5-a1 && echo "UNCHANGED"
echo "## R2 reassociate x2 onto a nested copy inside x1's enclosing pool slot must refuse and change nothing"
git -C "$W1" worktree add -q -b fm/x2-nested "$W1/.claude/n2" HEAD
snap > /tmp/r5-b2; ctl x2 reassociate --worktree "$W1/.claude/n2" --note "lab: into nested in x1 slot"; snap > /tmp/r5-a2; diff /tmp/r5-b2 /tmp/r5-a2 && echo "UNCHANGED"
git -C "$W1" worktree list
echo "## R3 control: reassociate x2 onto a disjoint copy outside the pool is accepted"
git -C "$PROJ" worktree add -q --detach "$FM_HOME/work/rep" HEAD
snap; ctl x2 reassociate --worktree "$FM_HOME/work/rep" --note "lab: move to disjoint copy"; snap
