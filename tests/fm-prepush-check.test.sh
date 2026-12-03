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

run_check() {
  local dir=$1 path=$2
  shift 2
  (cd "$dir" && PATH="$path" /bin/bash "$ROOT/bin/fm-prepush-check.sh" "$@" 2>&1)
}

make_runner_bin() {
  local bin=$1 log=$2
  mkdir -p "$bin"
  cat > "$bin/pre-commit" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exit "\${FAKE_PRECOMMIT_RC:-0}"
EOF
  printf '#!/usr/bin/env bash\nexit 1\n' > "$bin/uv"
  chmod +x "$bin/pre-commit" "$bin/uv"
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
  out=$(GIT_CEILING_DIRECTORIES="$TMP_ROOT" run_check "$dir" "$PATH"); rc=$?
  expect_code 1 "$rc" "non-git directory must fail closed"
  assert_contains "$out" "not a git repository" "non-git diagnostic should be clear"
  pass "fm-prepush-check: non-git directory fails closed"
}

test_no_precommit_config_exits_zero() {
  local dir="$TMP_ROOT/no-config" out rc
  init_repo "$dir"
  add_branch_commit "$dir"
  out=$(run_check "$dir" "$PATH"); rc=$?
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
  out=$(run_check "$dir" "$PATH"); rc=$?
  expect_code 0 "$rc" "HEAD == base should exit 0 (got: $out)"
  assert_contains "$out" "HEAD matches merge-base" "clean-base message should be printed"
  pass "fm-prepush-check: HEAD matching merge-base skips cleanly"
}

test_missing_runner_with_default_stage_hooks_fails_closed() {
  local dir="$TMP_ROOT/missing-runner" fakebin="$TMP_ROOT/empty-bin" out rc
  init_repo "$dir"
  add_branch_commit "$dir"
  printf 'repos:\n  - repo: local\n    hooks:\n      - id: sample\n        name: sample\n        entry: "true"\n        language: system\n' > "$dir/.pre-commit-config.yaml"
  mkdir -p "$fakebin"
  ln -s "$(command -v git)" "$fakebin/git"
  out=$(run_check "$dir" "$fakebin"); rc=$?
  expect_code 1 "$rc" "missing runner must fail closed (got: $out)"
  assert_contains "$out" "neither 'uv run pre-commit' nor 'pre-commit' is available" "missing runner diagnostic should name both"
  pass "fm-prepush-check: missing runner fails closed for hooks with default stages"
}

test_runner_receives_push_metadata_and_propagates_status() {
  local dir="$TMP_ROOT/with-runner" fakebin="$TMP_ROOT/fake-bin" log="$TMP_ROOT/runner.log"
  local base_sha head_sha out rc
  init_repo "$dir"
  git -C "$dir" remote set-url --push origin "https://example.com/owner/push.git"
  base_sha=$(git -C "$dir" rev-parse HEAD)
  add_branch_commit "$dir"
  head_sha=$(git -C "$dir" rev-parse HEAD)
  printf 'repos: []\n' > "$dir/.pre-commit-config.yaml"
  make_runner_bin "$fakebin" "$log"

  out=$(run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 0 "$rc" "passing pre-commit must exit 0 (got: $out)"
  [ "$(cat "$log")" = "run --hook-stage pre-push --from-ref $base_sha --to-ref $head_sha --local-branch refs/heads/feature/test --remote-branch refs/heads/feature/test --remote-name origin --remote-url https://example.com/owner/push.git" ] \
    || fail "runner must receive push-equivalent pre-push args once (got: $(cat "$log"))"

  out=$(FAKE_PRECOMMIT_RC=1 run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 1 "$rc" "failing hook must exit 1 (got: $out)"
  pass "fm-prepush-check: push metadata and failure propagation"
}

test_uv_runner_is_preferred_without_project_files() {
  local dir="$TMP_ROOT/uv-runner" fakebin="$TMP_ROOT/uv-bin" log="$TMP_ROOT/uv.log" direct="$TMP_ROOT/uv-direct.log"
  local out rc
  init_repo "$dir"
  add_branch_commit "$dir"
  printf 'repos: []\n' > "$dir/.pre-commit-config.yaml"
  make_runner_bin "$fakebin" "$direct"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$log" > "$fakebin/uv"

  out=$(run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 0 "$rc" "uv runner must succeed (got: $out)"
  assert_contains "$(cat "$log")" "run pre-commit run --hook-stage pre-push" "hooks must run through uv"
  [ ! -f "$direct" ] || fail "direct pre-commit must not run when uv run pre-commit works"
  pass "fm-prepush-check: uv run pre-commit is preferred"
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

  make_runner_bin "$fakebin" "$log"

  out=$(run_check "$dir" "$fakebin:$PATH" --base stacked/parent); rc=$?
  expect_code 0 "$rc" "--base stacked/parent must succeed (got: $out)"
  assert_contains "$(cat "$log")" "--from-ref $parent_sha --to-ref $(git -C "$dir" rev-parse HEAD)" "--base must compute merge-base against explicit parent branch"
  pass "fm-prepush-check: explicit --base resolves stacked parent merge-base"
}

test_help_and_parse
test_non_git_dir_fails_closed
test_no_precommit_config_exits_zero
test_head_matches_base_exits_zero
test_missing_runner_with_default_stage_hooks_fails_closed
test_runner_receives_push_metadata_and_propagates_status
test_uv_runner_is_preferred_without_project_files
test_explicit_base_ref

test_no_mistakes_preflight_prepush_and_seam_audit() {
  local brief_home="$TMP_ROOT/brief-home" default_brief stacked_brief
  mkdir -p "$brief_home/data"
  FM_HOME="$brief_home" bash "$ROOT/bin/fm-brief.sh" preflight-default demo --mode no-mistakes >/dev/null \
    || fail "fm-brief.sh default no-mistakes scaffold failed"
  default_brief="$brief_home/data/preflight-default/brief.md"
  assert_contains "$(cat "$default_brief")" "fm-prepush-check.sh" "no-mistakes brief should require local pre-push check"
  assert_contains "$(cat "$default_brief")" "caller-wiring and boundary seam audit" "no-mistakes brief should require multi-layer seam audit"

  FM_HOME="$brief_home" bash "$ROOT/bin/fm-brief.sh" preflight-stacked demo --mode no-mistakes --base-branch feat/seam-1 >/dev/null \
    || fail "fm-brief.sh stacked no-mistakes scaffold failed"
  stacked_brief="$brief_home/data/preflight-stacked/brief.md"
  assert_contains "$(cat "$stacked_brief")" "git fetch --quiet --refmap= origin refs/heads/feat/seam-1 && bash " "stacked no-mistakes brief should fetch its base before the pre-push check"
  assert_contains "$(cat "$stacked_brief")" "fm-prepush-check.sh --base FETCH_HEAD" "stacked no-mistakes brief should check against the fetched base"
  pass "fm-prepush-check: no-mistakes briefs include local pre-push check and seam audit"
}

test_no_mistakes_preflight_prepush_and_seam_audit
