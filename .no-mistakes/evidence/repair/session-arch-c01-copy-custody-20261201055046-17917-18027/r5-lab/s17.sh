# Own prior nested copy holding a unique ignored file: teardown must preserve it by content before removal.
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
git -C "$W" checkout -q -b fm/q1-root fm/q1-v2
( PATH=$FB:$PATH "$ROOT/bin/fm-control.sh" q1 reassociate --worktree "$W" --note "work moved back to the slot root" 2>&1 | grep -v '^●' | tail -1 )
echo "record: worktree=$(metaget q1 worktree) prior=$(metaget q1 prior_worktree)"
printf 'unique-ignored-payload\n' > "$N/keep.secret"
echo "sha256 before teardown: $(shasum -a 256 "$N/keep.secret" | cut -d' ' -f1)"
echo "ignored file written: $N/keep.secret"
"$ROOT/bin/fm-merge-local.sh" q1 2>&1 | grep "^merged\|REFUSED\|error"
# Vernant creation lock on the own nested copy; the closeout driver is an external repo script, so a minimal lab one stands in for it.
sleep 0.1 & DEAD=$!; wait $DEAD
git -C "$PROJ" worktree lock --reason "vernant-session-active owner=launcher:$DEAD launcher=$DEAD" "$N"
printf 'scripts/\n' >> "$(git -C "$W" rev-parse --path-format=absolute --git-path info/exclude)"
mkdir -p "$W/scripts/git-stability"
cat > "$W/scripts/git-stability/closeout_pr.py" <<'SH'
[ "${3:-}" = --execute-cleanup ] || { echo '{"allowed": true}'; exit 0; }
git worktree unlock "$2" && git worktree remove "$2"
SH
printf '#!/usr/bin/env bash\nexec bash "$@"\n' > "$FM_HOME/vpy"; chmod +x "$FM_HOME/vpy"; export FM_TEARDOWN_VERNANT_PYTHON=$FM_HOME/vpy
"$ROOT/bin/fm-teardown.sh" q1 > /tmp/r5-td8.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r5-td8.log | grep -i "preserv\|removed\|REFUSED\|remedy\|complete\|ignored" | cut -c1-420
echo "nested copy present? $(ls -d "$N" 2>/dev/null || echo removed)"
echo "preserved files:"; find "$FM_HOME/data/q1/nested-copy-preserved" -type f 2>/dev/null
f=$(find "$FM_HOME/data/q1" -name keep.secret | head -1); [ -n "$f" ] && echo "sha256 preserved: $(shasum -a 256 "$f" | cut -d' ' -f1)"
d=$(find "$FM_HOME/data/q1" -name SHA256SUMS | head -1); [ -n "$d" ] && { echo "SHA256SUMS:"; cat "$d"; }
tmux kill-server 2>/dev/null; chmod -R u+w "$FM_HOME"; "$ROOT/bin/fm-lab-home.sh" teardown "$FM_HOME" && rm -rf "$FM_HOME" && echo "lab removed"
