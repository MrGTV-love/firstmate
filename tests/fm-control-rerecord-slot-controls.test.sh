#!/usr/bin/env bash
# Rerecord-slot scope-check and git-config invariance tests.
# shellcheck disable=SC2016,SC2119,SC2015,SC2031
set -u

# shellcheck source=tests/fm-control-rerecord-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-rerecord-slot-helpers.sh"

test_H9f_core_filemode_and_ignore_submodules_do_not_bypass_scope_checks() {
  local before out
  rr_setup_L5 H9f-mode
  chmod +x "$RR_DIR/wt/src/other.txt"
  git -C "$RR_DIR/wt" config core.fileMode false
  before=$(rr_sha "$RR_META")
  if out=$(rr_write); then
    fail "H9f-mode: rerecord-slot unexpectedly succeeded with core.fileMode=false"$'\n'"$out"
  fi
  assert_contains "$out" "scope_release_strands_work: src/other.txt" "H9f-mode refusal"
  [ "$(rr_sha "$RR_META")" = "$before" ] || fail "H9f-mode mutated record on refusal"

  rr_make_f H9f-gitlink
  git -C "$RR_DIR/wt" update-index --add --cacheinfo "160000,$RR_M1,module"
  git -C "$RR_DIR/wt" -c user.name=Tests -c user.email=tests@example.invalid commit -qm "Add module gitlink"
  git -C "$RR_DIR/wt" config diff.ignoreSubmodules all
  before=$(rr_sha "$RR_META")
  if out=$(rr_write); then
    fail "H9f-gitlink: rerecord-slot unexpectedly succeeded with diff.ignoreSubmodules=all"$'\n'"$out"
  fi
  assert_contains "$out" "scope_uncovered_change: module" "H9f-gitlink refusal"
  [ "$(rr_sha "$RR_META")" = "$before" ] || fail "H9f-gitlink mutated record on refusal"

  # Accepted renewal with a task-authored file and gitlink under the same owned directory must not mislabel as side_branch_mixed.
  rr_make_f H9f-gitlink-own
  mkdir -p "$RR_DIR/wt/tools"
  printf 'readme\n' > "$RR_DIR/wt/tools/own.txt"
  git -C "$RR_DIR/wt" add tools/own.txt
  git -C "$RR_DIR/wt" update-index --add --cacheinfo "160000,$RR_M1,tools/gitlink-sub"
  git -C "$RR_DIR/wt" -c user.name=Tests -c user.email=tests@example.invalid commit -qm "Add file and gitlink under tools"
  git -C "$RR_DIR/wt" config diff.ignoreSubmodules all
  rr_manifest_set owned_paths '["src","lib","tools"]'
  out=$(rr_write) || fail "H9f-gitlink-own: accepted renewal unexpectedly refused"$'\n'"$out"
  assert_not_contains "$out" "side_branch_mixed=tools" "H9f-gitlink-own must not mislabel own-line gitlink as side_branch_mixed"
  rr_ok H9f "core.fileMode=false and diff.ignoreSubmodules=all cannot mask mode edits or gitlink commits from rerecord-slot scope checks or own-line provenance"
}

# A rename git sees only in the working copy is written " R <new>\0<old>": both ends are uncommitted, so a narrowing
# that releases the old end strands its deletion.
test_H9g_a_worktree_side_rename_strands_its_old_path() {
  local status
  rr_setup_L5 H9g
  mv "$RR_DIR/wt/src/other.txt" "$RR_DIR/wt/lib/other.txt"
  git -C "$RR_DIR/wt" add -N lib/other.txt
  status=$(git -C "$RR_DIR/wt" status --porcelain=v1 lib/other.txt src/other.txt)
  [ "$status" = ' R src/other.txt -> lib/other.txt' ] || fail "H9g: git does not report a worktree-side rename: $status"
  rr_expect_refusal H9g 'scope_release_strands_work: src/other.txt'
  [ -f "$RR_DIR/wt/lib/other.txt" ] && [ ! -e "$RR_DIR/wt/src/other.txt" ] || fail "H9g: the copy changed"
}

control_relaunch_test_cases=(
test_H9f_core_filemode_and_ignore_submodules_do_not_bypass_scope_checks
test_H9g_a_worktree_side_rename_strands_its_old_path
)
control_relaunch_run "$@"
