set -u
. "$1/lab.sh"
echo "$FM_HOME" > /tmp/r5-labhome; echo "$TMUX_TMPDIR" > /tmp/r5-tmuxdir
echo "## HEAD $(git -C "$ROOT" rev-parse --short HEAD)"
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
mkbrief y1; spawn y1 2>&1 | tail -1
W=$(metaget y1 worktree)
( cd "$W" && { git checkout -q fm/y1 2>/dev/null || git checkout -qb fm/y1; } && echo one > one.txt && git add one.txt && git commit -qm "first unlanded" )
OLD=$(git -C "$W" rev-parse HEAD)
git -C "$PROJ" worktree add -q -b fm/y1-v2 "$FM_HOME/work/rep" main
echo "## reassociate y1 away from its pool slot (old HEAD ${OLD:0:12} is unlanded)"
( PATH=$FB:$PATH "$ROOT/bin/fm-control.sh" y1 reassociate --worktree "$FM_HOME/work/rep" --note "lab move" 2>&1 | grep -v '^●'; echo "rc=${PIPESTATUS[0]}" )
echo "record: worktree=$(metaget y1 worktree) prior=$(metaget y1 prior_worktree)"
echo "anchors:"; git -C "$PROJ" for-each-ref refs/fm/anchor --format='%(refname) %(objectname:short=12)'
echo "pool: $(poolstate | tr '\n' ' ')"
