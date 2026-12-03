# Run from a checkout root. Own nested copy holding a unique ignored file: what survives teardown?
set -u
. "$1/lab.sh"
echo "$FM_HOME" > /tmp/r5-labhome; echo "$TMUX_TMPDIR" > /tmp/r5-tmuxdir
echo "## code: $(git -C "$ROOT" log -1 --format='%h %s' | cut -c1-60)"
FB=$FM_HOME/fakeps; mkdir -p $FB $FM_HOME/fake; echo $$ > $FM_HOME/fake/primary-pid; echo $$ > $FM_HOME/state/.lock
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
chmod +x $FB/ps
mkbrief q1; spawn q1 2>&1 | tail -1
W=$(metaget q1 worktree); N="$W/.claude/worktrees/q1-nested"
git -C "$W" worktree add -q -b fm/q1-v2 "$N" HEAD
( cd "$N" && echo q > q.txt && git add q.txt && git commit -qm "q1 nested work" )
( PATH=$FB:$PATH "$ROOT/bin/fm-control.sh" q1 reassociate --worktree "$N" --note "work moved to nested copy" 2>&1 | grep -v '^●' | tail -2 )
printf 'unique-ignored-payload\n' > "$N/keep.secret"
echo "ignored file written: $N/keep.secret"
"$ROOT/bin/fm-merge-local.sh" q1 2>&1 | grep "^merged"
"$ROOT/bin/fm-teardown.sh" q1 > /tmp/r5-td8.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r5-td8.log | grep -i "preserv\|removed\|REFUSED\|remedy\|complete\|ignored" | cut -c1-420
echo "nested copy present? $(ls -d "$N" 2>/dev/null || echo removed)"
echo "files under the lab home holding the payload:"; grep -rl "unique-ignored-payload" "$FM_HOME" 2>/dev/null || echo "NONE - the ignored file no longer exists anywhere"
tmux kill-server 2>/dev/null; chmod -R u+w "$FM_HOME"; "$ROOT/bin/fm-lab-home.sh" teardown "$FM_HOME" && rm -rf "$FM_HOME" && echo "lab removed"
