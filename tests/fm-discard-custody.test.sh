#!/usr/bin/env bash
# Regression tests for H4b: every discard caller holds and proves through
# bin/fm-custody.sh instead of keeping/skipping pushed-but-unmerged copies,
# and bin/fm-discard-lint.py rejects new unguarded discard calls.
# Usage: bash tests/fm-discard-custody.test.sh [test_function_name ...]
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-discard-custody)
trap 'rm -rf "$TMP_ROOT"' EXIT

init_repo_with_origin() { # <dir> -> sets ORIGIN, PROJECT, MAIN_SHA
  local dir=$1
  mkdir -p "$dir"
  ORIGIN="$dir/origin.git"
  PROJECT="$dir/project"
  git init -q --bare --initial-branch=main "$ORIGIN"
  git clone -q "$ORIGIN" "$PROJECT"
  git -C "$PROJECT" config user.name "Firstmate Tests"
  git -C "$PROJECT" config user.email "tests@example.invalid"
  printf 'base\n' > "$PROJECT/README.md"
  git -C "$PROJECT" add README.md
  git -C "$PROJECT" commit -q -m "initial"
  git -C "$PROJECT" push -q -u origin main
  git -C "$PROJECT" remote set-head origin main >/dev/null 2>&1 || true
  MAIN_SHA=$(git -C "$PROJECT" rev-parse HEAD)
}

test_merge_prune_holds_and_reclaims_pushed_unmerged_copy() {
  local w="$TMP_ROOT/mp" copy sha rc=0
  init_repo_with_origin "$w"
  copy="$w/slot"
  git -C "$PROJECT" worktree add -q -b fm/t1 "$copy" "$MAIN_SHA"
  printf 'followup\n' > "$copy/followup.txt"
  git -C "$copy" add followup.txt
  git -C "$copy" commit -q -m "pushed unmerged commit"
  git -C "$copy" push -q origin fm/t1
  sha=$(git -C "$copy" rev-parse HEAD)

  (
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$ROOT/bin/fm-timeout-lib.sh"
    # shellcheck source=bin/fm-backend.sh
    . "$ROOT/bin/fm-backend.sh"
    # shellcheck source=bin/fm-task-copy-lib.sh
    . "$ROOT/bin/fm-task-copy-lib.sh"
    # shellcheck source=bin/fm-merge-prune-lib.sh
    . "$ROOT/bin/fm-merge-prune-lib.sh"
    FM_MP_TASK_ID=t1
    fm_mp_prove_landed "$(cd "$copy" && pwd -P)" "" "" own 1 fetch
  ) || rc=$?
  expect_code 0 "$rc" "fm_mp_prove_landed should hold and prove a pushed-but-unmerged linked worktree"

  git -C "$PROJECT" worktree remove "$copy" || fail "worktree remove failed after custody hold"
  git -C "$PROJECT" cat-file -e "$sha^{commit}" 2>/dev/null || fail "unmerged commit $sha is not reachable after worktree removal"
  local ref
  ref=$(git -C "$PROJECT" rev-parse --verify --quiet "refs/fm/custody/t1/$sha" 2>/dev/null || true)
  assert_equals "$sha" "$ref" "custody ref refs/fm/custody/t1/$sha missing or wrong"
  pass "merge-prune holds and proves a pushed-but-unmerged linked copy with commit reachable"
}

test_copy_sweep_apply_holds_and_reclaims_pushed_unmerged_copy() {
  local w="$TMP_ROOT/sweep" home="$TMP_ROOT/sweep/home" copy sha out rc=0
  init_repo_with_origin "$w"
  mkdir -p "$home/state" "$home/data" "$home/projects"
  ln -s "$PROJECT" "$home/projects/demo"
  copy="$PROJECT/.claude/worktrees/orphan-unmerged"
  git -C "$PROJECT" worktree add -q -b feat/unmerged "$copy" "$MAIN_SHA"
  printf 'unmerged\n' > "$copy/unmerged.txt"
  git -C "$copy" add unmerged.txt
  git -C "$copy" commit -q -m "pushed unmerged"
  git -C "$copy" push -q origin feat/unmerged
  sha=$(git -C "$copy" rev-parse HEAD)

  out=$(FM_HOME="$home" FM_COPY_SWEEP_TREEHOUSE_ROOT="$w/no-treehouse" \
    bash "$ROOT/bin/fm-copy-sweep.sh" --apply 2>&1) || rc=$?
  expect_code 0 "$rc" "copy-sweep --apply exited $rc"$'\n'"$out"
  [ ! -e "$copy" ] || fail "copy-sweep --apply did not reclaim the pushed-but-unmerged copy"$'\n'"$out"
  git -C "$PROJECT" cat-file -e "$sha^{commit}" 2>/dev/null || fail "commit $sha unreachable after copy-sweep --apply"
  local custody_ref
  custody_ref=$(git -C "$PROJECT" for-each-ref --points-at "$sha" --format='%(refname)' refs/fm/custody/ 2>/dev/null | head -1)
  [ -n "$custody_ref" ] || fail "no refs/fm/custody/* ref holds $sha after copy-sweep --apply"
  pass "copy-sweep --apply holds and reclaims a pushed-but-unmerged orphan copy with commit reachable"
}

test_slot_move_holds_and_moves_pushed_unmerged_copy() {
  local w="$TMP_ROOT/slot" slot old_sha target_sha rc=0
  init_repo_with_origin "$w"
  # Advance origin/main by one commit so slot diverges from target
  printf 'main2\n' > "$PROJECT/main2.txt"
  git -C "$PROJECT" add main2.txt
  git -C "$PROJECT" commit -q -m "main advance"
  git -C "$PROJECT" push -q origin main
  target_sha=$(git -C "$PROJECT" rev-parse HEAD)

  slot="$w/slot1"
  git -C "$PROJECT" worktree add -q --detach "$slot" "$MAIN_SHA"
  printf 'side\n' > "$slot/side.txt"
  git -C "$slot" add side.txt
  git -C "$slot" commit -q -m "pushed unmerged on slot"
  git -C "$slot" push -q origin HEAD:refs/heads/feat/side
  old_sha=$(git -C "$slot" rev-parse HEAD)

  (
    # shellcheck source=bin/fm-task-copy-lib.sh
    . "$ROOT/bin/fm-task-copy-lib.sh"
    # shellcheck source=bin/fm-slot-provision-lib.sh
    . "$ROOT/bin/fm-slot-provision-lib.sh"
    FM_SLOT_CUSTODY_TASK='slot-test'
    fm_slot_move_forward "$slot" "$target_sha" "$PROJECT"
  ) || rc=$?
  expect_code 0 "$rc" "fm_slot_move_forward should hold and move a diverged slot instead of skipping"
  assert_equals "$target_sha" "$(git -C "$slot" rev-parse HEAD)" "slot HEAD did not move to target"
  git -C "$PROJECT" cat-file -e "$old_sha^{commit}" 2>/dev/null || fail "old commit $old_sha unreachable after slot move"
  local ref
  ref=$(git -C "$PROJECT" rev-parse --verify --quiet "refs/fm/custody/slot-test/$old_sha" 2>/dev/null || true)
  assert_equals "$old_sha" "$ref" "custody ref for $old_sha missing after slot move"
  pass "slot move holds and moves a pushed-but-unmerged copy with old commit reachable"
}

test_control_relocation_holds_diverged_recorded_head() {
  local w="$TMP_ROOT/reloc" state="$TMP_ROOT/reloc/state" pool="$TMP_ROOT/reloc/pool" fresh old_sha new_sha meta rc=0
  init_repo_with_origin "$w"
  mkdir -p "$state" "$pool/1"
  # Create an unmerged commit old_sha, then move branch fm/t1 to a sibling commit new_sha
  git -C "$PROJECT" checkout -q -b fm/t1 "$MAIN_SHA"
  printf 'old\n' > "$PROJECT/old.txt"
  git -C "$PROJECT" add old.txt
  git -C "$PROJECT" commit -q -m "old commit"
  git -C "$PROJECT" push -q origin fm/t1
  old_sha=$(git -C "$PROJECT" rev-parse HEAD)

  git -C "$PROJECT" checkout -q --detach "$MAIN_SHA"
  git -C "$PROJECT" branch -f fm/t1 "$MAIN_SHA"
  fresh="$pool/1/project"
  git -C "$PROJECT" worktree add -q "$fresh" fm/t1
  printf 'rebased\n' > "$fresh/rebased.txt"
  git -C "$fresh" add rebased.txt
  git -C "$fresh" commit -q -m "rebased commit"
  new_sha=$(git -C "$fresh" rev-parse HEAD)

  local fresh_real
  fresh_real=$(cd "$fresh" && pwd -P)
  printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"t1"}]}\n' "$fresh_real" > "$pool/treehouse-state.json"

  meta="$state/t1.meta"
  cat > "$meta" <<EOF
kind=ship
project=$PROJECT
worktree=$w/vanished-slot
branch=fm/t1
pr_head=$old_sha
EOF

  (
    # shellcheck source=bin/fm-backend.sh
    . "$ROOT/bin/fm-backend.sh"
    # shellcheck source=bin/fm-wake-lib.sh
    . "$ROOT/bin/fm-wake-lib.sh"
    # shellcheck source=bin/fm-task-copy-lib.sh
    . "$ROOT/bin/fm-task-copy-lib.sh"
    # shellcheck source=bin/fm-secondmate-registry-lib.sh
    . "$ROOT/bin/fm-secondmate-registry-lib.sh"
    # shellcheck source=bin/fm-control-worktree-lib.sh
    . "$ROOT/bin/fm-control-worktree-lib.sh"
    fm_control_worktree_relocation "$meta" t1 "$state" "$fresh"
  ) || rc=$?
  expect_code 0 "$rc" "fm_control_worktree_relocation should hold diverged recorded head in custody and succeed"
  local ref
  ref=$(git -C "$PROJECT" rev-parse --verify --quiet "refs/fm/custody/t1/$old_sha" 2>/dev/null || true)
  assert_equals "$old_sha" "$ref" "custody ref refs/fm/custody/t1/$old_sha missing after relocation"
  assert_equals "$new_sha" "$(git -C "$fresh" rev-parse HEAD)" "fresh copy HEAD changed unexpectedly"
  pass "control worktree relocation holds diverged recorded head in custody"
}

test_discard_lint_rejects_seeded_treehouse_destroy_without_prove() {
  local w="$TMP_ROOT/lint" bad="$TMP_ROOT/lint/bad.sh" good="$TMP_ROOT/lint/good.sh" out rc=0
  mkdir -p "$w"
  cat > "$bad" <<'EOF'
#!/usr/bin/env bash
seeded_unguarded_destroy() {
  local copy=$1
  treehouse destroy "$copy" --yes
}
EOF
  cat > "$good" <<'EOF'
#!/usr/bin/env bash
seeded_guarded_destroy() {
  local copy=$1 task=$2
  "$SCRIPT_DIR/fm-custody.sh" prove "$copy" "$task" HEAD || return 1
  treehouse destroy "$copy" --yes
}
EOF

  out=$(python3 "$ROOT/bin/fm-discard-lint.py" check "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-discard-lint.py passed a seeded treehouse destroy without fm-custody.sh prove"$'\n'"$out"
  assert_contains "$out" "seeded_unguarded_destroy" "lint output did not name the offending function"$'\n'"$out"

  rc=0
  out=$(python3 "$ROOT/bin/fm-discard-lint.py" check "$good" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-discard-lint.py rejected a function that calls fm-custody.sh prove"$'\n'"$out"
  pass "discard lint rejects seeded unguarded treehouse destroy and accepts proven destroy"
}

fm_test_run_cases \
  test_merge_prune_holds_and_reclaims_pushed_unmerged_copy \
  test_copy_sweep_apply_holds_and_reclaims_pushed_unmerged_copy \
  test_slot_move_holds_and_moves_pushed_unmerged_copy \
  test_control_relocation_holds_diverged_recorded_head \
  test_discard_lint_rejects_seeded_treehouse_destroy_without_prove -- "$@"
echo "# all fm-discard-custody tests passed"
