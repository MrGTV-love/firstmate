# Sourced by live-merge-prune.sh. Loads the merge-prune suite's own scratch-world
# builders (make_world/make_e2e_world/prune_real) without running any test case,
# so the drive uses the REAL bin/fm-merge-prune.sh and the REAL bin/fm-teardown.sh
# against a throwaway pool; only tmux/gh/no-mistakes/treehouse are stand-ins.
REPO=${REPO:?}
T=$REPO/tests/fm-merge-prune.test.sh
. "$REPO/tests/lib.sh"
unset FM_HOME
fm_git_identity fmtest fmtest@example.invalid
export FM_MERGE_PRUNE=1
eval "$(sed -n '33,479p' "$T")"
eval "$(sed -n '/^make_e2e_world() {/,/^wake_count_real()/p' "$T")"
