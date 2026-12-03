set -u
. "$1/lab.sh"
PIH=/tmp/r9-pihome; PISOCK=r9pi
cleanup() { tmux -L $PISOCK kill-server 2>/dev/null; lab_down; echo "lab removed"; }
trap cleanup EXIT
echo "## HEAD $(git -C "$ROOT" rev-parse --short HEAD)"
env -u TMUX HOME=$PIH tmux -L $PISOCK new-session -d -x 160 -y 40 -s p -c "$PWD" "pi"; sleep 6
PIPID=$(tmux -L $PISOCK list-panes -F '#{pane_pid}'); echo $PIPID > "$FM_HOME/state/.lock"
piexec() {
  local out=$FM_HOME/pi-out.txt; rm -f $out
  printf '#!/usr/bin/env bash\nexport FM_HOME=%q FM_BACKEND=tmux TREEHOUSE_ROOT=%q\n%s\n' "$FM_HOME" "$TREEHOUSE_ROOT" "$1" > $FM_HOME/pi-cmd.sh
  tmux -L $PISOCK send-keys -t p Escape; sleep 0.5
  tmux -L $PISOCK send-keys -t p -l "!bash $FM_HOME/pi-cmd.sh > $out 2>&1; echo \"rc=\$?\" >> $out"; sleep 0.5; tmux -L $PISOCK send-keys -t p Enter
  for i in $(seq 1 60); do grep -q '^rc=' $out 2>/dev/null && break; sleep 1; done; grep -v '^●' $out | cut -c1-300
}
mkbrief q1; spawn q1 2>&1 | tail -1 | cut -c1-120
W=$(metaget q1 worktree); N="$W/.claude/worktrees/q1-nested"
git -C "$W" worktree add -q -b fm/q1-v2 "$N" HEAD
( cd "$N" && echo q > q.txt && git add q.txt && git commit -qm "q1 nested work" )
echo "## reassociate q1 to its nested copy (from the lock-owning harness)"
piexec "$ROOT/bin/fm-control.sh q1 reassociate --worktree $N --note 'work moved to nested copy' 2>&1 | tail -2"
git -C "$W" checkout -q -b fm/q1-root fm/q1-v2
echo "## reassociate back to the slot root; nested copy becomes prior_worktree"
piexec "$ROOT/bin/fm-control.sh q1 reassociate --worktree $W --note 'back to root' 2>&1 | tail -1"
echo "record: worktree=$(metaget q1 worktree) prior=$(metaget q1 prior_worktree)"
printf 'unique-ignored-payload\n' > "$N/keep.secret"
echo "sha256 before teardown: $(shasum -a 256 "$N/keep.secret" | cut -d' ' -f1)"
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
"$ROOT/bin/fm-teardown.sh" q1 > /tmp/r9-td6.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r9-td6.log | grep -i "preserv\|REFUSED\|remedy\|complete" | cut -c1-420
echo "nested copy present? $(ls -d "$N" 2>/dev/null || echo removed)"
f=$(find "$FM_HOME/data/q1" -name keep.secret | head -1); [ -n "$f" ] && echo "preserved: $f sha256: $(shasum -a 256 "$f" | cut -d' ' -f1)"
d=$(find "$FM_HOME/data/q1" -name SHA256SUMS | head -1); [ -n "$d" ] && { echo "SHA256SUMS:"; cat "$d"; }
echo "pool: $(poolstate | tr '\n' ' ')"
