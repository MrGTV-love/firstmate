#!/usr/bin/env bash
# Behavior tests for bin/fm-prepush-check.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-prepush-check)

init_repo() {
  local dir=$1
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test"
  git -C "$dir" remote add origin "https://example.com/owner/repo.git"
  printf 'base\n' > "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "base"
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
}

add_branch_commit() {
  local dir=$1
  git -C "$dir" checkout -q -b feature/test
  printf 'change\n' >> "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "feature commit"
}

test_help_and_parse() {
  local out rc
  out=$(bash -n "$ROOT/bin/fm-prepush-check.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "bash -n bin/fm-prepush-check.sh must succeed (got: $out)"
  out=$(bash "$ROOT/bin/fm-prepush-check.sh" --help 2>&1); rc=$?
  expect_code 0 "$rc" "--help must exit 0"
  assert_contains "$out" "Usage: fm-prepush-check.sh" "help should show usage"
  pass "fm-prepush-check: parse and --help"
}

test_non_git_dir_fails_closed() {
  local dir="$TMP_ROOT/not-a-repo" out rc
  mkdir -p "$dir"
  out=$(bash "$ROOT/bin/fm-prepush-check.sh" --repo "$dir" 2>&1); rc=$?
  expect_code 1 "$rc" "non-git directory must fail closed"
  assert_contains "$out" "not a git repository" "non-git diagnostic should be clear"
  pass "fm-prepush-check: non-git directory fails closed"
}

test_no_precommit_config_exits_zero() {
  local dir="$TMP_ROOT/no-config" out rc
  init_repo "$dir"
  add_branch_commit "$dir"
  out=$(bash "$ROOT/bin/fm-prepush-check.sh" --repo "$dir" 2>&1); rc=$?
  expect_code 0 "$rc" "repo without .pre-commit-config.yaml should exit 0 (got: $out)"
  assert_contains "$out" "no .pre-commit-config.yaml" "skip message should explain why"
  pass "fm-prepush-check: missing .pre-commit-config.yaml skips cleanly"
}

test_head_matches_base_exits_zero() {
  local dir="$TMP_ROOT/clean-base" out rc
  init_repo "$dir"
  printf 'repos: []\n' > "$dir/.pre-commit-config.yaml"
  git -C "$dir" add .pre-commit-config.yaml
  git -C "$dir" commit -q -m "add config"
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
  out=$(bash "$ROOT/bin/fm-prepush-check.sh" --repo "$dir" 2>&1); rc=$?
  expect_code 0 "$rc" "HEAD == base should exit 0 (got: $out)"
  assert_contains "$out" "HEAD matches merge-base" "clean-base message should be printed"
  pass "fm-prepush-check: HEAD matching merge-base skips cleanly"
}

test_missing_runner_with_prepush_hooks_fails_closed() {
  local dir="$TMP_ROOT/missing-runner" fakebin="$TMP_ROOT/empty-bin" out rc
  init_repo "$dir"
  printf 'repos:\n  - repo: local\n    hooks:\n      - id: sample\n        stages: [pre-push]\n' > "$dir/.pre-commit-config.yaml"
  git -C "$dir" add .pre-commit-config.yaml
  git -C "$dir" commit -q -m "add pre-push config"
  mkdir -p "$fakebin"
  ln -s "$(command -v git)" "$fakebin/git"
  ln -s "$(command -v grep)" "$fakebin/grep"
  out=$(PATH="$fakebin" "$(command -v bash)" "$ROOT/bin/fm-prepush-check.sh" --repo "$dir" 2>&1); rc=$?
  expect_code 1 "$rc" "missing pre-commit with pre-push hooks must fail closed (got: $out)"
  assert_contains "$out" "neither 'uv run pre-commit' nor 'pre-commit' is available" "missing runner diagnostic should name both"
  pass "fm-prepush-check: missing pre-commit with pre-push hooks fails closed"
}

test_runner_receives_exact_range_and_propagates_status() {
  local dir="$TMP_ROOT/with-runner" fakebin="$TMP_ROOT/fake-bin" log="$TMP_ROOT/runner.log"
  local base_sha out rc
  init_repo "$dir"
  base_sha=$(git -C "$dir" rev-parse HEAD)
  add_branch_commit "$dir"
  printf 'repos:\n  - repo: local\n    hooks:\n      - id: complexity\n        stages: [pre-push]\n' > "$dir/.pre-commit-config.yaml"
  git -C "$dir" add .pre-commit-config.yaml
  git -C "$dir" commit -q -m "add pre-push config"

  mkdir -p "$fakebin"
  cat > "$fakebin/pre-commit" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exit "\${FAKE_PRECOMMIT_RC:-0}"
EOF
  chmod +x "$fakebin/pre-commit"

  # Dry-run should not invoke fake pre-commit.
  out=$(PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-prepush-check.sh" --repo "$dir" --dry-run 2>&1); rc=$?
  expect_code 0 "$rc" "--dry-run must exit 0 (got: $out)"
  assert_contains "$out" "dry-run base=$base_sha" "--dry-run must report merge-base SHA"
  [ ! -f "$log" ] || fail "--dry-run must not execute pre-commit"

  # Passing run forwards stage, range, branch, and remote metadata.
  out=$(PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-prepush-check.sh" --repo "$dir" 2>&1); rc=$?
  expect_code 0 "$rc" "passing pre-commit must exit 0 (got: $out)"
  local recorded
  recorded=$(cat "$log")
  assert_contains "$recorded" "run --hook-stage pre-push --from-ref $base_sha --to-ref HEAD --local-branch feature/test --remote-branch feature/test --remote-name origin --remote-url https://example.com/owner/repo.git" "runner must receive full pre-push args"

  # Failing run propagates non-zero exit code.
  rm -f "$log"
  out=$(FAKE_PRECOMMIT_RC=1 PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-prepush-check.sh" --repo "$dir" --hook h1 --hook h2 2>&1); rc=$?
  expect_code 1 "$rc" "failing hook must exit 1"
  recorded=$(cat "$log")
  assert_contains "$recorded" "h1" "first --hook id should be forwarded"
  assert_contains "$recorded" "h2" "second --hook id should be forwarded"
  pass "fm-prepush-check: runner args, --dry-run, --hook, and failure propagation"
}

test_explicit_base_ref() {
  local dir="$TMP_ROOT/explicit-base" fakebin="$TMP_ROOT/fake-bin-base" log="$TMP_ROOT/base.log"
  local parent_sha out rc
  init_repo "$dir"
  git -C "$dir" checkout -q -b stacked/parent
  printf 'parent\n' >> "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "parent seam"
  parent_sha=$(git -C "$dir" rev-parse HEAD)

  git -C "$dir" checkout -q -b stacked/child
  printf 'repos:\n  - repo: local\n    hooks:\n      - id: sample\n        stages: [pre-push]\n' > "$dir/.pre-commit-config.yaml"
  git -C "$dir" add .pre-commit-config.yaml
  git -C "$dir" commit -q -m "child seam"

  mkdir -p "$fakebin"
  cat > "$fakebin/pre-commit" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exit 0
EOF
  chmod +x "$fakebin/pre-commit"

  out=$(PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-prepush-check.sh" --repo "$dir" --base stacked/parent 2>&1); rc=$?
  expect_code 0 "$rc" "--base stacked/parent must succeed (got: $out)"
  assert_contains "$(cat "$log")" "--from-ref $parent_sha --to-ref HEAD" "--base must compute merge-base against explicit parent branch"
  pass "fm-prepush-check: explicit --base resolves stacked parent merge-base"
}

test_help_and_parse
test_non_git_dir_fails_closed
test_no_precommit_config_exits_zero
test_head_matches_base_exits_zero
test_missing_runner_with_prepush_hooks_fails_closed
test_runner_receives_exact_range_and_propagates_status
test_explicit_base_ref
