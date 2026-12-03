set -u
. "$1/lab.sh"
echo "$FM_HOME" > /tmp/r5-labhome; echo "$TMUX_TMPDIR" > /tmp/r5-tmuxdir
echo "## HEAD $(git -C "$ROOT" rev-parse --short HEAD)  treehouse $(treehouse --version)"
mkbrief t1
echo "## S1 spawn (real fm-spawn.sh, real tmux, real treehouse)"; spawn t1 2>&1 | tail -15; echo "spawn rc=${PIPESTATUS[0]}"
echo "pool state:"; poolstate
echo "meta worktree=$(metaget t1 worktree)"
WT=$(metaget t1 worktree)
echo "retired sidecars:"; find "$FM_HOME" "$TREEHOUSE_ROOT" -name '.fm-slot-owner' -o -name 'acquisition-pane.tsv' -o -name '.teardown-return-pending' | grep . || echo "(none)"
echo "## classify-pool (state hash must not change)"
S=$(ls "$TREEHOUSE_ROOT"/.treehouse/*/treehouse-state.json); h1=$(shasum "$S"|cut -c1-12)
custody classify-pool --help | head -12
