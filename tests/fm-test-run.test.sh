#!/usr/bin/env bash
# Contract tests for bin/fm-test-run.sh - the single owner of behavior suite
# selection, portable lane composition, bounded concurrency, budgets, timing
# markers, JSON artifacts, coverage guard, and aggregate exit status.
#
# These tests intentionally exercise the runner with fixtures, --list, and
# focused scheduler checks, not the complete Firstmate suite.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"

POOL_TMP=$(fm_test_tmproot fm-test-run-pool)
REAL_PYTHON=$(python3 -c 'import sys; print(sys.executable)')
mkdir -p "$POOL_TMP/bin"
printf '#!%s\n' "$REAL_PYTHON" >"$POOL_TMP/bin/python3"
cat >>"$POOL_TMP/bin/python3" <<'PY'
import os, runpy, sys
if len(sys.argv) > 1 and os.path.basename(sys.argv[1]) == "fm-cpu-pass.py":
    os.cpu_count = lambda: 4
    sys.argv = sys.argv[1:]
    runpy.run_path(sys.argv[0], run_name="__main__")
else:
    os.execv(sys.executable, [sys.executable] + sys.argv[1:])
PY
chmod +x "$POOL_TMP/bin/python3"
export PATH="$POOL_TMP/bin:$PATH"
export FM_CPU_POOL_DIR="$POOL_TMP/pool"
unset FM_CPU_PASS_HELD

assert_present "$RUNNER" "bin/fm-test-run.sh is missing"
[ -x "$RUNNER" ] || fail "bin/fm-test-run.sh must be executable"

test_list_all_exact_suite_coverage() {
  local listed expected missing extra f
  listed=$("$RUNNER" --list --all | LC_ALL=C sort)
  expected=$(
    for f in "$ROOT"/tests/*.test.sh; do
      [ -f "$f" ] || continue
      printf 'tests/%s\n' "$(basename "$f")"
    done | LC_ALL=C sort
  )
  [ -n "$listed" ] || fail "--list --all printed nothing"
  missing=$(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed") || true)
  extra=$(comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed") || true)
  [ -z "$missing" ] || fail "--list --all missing scripts: $missing"
  [ -z "$extra" ] || fail "--list --all unexpected scripts: $extra"
  # No duplicates.
  [ "$(printf '%s\n' "$listed" | uniq | wc -l | tr -d ' ')" = \
    "$(printf '%s\n' "$listed" | wc -l | tr -d ' ')" ] \
    || fail "--list --all must not duplicate scripts"
  pass "exact suite coverage: --all lists every tests/*.test.sh once"
}

test_family_selection() {
  local listed line
  listed=$("$RUNNER" --list --family pure-contract-unit)
  [ -n "$listed" ] || fail "--family pure-contract-unit selected nothing"
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-test-run.test.sh' \
    || fail "pure-contract-unit must include fm-test-run.test.sh"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      tests/*.test.sh) ;;
      *) fail "family selection produced non-test path: $line" ;;
    esac
  done <<<"$listed"
  # Family mode must not equal the complete suite for a narrow family.
  local all_count fam_count
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  fam_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
  [ "$fam_count" -lt "$all_count" ] \
    || fail "pure-contract-unit must be a proper subset of --all"
  pass "family selection returns a proper subset of the suite"
}

test_single_script_selection() {
  local listed
  listed=$("$RUNNER" --list tests/fm-lint.test.sh)
  [ "$listed" = "tests/fm-lint.test.sh" ] \
    || fail "single-script list expected tests/fm-lint.test.sh, got: $listed"
  pass "single-script selection lists exactly that path"
}

test_changed_file_selection_is_conservative() {
  local listed all_count fam_count listed_count
  # A path-mapped pure unit should not expand to --all.
  listed=$("$RUNNER" --list --family pure-contract-unit)
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  fam_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
  [ "$fam_count" -lt "$all_count" ] || fail "changed-informed pure family still full suite"
  # Directly exercise --changed: empty or partial selection is ok; must not
  # exceed the suite and must never silently become --all by accident.
  listed=$("$RUNNER" --list --changed --base HEAD 2>/dev/null || true)
  if [ -n "$listed" ]; then
    listed_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
    [ "$listed_count" -le "$all_count" ] || fail "changed selection larger than suite"
  fi
  # A single test path selects only that script (same contract as a
  # tests/*.test.sh change entry in the map).
  listed=$("$RUNNER" --list tests/fm-brief.test.sh)
  [ "$listed" = "tests/fm-brief.test.sh" ] \
    || fail "test-file-only change contract should select one script"
  pass "changed-file selection stays conservative (never silent full suite)"
}

init_changed_fixture_repo() {
  local repo=$1 script
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  for script in \
    fm-brief.test.sh \
    fm-ask-user-authority.test.sh \
    fm-documentation-audiences.test.sh \
    fm-test-isolation-proof.test.sh \
    fm-test-run.test.sh \
    fm-test-fixtures.test.sh \
    fm-arm-pretool-check.test.sh \
    fm-daemon.test.sh \
    fm-harness-adapter-instructions-live-e2e.test.sh \
    fm-harness-adapter-references.test.sh \
    fm-backend-herdr-smoke.test.sh \
    fm-secondmate-safety.test.sh \
    fm-session-start.test.sh \
    fm-supervision-events.test.sh \
    fm-omp-reboot-live-e2e.test.sh \
    fm-omp-composer-box-live-e2e.test.sh \
    fm-composer-native-band.test.sh \
    fm-composer-native-continuation.test.sh \
    fm-composer-native-idle-hint.test.sh \
    fm-task-inbox.test.sh \
    fm-wake-queue.test.sh \
    fm-afk-pi-herdr-return-e2e.test.sh \
    fm-backend.test.sh \
    fm-pr-merge.test.sh \
    fm-procevent-quota.test.sh \
    fm-quota-choose.test.sh \
    fm-pi-watch-extension.test.sh \
    fm-pi-windows-shell-invocation.test.sh \
    fm-afk-return.test.sh \
    fm-bearings-snapshot.test.sh \
    fm-backend-cmux.test.sh \
    fm-backend-zellij.test.sh \
    fm-control-herdr-smoke.test.sh \
    fm-backend-orca.test.sh; do
    printf '#!/usr/bin/env bash\n# tests/lib.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  : >"$repo/tests/lib.sh"
  : >"$repo/tests/fm-backend-herdr-eventwait.test.py"
  : >"$repo/bin/fm-supervisor-target-lib.sh"
  : >"$repo/bin/fm-control-lib.sh"
  : >"$repo/bin/fm-timeout-lib.sh"
  : >"$repo/bin/fm-launch-proof-lib.sh"
  : >"$repo/bin/fm-reboot-recover.sh"
  : >"$repo/bin/fm-composer-lib.sh"
  : >"$repo/bin/fm-procevent-quota.sh"
  : >"$repo/bin/fm-quota-axi-lib.sh"
  : >"$repo/bin/fm-quota-choose.sh"
  : >"$repo/bin/unmapped-source.sh"
  # A shared top-level test fixture read by two suites in different families,
  # beside a tests/ file nothing reads at all.
  : >"$repo/tests/shared-probe-fixture.sh"
  : >"$repo/tests/unread-thing.sh"
  printf '# shared-probe-fixture.sh\n' >>"$repo/tests/fm-pr-merge.test.sh"
  printf '# shared-probe-fixture.sh\n' >>"$repo/tests/fm-secondmate-safety.test.sh"
  # A nested fixture whose consuming suite names only the fixture directory,
  # the shape the tests/fixtures/<dir>/ arm is keyed for.
  mkdir -p "$repo/tests/fixtures/demo"
  : >"$repo/tests/fixtures/demo/demo-fixture.sh"
  printf '# tests/fixtures/demo\n' >>"$repo/tests/fm-backend-orca.test.sh"
  # A shared helper with no curated family of its own, named by exactly ONE
  # script of the expensive real-Herdr family and consumed by one curated
  # watcher script. This is the shape that made a one-line helper change select
  # every real-Herdr E2E.
  : >"$repo/bin/shared-probe-lib.sh"
  printf '# shared-probe-lib.sh\n' >>"$repo/tests/fm-backend-herdr-smoke.test.sh"
  # shellcheck disable=SC2016  # literal fixture text: the reference must reach
  # the file verbatim so the changed-file scan can find it, not expand here.
  printf '. "$ROOT/bin/shared-probe-lib.sh"\n' >"$repo/bin/fm-watch-probe.sh"
  printf '# .claude/settings.json\n# .pi/extensions/fm-primary-turnend-guard.ts\n' \
    >>"$repo/tests/fm-arm-pretool-check.test.sh"
  printf '# .pi/extensions/fm-primary-pi-watch.ts\n' >>"$repo/tests/fm-pi-watch-extension.test.sh"
  mkdir -p \
    "$repo/.agents/skills/example" \
    "$repo/.agents/skills/harness-adapters/references/common" \
    "$repo/.claude" "$repo/.pi/extensions" "$repo/docs" "$repo/src"
  : >"$repo/.agents/skills/example/SKILL.md"
  : >"$repo/.agents/skills/harness-adapters/SKILL.md"
  : >"$repo/.agents/skills/harness-adapters/references/common/dispatch.md"
  : >"$repo/.claude/settings.json"
  : >"$repo/.pi/extensions/fm-primary-pi-watch.ts"
  : >"$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions/lib"
  : >"$repo/.pi/extensions/lib/fm-operational-input.ts"
  : >"$repo/docs/fm-test-isolation-proof.md"
  : >"$repo/CONTRIBUTING.md"
  : >"$repo/src/unmapped.ts"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
}

# Build a repository with a primary checkout and one linked worktree, each
# holding a runnable copy of the runner and a probe suite that records the fact
# that it ran. Untracked copies are enough: the runner resolves its root from
# its own path, and the probe is named explicitly.
init_primary_and_linked_worktree() {
  local repo=$1 linked=$2 tree
  fm_git_init_commit "$repo"
  git -C "$repo" worktree add --quiet -b linked-probe "$linked"
  for tree in "$repo" "$linked"; do
    mkdir -p "$tree/bin" "$tree/tests"
    cp "$RUNNER" "$tree/bin/fm-test-run.sh"
    cp "$ROOT/tests/git-config-helpers.sh" "$tree/tests/"
    chmod +x "$tree/bin/fm-test-run.sh"
    cat >"$tree/tests/probe.test.sh" <<PROBE
#!/usr/bin/env bash
echo "ok - probe suite"
: >"$tree/ran"
PROBE
    chmod +x "$tree/tests/probe.test.sh"
  done
}

# A task worker's isolated placement is checked once, when the task starts.
# Nothing re-checks it, so a worker that later changes directory into the
# repository's primary checkout would run this branch-switching suite in the one
# checkout every linked worktree resolves against. The runner refuses that.
test_task_marker_refuses_the_primary_checkout() {
  local tmp repo linked out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-primary.XXXXXX")
  repo="$tmp/repo"
  linked="$tmp/linked"
  init_primary_and_linked_worktree "$repo" "$linked"

  # Marker set, primary checkout: refuse, name the primary, and run nothing.
  out=$(FM_TASK_ID=probe-task "$repo/bin/fm-test-run.sh" tests/probe.test.sh 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "the runner must refuse the primary checkout under a task marker"; }
  assert_contains "$out" "primary checkout" "refusal did not name the primary checkout"
  assert_contains "$out" "FM_TASK_ID=probe-task" "refusal did not name the task marker"
  assert_contains "$out" "task worktree" "refusal did not point at the task worktree"
  assert_not_contains "$out" "FM_TEST_BEGIN" "the refusal must happen before any suite runs"
  assert_absent "$repo/ran" "the refused run still executed a suite"

  # Marker set, linked worktree: the assigned placement, so the suite runs.
  FM_TASK_ID=probe-task "$linked/bin/fm-test-run.sh" tests/probe.test.sh >/dev/null 2>&1 \
    || { rm -rf "$tmp"; fail "the runner must still run in a linked task worktree"; }
  assert_present "$linked/ran" "the linked-worktree run did not execute its suite"

  # No marker: a person in their own checkout is unaffected.
  "$repo/bin/fm-test-run.sh" tests/probe.test.sh >/dev/null 2>&1 \
    || { rm -rf "$tmp"; fail "an unmarked run in the primary checkout must be unchanged"; }
  assert_present "$repo/ran" "the unmarked run did not execute its suite"

  # Inspection executes nothing, so it stays available even in the primary.
  rm -f "$repo/ran"
  out=$(FM_TASK_ID=probe-task "$repo/bin/fm-test-run.sh" --list tests/probe.test.sh 2>&1) \
    || { rm -rf "$tmp"; fail "--list must remain available under a task marker"; }
  [ "$out" = "tests/probe.test.sh" ] \
    || { rm -rf "$tmp"; fail "--list under a task marker printed: $out"; }
  assert_absent "$repo/ran" "--list must not execute a suite"

  rm -rf "$tmp"
  pass "a task marker refuses execution in the primary checkout and leaves worktrees and inspection alone"
}

test_changed_runner_surfaces_select_their_family() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-owner-scope.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  # A change to the runner selects the WHOLE pure-contract-unit family, not
  # just its own contract test. The runner executes every script in that
  # family, so its own test passing proves its logic is right, not that the
  # suite it drives still runs. Narrowing this to the contract owners would
  # also make any wall-clock claim about the changed suite trivially true by
  # not running the work.
  printf '\n' >>"$repo/bin/fm-test-run.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort)
  case "$listed" in
    *tests/fm-test-run.test.sh*) ;;
    *) fail "runner change did not select its own contract test: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-brief.test.sh*) ;;
    *) fail "runner change did not select its pure-contract-unit family: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-ask-user-authority.test.sh*) ;;
    *) fail "runner change did not select its pure-contract-unit family: $listed" ;;
  esac
  # The suite that proves the runner's per-suite fixture Git isolation lives in
  # the standalone family, which pure-contract-unit never reaches.
  case "$listed" in
    *tests/fm-test-fixtures.test.sh*) ;;
    *) fail "runner change did not select its fixture-isolation regression: $listed" ;;
  esac
  git -C "$repo" add bin/fm-test-run.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm runner-change

  # The same holds for the surfaces that document that contract.
  printf '\n' >>"$repo/docs/fm-test-isolation-proof.md"
  printf '\n' >>"$repo/CONTRIBUTING.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort)
  case "$listed" in
    *tests/fm-documentation-audiences.test.sh*) ;;
    *) fail "documentation surface change did not select audience coverage: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-brief.test.sh*) ;;
    *) fail "documentation surface change did not select its curated family: $listed" ;;
  esac

  rm -rf "$tmp"
  pass "runner and its documentation surfaces select their curated family, not just their contract owners"
}

test_shell_line_ending_policy_selects_runner_contract() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-attributes.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '*.sh text eol=lf\n' >"$repo/.gitattributes"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-test-run.test.sh" \
    "shell line-ending policy selects the runner contract"
  rm -rf "$tmp"
  pass "shell line-ending policy selects runner coverage"
}

test_changed_wake_classifier_selects_both_consumers() {
  local tmp repo listed script expected
  tmp=$(fm_test_tmproot fm-test-run-wake-classifier)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for script in fm-omp-wake-turns.test.sh fm-omp-stale-wake-live-e2e.test.sh; do
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm wake-classifier-consumers
  : >"$repo/tests/omp_wake_turns.py"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "wake classifier changed selection failed"
  listed=$(printf '%s\n' "$listed" | LC_ALL=C sort)
  expected=$(printf '%s\n' tests/fm-omp-stale-wake-live-e2e.test.sh tests/fm-omp-wake-turns.test.sh)
  [ "$listed" = "$expected" ] || fail "wake classifier must select exactly both consumers: $listed"
  rm -rf "$tmp"
  pass "wake classifier changes select both consuming suites without broadening coverage"
}

# The real-Treehouse cases were moved out of backend-dispatch and pr-forge scripts, so every owner change that selected
# them there must still select them; a change no moved case ever depended on must not.
test_changed_owners_of_the_moved_real_treehouse_cases_select_them() {
  local tmp repo listed source script
  local -a scripts=(fm-spawn-real-treehouse fm-spawn-acquisition-real-treehouse fm-control-relaunch-real-treehouse fm-teardown-pool-real-treehouse)
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-real-treehouse-selection.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  mkdir -p "$repo/bin/backends"
  for script in "${scripts[@]}"; do
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$script.test.sh"
    chmod +x "$repo/tests/$script.test.sh"
  done
  for source in backends/tmux.sh backends/herdr.sh fm-control-lib.sh fm-teardown-nested-lib.sh fm-teardown.sh fm-spawn.sh fm-model-index.sh fm-watch.sh; do
    : >"$repo/bin/$source"
  done
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm real-treehouse-selection-fixture

  for source in backends/tmux.sh backends/herdr.sh fm-control-lib.sh fm-teardown-nested-lib.sh fm-teardown.sh fm-spawn.sh fm-model-index.sh fm-watch.sh; do
    printf '\n' >"$repo/bin/$source"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$source changed selection failed"
    for script in "${scripts[@]}"; do
      if [ "$source" = fm-watch.sh ]; then
        assert_not_contains "$listed" "tests/$script.test.sh" "$source does not select $script"
      elif [ "$source" = fm-model-index.sh ]; then
        [ "$script" != fm-control-relaunch-real-treehouse ] \
          || assert_contains "$listed" "tests/$script.test.sh" "$source selects $script, as it selected its old host script"
      else
        assert_contains "$listed" "tests/$script.test.sh" "$source selects $script"
      fi
    done
    : >"$repo/bin/$source"
  done

  rm -rf "$tmp"
  pass "every owner change that selected a moved real-Treehouse case still selects it, and an unrelated change does not"
}

# A case moved out of a script into the real-treehouse family is selected wherever that former host script is: by the
# host's --family, by a change to the host itself, and by a path that selects the host. A reference that moved from the
# host into a helper the host sources still selects the host (the reference scan follows sourced helpers).
test_moved_real_treehouse_cases_follow_their_former_host() {
  local tmp repo listed entry host moved family trigger
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-moved-host.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  mkdir -p "$repo/bin/backends"
  local -a pairs=(
    'fm-spawn-pool-base-freshen fm-spawn-real-treehouse standalone tests/skip-clock.sh'
    'fm-spawn-acquisition-cleanup fm-spawn-acquisition-real-treehouse backend-dispatch bin/backends/tmux.sh'
    'fm-control-relaunch-backends fm-control-relaunch-real-treehouse backend-dispatch bin/fm-model-index.sh'
    'fm-teardown-pool fm-teardown-pool-real-treehouse pr-forge bin/fm-teardown-nested-lib.sh'
  )
  for entry in "${pairs[@]}"; do
    read -r host moved family trigger <<<"$entry"
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$host.test.sh"
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$moved.test.sh"
    chmod +x "$repo/tests/$host.test.sh" "$repo/tests/$moved.test.sh"
  done
  # The freshen host names the clock only through the helper it sources, as at the moved head.
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf '. "$(dirname "${BASH_SOURCE[0]}")/fm-spawn-pool-helpers.sh"\n' >>"$repo/tests/fm-spawn-pool-base-freshen.test.sh"
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf '# shared pool helpers\nSKIP_CLOCK="$ROOT/tests/skip-clock.sh"\n' >"$repo/tests/fm-spawn-pool-helpers.sh"
  printf '# a clock\n' >"$repo/tests/skip-clock.sh"
  for trigger in backends/tmux.sh fm-model-index.sh fm-teardown-nested-lib.sh fm-watch.sh; do : >"$repo/bin/$trigger"; done
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm moved-host-fixture

  for entry in "${pairs[@]}"; do
    read -r host moved family trigger <<<"$entry"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --family "$family") || fail "--family $family listing failed"
    assert_contains "$listed" "tests/$host.test.sh" "--family $family lists the host $host"
    assert_contains "$listed" "tests/$moved.test.sh" "--family $family lists $moved, whose cases came from $host"
    printf '\n' >>"$repo/tests/$host.test.sh"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || fail "$host changed selection failed"
    assert_contains "$listed" "tests/$moved.test.sh" "a change to $host selects $moved"
    git -C "$repo" checkout -q -- "tests/$host.test.sh"
    printf '\n' >>"$repo/$trigger"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || fail "$trigger changed selection failed"
    assert_contains "$listed" "tests/$host.test.sh" "a change to $trigger selects $host"
    assert_contains "$listed" "tests/$moved.test.sh" "a change to $trigger selects $moved, as it selects $host"
    git -C "$repo" checkout -q -- "$trigger"
  done
  printf '\n' >>"$repo/bin/fm-watch.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || fail "fm-watch.sh changed selection failed"
  for entry in "${pairs[@]}"; do
    read -r host moved family trigger <<<"$entry"
    assert_not_contains "$listed" "tests/$moved.test.sh" "an unrelated change does not select $moved"
  done
  git -C "$repo" checkout -q -- bin/fm-watch.sh

  # The base library is not followed: a script named only in tests/lib.sh's code, which every test sources, selects
  # the test that names it, not every test.
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf '. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"\n' | tee -a "$repo/tests/fm-teardown-pool.test.sh" >>"$repo/tests/fm-spawn-acquisition-cleanup.test.sh"
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf 'BASE_TOOL="$ROOT/bin/fm-base-only.sh"\n' >"$repo/tests/lib.sh"
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf '#!/usr/bin/env bash\n"$ROOT/bin/fm-base-only.sh"\n' >"$repo/tests/fm-base-only.test.sh"
  : >"$repo/bin/fm-base-only.sh"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm base-library-fixture
  printf '\n' >>"$repo/bin/fm-base-only.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || fail "fm-base-only.sh changed selection failed"
  assert_contains "$listed" "tests/fm-base-only.test.sh" "a change to a script selects the test that names it"
  assert_not_contains "$listed" "tests/fm-teardown-pool.test.sh" "a script named only in tests/lib.sh does not select every test"

  rm -rf "$tmp"
  pass "a moved real-Treehouse case is selected by its former host's family, its host's change and its host's triggers"
}

# A concurrency-safe family run under an explicit --jobs still runs the script that holds cases moved out of one of its
# members: that script entered only through the moved-case mapping, so it is not refused for lacking a concurrency
# proof; it runs in the serial phase after every concurrent phase, and the output names it. Named directly, the same
# unproven script keeps the explicit --jobs refusal.
test_inherited_moved_script_runs_serially_under_explicit_jobs() {
  local tmp repo entry family host moved rc out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-inherited-jobs.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  for entry in 'standalone fm-spawn-pool-base-freshen fm-spawn-real-treehouse' \
    'pr-forge fm-teardown-pool fm-teardown-pool-real-treehouse'; do
    read -r family host moved <<<"$entry"
    for s in "$host" "$moved" fm-teardown; do
      printf '#!/usr/bin/env bash\necho "ok - %s ran"\n' "$s" >"$repo/tests/$s.test.sh"
      chmod +x "$repo/tests/$s.test.sh"
    done
  done
  for entry in 'standalone fm-spawn-pool-base-freshen fm-spawn-real-treehouse' \
    'pr-forge fm-teardown-pool fm-teardown-pool-real-treehouse'; do
    read -r family host moved <<<"$entry"
    rc=0
    (cd "$repo" && bin/fm-test-run.sh --family "$family" --jobs 2) >"$tmp/out" 2>"$tmp/err" || rc=$?
    [ "$rc" -eq 0 ] || fail "--family $family --jobs 2 refused or failed: $(cat "$tmp/err")"
    assert_grep "ok - $host ran" "$tmp/out" "--family $family --jobs 2 did not run $host"
    assert_grep "ok - $moved ran" "$tmp/out" "--family $family --jobs 2 did not run the inherited $moved"
    assert_grep "tests/$moved.test.sh entered this selection only as the holder of cases moved out of a selected script" \
      "$tmp/err" "--family $family --jobs 2 did not name the inherited $moved as serial"
    python3 - "$tmp/out" "tests/$moved.test.sh" <<'PY' || fail "--family $family --jobs 2 ran $moved beside another script: $(cat "$tmp/out")"
import sys
active, moved, beside = set(), sys.argv[2], False
for line in open(sys.argv[1], encoding="utf-8"):
    parts = line.split()
    if line.startswith("FM_TEST_BEGIN "):
        path = parts[2]
        if active and (path == moved or moved in active):
            beside = True
        active.add(path)
    elif line.startswith("FM_TEST_END "):
        active.discard(parts[2])
sys.exit(1 if beside else 0)
PY
    rc=0
    (cd "$repo" && bin/fm-test-run.sh "tests/$moved.test.sh" "tests/$host.test.sh" --jobs 2) >"$tmp/out" 2>"$tmp/err" || rc=$?
    [ "$rc" -ne 0 ] || fail "naming the unproven $moved directly under --jobs 2 was not refused"
    assert_grep "--jobs 2 refused: tests/$moved.test.sh is not in the proven-isolated set" "$tmp/err" \
      "naming $moved directly did not keep the explicit --jobs refusal"
  done
  # A --changed --jobs 2 run for a former owner (bin/fm-teardown.sh) must also admit inherited real-treehouse scripts
  # into the serial phase, while changing a real-treehouse script itself keeps the explicit --jobs refusal.
  : >"$repo/bin/fm-teardown.sh"
  git -C "$repo" init -q
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm inherited-changed-fixture
  printf '\n' >>"$repo/bin/fm-teardown.sh"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --jobs 2) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "--changed --jobs 2 for bin/fm-teardown.sh refused or failed: $(cat "$tmp/err")"
  assert_grep "ok - fm-teardown-pool ran" "$tmp/out" "--changed --jobs 2 for bin/fm-teardown.sh did not run fm-teardown-pool"
  assert_grep "ok - fm-teardown-pool-real-treehouse ran" "$tmp/out" "--changed --jobs 2 for bin/fm-teardown.sh did not run inherited real-treehouse"
  git -C "$repo" checkout -q -- bin/fm-teardown.sh
  printf '\n' >>"$repo/tests/fm-teardown-pool-real-treehouse.test.sh"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --jobs 2) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -ne 0 ] || fail "--changed --jobs 2 when real-treehouse script itself changed was not refused"
  assert_grep "--jobs 2 refused: tests/fm-teardown-pool-real-treehouse.test.sh is not in the proven-isolated set" "$tmp/err" \
    "direct change to real-treehouse script did not keep explicit --jobs refusal"
  rm -rf "$tmp"
  pass "an inherited moved-case script runs in the serial phase under an explicit --jobs, and a directly named one is still refused"
}

test_changed_spawn_selects_picker_without_broadening_siblings() {
  local tmp repo listed source
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-spawn-selection.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-skill-pick.test.sh"
  chmod +x "$repo/tests/fm-skill-pick.test.sh"
  for source in fm-spawn.sh fm-send.sh fm-harness.sh fm-peek.sh fm-composer.sh fm-composer-lib.sh; do
    : >"$repo/bin/$source"
  done
  git -C "$repo" add bin tests/fm-skill-pick.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm spawn-selection-fixture

  for source in fm-spawn.sh fm-send.sh fm-harness.sh fm-peek.sh fm-composer.sh fm-composer-lib.sh; do
    printf '\n' >"$repo/bin/$source"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$source changed selection failed"
    assert_contains "$listed" "tests/fm-backend.test.sh" "$source retains backend-dispatch coverage"
    assert_contains "$listed" "tests/fm-brief.test.sh" "$source retains pure-contract-unit coverage"
    if [ "$source" = fm-spawn.sh ]; then
      assert_contains "$listed" "tests/fm-skill-pick.test.sh" "spawn selects worker picker coverage"
    else
      assert_not_contains "$listed" "tests/fm-skill-pick.test.sh" "$source does not select worker picker coverage"
    fi
    : >"$repo/bin/$source"
  done

  rm -rf "$tmp"
  pass "spawn changes select picker coverage without broadening sibling commands"
}

test_supervision_groups_share_coverage_and_changed_selection() {
  local tmp repo listed script owner
  tmp=$(fm_test_tmproot fm-test-run-supervision-selection)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for script in fm-supervision-host.test.sh fm-supervision-host-hook.test.sh; do
    printf '#!/usr/bin/env bash\n# fm-supervision-host-helpers.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  printf '# wake-helpers.sh\n' >"$repo/tests/fm-supervision-host-helpers.sh"
  : >"$repo/tests/wake-helpers.sh"
  : >"$repo/.pi/extensions/lib/fm-branch-dispatch.ts"
  git -C "$repo" add tests .pi
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervision-selection-fixture

  for owner in tests/fm-supervision-host-helpers.sh tests/wake-helpers.sh .pi/extensions/lib/fm-branch-dispatch.ts; do
    printf '\n' >>"$repo/$owner"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$owner failed supervision selection"
    for script in fm-supervision-host.test.sh fm-supervision-host-hook.test.sh; do
      assert_contains "$listed" "tests/$script" "$owner selects $script"
    done
    assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" "$owner must not widen to unrelated suites"
    git -C "$repo" add "$owner"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervision-owner-change
  done
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --family afk)
  for script in fm-supervision-host.test.sh fm-supervision-host-hook.test.sh; do
    assert_contains "$listed" "tests/$script" "AFK family includes $script"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list "tests/$script")
    [ "$listed" = "tests/$script" ] || fail "$script must be independently selectable: $listed"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --family afk)
  done
  pass "both supervision groups retain family coverage and direct/transitive changed selection"

  for script in fm-watch-triage.test.sh fm-watch-triage-waits.test.sh; do
    printf '#!/usr/bin/env bash\n# fm-watch-triage-helpers.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  printf '# wake-helpers.sh\n' >"$repo/tests/fm-watch-triage-helpers.sh"
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm triage-selection-fixture
  for owner in tests/fm-watch-triage-helpers.sh tests/wake-helpers.sh; do
    printf '\n' >>"$repo/$owner"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$owner failed triage selection"
    for script in fm-watch-triage.test.sh fm-watch-triage-waits.test.sh; do
      assert_contains "$listed" "tests/$script" "$owner retains $script coverage"
    done
    assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" "$owner must not widen to unrelated suites"
    git -C "$repo" add "$owner"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm triage-owner-change
  done
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --family watcher-wake-lock)
  for script in fm-watch-triage.test.sh fm-watch-triage-waits.test.sh; do
    assert_contains "$listed" "tests/$script" "watcher family retains $script"
  done
  pass "both triage groups retain watcher coverage and direct/transitive changed selection"
}

# A split moves shared setup into a sourced tests/*-helpers.sh. A source path
# that only such a helper names, directly or through another helper it sources,
# must still select every suite that sources it.
test_changed_selection_reaches_suites_through_sourced_helper() {
  local tmp repo listed script
  tmp=$(fm_test_tmproot fm-test-run-sourced-helper)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  : >"$repo/bin/fm-tasks-axi.sh"
  mkdir -p "$repo/tests/fixtures/demo-split"
  : >"$repo/tests/fixtures/demo-split/case.json"
  printf '# bin/fm-tasks-axi.sh\n# fm-demo-inner-helpers.sh\n' >"$repo/tests/fm-demo-split-helpers.sh"
  printf '# tests/fixtures/demo-split/case.json\n' >"$repo/tests/fm-demo-inner-helpers.sh"
  for script in fm-demo-split.test.sh fm-demo-split-edge.test.sh; do
    printf '#!/usr/bin/env bash\n# fm-demo-split-helpers.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-demo-unrelated.test.sh"
  chmod +x "$repo/tests/fm-demo-unrelated.test.sh"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm sourced-helper-fixture

  printf '\n' >>"$repo/bin/fm-tasks-axi.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "a bin path named only by a sourced helper failed changed selection"
  for script in fm-demo-split.test.sh fm-demo-split-edge.test.sh; do
    assert_contains "$listed" "tests/$script" "bin/fm-tasks-axi.sh selects $script through its sourced helper"
  done
  assert_not_contains "$listed" "tests/fm-demo-unrelated.test.sh" "bin/fm-tasks-axi.sh must not widen to a suite that does not source the helper"
  git -C "$repo" add bin
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm sourced-helper-bin-change

  printf '{}\n' >"$repo/tests/fixtures/demo-split/case.json"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "a fixture named only by a nested sourced helper failed changed selection"
  for script in fm-demo-split.test.sh fm-demo-split-edge.test.sh; do
    assert_contains "$listed" "tests/$script" "the demo-split fixture selects $script through its nested helper"
  done
  rm -rf "$tmp"
  pass "a path named only by a sourced or nested helper selects every suite that sources it"
}

test_captain_hold_groups_share_helper_changed_selection() {
  local tmp repo listed listed_alone script group
  local -a groups=(archive cleanup keyed-answers lifecycle reconcile sweep)
  tmp=$(fm_test_tmproot fm-test-run-captain-hold-selection)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for group in "${groups[@]}"; do
    printf '#!/usr/bin/env bash\n# fm-captain-hold-lifecycle-helpers.sh\n' >"$repo/tests/fm-captain-hold-$group.test.sh"
    chmod +x "$repo/tests/fm-captain-hold-$group.test.sh"
  done
  printf '# helpers\n' >"$repo/tests/fm-captain-hold-lifecycle-helpers.sh"
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm captain-hold-selection-fixture
  printf '\n' >>"$repo/tests/fm-captain-hold-lifecycle-helpers.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "the captain-hold helper change failed selection"
  for group in "${groups[@]}"; do
    script=fm-captain-hold-$group.test.sh
    assert_contains "$listed" "tests/$script" "the shared helper change selects $script"
    listed_alone=$(cd "$repo" && bin/fm-test-run.sh --list "tests/$script")
    [ "$listed_alone" = "tests/$script" ] || fail "$script must be independently selectable: $listed_alone"
  done
  assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" "the helper change must not widen to unrelated suites"
  rm -rf "$tmp"
  pass "every captain-hold group is independently selectable and the shared helper selects all of them"
}

# A split suite is judged against the code, never against a hand-kept case
# total. The harm a split can do is to lose or double a case while every
# remaining assertion still passes. That harm has three shapes, and each is
# derived from the files themselves: a case a group defines but does not
# register never runs, a case a group registers but does not define cannot
# run, and a case registered by two groups runs twice and hides a copy that
# should have moved. A case defined twice in one file loses its first body, so
# that is judged too. A group file missing from the list, or a stray script
# that declares the same registry, is the same loss one level up. A total
# added nothing to these and failed every PR that legitimately added a test;
# a deliberate deletion removes the definition and the registration together,
# which is a code-review fact rather than a split fault, so it passes.
#
# partition_problems <root> <array|array-nested|calls> <registry> <helper> <group>...
# prints one line per problem and nothing for an exact cover. In array mode each
# group file defines and registers its own cases in <registry>, and the two sets
# must be equal. Array-nested mode is for a suite whose registered case also
# calls smaller cases by name: a defined case that is not registered must then
# be called as a command from another line of its file, because a case nothing
# runs is the loss, while one a registered case runs is not. In both array
# modes no case may be defined by two groups, because a forgotten copy that a
# registered case still calls runs twice. Definitions inside a heredoc are
# fixture text for another script, never cases; a heredoc opener whose
# terminator never comes, or that opens again inside its own body, would hide
# the cases after it, so it is a problem named by file and line. In calls mode the cases live in <helper> and each
# listed script calls its share by bare name, optionally followed by
# "|| exit $?"; the helper's definitions are then the inventory and every one
# of them must be called by exactly one listed script.
partition_registered() {
  awk -v var="$2" '
    $0 ~ ("^[[:space:]]*" var "=\\(\\)") { next }
    $0 ~ ("^[[:space:]]*" var "\\+?=\\(") { inarr = 1; next }
    inarr && /^[[:space:]]*\)[[:space:]]*$/ { inarr = 0; next }
    inarr {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (line ~ /^test_[A-Za-z0-9_]+$/) print line
    }
  ' "$1" | LC_ALL=C sort
}

partition_called() {
  sed -nE 's/^(test_[A-Za-z0-9_]+)([[:space:]]*\|\|[[:space:]]*exit[[:space:]]+\$\?)?[[:space:]]*$/\1/p' "$1" \
    | LC_ALL=C sort
}

partition_defined() {
  awk -v label="$2" '
    function opener(tag) {
      if (!match($0, /<<-?[[:space:]]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/) || substr($0, RSTART - 1, 1) == "<") return ""
      tag = substr($0, RSTART, RLENGTH)
      gsub(/^<<-?[[:space:]]*["\047]?|["\047]$/, "", tag)
      return tag
    }
    hd != "" {
      line = $0
      sub(/^\t+/, "", line)
      if (line == hd) { hd = ""; next }
      if (opener() == hd) printf "%s:%d: heredoc <<%s opens inside the <<%s heredoc from line %d, so the cases between are unjudged\n", label, NR, hd, hd, hdline
      next
    }
    match($0, /^test_[A-Za-z0-9_]+\(\)/) { print substr($0, 1, RLENGTH - 2) }
    (tag = opener()) != "" { hd = tag; hdline = NR }
    END { if (hd != "") printf "%s:%d: heredoc <<%s never closes, so the rest of the file is unjudged\n", label, hdline, hd }
  ' "$1" | LC_ALL=C sort
}

# partition_called_elsewhere <file> <case>: true when a non-comment line of the
# file runs the case as a command, alone or with arguments.
partition_called_elsewhere() {
  grep -vE '^[[:space:]]*#' "$1" | grep -qE "(^|[;{(|&])[[:space:]]*$2([[:space:]]|[;)]|$)"
}

partition_problems() {
  local root=$1 mode=$2 registry=$3 helper=$4 group file registered defined helper_defined seen='' all_defined='' dup name stray listed=''
  shift 4
  if [ "$mode" = calls ]; then
    helper_defined=$(partition_defined "$root/tests/$helper" "tests/$helper")
    printf '%s\n' "$helper_defined" | grep -vE '^(test_|$)' || true
    helper_defined=$(printf '%s\n' "$helper_defined" | grep '^test_' || true)
    for name in $(printf '%s\n' "$helper_defined" | uniq -d); do
      printf 'tests/%s defines %s twice\n' "$helper" "$name"
    done
    helper_defined=$(printf '%s\n' "$helper_defined" | uniq)
  fi
  for group in "$@"; do
    file=$root/tests/$group.test.sh
    listed=$(printf '%s\n%s' "$listed" "$file")
    if [ ! -f "$file" ]; then
      printf 'missing group file: tests/%s.test.sh\n' "$group"
      continue
    fi
    if [ "$mode" = calls ]; then
      registered=$(partition_called "$file")
      defined=$helper_defined
    else
      registered=$(partition_registered "$file" "$registry")
      defined=$(partition_defined "$file" "tests/$group.test.sh")
      printf '%s\n' "$defined" | grep -vE '^(test_|$)' || true
      defined=$(printf '%s\n' "$defined" | grep '^test_' || true)
      for name in $(printf '%s\n' "$defined" | uniq -d); do
        printf 'tests/%s.test.sh defines %s twice\n' "$group" "$name"
      done
      defined=$(printf '%s\n' "$defined" | uniq)
    fi
    if [ -z "$registered" ]; then
      printf 'tests/%s.test.sh registers no cases\n' "$group"
      continue
    fi
    for name in $registered; do
      printf '%s\n' "$defined" | grep -qx "$name" \
        || printf 'tests/%s.test.sh registers %s but does not define it\n' "$group" "$name"
    done
    if [ "$mode" != calls ]; then
      for name in $defined; do
        printf '%s\n' "$registered" | grep -qx "$name" && continue
        [ "$mode" = array-nested ] && partition_called_elsewhere "$file" "$name" && continue
        printf 'tests/%s.test.sh defines %s but does not register it\n' "$group" "$name"
      done
      all_defined=$(printf '%s\n%s\n' "$all_defined" "$defined")
    fi
    seen=$(printf '%s\n%s\n' "$seen" "$registered")
  done
  seen=$(printf '%s\n' "$seen" | grep '^test_' | LC_ALL=C sort || true)
  dup=$(printf '%s\n' "$seen" | uniq -d | tr '\n' ' ')
  [ -z "$dup" ] || printf 'registered in more than one group: %s\n' "$dup"
  dup=$(printf '%s\n' "$all_defined" | grep '^test_' | LC_ALL=C sort | uniq -d | tr '\n' ' ')
  [ -z "$dup" ] || printf 'defined in more than one group: %s\n' "$dup"
  if [ "$mode" = calls ]; then
    for name in $helper_defined; do
      printf '%s\n' "$seen" | grep -qx "$name" \
        || printf 'tests/%s defines %s but no listed script calls it\n' "$helper" "$name"
    done
    stray=$(grep -lE "^[[:space:]]*(\\.|source)[[:space:]].*${helper//./\\.}" "$root"/tests/*.test.sh 2>/dev/null || true)
  else
    stray=$(grep -lE "^[[:space:]]*${registry}\\+?=\\(" "$root"/tests/*.test.sh 2>/dev/null || true)
  fi
  for file in $stray; do
    case "$listed" in
      *"$file"*) ;;
      *) printf '%s uses the same suite but is not a listed group\n' "${file#"$root"/}" ;;
    esac
  done
}

assert_partition_exact() {
  local label=$1 problems
  shift
  problems=$(partition_problems "$ROOT" "$@")
  [ -z "$problems" ] \
    || fail "the $label groups do not partition their suite: $(printf '%s' "$problems" | tr '\n' ';')"
}

# partition_fixture_group <root> <group> <registry> "<registered>" "<defined>"
# writes one demo group file. The fixtures are built with printf, never a
# heredoc, so no line of this file starts a registry declaration that the stray
# group scan would mistake for a real suite.
partition_fixture_group() {
  local root=$1 group=$2 registry=$3 name file=$1/tests/$2.test.sh
  mkdir -p "$root/tests"
  { printf '%s=(\n' "$registry"; for name in $4; do printf '  %s\n' "$name"; done; printf ')\n'
    for name in $5; do printf '%s() { :; }\n' "$name"; done; } > "$file"
}

# partition_fixture_calls <root> <script> "<called>" ["|| exit $?"]
# writes a demo script that sources the demo helper and calls its share.
partition_fixture_calls() {
  local root=$1 script=$2 name file=$1/tests/$2.test.sh
  mkdir -p "$root/tests"
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  { printf '. "$(dirname "$0")/demo-helpers.sh"\n'
    for name in $3; do printf '%s%s\n' "$name" "${4:+ $4}"; done; } > "$file"
}

# The partition checks must keep catching the harm they exist for and must stop
# failing a PR that merely adds a test. Each case builds a two-group fixture.
test_partition_checks_judge_loss_and_duplication() {
  local root problems g1_reg='test_a test_b'
  root=$(mktemp -d "${TMPDIR:-/tmp}/fm-partition.XXXXXX")
  array_problems() { partition_problems "$root" array demo_test_cases '' demo-one demo-two; }
  array_base() {
    rm -rf "$root/tests"
    partition_fixture_group "$root" demo-one demo_test_cases "$g1_reg" "$g1_reg"
    partition_fixture_group "$root" demo-two demo_test_cases 'test_c' 'test_c'
  }

  array_base
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "an exact cover was refused: $(array_problems)"; }

  # Adding one registered and defined case anywhere is not a partition fault.
  partition_fixture_group "$root" demo-two demo_test_cases 'test_c test_d' 'test_c test_d'
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "adding a registered case was refused: $(array_problems)"; }

  # Removing a case's definition and registration together is a deliberate
  # deletion, which review sees; the partition check does not judge it.
  partition_fixture_group "$root" demo-one demo_test_cases 'test_a' 'test_a'
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "a deliberate deletion was refused: $(array_problems)"; }

  # Moving a case between groups keeps the cover exact.
  partition_fixture_group "$root" demo-one demo_test_cases 'test_a' 'test_a'
  partition_fixture_group "$root" demo-two demo_test_cases 'test_b test_c' 'test_b test_c'
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "moving a case between groups was refused: $(array_problems)"; }

  array_base
  partition_fixture_group "$root" demo-one demo_test_cases 'test_a' 'test_a test_b'
  problems=$(array_problems)
  assert_contains "$problems" "defines test_b but does not register it" "a defined but unregistered case must fail"

  array_base
  partition_fixture_group "$root" demo-one demo_test_cases 'test_a test_b test_ghost' 'test_a test_b'
  problems=$(array_problems)
  assert_contains "$problems" "registers test_ghost but does not define it" "a registered but undefined case must fail"

  array_base
  partition_fixture_group "$root" demo-two demo_test_cases 'test_b test_c' 'test_b test_c'
  problems=$(array_problems)
  assert_contains "$problems" "registered in more than one group: test_b" "a case registered in two groups must fail"

  array_base
  printf '%s\n' 'test_b() { :; }' >> "$root/tests/demo-one.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-one.test.sh defines test_b twice" "a case defined twice in one file must fail"

  array_base
  rm "$root/tests/demo-two.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "missing group file: tests/demo-two.test.sh" "a missing group file must fail"

  array_base
  partition_fixture_group "$root" demo-three demo_test_cases 'test_z' 'test_z'
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-three.test.sh uses the same suite but is not a listed group" "an unlisted group must fail"

  # A registered case may run smaller cases by name; only a case nothing runs
  # is lost. Definitions inside a heredoc are fixture text, not cases.
  nested_problems() { partition_problems "$root" array-nested demo_test_cases '' demo-one demo-two; }
  array_base
  printf '%s\n' 'test_a() { test_child; }' >> "$root/tests/demo-one.test.sh"
  sed -i.bak 's/^test_a() { :; }$//' "$root/tests/demo-one.test.sh"
  printf '%s\n' 'test_child() { :; }' >> "$root/tests/demo-one.test.sh"
  [ -z "$(nested_problems)" ] || { rm -rf "$root"; fail "a case run by a registered case was refused: $(nested_problems)"; }
  problems=$(array_problems)
  assert_contains "$problems" "defines test_child but does not register it" "the strict mode must still require registration"
  array_base
  printf '%s\n' 'test_orphan() { :; }' >> "$root/tests/demo-one.test.sh"
  problems=$(nested_problems)
  assert_contains "$problems" "defines test_orphan but does not register it" "a case nothing runs must fail even in nested mode"
  array_base
  printf '%s\n' 'test_a() { echo "test_named"; }' 'test_named() { :; }' >> "$root/tests/demo-one.test.sh"
  problems=$(nested_problems)
  assert_contains "$problems" "defines test_named but does not register it" "a case only named in a string must fail in nested mode"
  array_base
  printf '%s\n' 'test_a() { test_child; }' 'test_child() { :; }' >> "$root/tests/demo-one.test.sh"
  partition_fixture_group "$root" demo-two demo_test_cases 'test_c test_child' 'test_c test_child'
  problems=$(nested_problems)
  assert_contains "$problems" "defined in more than one group: test_child" "a copy left behind that a registered case still runs must fail"
  array_base
  printf '%s\n' "cat <<'SH'" 'test_fixture_only() { :; }' 'SH' >> "$root/tests/demo-one.test.sh"
  [ -z "$(array_problems)" ] || { rm -rf "$root"; fail "a definition inside a heredoc was counted as a case: $(array_problems)"; }

  # A "<<WORD" in a comment or a string opens no heredoc, so a scan that treats
  # it as one must fail closed rather than skip the cases after it.
  array_base
  printf '%s\n' '# feed it with <<EOF when needed' 'test_hidden() { :; }' >> "$root/tests/demo-one.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-one.test.sh:7: heredoc <<EOF never closes" "a comment heredoc opener must not hide a case"
  array_base
  printf '%s\n' 'echo "use <<DONE here"' 'test_hidden() { :; }' >> "$root/tests/demo-two.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-two.test.sh:5: heredoc <<DONE never closes" "a string heredoc opener must not hide a case"
  array_base
  printf '%s\n' "# the stub is written with <<'SH' below" 'test_hidden() {' "  cat > f <<'SH'" 'x' 'SH' '}' >> "$root/tests/demo-one.test.sh"
  problems=$(array_problems)
  assert_contains "$problems" "tests/demo-one.test.sh:9: heredoc <<SH opens inside the <<SH heredoc from line 7" "a false opener closed by a later real heredoc must not hide a case"

  calls_problems() { partition_problems "$root" calls '' demo-helpers.sh demo-one demo-two; }
  calls_base() {
    rm -rf "$root/tests"
    mkdir -p "$root/tests"
    { printf '%s() { :; }\n' test_a test_b test_c; } > "$root/tests/demo-helpers.sh"
    partition_fixture_calls "$root" demo-one 'test_a test_b'
    partition_fixture_calls "$root" demo-two 'test_c'
  }

  calls_base
  [ -z "$(calls_problems)" ] || { rm -rf "$root"; fail "an exact call cover was refused: $(calls_problems)"; }

  # A new helper case called by one script, and a call guarded by "|| exit $?".
  printf '%s() { :; }\n' test_d >> "$root/tests/demo-helpers.sh"
  partition_fixture_calls "$root" demo-two 'test_c test_d' '|| exit $?'
  [ -z "$(calls_problems)" ] || { rm -rf "$root"; fail "adding a called helper case was refused: $(calls_problems)"; }

  calls_base
  printf '%s() { :; }\n' test_d >> "$root/tests/demo-helpers.sh"
  problems=$(calls_problems)
  assert_contains "$problems" "defines test_d but no listed script calls it" "a helper case no script calls must fail"

  calls_base
  partition_fixture_calls "$root" demo-one 'test_a test_b test_ghost'
  problems=$(calls_problems)
  assert_contains "$problems" "registers test_ghost but does not define it" "a call to an undefined case must fail"

  calls_base
  partition_fixture_calls "$root" demo-two 'test_c test_a'
  problems=$(calls_problems)
  assert_contains "$problems" "registered in more than one group: test_a" "a case called by two scripts must fail"

  calls_base
  printf '%s() { :; }\n' test_a >> "$root/tests/demo-helpers.sh"
  problems=$(calls_problems)
  assert_contains "$problems" "tests/demo-helpers.sh defines test_a twice" "a helper case defined twice must fail"

  calls_base
  printf '%s\n' '# see <<EOF' 'test_z() { :; }' >> "$root/tests/demo-helpers.sh"
  problems=$(calls_problems)
  assert_contains "$problems" "tests/demo-helpers.sh:4: heredoc <<EOF never closes" "a helper heredoc opener must not hide a case"

  calls_base
  partition_fixture_calls "$root" demo-three 'test_a'
  problems=$(calls_problems)
  assert_contains "$problems" "tests/demo-three.test.sh uses the same suite but is not a listed group" "an unlisted script sharing the helper must fail"

  rm -rf "$root"
  pass "the partition checks catch an unregistered, ghost, duplicated, or unlisted case and accept an added test"
}

# The teardown groups partition one suite: every case a group file
# defines is registered by that file, and no case is registered by two groups.
test_teardown_groups_register_each_case_once() {
  assert_partition_exact teardown array teardown_test_cases '' \
    fm-teardown fm-teardown-pool fm-teardown-pool-nested \
    fm-teardown-cleanup fm-teardown-docker fm-teardown-retained fm-teardown-closeout \
    fm-teardown-real-treehouse fm-teardown-pool-real-treehouse
  pass "the teardown groups are a duplicate-free cover, each case registered by the file that defines it"
}

# Each group must stay independently runnable and keep its lane coverage: the
# shared helper change selects all groups, and the pr-forge family still owns the
# landing and cleanup paths the former single file carried.
test_teardown_groups_share_helper_and_stay_selectable() {
  local tmp repo listed listed_alone family script group helper lock_helper
  local -a groups=(fm-teardown fm-teardown-pool fm-teardown-pool-nested fm-teardown-cleanup fm-teardown-docker fm-teardown-retained fm-teardown-closeout fm-teardown-real-treehouse)
  helper=fm-teardown-helpers
  helper=$helper.sh
  lock_helper=git-lock-helpers
  lock_helper=$lock_helper.sh
  family=$("$RUNNER" --list --family pr-forge)
  for group in "${groups[@]}"; do
    script=$group.test.sh
    assert_contains "$family" "tests/$script" "the pr-forge family must keep $script"
    listed_alone=$("$RUNNER" --list "tests/$script")
    [ "$listed_alone" = "tests/$script" ] || fail "$script must be independently selectable: $listed_alone"
  done
  tmp=$(fm_test_tmproot fm-test-run-teardown-selection)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for group in "${groups[@]}"; do
    printf '#!/usr/bin/env bash\n# %s\n' "$helper" >"$repo/tests/$group.test.sh"
    chmod +x "$repo/tests/$group.test.sh"
  done
  printf '# helpers\n# %s\n' "$lock_helper" >"$repo/tests/$helper"
  printf '# lock helpers\n' >"$repo/tests/$lock_helper"
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm teardown-selection-fixture
  printf '\n' >>"$repo/tests/$helper"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "the teardown helper change failed selection"
  for group in "${groups[@]}"; do
    script=$group.test.sh
    assert_contains "$listed" "tests/$script" "the shared teardown helper change must select $script"
  done
  # The reference scan selects the consumer's whole family, and every teardown
  # group is in pr-forge. So the helper change must land exactly on that family
  # in this fixture - nothing outside it, nothing missing from it.
  expected=$(cd "$repo" && bin/fm-test-run.sh --list --family pr-forge | LC_ALL=C sort)
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "the teardown helper change must select exactly the pr-forge family; got: $(printf '%s\n' "$listed" | tr '\n' ' ')"
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm teardown-helper-change
  printf '\n' >>"$repo/tests/$lock_helper"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "the git lock helper change failed selection"
  for group in "${groups[@]}"; do
    script=$group.test.sh
    assert_contains "$listed" "tests/$script" "the git lock helper change must select $script through the teardown helper"
  done
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "the git lock helper change must select exactly the pr-forge family; got: $(printf '%s\n' "$listed" | tr '\n' ' ')"
  rm -rf "$tmp"
  pass "every teardown group stays independently selectable, the shared and git lock helpers select its pr-forge family, and pr-forge keeps them"
}

test_changed_task_copy_lib_selects_retained_and_secondmate() {
  local tmp repo listed path family expected
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-allocation.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-spawn-retained-copy.test.sh"
  chmod +x "$repo/tests/fm-spawn-retained-copy.test.sh"
  : >"$repo/bin/fm-task-copy-lib.sh"
  : >"$repo/bin/fm-spawn.sh"
  : >"$repo/bin/fm-wake-lib.sh"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm allocation-fixture

  listed=$("$repo/bin/fm-test-run.sh" --list --family backend-dispatch)
  assert_contains "$listed" "tests/fm-spawn-retained-copy.test.sh" \
    "retained-spawn belongs to backend-dispatch"

  for path in bin/fm-task-copy-lib.sh bin/fm-spawn.sh bin/fm-wake-lib.sh; do
    printf '\n' >>"$repo/$path"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort) \
      || fail "$path production-only selection failed"
    case "$path" in
      bin/fm-task-copy-lib.sh) set -- backend-dispatch pr-forge session-bootstrap secondmate ;;
      bin/fm-spawn.sh) set -- backend-dispatch pure-contract-unit ;;
      bin/fm-wake-lib.sh) set -- watcher-wake-lock ;;
    esac
    expected=$(
      for family in "$@"; do
        "$repo/bin/fm-test-run.sh" --list --family "$family"
      done | LC_ALL=C sort -u
    )
    [ "$listed" = "$expected" ] \
      || fail "$path must select exactly its consuming families: $listed"
    git -C "$repo" add "$path"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm allocation-owner
  done
  rm -rf "$tmp"
  pass "a task-copy change selects retained-spawn and secondmate safety; spawn and wake changes keep their own families"
}

test_changed_dependency_selection_and_unmapped_failure() {
  local tmp repo listed rc source script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  : >"$repo/bin/fm-env-lib.sh"
  for script in fm-dispatch-resolve.test.sh fm-skill-pick.test.sh; do
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" add bin/fm-env-lib.sh tests/fm-dispatch-resolve.test.sh tests/fm-skill-pick.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm typesafe-fixture
  printf '\n' >>"$repo/bin/fm-env-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "environment accessor retains pr-forge coverage"
  assert_contains "$listed" "tests/fm-dispatch-resolve.test.sh" "environment accessor selects dispatch coverage"
  assert_contains "$listed" "tests/fm-skill-pick.test.sh" "environment accessor selects picker coverage"
  assert_not_contains "$listed" "tests/fm-daemon.test.sh" "environment accessor selection stays focused"
  git -C "$repo" add bin/fm-env-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm environment-change

  printf '\n' >>"$repo/tests/lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "shared helper selects pr-forge dependents"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" "shared helper selects secondmate dependents"
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "shared helper selects snapshot dependents"
  git -C "$repo" add tests/lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm helper-change

  printf '\n' >>"$repo/tests/git-config-helpers.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "git-config helper selects lib.sh dependents"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" "git-config helper selects secondmate dependents"
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "git-config helper selects snapshot dependents"
  git -C "$repo" add tests/git-config-helpers.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm git-config-helper-change

  printf '\n' >>"$repo/tests/fm-backend-herdr-eventwait.test.py"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend-herdr-smoke.test.sh" "eventwait test selects Herdr coverage"
  assert_contains "$listed" "tests/fm-backend.test.sh" "eventwait test selects backend coverage"
  git -C "$repo" add tests/fm-backend-herdr-eventwait.test.py
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm eventwait-change

  printf '\n' >>"$repo/bin/fm-supervisor-target-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-daemon.test.sh" "supervisor target selects daemon coverage"
  assert_contains "$listed" "tests/fm-afk-return.test.sh" "supervisor target selects afk coverage"
  git -C "$repo" add bin/fm-supervisor-target-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervisor-change

  printf '\n' >>"$repo/.agents/skills/example/SKILL.md"
  printf '\n' >>"$repo/.claude/settings.json"
  printf '\n' >>"$repo/.pi/extensions/fm-primary-pi-watch.ts"
  printf '\n' >>"$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-ask-user-authority.test.sh" "skill source selects pure contract coverage"
  assert_contains "$listed" "tests/fm-arm-pretool-check.test.sh" "Claude and Pi source selects hook coverage"
  assert_contains "$listed" "tests/fm-pi-watch-extension.test.sh" "Pi source selects watcher coverage"
  assert_contains "$listed" "tests/fm-pi-windows-shell-invocation.test.sh" \
    "turn-end extension selects native-Windows shell coverage"
  git -C "$repo" add .agents .claude .pi
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm non-bin-source-change

  printf '\n' >>"$repo/.pi/extensions/lib/fm-operational-input.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pi-windows-shell-invocation.test.sh" \
    "operational-input extension selects native-Windows shell coverage"
  git -C "$repo" add .pi/extensions/lib/fm-operational-input.ts
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm operational-input-source-change

  printf '\n' >>"$repo/.agents/skills/harness-adapters/references/common/dispatch.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-harness-adapter-references.test.sh" "harness adapter reference selects portable structural coverage"
  assert_contains "$listed" "tests/fm-harness-adapter-instructions-live-e2e.test.sh" "harness adapter reference selects opt-in instruction coverage"
  git -C "$repo" add .agents/skills/harness-adapters
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm harness-adapter-reference-change

  printf '\n' >>"$repo/.agents/skills/harness-adapters/SKILL.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-harness-adapter-references.test.sh" "harness adapter router selects portable structural coverage"
  assert_contains "$listed" "tests/fm-harness-adapter-instructions-live-e2e.test.sh" "harness adapter router selects opt-in instruction coverage"
  git -C "$repo" add .agents/skills/harness-adapters/SKILL.md
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm harness-adapter-router-change

  mkdir -p "$repo/.agents/skills/hyper-jev/cookbook" "$repo/.agents/skills/hyper-jev/templates/starter/src/core"
  : >"$repo/.agents/skills/hyper-jev/LICENSE"
  : >"$repo/.agents/skills/hyper-jev/cookbook/README.md"
  : >"$repo/.agents/skills/hyper-jev/templates/starter/src/core/client.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "vendored skill files were refused as unmapped changed sources"
  assert_not_contains "$listed" "tests/fm-ask-user-authority.test.sh" "vendored skill files select no suite"
  git -C "$repo" add .agents/skills/hyper-jev
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm vendored-skill-change

  mkdir -p "$repo/bin/ten-levels/extensions" "$repo/tests/assets"
  : >"$repo/bin/ten-levels/extensions/report.ts"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-jev-guard.test.sh"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-jev-guard-audit.test.sh"
  chmod +x "$repo/tests/fm-jev-guard.test.sh" "$repo/tests/fm-jev-guard-audit.test.sh"
  : >"$repo/tests/assets/retired-asset.mjs"
  git -C "$repo" add tests/fm-jev-guard.test.sh tests/fm-jev-guard-audit.test.sh tests/assets/retired-asset.mjs
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm guard-fixture
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-jev-guard.test.sh" "vendored jev-guard files select the jev-guard suite"
  assert_contains "$listed" "tests/fm-jev-guard-audit.test.sh" "a report.ts-only change selects the audit-row suite"
  git -C "$repo" add bin/ten-levels
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm vendored-guard-change
  git -C "$repo" rm -q tests/assets/retired-asset.mjs
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "a retired test asset was refused as an unmapped changed source"
  [ -z "$listed" ] || fail "an unreferenced retired test asset must select no suite: $listed"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm retired-asset-change

  mkdir -p "$repo/bin/ten-levels/src/levels/level05"
  : >"$repo/bin/ten-levels/src/levels/level05/model-router.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-dispatch-resolve.test.sh" "vendored Level 5 routers select the typed dispatch resolver suite"
  assert_contains "$listed" "tests/fm-jev-guard.test.sh" "vendored Level 5 routers keep the jev-guard suite"
  git -C "$repo" add bin/ten-levels
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm vendored-level5-change

  mkdir -p "$repo/tests/assets"
  : >"$repo/tests/assets/board-render-harness.mjs"
  printf '#!/usr/bin/env bash\nnode tests/assets/board-render-harness.mjs\n' >"$repo/tests/fm-bearings-board-render.test.sh"
  chmod +x "$repo/tests/fm-bearings-board-render.test.sh"
  git -C "$repo" add tests/assets/board-render-harness.mjs tests/fm-bearings-board-render.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm board-render-fixture
  git -C "$repo" rm -q tests/assets/board-render-harness.mjs
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "a referenced deleted test asset must select its consumer"
  assert_contains "$listed" "tests/fm-bearings-board-render.test.sh" "a deleted board-render harness selects its surviving consumer"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm referenced-asset-deletion

  printf '\n' >>"$repo/bin/fm-procevent-quota.sh"
  printf '\n' >>"$repo/bin/fm-quota-choose.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "quota process-event source selects its focused test"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "quota chooser source selects its focused test"
  git -C "$repo" add bin/fm-procevent-quota.sh bin/fm-quota-choose.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm quota-source-change

  printf '\n' >>"$repo/bin/fm-quota-axi-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "shared quota validator selects process-event coverage"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "shared quota validator selects chooser coverage"
  git -C "$repo" add bin/fm-quota-axi-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm quota-validator-change

  printf '\n' >>"$repo/bin/fm-control-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend.test.sh" \
    "control library keeps backend coverage"
  assert_contains "$listed" "tests/fm-session-start.test.sh" \
    "control library keeps session coverage"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "control library selects chooser coverage"
  git -C "$repo" add bin/fm-control-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm control-lib-change
  for source in fm-launch-proof-lib.sh fm-reboot-recover.sh; do
    printf '\n' >>"$repo/bin/$source"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
    assert_contains "$listed" "tests/fm-backend.test.sh" \
      "$source keeps backend coverage"
    assert_contains "$listed" "tests/fm-session-start.test.sh" \
      "$source keeps session coverage"
    assert_contains "$listed" "tests/fm-supervision-events.test.sh" \
      "$source selects supervision event coverage"
    assert_contains "$listed" "tests/fm-omp-reboot-live-e2e.test.sh" \
      "$source selects live reboot coverage"
    assert_contains "$listed" "tests/fm-omp-composer-box-live-e2e.test.sh" \
      "$source selects live composer recovery coverage"
    assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" \
      "$source selection stays focused"
    git -C "$repo" add "bin/$source"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm "$source-change"
  done

  printf '\n' >>"$repo/bin/fm-composer-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend.test.sh" \
    "composer library keeps backend coverage"
  assert_contains "$listed" "tests/fm-ask-user-authority.test.sh" \
    "composer library keeps pure contract coverage"
  assert_contains "$listed" "tests/fm-omp-composer-box-live-e2e.test.sh" \
    "composer library keeps live coverage"
  for script in fm-composer-native-band.test.sh fm-composer-native-continuation.test.sh fm-composer-native-idle-hint.test.sh fm-task-inbox.test.sh fm-wake-queue.test.sh; do
    assert_contains "$listed" "tests/$script" \
      "composer library selects $script"
  done
  assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" \
    "composer library selection stays focused"
  git -C "$repo" add bin/fm-composer-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm composer-lib-change

  printf '\n' >>"$repo/bin/fm-timeout-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "timeout library selects quota polling coverage"
  git -C "$repo" add bin/fm-timeout-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm timeout-lib-change

  printf '\n' >>"$repo/src/unmapped.ts"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 2 ] || fail "unmapped changed source must fail with exit 2, got $rc"
  grep -Fq 'no changed-test mapping for source path: src/unmapped.ts' "$tmp/err" \
    || fail "unmapped changed source failure is not actionable: $(cat "$tmp/err")"

  rm -f "$repo/src/unmapped.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  [ -z "$listed" ] || fail "a retired unmapped source without consumers selected tests: $listed"
  rm -rf "$tmp"
  pass "changed selection covers dependents, fails closed for live unmapped source, and accepts retired unconsumed source"
}

test_changed_fleet_snapshot_selects_only_its_exact_ledger_consumer() {
  local tmp repo owner script listed expected family
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fleet-snapshot.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for script in fm-open-loops.test.sh fm-fleet-snapshot-view.test.sh; do
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  for owner in fm-bearings-snapshot.sh fm-fleet-snapshot.sh fm-fleet-view.sh fm-contributions.sh fm-contributions.jq fm-home-summary-refresh.sh; do
    : >"$repo/bin/$owner"
  done
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fleet-snapshot-fixture
  family=$(cd "$repo" && bin/fm-test-run.sh --list --family snapshot-bearings)
  [ -n "$family" ] || fail "snapshot fixture family is empty"
  for owner in fm-fleet-snapshot.sh fm-bearings-snapshot.sh fm-fleet-view.sh fm-contributions.sh fm-contributions.jq fm-home-summary-refresh.sh; do
    printf '\n' >>"$repo/bin/$owner"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$owner changed selection failed"
    if [ "$owner" = fm-fleet-snapshot.sh ]; then
      expected=$(printf '%s\n%s\n' "$family" tests/fm-open-loops.test.sh | LC_ALL=C sort)
    else
      expected=$(printf '%s\n' "$family" | LC_ALL=C sort)
    fi
    [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
      || fail "$owner selected unrelated suites, omitted a consumer, or duplicated a suite: $listed"
    assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" "$owner must not select unrelated pr-forge coverage"
    git -C "$repo" add "bin/$owner"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm "$owner-change"
  done
  rm -rf "$tmp"
  pass "fleet snapshot selects its exact ledger consumer without widening snapshot siblings"
}

test_changed_watch_helpers_select_runnable_consumers() {
  local tmp repo listed expected path out status
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-watch-helpers.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cp -R "$ROOT/bin/." "$repo/bin/"
  cp "$ROOT/tests/fm-pi-watch-loader-live.test.sh" "$repo/tests/"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-omp-harness.test.sh"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-omp-harness-watch.test.sh"
  : >"$repo/tests/fm-pi-watch-loader-live.test.mjs"
  : >"$repo/tests/watch-lifecycle-expiry.mjs"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm watch-fixture
  for path in fm-pi-watch-loader-live.test.mjs watch-lifecycle-expiry.mjs; do
    printf '\n' >>"$repo/tests/$path"
    listed=$("$repo/bin/fm-test-run.sh" --list --changed --base HEAD) \
      || fail "$path failed changed-test selection"
    case "$path" in
      fm-pi-watch-loader-live.test.mjs) expected=tests/fm-pi-watch-loader-live.test.sh ;;
      watch-lifecycle-expiry.mjs) expected=$(printf '%s\n' tests/fm-omp-harness-watch.test.sh tests/fm-omp-harness.test.sh tests/fm-pi-watch-extension.test.sh) ;;
    esac
    [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] || fail "$path selected incorrect consumers: $listed"
    git -C "$repo" add "tests/$path"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm helper-change
  done
  listed=$("$repo/bin/fm-test-run.sh" --list --family live-harness-optin)
  assert_contains "$listed" tests/fm-pi-watch-loader-live.test.sh "loader regression must belong to the opt-in family"
  cp "$ROOT/tests/lib.sh" "$repo/tests/"
  out=$(FM_LIVE=0 FM_PI_WATCH_LOADER_LIVE_E2E=0 "$repo/bin/fm-test-run.sh" --jobs 1 tests/fm-pi-watch-loader-live.test.sh 2>&1) && status=0 || status=$?
  expect_code 0 "$status" "disabled Pi loader regression: $out"
  assert_contains "$out" "skip: live: disabled by FM_PI_WATCH_LOADER_LIVE_E2E=0" "loader must skip before requiring the SDK"
  assert_contains "$out" "expected_gate_skip=live-capability" "loader skip must use the live capability class"
  assert_contains "$out" "skipped_gate=1" "runner must record the disabled loader regression"
  rm -rf "$tmp"
  pass "watch JavaScript helpers select runnable consumers and the loader regression is gated"
}

test_changed_status_owners_select_all_consuming_tests() {
  local tmp repo listed expected family script owner
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-status-record.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cp -R "$ROOT/bin/." "$repo/bin/"
  cp -R "$ROOT/tests/." "$repo/tests/"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm status-owner-fixture

  for owner in \
    fm-status-record-lib.sh \
    fm-status-decision-lib.sh \
    fm-status-event-lib.sh \
    fm-status-wake-lib.sh \
    fm-status-io-lib.sh \
    fm-file-identity-lib.sh \
    fm-utc-lib.sh; do
    printf '\n' >>"$repo/bin/$owner"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$owner owner-only change failed selection"
    expected=$(
      {
        for family in pure-contract-unit standalone secondmate session-bootstrap afk watcher-wake-lock backend-dispatch pr-forge snapshot-bearings real-treehouse; do
          "$repo/bin/fm-test-run.sh" --list --family "$family"
        done
        printf '%s\n' \
          tests/fm-afk-pi-herdr-return-e2e.test.sh \
          tests/fm-backend-orca.test.sh \
          tests/fm-backend-zellij.test.sh \
          tests/fm-stat-shadowing.test.sh
        if [ "$owner" = fm-utc-lib.sh ]; then
          printf '%s\n' tests/fm-afk-launch.test.sh
        fi
      } | LC_ALL=C sort -u
    )
    [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
      || fail "$owner change must select exactly its ten consuming families and owner-specific scripts: $listed"
    for script in \
      fm-classify-corr-token.test.sh \
      fm-pending-reply.test.sh \
      fm-remote-transport-lanes.test.sh \
      fm-afk-return.test.sh \
      fm-gotmp.test.sh \
      fm-pi-branch-extension.test.sh \
      fm-send-resolve-key.test.sh \
      fm-pr-merge.test.sh \
      fm-pr-check-security.test.sh \
      fm-fleet-snapshot-view.test.sh \
      fm-afk-pi-herdr-return-e2e.test.sh \
      fm-backend-orca.test.sh \
      fm-backend-zellij.test.sh \
      fm-stat-shadowing.test.sh; do
      assert_contains "$listed" "tests/$script" "$owner change missed $script"
    done
    if [ "$owner" = fm-utc-lib.sh ]; then
      assert_contains "$listed" "tests/fm-afk-launch.test.sh" "$owner change missed away-contract launch coverage"
    fi
    git -C "$repo" add "bin/$owner"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm "$owner-change"
  done
  rm -rf "$tmp"
  pass "all status, identity, and UTC owner-only changes select consuming families and exact additional consumers"
}

# A direct test reference is per-script evidence. Widening it to the referencing
# test's whole family is what turned a one-line change to a shared helper into
# every real-Herdr E2E, including scripts with no dependency on it at all.
# Consumer bin/ scripts must still resolve through the curated map, so recorded
# family-level coupling is not lost along the way.
test_changed_bin_reference_selects_per_script_not_per_family() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed-scope.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/bin/shared-probe-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)

  assert_contains "$listed" "tests/fm-backend-herdr-smoke.test.sh" \
    "the one gated script that names the helper must still be selected"
  case "$listed" in
    *tests/fm-control-herdr-smoke.test.sh*)
      fail "a single gated script's reference dragged in its whole family: $listed"
      ;;
  esac
  # The curated consumer keeps its family-level coupling.
  assert_contains "$listed" "tests/fm-daemon.test.sh" \
    "a curated consumer of the helper must still select its whole family"
  assert_contains "$listed" "tests/fm-pi-watch-extension.test.sh" \
    "a curated consumer of the helper must still select its whole family"

  rm -rf "$tmp"
  pass "a bin reference selects the referencing scripts, and consumers still select their curated families"
}

# Exercise begin/end markers from real fixture processes to prove the automatic
# changed-suite default and its explicit serial override.
test_changed_uses_bounded_automatic_concurrency() {
  local tmp repo script serial_shape parallel_shape timeout_repo timeout_script expected_jobs rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed-consent.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  for script in fm-backend-herdr-smoke.test.sh fm-daemon.test.sh fm-pi-watch-extension.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - concurrency consent fixture"
SH
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixtures
  printf '\n' >>"$repo/bin/shared-probe-lib.sh"

  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --json "$tmp/parallel.json") \
    >"$tmp/parallel.out" 2>"$tmp/parallel.err" \
    || fail "default changed fixture run failed: $(cat "$tmp/parallel.err")"
  parallel_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/parallel.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$parallel_shape" = FM_TEST_BEGIN,FM_TEST_BEGIN ] \
    || fail "plain --changed did not use bounded concurrent scheduling: $parallel_shape"

  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --jobs 1 --json "$tmp/serial.json") \
    >"$tmp/serial.out" 2>"$tmp/serial.err" \
    || fail "explicit serial changed fixture run failed: $(cat "$tmp/serial.err")"
  serial_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/serial.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$serial_shape" = FM_TEST_BEGIN,FM_TEST_END ] \
    || fail "explicit --jobs 1 did not force serial execution: $serial_shape"
  expected_jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$expected_jobs" in
    ''|*[!0-9]*) expected_jobs=1 ;;
  esac
  [ "$expected_jobs" -le 4 ] || expected_jobs=4
  [ "$expected_jobs" -ge 1 ] || expected_jobs=1
  python3 - "$tmp/parallel.json" "$tmp/serial.json" "$expected_jobs" <<'PY' \
    || fail "changed timing artifacts did not record their resolved worker counts"
import json, sys
automatic = json.load(open(sys.argv[1], encoding="utf-8"))
serial = json.load(open(sys.argv[2], encoding="utf-8"))
expected = int(sys.argv[3])
assert automatic["selection"].split(";")[-1] == f"jobs={expected}"
assert serial["selection"].split(";")[-1] == "jobs=1"
PY

  timeout_repo="$tmp/timeout-repo"
  timeout_script=tests/fm-calm-pi-extension.test.sh
  mkdir -p "$timeout_repo/bin" "$timeout_repo/tests"
  cp "$RUNNER" "$timeout_repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-duration.py" "$timeout_repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$timeout_repo/tests/"
  cat >"$timeout_repo/$timeout_script" <<'SH'
#!/usr/bin/env bash
echo "not ok - automatic progress guard was bypassed"
sleep 30
SH
  chmod +x "$timeout_repo/bin/fm-test-run.sh" "$timeout_repo/$timeout_script"
  git -C "$timeout_repo" init -q
  git -C "$timeout_repo" add .
  git -C "$timeout_repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  printf '\n' >>"$timeout_repo/$timeout_script"
  rc=0
  (cd "$timeout_repo" && FM_DURATION_NO_PROGRESS_SECS=2 FM_DURATION_FILE="$tmp/timeout-durations.jsonl" \
    bin/fm-test-run.sh --changed --base HEAD) \
    >"$tmp/timeout.out" 2>"$tmp/timeout.err" || rc=$?
  [ "$rc" -eq 1 ] || fail "a script that stops making progress must fail the run, got $rc: $(cat "$tmp/timeout.out" "$tmp/timeout.err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-calm-pi-extension\.test\.sh exit=124 ' "$tmp/timeout.out" \
    || fail "single unproven changed script did not receive the automatic progress guard: $(cat "$tmp/timeout.out")"
  assert_contains "$(cat "$tmp/timeout.err")" "no_progress" \
    "the progress guard did not report why the changed script was stopped"

  rm -rf "$tmp"
  pass "changed defaults to bounded automatic scheduling with serial override"
}

# The progress guard wraps every automatic --changed script, and a parallel
# worker captures that wrapper's stderr beside the script's. The guard's own
# lines (calibration notes and heartbeats) must never reach the script's captured
# output: gate-skip detection reads that output's first line, so a skip printed
# after any of them, as a script slow to print on a loaded host does, would be a
# silent green. A gate-skipped run also stays out of calibration, as it always
# has. tests/fm-daemon.test.sh runs in the concurrent phase of this fixture.
test_changed_progress_guard_keeps_delayed_gate_skip_and_calibration_hygiene() {
  local tmp repo rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-guard-skip.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cat >"$repo/tests/fm-daemon.test.sh" <<'SH'
#!/usr/bin/env bash
sleep 3
echo "skip: herdr not found"
SH
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixtures
  printf '\n' >>"$repo/bin/shared-probe-lib.sh"

  rc=0
  (cd "$repo" && FM_DURATION_FILE="$tmp/durations.jsonl" \
    bin/fm-test-run.sh --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "a delayed gate skip must still pass the run, got $rc: $(cat "$tmp/out" "$tmp/err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-daemon\.test\.sh exit=0 .*gate_skip=true' "$tmp/out" \
    || fail "a gate skip printed after the guard's own lines was counted as a plain pass: $(cat "$tmp/out")"
  assert_contains "$(cat "$tmp/out")" "skipped_gate=1" "the delayed gate skip was not counted in the summary"
  assert_contains "$(cat "$tmp/err")" "gate skip: tests/fm-daemon.test.sh: herdr not found" \
    "the delayed gate skip's reason was lost"
  if grep -Eq '^(progress|calibration|fallback):' "$tmp/out"; then
    fail "the progress guard's own lines reached the replayed script output: $(cat "$tmp/out")"
  fi
  python3 - "$tmp/durations.jsonl" <<'PY' || fail "gate-skipped and ordinary guarded runs were not recorded as calibration hygiene requires: $(cat "$tmp/durations.jsonl" 2>&1)"
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
by_key = {}
for row in rows:
    by_key.setdefault(row["key"], []).append(row)
skip = by_key.get("test.tests/fm-daemon.test.sh", [])
assert len(skip) == 1 and skip[0]["exit"] == 0 and skip[0]["calibration"] is False, skip
ordinary = by_key.get("test.tests/fm-pi-watch-extension.test.sh", [])
assert len(ordinary) == 1 and ordinary[0]["calibration"] is True, ordinary
PY
  rm -rf "$tmp"
  pass "the changed progress guard keeps a delayed gate skip a gate skip and out of calibration"
}

# Output is progress as well as CPU time, in the concurrent path too. A script
# that prints steadily while it waits on something slow spends almost no CPU, and
# ps reports CPU time in whole seconds on Linux, so output is the only signal that
# keeps it alive. tests/fm-daemon.test.sh runs in the concurrent phase of this
# fixture beside other admissible scripts.
test_changed_parallel_guard_counts_low_cpu_script_output_as_progress() {
  local tmp repo rc shape
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-guard-talker.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cat >"$repo/tests/fm-daemon.test.sh" <<'SH'
#!/usr/bin/env bash
python3 -c 'import time
for tick in range(40):
    print("tick", tick, flush=True)
    time.sleep(0.25)'
echo "ok - patient low-CPU script"
SH
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixtures
  printf '\n' >>"$repo/bin/shared-probe-lib.sh"

  rc=0
  (cd "$repo" && FM_DURATION_NO_PROGRESS_SECS=4 FM_DURATION_FILE="$tmp/durations.jsonl" \
    bin/fm-test-run.sh --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$shape" = FM_TEST_BEGIN,FM_TEST_BEGIN ] \
    || fail "the fixture did not take the concurrent path: $shape"
  [ "$rc" -eq 0 ] || fail "a script whose output keeps coming must not be stopped, got $rc: $(cat "$tmp/err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-daemon\.test\.sh exit=0 ' "$tmp/out" \
    || fail "the patient low-CPU script did not finish green: $(cat "$tmp/out")"
  assert_contains "$(cat "$tmp/out")" "ok - patient low-CPU script" "the script's output was not replayed"
  if grep -q 'no_progress' "$tmp/err"; then
    fail "the progress guard stopped a script that was printing: $(cat "$tmp/err")"
  fi
  rm -rf "$tmp"
  pass "the concurrent changed progress guard treats a low-CPU script's output as progress"
}

test_windows_posix_mode_emulation_does_not_fail_parallel_runs() {
  local tmp repo fakebin real_stat out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-windows-modes.XXXXXX")
  repo="$tmp/repo"
  fakebin="$tmp/fakebin"
  real_stat=$(command -v stat)
  init_changed_fixture_repo "$repo"
  mkdir -p "$fakebin"
  cat >"$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_UNAME:-MINGW64_NT-10.0}"
SH
  cat >"$fakebin/stat" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -c ] && [ "${2:-}" = %a ]; then
  printf '%s\n' 755
  exit 0
fi
exec "$REAL_STAT" "$@"
SH
  chmod +x "$fakebin/uname" "$fakebin/stat"
  rc=0
  out=$(cd "$repo" && PATH="$fakebin:$PATH" REAL_STAT="$real_stat" \
    bin/fm-test-run.sh --jobs 2 \
      tests/fm-arm-pretool-check.test.sh tests/fm-ask-user-authority.test.sh 2>&1) || rc=$?
  expect_code 0 "$rc" "native-Windows POSIX-mode emulation"
  assert_contains "$out" "FM_TEST_SUMMARY total=2 failed=0" \
    "Windows mode emulation did not complete both parallel scripts"

  rc=0
  out=$(cd "$repo" && PATH="$fakebin:$PATH" REAL_STAT="$real_stat" FAKE_UNAME=CYGWIN_NT-10.0 \
    bin/fm-test-run.sh --jobs 2 \
      tests/fm-arm-pretool-check.test.sh tests/fm-ask-user-authority.test.sh 2>&1) || rc=$?
  expect_code 1 "$rc" "Cygwin POSIX-mode enforcement"
  assert_contains "$out" "isolation failure: worker root mode is 755, expected 0700" \
    "Cygwin mode enforcement did not reject a non-0700 worker root"
  rm -rf "$tmp"
  pass "Windows emulation exempts only synthetic POSIX modes"
}

# Native Windows Python cannot start bin/fm-duration.py run (it has no POSIX
# process groups), so plain --changed must run the selected scripts itself on a
# Windows bash host instead of routing each one through that runner. The fixture
# helper refuses `run` the way that Python does and hands every other subcommand
# to the real helper, and a fake uname emulates the host. The same fixture on a
# POSIX host still sends every script through the progress runner, so the guard
# is gone only where the runner cannot exist.
test_changed_runs_unguarded_on_native_windows_bash() {
  local tmp repo fakebin script out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-windows-guard.XXXXXX")
  repo="$tmp/repo"
  fakebin="$tmp/fakebin"
  init_changed_fixture_repo "$repo"
  mkdir -p "$fakebin"
  cat >"$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_UNAME:-MINGW64_NT-10.0}"
SH
  chmod +x "$fakebin/uname"
  cat >"$repo/bin/fm-duration.py" <<'PY'
import os, sys
if sys.argv[1:2] == ['run']:
    with open(os.environ['FM_TEST_RUN_LOG'], 'a') as log:
        log.write(' '.join(sys.argv[1:3]) + '\n')
    sys.exit('error: progress runner requires the Firstmate POSIX shell and POSIX Python process groups')
os.execv(sys.executable, [sys.executable, os.environ['FM_TEST_REAL_DURATION'], *sys.argv[1:]])
PY
  for script in fm-daemon.test.sh fm-pi-watch-extension.test.sh; do
    printf '#!/usr/bin/env bash\n: >"%s/ran.%s"\necho "ok - windows guard fixture"\n' \
      "$tmp" "$script" >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixtures
  printf '\n' >>"$repo/bin/shared-probe-lib.sh"

  : >"$tmp/run.log"
  rc=0
  out=$(cd "$repo" && PATH="$fakebin:$PATH" FM_DURATION_FILE="$tmp/durations.jsonl" \
    FM_TEST_REAL_DURATION="$ROOT/bin/fm-duration.py" FM_TEST_RUN_LOG="$tmp/run.log" \
    bin/fm-test-run.sh --changed --base HEAD 2>&1) || rc=$?
  expect_code 0 "$rc" "plain --changed on an emulated native Windows bash: $out"
  for script in fm-daemon.test.sh fm-pi-watch-extension.test.sh; do
    [ -e "$tmp/ran.$script" ] || fail "$script was not run on the emulated Windows host: $out"
    grep -Fq "tests/$script exit=0 " <<<"$out" \
      || fail "$script did not finish green on the emulated Windows host: $out"
  done
  [ ! -s "$tmp/run.log" ] \
    || fail "the Windows host still routed scripts through the progress runner: $(cat "$tmp/run.log")"
  assert_contains "$out" "failed=0" "the emulated Windows run did not report every script green"

  rm -f "$tmp"/ran.*
  : >"$tmp/run.log"
  rc=0
  out=$(cd "$repo" && FM_DURATION_FILE="$tmp/durations.jsonl" \
    FM_TEST_REAL_DURATION="$ROOT/bin/fm-duration.py" FM_TEST_RUN_LOG="$tmp/run.log" \
    bin/fm-test-run.sh --changed --base HEAD 2>&1) || rc=$?
  expect_code 1 "$rc" "plain --changed on a POSIX host keeps the progress runner: $out"
  assert_contains "$(cat "$tmp/run.log")" "run test.tests/fm-daemon.test.sh" \
    "a POSIX host did not send the changed script through the progress runner"
  [ ! -e "$tmp/ran.fm-daemon.test.sh" ] \
    || fail "the refusing progress runner still let a guarded script run: $out"

  rm -rf "$tmp"
  pass "plain --changed runs unguarded on native Windows bash and stays guarded on POSIX"
}

# A local verification round names the subjects it cares about. Exercise begin/end
# markers from real fixture processes to prove that a plain list of script paths
# gets bounded automatic scheduling without changing its per-script timeout
# contract, so verifying several subjects is one bounded concurrent run rather
# than a serial chain of separate `bash tests/X.test.sh` invocations.
test_script_list_uses_bounded_automatic_concurrency() {
  local tmp repo script parallel_shape serial_shape mixed_shape expected_jobs
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-script-list.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  rm -f "$repo/bin/fm-timeout-lib.sh"
  # fm-arm-pretool-check and fm-pr-merge are individually proven isolated;
  # fm-backend-orca is not, so it must still land in the serial tail.
  for script in fm-arm-pretool-check.test.sh fm-pr-merge.test.sh fm-backend-orca.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - script-list concurrency fixture"
SH
    chmod +x "$repo/tests/$script"
  done

  (cd "$repo" && bin/fm-test-run.sh tests/fm-arm-pretool-check.test.sh tests/fm-pr-merge.test.sh \
      --json "$tmp/parallel.json") >"$tmp/parallel.out" 2>"$tmp/parallel.err" \
    || fail "default script-list run failed: $(cat "$tmp/parallel.err")"
  parallel_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/parallel.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$parallel_shape" = FM_TEST_BEGIN,FM_TEST_BEGIN ] \
    || fail "a plain script list did not use bounded concurrent scheduling: $parallel_shape"

  (cd "$repo" && bin/fm-test-run.sh tests/fm-arm-pretool-check.test.sh tests/fm-pr-merge.test.sh \
      --jobs 1 --json "$tmp/serial.json") >"$tmp/serial.out" 2>"$tmp/serial.err" \
    || fail "explicit serial script-list run failed: $(cat "$tmp/serial.err")"
  serial_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/serial.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$serial_shape" = FM_TEST_BEGIN,FM_TEST_END ] \
    || fail "explicit --jobs 1 did not force a serial script list: $serial_shape"

  # An unproven script in the list is scheduled around, never refused and never
  # run beside another script.
  (cd "$repo" && bin/fm-test-run.sh tests/fm-arm-pretool-check.test.sh tests/fm-pr-merge.test.sh \
      tests/fm-backend-orca.test.sh) >"$tmp/mixed.out" 2>"$tmp/mixed.err" \
    || fail "mixed proven/unproven script list failed: $(cat "$tmp/mixed.err")"
  mixed_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/mixed.out" | awk '{print $1}' | paste -sd, -)
  [ "$mixed_shape" = FM_TEST_BEGIN,FM_TEST_BEGIN,FM_TEST_END,FM_TEST_END,FM_TEST_BEGIN,FM_TEST_END ] \
    || fail "an unproven script was not kept in the serial tail: $mixed_shape"

  expected_jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$expected_jobs" in
    ''|*[!0-9]*) expected_jobs=1 ;;
  esac
  [ "$expected_jobs" -le 4 ] || expected_jobs=4
  [ "$expected_jobs" -ge 1 ] || expected_jobs=1
  python3 - "$tmp/parallel.json" "$tmp/serial.json" "$expected_jobs" <<'PYJSON' \
    || fail "script-list timing artifacts did not record their resolved worker counts"
import json, sys
automatic = json.load(open(sys.argv[1], encoding="utf-8"))
serial = json.load(open(sys.argv[2], encoding="utf-8"))
expected = int(sys.argv[3])
assert automatic["selection"].split(";")[-1] == f"jobs={expected}"
assert serial["selection"].split(";")[-1] == "jobs=1"
PYJSON

  (cd "$repo" && bin/fm-test-run.sh tests/fm-backend-orca.test.sh) \
    >"$tmp/named.out" 2>"$tmp/named.err" \
    || fail "a named script unexpectedly required a timeout helper: $(cat "$tmp/named.err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-backend-orca\.test\.sh exit=0 ' "$tmp/named.out" \
    || fail "a named script did not run without an automatic bound: $(cat "$tmp/named.out")"

  rm -rf "$tmp"
  pass "a plain script list defaults to bounded automatic concurrency without an automatic timeout"
}

test_family_proofs_run_in_separate_concurrent_phases() {
  local tmp repo script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-family-phases.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  chmod +x "$repo/bin/fm-test-run.sh"
  for script in \
    fm-calm-pi-extension.test.sh fm-vendor-auth-probe.test.sh \
    fm-pr-check-security.test.sh fm-teardown.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - family phase fixture"
SH
    chmod +x "$repo/tests/$script"
  done

  (cd "$repo" && bin/fm-test-run.sh \
      tests/fm-pr-check-security.test.sh tests/fm-calm-pi-extension.test.sh \
      tests/fm-teardown.test.sh tests/fm-vendor-auth-probe.test.sh --jobs 4) \
    >"$tmp/out" 2>"$tmp/err" \
    || fail "cross-family phase fixture failed: $(cat "$tmp/err")"

  python3 - "$tmp/out" <<'PY' \
    || fail "family-proof scripts from different families overlapped: $(cat "$tmp/out")"
import re, sys
active = {}
overlap = {"pure-contract-unit": False, "pr-forge": False}
for line in open(sys.argv[1], encoding="utf-8"):
    if line.startswith("FM_TEST_BEGIN "):
        match = re.search(r" (tests/\S+) family=(\S+) ", line)
        assert match, line
        path, family = match.groups()
        assert not active or set(active.values()) == {family}, (active, line)
        active[path] = family
        if sum(value == family for value in active.values()) > 1:
            overlap[family] = True
    elif line.startswith("FM_TEST_END "):
        match = re.search(r" (tests/\S+) exit=", line)
        assert match and match.group(1) in active, (active, line)
        del active[match.group(1)]
assert not active, active
assert all(overlap.values()), overlap
PY

  rm -rf "$tmp"
  pass "family proofs run concurrently only within separate family phases"
}

test_empty_selection_emits_summary() {
  local tmp repo out json rc fake_bin real_git
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-empty.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf 'documentation only\n' >"$repo/README.md"
  out=$(cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --json "$tmp/artifacts/timing.json" 2>"$tmp/err") \
    || fail "empty valid changed selection must pass"
  printf '%s\n' "$out" | grep -Eq \
    '^FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=[0-9]+$' \
    || fail "empty selection summary is missing or malformed: $out"
  json="$tmp/artifacts/timing.json"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["summary"]["total"] == 0
assert doc["summary"]["failed"] == 0
assert doc["summary"]["skipped_gate"] == 0
assert doc["summary"]["duration_ms"] >= 0
assert doc["scripts"] == []
assert doc["families"] == []
' "$json" || { rm -rf "$tmp"; fail "empty selection JSON summary is wrong"; }
  fake_bin="$tmp/fake-bin"
  real_git=$(command -v git)
  mkdir -p "$fake_bin"
  cat >"$fake_bin/git" <<'SH'
#!/usr/bin/env bash
if [ ! -e "$SLOW_GIT_MARKER" ]; then
  : >"$SLOW_GIT_MARKER"
  sleep 1
fi
exec "$REAL_GIT" "$@"
SH
  chmod +x "$fake_bin/git"
  rc=0
  (cd "$repo" && PATH="$fake_bin:$PATH" REAL_GIT="$real_git" SLOW_GIT_MARKER="$tmp/slow-git" \
    bin/fm-test-run.sh --changed --base HEAD --max-wall-ms 100) \
    >"$tmp/slow-selection.out" 2>"$tmp/slow-selection.err" || rc=$?
  [ "$rc" -eq 1 ] || fail "an empty run past its budget must fail normally, got $rc"
  grep -Eq '^FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=[0-9]+$' "$tmp/slow-selection.out" \
    || fail "over-budget empty selection omitted its summary"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=100 duration_ms=[0-9]+$' "$tmp/slow-selection.out" \
    || fail "over-budget empty selection omitted its budget result"
  [ -e "$tmp/slow-git" ] || fail "the slow selection fixture did not run"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --max-wall-ms nope) \
    >"$tmp/bad-budget.out" 2>"$tmp/bad-budget.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "malformed budget on an empty selection must be refused, got $rc"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --per-script-timeout-secs nope) \
    >"$tmp/bad-timeout.out" 2>"$tmp/bad-timeout.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "malformed timeout on an empty selection must be refused, got $rc"
  rm -rf "$tmp"
  pass "empty changed selection emits deterministic text and JSON summaries"
}

test_timing_markers_and_json() {
  local tmp fixture out json begin_n end_n summary
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-timing.XXXXXX")
  fixture="$tmp/ok.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$fixture" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture"
exit 0
SH
  chmod +x "$fixture"
  FM_TEST_KEY_SLOTS=1 FM_TEST_SLOT_DIR="$tmp/slots" \
    "$RUNNER" --json "$json" "$fixture" >"$out" 2>"$tmp/err.txt" \
    || { rm -rf "$tmp"; fail "runner should pass on a green fixture"; }
  begin_n=$(grep -c '^FM_TEST_BEGIN ' "$out" || true)
  end_n=$(grep -c '^FM_TEST_END ' "$out" || true)
  [ "$begin_n" -eq 1 ] || fail "expected one FM_TEST_BEGIN, got $begin_n"
  [ "$end_n" -eq 1 ] || fail "expected one FM_TEST_END, got $end_n"
  grep -Eq '^FM_TEST_BEGIN .+ family=unclassified expected_gate_skip=none$' "$out" \
    || fail "BEGIN line missing family/expected_gate_skip: $(grep '^FM_TEST_BEGIN' "$out")"
  grep -Eq '^FM_TEST_END .+ exit=0 duration_ms=[0-9]+ gate_skip=false$' "$out" \
    || fail "END line missing exit/duration/gate_skip: $(grep '^FM_TEST_END' "$out")"
  summary=$(grep '^FM_TEST_SUMMARY ' "$out" || true)
  assert_contains "$summary" "total=1" "summary total"
  assert_contains "$summary" "failed=0" "summary failed"
  assert_contains "$summary" "skipped_gate=0" "summary skipped_gate"
  grep -q '^FM_TEST_SLOWEST rank=1 ' "$out" \
    || fail "expected FM_TEST_SLOWEST rank=1"
  [ -f "$json" ] || fail "JSON timing artifact was not written"
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$json" \
    || fail "JSON timing artifact is not valid JSON"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert "scripts" in doc and len(doc["scripts"]) == 1, doc
assert doc["scripts"][0]["exit"] == 0
assert doc["scripts"][0]["gate_skip"] is False
assert doc["summary"]["total"] == 1
assert doc["summary"]["failed"] == 0
assert "duration_ms" in doc["scripts"][0]
assert "family" in doc["scripts"][0]
assert "cpu_ms" in doc["scripts"][0], "the artifact must carry the CPU field"
cpu_ms = doc["scripts"][0]["cpu_ms"]
assert isinstance(cpu_ms, int) and cpu_ms > 0, cpu_ms
' "$json" || { rm -rf "$tmp"; fail "JSON timing artifact missing required fields"; }
  rm -rf "$tmp"
  pass "timing markers and JSON artifact are valid"
}

test_aggregate_exit_behavior() {
  local tmp pass_f fail_f rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-agg.XXXXXX")
  pass_f="$tmp/pass.test.sh"
  fail_f="$tmp/fail.test.sh"
  cat >"$pass_f" <<'SH'
#!/usr/bin/env bash
echo "ok - pass"
exit 0
SH
  cat >"$fail_f" <<'SH'
#!/usr/bin/env bash
echo "not ok - fail"
exit 1
SH
  chmod +x "$pass_f" "$fail_f"
  rc=0
  "$RUNNER" "$pass_f" "$fail_f" >"$tmp/out.txt" 2>"$tmp/err.txt" || rc=$?
  [ "$rc" -ne 0 ] || fail "aggregate exit must be non-zero when any script fails"
  grep -q 'FM_TEST_SUMMARY total=2 failed=1' "$tmp/out.txt" \
    || fail "summary should report total=2 failed=1: $(grep FM_TEST_SUMMARY "$tmp/out.txt")"
  # All-green stays 0.
  rc=0
  "$RUNNER" "$pass_f" >"$tmp/out2.txt" 2>"$tmp/err2.txt" || rc=$?
  [ "$rc" -eq 0 ] || { rm -rf "$tmp"; fail "aggregate exit must be 0 when every script passes"; }
  rm -rf "$tmp"
  pass "aggregate exit reflects any script failure"
}

test_gate_skip_accounting() {
  local tmp skip_f out json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-skip.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found"
exit 0
SH
  chmod +x "$skip_f"
  "$RUNNER" --json "$json" "$skip_f" >"$out" 2>"$tmp/err.txt" \
    || fail "gate-skip fixture must exit 0 from the runner"
  grep -Eq '^FM_TEST_END .+ exit=0 duration_ms=[0-9]+ gate_skip=true$' "$out" \
    || fail "END must mark gate_skip=true: $(grep '^FM_TEST_END' "$out")"
  grep -q 'FM_TEST_SUMMARY total=1 failed=0 skipped_gate=1' "$out" \
    || fail "summary must count skipped_gate=1: $(grep FM_TEST_SUMMARY "$out")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["scripts"][0]["gate_skip"] is True
assert doc["summary"]["skipped_gate"] == 1
assert doc["summary"]["failed"] == 0
' "$json" || { rm -rf "$tmp"; fail "JSON gate_skip accounting is wrong"; }
  rm -rf "$tmp"
  pass "gate-skip accounting is honest and non-failing"
}

test_gate_skip_reason_is_recorded() {
  local tmp skip_f out json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-skipreason.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: live: fmnosuchharness absent"
exit 0
SH
  chmod +x "$skip_f"
  "$RUNNER" --json "$json" "$skip_f" >"$out" 2>"$tmp/err.txt" \
    || fail "a capability skip must still exit 0 from the runner"
  grep -q 'live: fmnosuchharness absent' "$tmp/err.txt" \
    || fail "the runner log must name what this host could not exercise: $(cat "$tmp/err.txt")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
record = doc["scripts"][0]
assert record["gate_skip"] is True, record
assert record["gate_skip_reason"] == "live: fmnosuchharness absent", record
' "$json" || { rm -rf "$tmp"; fail "the timing artifact must carry the skip reason"; }
  rm -rf "$tmp"
  pass "a gate skip records why it skipped"
}

test_model_index_live_guard_accounting() {
  local tmp tools tool scenario expected_skip expected_failed rc out first
  tmp=$(fm_test_tmproot fm-test-run-model-index-live)
  tools="$tmp/tools"
  mkdir -p "$tools" "$tmp/home"
  for tool in bash jq awk dirname basename mkdir mktemp rm cat cp stat \
    find chmod ps sed uname od tr sleep; do
    ln -s "$(command -v "$tool")" "$tools/$tool" \
      || fail "could not isolate live guard dependency $tool"
  done
  cat >"$tmp/codex" <<'SH'
#!/usr/bin/env bash
[ "$1" = --version ] || exit 90
printf 'fixture-codex\n'
SH
  cat >"$tmp/opencode" <<'SH'
#!/usr/bin/env bash
case "$1" in
  --version) printf 'fixture-opencode\n' ;;
  models)
    printf 'models\n' >> "$FM_INDEX_GUARD_CALLS"
    printf 'fixture/model\n'
    ;;
  *) exit 90 ;;
esac
SH
  cat >"$tmp/guard.test.sh" <<'SH'
#!/usr/bin/env bash
unset FM_LIVE FM_MODEL_INDEX_LIVE_E2E FM_TEST_LIB_SOURCED
export PATH="$FM_INDEX_GUARD_TOOLS"
export HOME="$FM_INDEX_GUARD_HOME" CODEX_HOME="$FM_INDEX_GUARD_HOME/.codex"
export FM_TEST_SKIP_ORPHAN_REAP=1 FM_TIMEOUT_MECHANISM_OVERRIDE=bash
case "$FM_INDEX_GUARD_CASE" in forced-*) export FM_MODEL_INDEX_LIVE_E2E=1 ;; esac
bash "$FM_INDEX_GUARD_ROOT/tests/fm-model-index-live-e2e.test.sh" >"$FM_INDEX_GUARD_OUTPUT" 2>&1
rc=$?
cat "$FM_INDEX_GUARD_OUTPUT"
exit "$rc"
SH
  chmod +x "$tmp/codex" "$tmp/opencode" "$tmp/guard.test.sh"
  for scenario in absent empty partial forced-absent forced-empty; do
    rm -f "$tools/codex" "$tools/opencode" "$tmp/calls"
    case "$scenario" in
      empty|partial|forced-empty) ln -s "$tmp/codex" "$tools/codex" ;;
    esac
    [ "$scenario" != partial ] || ln -s "$tmp/opencode" "$tools/opencode"
    expected_skip=1
    expected_failed=0
    case "$scenario" in
      partial) expected_skip=0 ;;
      forced-*) expected_skip=0; expected_failed=1 ;;
    esac
    FM_INDEX_GUARD_CASE="$scenario" FM_INDEX_GUARD_TOOLS="$tools" \
      FM_INDEX_GUARD_HOME="$tmp/home" FM_INDEX_GUARD_ROOT="$ROOT" \
      FM_INDEX_GUARD_OUTPUT="$tmp/guard.out" FM_INDEX_GUARD_CALLS="$tmp/calls" \
      "$RUNNER" --json "$tmp/timing.json" "$tmp/guard.test.sh" >"$tmp/runner.out" 2>&1 \
      && rc=0 || rc=$?
    [ "$rc" -eq "$expected_failed" ] \
      || fail "$scenario live guard runner exit was $rc: $(cat "$tmp/runner.out")"
    python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
skipped, failed = map(int, sys.argv[2:])
assert doc["summary"]["total"] == 1, doc
assert doc["summary"]["skipped_gate"] == skipped, doc
assert doc["summary"]["failed"] == failed, doc
record = doc["scripts"][0]
assert record["gate_skip"] is bool(skipped), record
assert (record["exit"] != 0) is bool(failed), record
assert record["gate_skip_reason"] == (
    "live: no installed native adapter has an available catalog" if skipped else ""
), record
' "$tmp/timing.json" "$expected_skip" "$expected_failed" \
      || fail "$scenario live guard accounting was wrong"
    out=$(cat "$tmp/guard.out")
    first=$(awk 'NF {print; exit}' "$tmp/guard.out")
    case "$scenario" in
      absent|empty)
        [ "$first" = 'skip: live: no installed native adapter has an available catalog' ] \
          || fail "$scenario guard did not begin with its aggregate skip marker: $out"
        assert_contains "$out" 'skip - claude catalog adapter: executable absent' \
          "$scenario guard lost missing-executable diagnostics"
        ;;
      partial)
        [ "$first" = 'ok - opencode fixture-opencode: catalog id accepted; absent id refused' ] \
          || fail "partial guard did not begin with checked coverage: $out"
        assert_contains "$out" '# model-index live adapters checked: 1' \
          "partial guard lost its coverage count"
        assert_contains "$out" 'skip - claude catalog adapter: executable absent' \
          "partial guard lost missing-executable diagnostics"
        [ "$(cat "$tmp/calls")" = $'models\nmodels' ] \
          || fail "partial coverage must exercise both the CLI listing and native adapter"
        ;;
      forced-absent)
        assert_contains "$out" 'no installed native catalog adapter was checked' \
          "forced absence must fail for lack of checked coverage"
        ;;
      forced-empty)
        assert_contains "$out" 'its own listing named no model' \
          "forced empty catalog must fail rather than skip"
        ;;
    esac
    case "$scenario" in
      empty|partial)
        assert_contains "$out" 'skip - codex fixture-codex: no listed model (signed out or no catalog)' \
          "$scenario guard lost no-listed-model diagnostics"
        ;;
    esac
    case "$scenario" in
      partial) ;;
      *) assert_absent "$tmp/calls" "a wholly uncovered guard must not query a native catalog" ;;
    esac
  done
  pass "live model-index coverage skips only when no adapter was checked"
}

test_a_run_that_ran_records_no_skip_reason() {
  local tmp ran_f json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-ranreason.XXXXXX")
  ran_f="$tmp/ran.test.sh"
  json="$tmp/timing.json"
  cat >"$ran_f" <<'SH'
#!/usr/bin/env bash
echo "ok - ran"
exit 0
SH
  chmod +x "$ran_f"
  "$RUNNER" --json "$json" "$ran_f" >"$tmp/out.txt" 2>&1 \
    || fail "a passing fixture must exit 0 from the runner"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
record = doc["scripts"][0]
assert record["gate_skip"] is False, record
assert record["gate_skip_reason"] == "", record
' "$json" || { rm -rf "$tmp"; fail "a script that ran must carry an empty skip reason"; }
  rm -rf "$tmp"
  pass "a script that actually ran records no skip reason"
}

test_live_guards_expect_a_capability_skip_class() {
  local tmp out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-liveclass.XXXXXX")
  out="$tmp/out.txt"
  # FM_LIVE=0 makes every live guard refuse without touching a harness, so this
  # exercises the real family through the real runner in bounded time.
  FM_LIVE=0 "$RUNNER" --json "$tmp/timing.json" \
    tests/fm-composer-matrix-live-e2e.test.sh >"$out" 2>"$tmp/err.txt" \
    || fail "a disabled live guard must not fail the runner: $(cat "$tmp/err.txt")"
  grep -q 'expected_gate_skip=live-capability' "$out" \
    || fail "the live-harness family must expect a capability skip: $(grep FM_TEST_BEGIN "$out")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
record = doc["scripts"][0]
assert record["expected_gate_skip"] == "live-capability", record
assert record["gate_skip"] is True, record
assert record["gate_skip_reason"].startswith("live: "), record
' "$tmp/timing.json" || { rm -rf "$tmp"; fail "the live guard record is wrong"; }
  rm -rf "$tmp"
  pass "live guards are recorded as a capability class, not a bare env opt-in"
}

test_fail_on_gate_skip_token() {
  local tmp skip_f out rc token form
  local -a flags
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fail-skip.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  out="$tmp/out.txt"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: ${TEST_GATE_SKIP_TOKEN:-herdr not found}"
exit 0
SH
  chmod +x "$skip_f"
  rc=0
  "$RUNNER" --fail-on-gate-skip 'herdr not found' "$skip_f" >"$out" 2>"$tmp/err.txt" || rc=$?
  [ "$rc" -ne 0 ] || fail "fail-on-gate-skip must make herdr-not-found a hard failure"
  grep -q 'FM_TEST_SUMMARY total=1 failed=1' "$out" \
    || fail "summary must report failed=1 under fail-on-gate-skip: $(grep FM_TEST_SUMMARY "$out")"
  grep -q 'required gate skip token' "$tmp/err.txt" \
    || fail "runner must log the required gate skip token"

  # Each token must survive accumulation, especially the first flag that the
  # former singleton lost. Exercise repeated separate and equals-form flags.
  for form in separate equals; do
    case "$form" in
      separate)
        flags=(--fail-on-gate-skip 'herdr not found' --fail-on-gate-skip 'tasks-axi not found')
        ;;
      equals)
        flags=('--fail-on-gate-skip=tasks-axi not found' '--fail-on-gate-skip=herdr not found')
        ;;
    esac
    for token in 'herdr not found' 'tasks-axi not found'; do
      rc=0
      TEST_GATE_SKIP_TOKEN="$token" "$RUNNER" "${flags[@]}" --json "$tmp/timing.json" \
        "$skip_f" >"$out" 2>"$tmp/err.txt" || rc=$?
      [ "$rc" -ne 0 ] || fail "$form repeated flags must make $token a hard failure"
      grep -q 'FM_TEST_SUMMARY total=1 failed=1' "$out" \
        || fail "$form repeated flags must report failed=1 for $token"
      grep -F -q "required gate skip token seen in $skip_f: skip: $token" "$tmp/err.txt" \
        || fail "$form repeated flags must log the matching token $token"
      python3 -c '
import json, sys
selection = json.load(open(sys.argv[1]))["selection"]
for token in ("herdr not found", "tasks-axi not found"):
    assert ";fail-on-gate-skip=" + token in selection, selection
' "$tmp/timing.json" || fail "selection must retain both configured gate skip tokens"
    done
  done
  rm -rf "$tmp"
  pass "single and repeated fail-on-gate-skip flags hard-fail each configured token"
}

test_exclude_family() {
  local listed
  listed=$("$RUNNER" --list --all --exclude-family real-herdr-gated)
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    && fail "exclude-family real-herdr-gated left a real-herdr script"
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-lint.test.sh' \
    || fail "exclude-family must retain pure-contract-unit scripts"
  # Explicit family mode still works; exclude of a different family is a no-op.
  listed=$("$RUNNER" --list --family real-herdr-gated)
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    || fail "family real-herdr-gated must list smoke test"
  pass "exclude-family drops the named primary family after selection"
}

test_list_scheduled_proven_isolated_uses_serial_weights() {
  local tmp
  tmp=$(fm_test_tmproot fm-test-run-proven-schedule)
  "$RUNNER" --list --proven-isolated | LC_ALL=C sort >"$tmp/expected"
  "$RUNNER" --list-scheduled --proven-isolated >"$tmp/actual" \
    || fail "--list-scheduled --proven-isolated failed"
  cmp -s "$tmp/expected" "$tmp/actual" \
    || fail "proven-isolated scheduling must break serial-default ties by path"
  pass "proven-isolated scheduling ignores parallel hints"
}

test_list_scheduled_non_lane_selections_use_serial_weights() {
  local tmp repo script selection
  local -a scripts=(
    tests/fm-operational-input.test.sh
    tests/fm-lint.test.sh
    tests/fm-muse-harness.test.sh
    tests/fm-captain-hold-lifecycle.test.sh
    tests/fm-kimi-harness.test.sh
    tests/fm-brief.test.sh
  )
  tmp=$(fm_test_tmproot fm-test-run-non-lane-schedule)
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  for script in "${scripts[@]}"; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/$script"
    chmod +x "$repo/$script"
  done
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  for script in "${scripts[@]}"; do
    printf '\n' >>"$repo/$script"
  done
  printf '%s\n' \
    tests/fm-kimi-harness.test.sh \
    tests/fm-muse-harness.test.sh \
    tests/fm-brief.test.sh \
    tests/fm-captain-hold-lifecycle.test.sh \
    tests/fm-lint.test.sh \
    tests/fm-operational-input.test.sh >"$tmp/expected"
  for selection in family all changed scripts; do
    case "$selection" in
      family) set -- --family pure-contract-unit ;;
      all) set -- --all ;;
      changed) set -- --changed --base HEAD ;;
      scripts) set -- "${scripts[@]}" ;;
    esac
    "$repo/bin/fm-test-run.sh" --list-scheduled "$@" >"$tmp/actual" \
      || fail "--list-scheduled $selection failed"
    cmp -s "$tmp/expected" "$tmp/actual" \
      || fail "$selection scheduling must use serial hints and path-ordered default ties"
  done
  pass "family, all, changed, and script selections ignore parallel hints"
}

test_portable_shard_union_and_coverage_guard() {
  local s1 s2 proven family_parallel serial herdr all_count union_count overlap out lane
  s1=$("$RUNNER" --list --lane portable-parallel-1)
  s2=$("$RUNNER" --list --lane portable-parallel-2)
  proven=$("$RUNNER" --list --proven-isolated)
  family_parallel=$("$RUNNER" --list --lane portable-family-parallel)
  serial=$("$RUNNER" --list --lane portable-serial)
  herdr=$("$RUNNER" --list --family real-herdr-gated)
  [ -n "$s1" ] && [ -n "$s2" ] && [ -n "$family_parallel" ] || fail "portable parallel and family-parallel lanes must be non-empty"
  # Shards disjoint.
  overlap=$(comm -12 <(printf '%s\n' "$s1" | LC_ALL=C sort) <(printf '%s\n' "$s2" | LC_ALL=C sort) || true)
  [ -z "$overlap" ] || fail "portable parallel shards overlap: $overlap"
  # Union of shards equals proven-isolated.
  [ "$(printf '%s\n' "$s1" "$s2" | LC_ALL=C sort -u)" = \
    "$(printf '%s\n' "$proven" | LC_ALL=C sort -u)" ] \
    || fail "shard union must equal proven-isolated set"
  # No herdr in portable lanes.
  printf '%s\n' "$s1" "$s2" "$family_parallel" "$serial" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    && fail "portable lanes must not include real-herdr-gated smoke"
  printf '%s\n' "$herdr" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    || fail "herdr family must include smoke"
  out=$("$RUNNER" --check-coverage)
  assert_contains "$out" "FM_TEST_COVERAGE ok" "coverage guard success marker"
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  union_count=$(printf '%s\n' "$s1" "$s2" "$family_parallel" "$serial" "$herdr" | LC_ALL=C sort -u | wc -l | tr -d ' ')
  [ "$union_count" = "$all_count" ] \
    || fail "union of lanes ($union_count) must equal --all ($all_count)"
  # No duplicates across the partitions.
  [ "$(printf '%s\n' "$s1" "$s2" "$family_parallel" "$serial" "$herdr" | LC_ALL=C sort | uniq -d | wc -l | tr -d ' ')" = "0" ] \
    || fail "lanes must not duplicate scripts"
  # LPT execution order, asserted against the runner's own measured schedule
  # rather than against a script name: naming the current longest script here is
  # what let the recorded lane duration go stale unnoticed in the first place.
  for lane in portable-parallel-1 portable-parallel-2; do
    [ "$("$RUNNER" --list --lane "$lane")" = "$("$RUNNER" --list-scheduled --lane "$lane")" ] \
      || fail "$lane membership must be stored longest-measured-first"
  done
  pass "portable shard union, disjointness, and coverage guard hold"
}

# The two parallel lanes are only "duration-balanced" while every member has a
# measured hint and the packing over those hints stays even. Both halves went
# unchecked until one lane grew past its CI job cap and was cancelled on every
# run, so assert them through the guard's own reported numbers.
test_portable_parallel_lanes_stay_duration_balanced() {
  local out max imbalance unhinted
  out=$("$RUNNER" --check-coverage)
  unhinted=$(printf '%s\n' "$out" | sed -n 's/.*parallel_unhinted=\([0-9]*\).*/\1/p')
  max=$(printf '%s\n' "$out" | sed -n 's/.*parallel_max_ms=\([0-9]*\).*/\1/p')
  imbalance=$(printf '%s\n' "$out" | sed -n 's/.*parallel_imbalance_ms=\([0-9]*\).*/\1/p')
  [ -n "$unhinted" ] && [ -n "$max" ] && [ -n "$imbalance" ] \
    || fail "coverage guard must report parallel_unhinted, parallel_max_ms, parallel_imbalance_ms: $out"
  [ "$unhinted" = "0" ] \
    || fail "$unhinted proven-isolated scripts have no measured parallel hint, so the lanes are packed on a guess"
  [ "$max" -gt 0 ] || fail "parallel_max_ms must be a positive packed duration, got $max"
  # 5% of the worst lane: wide enough that one script's growth does not trip it,
  # narrow enough that a lopsided partition cannot call itself balanced.
  [ "$((imbalance * 20))" -le "$max" ] \
    || fail "parallel lanes differ by ${imbalance}ms against a ${max}ms worst lane, more than 5%"
  pass "portable parallel lanes are fully hinted and packed within 5% of each other"
}

test_portable_parallel_lanes_run_bounded_and_concurrently() {
  local out jobs effective makespan budget
  out=$("$RUNNER" --check-coverage)
  jobs=$(printf '%s\n' "$out" | sed -n 's/.*parallel_jobs=\([0-9]*\).*/\1/p')
  effective=$(printf '%s\n' "$out" | sed -n 's/.*parallel_effective_jobs=\([0-9]*\).*/\1/p')
  makespan=$(printf '%s\n' "$out" | sed -n 's/.*parallel_makespan_ms=\([0-9]*\).*/\1/p')
  budget=$(printf '%s\n' "$out" | sed -n 's/.*parallel_budget_ms=\([0-9]*\).*/\1/p')
  [ -n "$jobs" ] && [ -n "$makespan" ] && [ -n "$budget" ] \
    || fail "coverage guard must report parallel_jobs, parallel_makespan_ms, parallel_budget_ms: $out"
  # These are the only CI jobs whose members run beside each other, so the model
  # has to bound the makespan the concurrency produces, not the summed hints.
  [ "$jobs" -gt 1 ] \
    || fail "portable parallel lanes must run more than one script at a time, got $jobs"
  [ "$jobs" -le 4 ] \
    || fail "$jobs exceeds the recorded four-way isolation proof; re-prove the set before running wider"
  [ -n "$effective" ] && [ "$effective" -ge 1 ] && [ "$effective" -le "$jobs" ] \
    || fail "parallel_effective_jobs must be the bin count the model packed, between 1 and parallel_jobs=$jobs, got ${effective:-none}"
  [ "$makespan" -gt 0 ] || fail "parallel_makespan_ms must be a positive modeled duration, got $makespan"
  [ "$makespan" -le "$budget" ] \
    || fail "modeled parallel makespan ${makespan}ms exceeds the ${budget}ms budget"

  # The reported bin count must be the one the model actually packed: no
  # partition can beat total/bins, so a makespan below that bound means the
  # reported count and the packing disagree.
  local work
  work=$(printf '%s\n' "$out" | sed -n 's/.*parallel_max_ms=\([0-9]*\).*/\1/p')
  [ -n "$work" ] || fail "coverage summary must carry parallel_max_ms: $out"
  [ "$((makespan * effective))" -ge "$work" ] \
    || fail "modeled makespan ${makespan}ms over ${work}ms of hinted work is below the ${effective}-bin lower bound, so the reported bin count is not the one packed"

  # A wider job count must not widen the model, and a budget below it must refuse
  # with the packed bin count in the message.
  local tmp repo rc wide narrow out2
  tmp=$(fm_test_tmproot fm-test-run-parallel-bound)
  repo="$tmp/repo"
  shard_fixture_init "$repo" 1
  sed -i.bak 's/^PORTABLE_PARALLEL_JOBS=.*/PORTABLE_PARALLEL_JOBS=4/' "$repo/bin/fm-test-run.sh"
  rc=0
  out2=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "the fixture coverage check failed: $out2"
  wide=$(printf '%s\n' "$out2" | sed -n 's/.*parallel_effective_jobs=\([0-9]*\).*/\1/p')
  [ "${wide:-none}" = "$effective" ] \
    || fail "raising PORTABLE_PARALLEL_JOBS to 4 changed the modeled bins from $effective to ${wide:-none}; the clamp must hold the effective count"
  narrow=$(printf '%s\n' "$out2" | sed -n 's/.*parallel_makespan_ms=\([0-9]*\).*/\1/p')
  [ "${narrow:-none}" = "$makespan" ] \
    || fail "raising PORTABLE_PARALLEL_JOBS to 4 changed the makespan from $makespan to ${narrow:-none}; the model must not assume perfect scaling"

  sed -i.bak 's/^PORTABLE_PARALLEL_MAX_MSPAN_MS=.*/PORTABLE_PARALLEL_MAX_MSPAN_MS=1/' "$repo/bin/fm-test-run.sh"
  rc=0
  out2=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a budget below the modeled makespan must be refused"
  printf '%s\n' "$out2" | grep -Fq "packed into ${effective} bins" \
    || fail "the refusal must name the packed bin count: $out2"
  pass "portable parallel lanes are bounded by a modeled makespan packed into the effective bin count"
}

# The makespan model packs a lane longest-first over its parallel hints, so the
# concurrent run must start the lane's scripts in that same order. Run the real
# lane at the modeled job count in a fixture checkout and compare the order the
# runner dispatched them in against its own --list-scheduled output.
test_portable_parallel_run_order_matches_list_scheduled() {
  local tmp repo runner jobs lane script
  tmp=$(fm_test_tmproot fm-test-run-parallel-order)
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  jobs=$("$RUNNER" --check-coverage | sed -n 's/.*parallel_jobs=\([0-9]*\).*/\1/p')
  [ -n "$jobs" ] || fail "coverage guard must report parallel_jobs"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  for lane in portable-parallel-1 portable-parallel-2; do
    while IFS= read -r script; do
      printf '#!/usr/bin/env bash\necho "ok - %s"\n' "$script" >"$repo/$script"
      chmod +x "$repo/$script"
    done < <("$RUNNER" --list --lane "$lane")
  done
  for lane in portable-parallel-1 portable-parallel-2; do
    "$runner" --list-scheduled --lane "$lane" >"$tmp/$lane.scheduled" \
      || fail "--list-scheduled --lane $lane failed"
    FM_TEST_KEY_SLOTS=0 "$runner" --lane "$lane" --jobs "$jobs" >"$tmp/$lane.out" 2>"$tmp/$lane.err" \
      || { cat "$tmp/$lane.out" "$tmp/$lane.err"; fail "$lane must run at --jobs $jobs"; }
    awk '$1 == "FM_TEST_BEGIN" { print $3 }' "$tmp/$lane.out" >"$tmp/$lane.started"
    cmp -s "$tmp/$lane.scheduled" "$tmp/$lane.started" \
      || fail "$lane at --jobs $jobs must start scripts in its --list-scheduled order"$'\n'"$(diff "$tmp/$lane.scheduled" "$tmp/$lane.started" || true)"
  done
  rm -rf "$tmp"
  pass "portable parallel lanes start their scripts in the order the makespan model packs"
}

test_portable_serial_shards_partition_the_serial_lane() {
  local lanes count serial shard listed union dups shard_lane total cap
  lanes=$("$RUNNER" --list-lanes)
  count=$(printf '%s\n' "$lanes" | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  [ "$count" -ge 2 ] || fail "expected at least two portable serial shard lanes, got $count"
  printf '%s\n' "$lanes" | grep -q "^portable-serial-1of${count}\$" \
    || fail "shard lane names must carry the shard count ${count}: $lanes"

  serial=$("$RUNNER" --list --lane portable-serial | LC_ALL=C sort)
  union=""
  shard=1
  while [ "$shard" -le "$count" ]; do
    shard_lane="portable-serial-${shard}of${count}"
    listed=$("$RUNNER" --list --lane "$shard_lane")
    [ -n "$listed" ] || fail "$shard_lane selected no tests"
    union=$(printf '%s\n%s' "$union" "$listed")
    shard=$((shard + 1))
  done
  union=$(printf '%s\n' "$union" | grep -v '^$' || true)

  dups=$(printf '%s\n' "$union" | LC_ALL=C sort | uniq -d || true)
  [ -z "$dups" ] || fail "portable serial shards run the same script twice: $dups"
  [ "$(printf '%s\n' "$union" | LC_ALL=C sort)" = "$serial" ] \
    || fail "portable serial shards must exactly cover the portable serial lane"

  # Every shard carries a real share of the lane, so no degenerate partition
  # leaves one runner doing nearly all of the work the split exists to spread.
  total=$(printf '%s\n' "$serial" | wc -l | tr -d ' ')
  cap=$((total * 6 / 10))
  shard=1
  while [ "$shard" -le "$count" ]; do
    listed=$("$RUNNER" --list --lane "portable-serial-${shard}of${count}" | wc -l | tr -d ' ')
    # One expensive suite can legitimately occupy a whole runner. Non-empty
    # coverage is asserted above; script counts are not duration weights.
    [ "$listed" -le "$cap" ] \
      || fail "portable-serial-${shard}of${count} holds $listed of $total scripts"
    shard=$((shard + 1))
  done

  # Assignment is deterministic across invocations.
  [ "$("$RUNNER" --list --lane "portable-serial-1of${count}")" = \
    "$("$RUNNER" --list --lane "portable-serial-1of${count}")" ] \
    || fail "portable serial shard membership must be deterministic"
  pass "portable serial shards are a deterministic disjoint cover of the serial lane"
}

test_portable_serial_hint_coverage_is_reported_and_bounded() {
  local out serial unhinted max budget indivisible
  # Shards are packed from measured duration hints, so an unmeasured script is
  # placed on a guess. Enough of them and the partition still looks balanced by
  # script count while one shard carries far more real work than another and
  # reaches its CI job cap. The coverage guard therefore reports the unmeasured
  # share and refuses past its bound; assert that contract is live rather than
  # trusting the hint table to stay fresh on its own.
  out=$("$RUNNER" --check-coverage)
  assert_contains "$out" "serial_unhinted=" "coverage guard must report the unmeasured serial share"
  serial=$(printf '%s\n' "$out" | sed -n 's/.*[^_]serial=\([0-9][0-9]*\).*/\1/p')
  unhinted=$(printf '%s\n' "$out" | sed -n 's/.*serial_unhinted=\([0-9][0-9]*\).*/\1/p')
  [ -n "$serial" ] && [ -n "$unhinted" ] \
    || fail "coverage summary must carry numeric serial counts: $out"
  [ "$serial" -gt 0 ] || fail "portable serial lane must be non-empty, got $serial"
  [ "$unhinted" -le "$serial" ] \
    || fail "unmeasured count $unhinted exceeds the serial lane size $serial"
  # 15% is the guard's own bound; staying well inside it is what keeps the
  # balance evidence-based. Refresh from a green run's timing artifacts when
  # this trips (docs/fm-test-portable-shards.md).
  [ "$((unhinted * 100))" -le "$((serial * 15))" ] \
    || fail "$unhinted of $serial portable serial scripts lack a measured hint; refresh them"
  # A complete partition can still overflow a CI job. Assert the runner's
  # modeled packing target through its executable interface, not source hints.
  max=$(printf '%s\n' "$out" | sed -n 's/.*serial_max_ms=\([0-9][0-9]*\).*/\1/p')
  budget=$(printf '%s\n' "$out" | sed -n 's/.*serial_budget_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$max" ] && [ -n "$budget" ] \
    || fail "coverage summary must carry serial packing and budget: $out"
  indivisible=$(printf '%s\n' "$out" | sed -n 's/.*serial_indivisible_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$indivisible" ] || fail "coverage summary must carry the indivisible-script floor: $out"
  [ "$budget" -eq 1200000 ] || fail "serial packing target must stay at twenty minutes, got ${budget}ms"
  [ "$max" -gt 0 ] || fail "largest serial shard must be a positive duration, got $max"
  # The target bounds packing, not an unsplittable suite: a shard may exceed it
  # only when it holds one script alone, so the largest shard is then exactly the
  # largest single script.
  [ "$max" -le "$budget" ] || [ "$max" -eq "$indivisible" ] \
    || fail "largest serial shard packs ${max}ms above the ${budget}ms target and is not the ${indivisible}ms largest script alone"
  pass "coverage guard bounds the unmeasured share and bounds serial packing by the target or one script alone"
}

test_portable_serial_packing_budget_boundary() {
  local tmp repo weight out rc base over
  tmp=$(fm_test_tmproot fm-test-run-packing-boundary)
  repo="$tmp/repo"

  for weight in 1200000 1500000; do
    shard_fixture_init "$repo" "$weight"
    out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
    expect_code 0 "$rc" "a shard at or above the budget only through one indivisible script must be accepted"
    assert_contains "$out" "FM_TEST_COVERAGE ok" "boundary coverage did not pass"
    assert_contains "$out" "serial_max_ms=${weight}" "fixture did not pack the seeded script"
    assert_contains "$out" "serial_budget_ms=1200000" "fixture changed the packing budget"
    assert_contains "$out" "serial_indivisible_ms=${weight}" "fixture did not report the indivisible floor"
  done

  # One shard holds the whole lane, so its sum is the seeded script plus the
  # other members at their fixture weight. Read that base sum from the runner
  # and seed the script so the shard sums to exactly the target, then one
  # millisecond above it. The seeded script is the shard's largest, and the
  # shard is still more than that script, so the packed edge is the target.
  # Unmeasured members also take the filler weight, so new unhinted suites
  # cannot outweigh the seeded script as the shard's largest.
  shard_fixture_init "$repo" 1
  sed -i.bak \
    -e 's/^PORTABLE_SERIAL_SHARDS=.*/PORTABLE_SERIAL_SHARDS=1/' \
    -e 's/^PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=.*/PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=1/' \
    "$repo/bin/fm-test-run.sh"
  out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) \
    || fail "one-shard fixture must pass coverage before seeding: $out"
  base=$(printf '%s\n' "$out" | sed -n 's/.*serial_max_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$base" ] || fail "one-shard fixture did not report serial_max_ms: $out"
  for over in 0 1; do
    weight=$((1200000 - base + 1 + over))
    shard_fixture_init "$repo" "$weight"
    sed -i.bak \
      -e 's/^PORTABLE_SERIAL_SHARDS=.*/PORTABLE_SERIAL_SHARDS=1/' \
      -e 's/^PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=.*/PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=1/' \
      "$repo/bin/fm-test-run.sh"
    out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
    if [ "$over" -eq 0 ]; then
      expect_code 0 "$rc" "a packed shard summing exactly to the target must be accepted"
      assert_contains "$out" "serial_max_ms=1200000" "fixture did not pack exactly at the target"
    else
      expect_code 1 "$rc" "a packed shard one millisecond above the target must be refused"
      assert_contains "$out" "packs 1200001ms above the 1200000ms target and beyond its own largest script (${weight}ms)" \
        "packed-shard refusal did not name the shard's own largest script"
      assert_not_contains "$out" "FM_TEST_COVERAGE ok" "over-target packing reported success"
    fi
  done

  # Three shards: the 1500000 ms script fills one alone, two of the three
  # 700000 ms scripts must share another, and that 1400000 ms shard is packing.
  # The lane's larger single script elsewhere must not license it.
  # Keep all other fixture members weightless in this case so inventory growth
  # cannot shift the exact total. Earlier cases exercise nonzero filler weight.
  shard_fixture_init "$repo" 1500000 0
  sed -i.bak \
    -e 's/^PORTABLE_SERIAL_SHARDS=.*/PORTABLE_SERIAL_SHARDS=3/' \
    -e 's/^PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=.*/PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=0/' \
    -e 's/^tests\/fm-control\.test\.sh 0$/tests\/fm-control.test.sh 700000/' \
    -e 's/^tests\/fm-supervision-host\.test\.sh 0$/tests\/fm-supervision-host.test.sh 700000/' \
    -e 's/^tests\/fm-control-relaunch\.test\.sh 0$/tests\/fm-control-relaunch.test.sh 700000/' \
    "$repo/bin/fm-test-run.sh"
  out=$(bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1) && rc=0 || rc=$?
  expect_code 1 "$rc" "a multi-script shard above the target must be refused beside a larger lone script"
  assert_contains "$out" "packs 1400000ms above the 1200000ms target and beyond its own largest script (700000ms)" \
    "packing refusal did not name the shard's own largest script"
  assert_not_contains "$out" "FM_TEST_COVERAGE ok" "over-budget packing reported success"
  pass "serial packing accepts a lone script above the target, accepts a packed shard at it, and refuses one a millisecond above"
}

# The serial shard lists are computed again for every shard and for the whole
# lane inside one coverage-guard process. macOS /bin/bash 3.2 loses lines from
# later reads once one long-lived shell has run enough per-script process
# substitutions, so a lane past a size threshold used to land the same script in
# two shards inside the guard while every standalone --list was correct. Build a
# fixture runner with extra scripts and require the guard and the shard lists to
# stay a disjoint cover of the serial lane whatever the lane size is.
#
# The corruption depends on the process environment's memory layout, so the
# guard runs under a scrubbed environment here: the exported variables the test
# harness adds are enough to hide it, and a regression test that cannot fail on
# the old code proves nothing.
shard_fixture_init() {
  local dir=$1 name weight=${2:-1} filler_weight=${3:-1}
  mkdir -p "$dir/bin" "$dir/tests"
  cp "$RUNNER" "$dir/bin/fm-test-run.sh"
  # Keep coverage fixtures independent of production duration growth.
  python3 - "$dir/bin/fm-test-run.sh" "$weight" "$filler_weight" <<'PY' \
    || fail "could not seed the fixture's measured timing input"
from pathlib import Path
import re, sys
runner = Path(sys.argv[1])
text = runner.read_text()
start = text.index("portable_serial_weight_hints() {")
end = text.index("\nEOF", start)
text = text[:start] + re.sub(
    r"(?m)^(tests/[^ ]+\.test\.sh) [0-9]+$",
    lambda match: f"{match[1]} {sys.argv[2] if match[1] == 'tests/fm-copy-sweep.test.sh' else sys.argv[3]}",
    text[start:end],
) + text[end:]
runner.write_text(text)
PY
  chmod +x "$dir/bin/fm-test-run.sh"
  for name in "$ROOT"/tests/*.test.sh; do
    : >"$dir/tests/${name##*/}"
  done
}

# Grow the fixture's extra scripts to <count> (never shrinks).
shard_fixture_grow() {
  local dir=$1 count=$2 i=1
  while [ "$i" -le "$count" ]; do
    : >"$dir/tests/zz-shard-dummy-$i.test.sh"
    i=$((i + 1))
  done
}

shard_fixture_guard() {
  env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
    "$1/bin/fm-test-run.sh" --check-coverage 2>&1
}

assert_serial_shards_are_a_disjoint_cover() {
  local runner=$1 label=$2 shards shard serial union dups listed
  shards=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
    "$runner" --list-lanes | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  serial=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
    "$runner" --list --lane portable-serial | LC_ALL=C sort)
  union=""
  shard=1
  while [ "$shard" -le "$shards" ]; do
    listed=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
      "$runner" --list --lane "portable-serial-${shard}of${shards}") \
      || fail "$label: serial shard $shard listing failed"
    union=$(printf '%s\n%s' "$union" "$listed")
    shard=$((shard + 1))
  done
  union=$(printf '%s\n' "$union" | grep -v '^$' || true)
  dups=$(printf '%s\n' "$union" | LC_ALL=C sort | uniq -d || true)
  [ -z "$dups" ] || fail "$label: a script runs in two serial shards: $dups"
  [ "$(printf '%s\n' "$union" | LC_ALL=C sort)" = "$serial" ] \
    || fail "$label: serial shards must exactly cover the serial lane"
}

test_serial_shard_guard_holds_at_every_lane_size() {
  local tmp dir count out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-shard-sizes.XXXXXX")
  dir="$tmp/fixture"
  shard_fixture_init "$dir"
  # 5 and 6 extra scripts are the lane sizes that failed in the coverage guard;
  # 20 proves the result does not depend on one particular size.
  for count in 5 6 20; do
    shard_fixture_grow "$dir" "$count"
    rc=0
    out=$(shard_fixture_guard "$dir") || rc=$?
    assert_not_contains "$out" "serial shards share scripts" \
      "$count extra scripts: the guard put one script in two serial shards"
    assert_not_contains "$out" "serial shards must equal" \
      "$count extra scripts: serial shards no longer cover the serial lane"
    # The only other refusal an unmeasured new script may cause is the bounded
    # unmeasured share, which is the guard working as intended.
    if [ "$rc" -ne 0 ]; then
      assert_contains "$out" "have no measured duration hint" \
        "$count extra scripts: the guard refused for an unexpected reason"
    fi
    assert_serial_shards_are_a_disjoint_cover "$dir/bin/fm-test-run.sh" "$count extra scripts"
  done
  rm -rf "$tmp"
  pass "serial shards stay a disjoint cover of the serial lane with 5, 6, and 20 extra scripts"
}

test_serial_shard_generation_failure_is_not_a_partial_success() {
  local tmp dir real_sort rc shard_lane
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-shard-failure.XXXXXX")
  dir="$tmp/fixture"
  shard_fixture_init "$dir"
  shard_fixture_grow "$dir" 5
  shard_lane=$("$dir/bin/fm-test-run.sh" --list-lanes | grep -m1 '^portable-serial-[0-9]*of[0-9]*$')
  real_sort=$(command -v sort)
  mkdir -p "$tmp/fakebin"
  cat >"$tmp/fakebin/sort" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "-k1,1nr" ]; then
    "$REAL_SORT" "$@" | awk 'NR == 1'
    exit 1
  fi
done
exec "$REAL_SORT" "$@"
SH
  chmod +x "$tmp/fakebin/sort"
  rc=0
  env -i PATH="$tmp/fakebin:$PATH" REAL_SORT="$real_sort" \
    HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" \
    "$dir/bin/fm-test-run.sh" --list --lane "$shard_lane" \
    >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -ne 0 ] || fail "failed shard generation returned successful partial coverage"
  [ ! -s "$tmp/out" ] || fail "failed shard generation published a partial script list"
  rm -rf "$tmp"
  pass "serial shard generation failures refuse rather than publish partial coverage"
}

test_coverage_guard_passes_with_extra_scripts() {
  local tmp dir out unmeasured script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-guard-pass.XXXXXX")
  dir="$tmp/fixture"
  shard_fixture_init "$dir"
  shard_fixture_grow "$dir" 5
  # Drop the scripts that have no measured duration hint so the five new ones
  # stay inside the guard's unmeasured-share bound; the guard then has nothing
  # left to refuse except a shard conflict.
  out=$(shard_fixture_guard "$dir") || true
  unmeasured=$(printf '%s\n' "$out" | grep '^tests/.*\.test\.sh$' | grep -v 'zz-shard-dummy' || true)
  for script in $unmeasured; do
    rm -f "$dir/$script"
  done
  out=$(shard_fixture_guard "$dir") \
    || fail "coverage guard refused a lane with five extra scripts: $out"
  assert_contains "$out" "FM_TEST_COVERAGE ok" "coverage guard success marker with five extra scripts"
  rm -rf "$tmp"
  pass "coverage guard passes with five extra scripts and no script in two shards"
}

test_coverage_guard_still_refuses_a_true_duplicate() {
  local tmp dir out rc dup
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-guard-dup.XXXXXX")
  dir="$tmp/fixture"
  shard_fixture_init "$dir"
  # Put one script in both portable parallel shards, which is a real duplicate
  # the guard must keep refusing whatever the shard-assignment code does.
  dup=$("$dir/bin/fm-test-run.sh" --list --lane portable-parallel-1 | head -n 1)
  awk -v dup="$dup" '
    /^list_portable_parallel_2\(\) \{/ { inside = 1 }
    { print }
    inside && /^  cat <<.EOF.$/ { print dup; inside = 0 }
  ' "$dir/bin/fm-test-run.sh" >"$dir/bin/fm-test-run.sh.new"
  mv "$dir/bin/fm-test-run.sh.new" "$dir/bin/fm-test-run.sh"
  chmod +x "$dir/bin/fm-test-run.sh"
  rc=0
  out=$(shard_fixture_guard "$dir") || rc=$?
  [ "$rc" -ne 0 ] || fail "coverage guard accepted a script that sits in two shards: $out"
  assert_contains "$out" "shards share scripts" "duplicate refusal names the shared scripts"
  assert_contains "$out" "$dup" "duplicate refusal names the duplicated script"
  rm -rf "$tmp"
  pass "coverage guard still refuses a script that sits in two shards"
}

test_portable_serial_shard_lane_refusals() {
  local tmp count rc other
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-shard-lane.XXXXXX")
  count=$("$RUNNER" --list-lanes | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  other=$((count + 1))

  # A lane built for a different shard count must refuse rather than run a
  # partial suite: this is what keeps a CI matrix from silently dropping tests.
  rc=0
  "$RUNNER" --list --lane "portable-serial-1of${other}" >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 2 ] || fail "mismatched shard count must refuse (exit 2), got $rc"
  [ ! -s "$tmp/out" ] || fail "mismatched shard count must not list tests"
  grep -Fq "configured for $count" "$tmp/err" \
    || fail "mismatch refusal must name the configured count: $(cat "$tmp/err")"

  rc=0
  "$RUNNER" --list --lane "portable-serial-$((count + 1))of${count}" >"$tmp/out2" 2>"$tmp/err2" || rc=$?
  [ "$rc" -eq 2 ] || fail "out-of-range shard index must refuse (exit 2), got $rc"
  grep -Fq "outside 1..$count" "$tmp/err2" \
    || fail "range refusal message missing: $(cat "$tmp/err2")"

  rc=0
  "$RUNNER" --list --lane portable-serial-1 >"$tmp/out3" 2>"$tmp/err3" || rc=$?
  [ "$rc" -eq 2 ] || fail "shard lane without a count must refuse (exit 2), got $rc"
  rm -rf "$tmp"
  pass "portable serial shard lanes refuse mismatched, out-of-range, and countless names"
}

test_jobs_requires_proven_isolated() {
  local tmp rc shard_lane
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs.XXXXXX")
  rc=0
  "$RUNNER" --jobs 2 --lane portable-serial >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 2 ] || fail "--jobs with portable-serial must refuse (exit 2), got $rc"
  grep -Fq 'portable serial lanes stay serial' "$tmp/err" \
    || fail "--jobs refusal message missing: $(cat "$tmp/err")"
  rc=0
  "$RUNNER" --jobs 2 tests/fm-afk-inject-e2e.test.sh >"$tmp/out2" 2>"$tmp/err2" || rc=$?
  [ "$rc" -eq 2 ] || fail "--jobs on a family with no recorded proof must refuse, got $rc"
  # Sharding across runners never relaxes the serial rule inside one shard.
  shard_lane=$("$RUNNER" --list-lanes | grep -m1 '^portable-serial-[0-9]*of[0-9]*$')
  rc=0
  "$RUNNER" --jobs 2 --lane "$shard_lane" >"$tmp/out3" 2>"$tmp/err3" || rc=$?
  [ "$rc" -eq 2 ] || fail "--jobs with a portable serial shard must refuse, got $rc"
  grep -Fq 'portable serial lanes stay serial' "$tmp/err3" \
    || fail "shard --jobs refusal message missing: $(cat "$tmp/err3")"
  rm -rf "$tmp"
  pass "--jobs refuses non-proven / stateful selections"
}

# The complement of the refusal above: a family carrying a recorded concurrent
# proof is admitted and actually scheduled, so the admission rule is two-sided
# rather than a blanket refusal that happens to pass its negative cases.
test_jobs_admits_a_concurrent_safe_family() {
  local tmp repo rc external script executed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs-admit.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  : >"$tmp/executed"
  cp "$RUNNER" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" \
    "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  # Execute the real admission/scheduler boundary without nesting unrelated
  # watcher lifecycle suites and their own process-start deadlines.
  for script in fm-supervision-events.test.sh fm-session-lock-ancestry.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${0##*/}" >> "$ADMISSION_RESULTS"
SH
    chmod +x "$repo/tests/$script"
  done
  rc=0
  ADMISSION_RESULTS="$tmp/executed" bash "$repo/bin/fm-test-run.sh" --jobs 2 \
    tests/fm-supervision-events.test.sh tests/fm-session-lock-ancestry.test.sh \
    >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "--jobs on a proven family must be admitted, got $rc: $(cat "$tmp/err") $(cat "$tmp/out")"
  grep -Fq 'FM_TEST_SUMMARY total=2 failed=0' "$tmp/out" \
    || fail "the admitted concurrent run did not report both scripts green: $(cat "$tmp/out")"
  executed=$(LC_ALL=C sort "$tmp/executed")
  [ "$executed" = $'fm-session-lock-ancestry.test.sh\nfm-supervision-events.test.sh' ] \
    || fail "admission must execute each selected script exactly once: $executed"

  rc=0
  bash "$repo/bin/fm-test-run.sh" --jobs 5 tests/fm-session-lock-ancestry.test.sh \
    >"$tmp/over-cap.out" 2>"$tmp/over-cap.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "a family run above its proven four-worker cap must be refused, got $rc"

  external="$tmp/fm-session-lock-ancestry.test.sh"
  printf '#!/usr/bin/env bash\necho "ok - colliding external fixture"\n' >"$external"
  chmod +x "$external"
  rc=0
  bash "$repo/bin/fm-test-run.sh" --jobs 2 "$external" >"$tmp/external.out" 2>"$tmp/external.err" || rc=$?
  [ "$rc" -eq 2 ] \
    || fail "an external script colliding with a proven family member must be refused, got $rc"
  rm -rf "$tmp"
  pass "--jobs admits and schedules a family with a recorded concurrent proof"
}

# The residual `standalone` family carries a concurrent proof, but the `*)`
# catch-all it was split out of must not: a test nobody has classified yet is
# exactly the one with no proof, so it has to stay serial rather than inherit
# concurrency from the family map's default arm.
test_unmapped_new_test_never_inherits_family_concurrency() {
  local tmp repo rc script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-unmapped.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  # Two members of the proven residual family, plus a test basename the family
  # map has never seen - the shape of any test added tomorrow.
  for script in fm-procevent.test.sh fm-quota-choose.test.sh fm-zz-unmapped-fixture.test.sh; do
    printf '#!/usr/bin/env bash\necho "ok - %s fixture"\n' "$script" >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done

  rc=0
  (cd "$repo" && bin/fm-test-run.sh --jobs 2 \
    tests/fm-procevent.test.sh tests/fm-quota-choose.test.sh) \
    >"$tmp/family.out" 2>"$tmp/family.err" || rc=$?
  [ "$rc" -eq 0 ] \
    || fail "two members of the proven residual family must be admitted, got $rc: $(cat "$tmp/family.err")"
  grep -Fq 'FM_TEST_SUMMARY total=2 failed=0' "$tmp/family.out" \
    || fail "the admitted residual-family run did not report both scripts green: $(cat "$tmp/family.out")"

  rc=0
  (cd "$repo" && bin/fm-test-run.sh --jobs 2 \
    tests/fm-procevent.test.sh tests/fm-zz-unmapped-fixture.test.sh) \
    >"$tmp/unmapped.out" 2>"$tmp/unmapped.err" || rc=$?
  [ "$rc" -eq 2 ] \
    || fail "an unclassified new test must not be admitted under --jobs, got $rc: $(cat "$tmp/unmapped.out")"
  grep -Fq 'fm-zz-unmapped-fixture.test.sh' "$tmp/unmapped.err" \
    || fail "the refusal did not name the unclassified script: $(cat "$tmp/unmapped.err")"

  # It is only concurrency that is refused: the same script still runs serially.
  rc=0
  (cd "$repo" && bin/fm-test-run.sh tests/fm-zz-unmapped-fixture.test.sh) \
    >"$tmp/serial.out" 2>"$tmp/serial.err" || rc=$?
  [ "$rc" -eq 0 ] \
    || fail "an unclassified test must still run serially, got $rc: $(cat "$tmp/serial.err")"
  grep -Eq '^FM_TEST_BEGIN .+ family=unclassified expected_gate_skip=none$' "$tmp/serial.out" \
    || fail "the unmapped fixture did not land in the catch-all family: $(cat "$tmp/serial.out")"
  rm -rf "$tmp"
  pass "an unclassified new test stays serial while the proven residual family runs concurrently"
}

test_changed_shared_fixture_selects_its_readers() {
  local tmp repo listed rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fixture.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/tests/shared-probe-fixture.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" \
    "shared test fixture selects its pr-forge reader"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" \
    "shared test fixture selects its secondmate reader"
  case "$listed" in
    *fm-backend-orca.test.sh*)
      fail "shared test fixture selection widened past its readers: $listed" ;;
  esac
  git -C "$repo" add tests/shared-probe-fixture.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixture-change

  printf '\n' >>"$repo/tests/unread-thing.sh"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 2 ] || fail "an unread tests/ path must still fail with exit 2, got $rc"
  grep -Fq 'no changed-test mapping for source path: tests/unread-thing.sh' "$tmp/err" \
    || fail "the refusal did not name the unread tests/ path: $(cat "$tmp/err")"
  git -C "$repo" checkout -q -- tests/unread-thing.sh

  # A nested tests/fixtures/<dir>/<name>-fixture.sh still reaches the
  # directory-scan arm rather than the top-level fixture arm's basename scan.
  printf '\n' >>"$repo/tests/fixtures/demo/demo-fixture.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend-orca.test.sh" \
    "a nested fixture selects the suite that reads its directory"

  rm -rf "$tmp"
  pass "a changed shared test fixture selects its readers while an unread tests/ path still refuses"
}

test_changed_omp_composer_captures_select_their_consumers() {
  local tmp repo fixture listed expected rc
  tmp=$(fm_test_tmproot fm-test-run-omp-captures)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-composer-lib.test.sh"
  chmod +x "$repo/tests/fm-composer-lib.test.sh"
  mkdir -p "$repo/tests/fixtures"
  for fixture in omp-bordered-empty omp-bordered-pending omp-native-band-empty omp-native-band-pending \
    omp-native-band-18.8.1-empty omp-native-band-18.8.1-worktree-empty; do
    : >"$repo/tests/fixtures/$fixture.ansi"
  done
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm capture-baseline

  for fixture in omp-bordered-empty omp-bordered-pending omp-native-band-empty omp-native-band-pending \
    omp-native-band-18.8.1-empty omp-native-band-18.8.1-worktree-empty; do
    printf '\n' >>"$repo/tests/fixtures/$fixture.ansi"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "changed omp capture was refused: $fixture"
    case "$fixture" in
      omp-bordered-*) expected=tests/fm-composer-lib.test.sh ;;
      omp-native-band-*) expected=tests/fm-composer-native-band.test.sh ;;
    esac
    [ "$listed" = "$expected" ] \
      || fail "$fixture must select exactly its consumer, got: $listed"
    git -C "$repo" add "tests/fixtures/$fixture.ansi"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm capture-change
  done

  : >"$repo/tests/fixtures/unmapped.ansi"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    >"$tmp/out" 2>"$tmp/err" || rc=$?
  expect_code 2 "$rc" "an unrelated flat capture must remain unmapped"
  assert_contains "$(cat "$tmp/err")" "tests/fixtures/unmapped.ansi" \
    "the refusal must identify the unrelated capture"
  pass "changed omp captures select their exact consumers without admitting unrelated fixtures"
}

# Workers are handed scripts in order, so the slowest script must start first or
# it runs alone at the tail and throws away most of the concurrency.
test_concurrent_runs_are_ordered_longest_first() {
  local tmp listed first
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-order.XXXXXX")
  "$RUNNER" --jobs 2 --family watcher-wake-lock --list >"$tmp/serial" 2>&1 || true
  # The scheduler reorders the real run, so assert on the begin-marker order of
  # a real concurrent run over scripts whose hints differ by a wide margin.
  "$RUNNER" --jobs 2 \
    tests/fm-session-lock-ancestry.test.sh tests/fm-task-inbox.test.sh \
    >"$tmp/out" 2>"$tmp/err" || true
  first=$(grep -m1 '^FM_TEST_BEGIN' "$tmp/out" | awk '{print $3}')
  [ "$first" = tests/fm-task-inbox.test.sh ] \
    || fail "concurrent run did not start the longest script first, started: $first"
  rm -rf "$tmp"
  pass "a concurrent run starts the longest-hint script first"
}

# --max-wall-ms is checked after the run, so it cannot end a run that never
# finishes. A hung script has to become a bounded failure, because an unbounded
# suite is exactly what silently outruns its caller's invocation budget.
test_per_script_timeout_bounds_a_hang() {
  local tmp repo runner hang rc began ended grandchild_pid grandchild waited
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-hang.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  hang=tests/fm-hang-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-duration.py" "$repo/bin/fm-duration.py"
  grandchild_pid="$tmp/grandchild.pid"
  cat >"$repo/$hang" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture is about to hang"
sh -c 'trap "" TERM; echo $$ >"$1"; sleep 25' _ "$GRANDCHILD_PID" &
sleep 25
SH
  chmod +x "$runner" "$repo/$hang"

  began=$(date +%s)
  rc=0
  GRANDCHILD_PID="$grandchild_pid" FM_TEST_KEY_SLOTS=1 FM_TEST_SLOT_DIR="$tmp/slots" \
    "$runner" --per-script-timeout-secs 3 --json "$tmp/timing.json" "$hang" >"$tmp/out" 2>"$tmp/err" || rc=$?
  ended=$(date +%s)

  [ "$rc" -ne 0 ] || fail "a terminated script must fail the run: $(cat "$tmp/out")"
  [ "$((ended - began))" -lt 120 ] \
    || fail "the per-script bound did not stop a 600s hang (took $((ended - began))s)"
  grep -Fq 'exceeded the per-script bound' "$tmp/out" \
    || fail "the terminated script was not named: $(cat "$tmp/out")"
  grep -Eq 'FM_TEST_END .* exit=124 ' "$tmp/out" \
    || fail "a terminated script must be recorded as exit 124: $(cat "$tmp/out")"
  # The run still completes and accounts for the script, rather than dying.
  grep -Fq 'FM_TEST_SUMMARY total=1 failed=1' "$tmp/out" \
    || fail "the bounded run did not report a complete summary: $(cat "$tmp/out")"
  python3 -c '
import json, sys
script = json.load(open(sys.argv[1]))["scripts"][0]
assert script["exit"] == 124, script
assert "cpu_ms" in script and script["cpu_ms"] is None, script
' "$tmp/timing.json" || fail "a bounded script must carry a null cpu_ms: $(cat "$tmp/timing.json")"
  [ -s "$grandchild_pid" ] || fail "the hanging fixture did not record its grandchild"
  grandchild=$(cat "$grandchild_pid")
  waited=0
  while kill -0 "$grandchild" 2>/dev/null && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  if kill -0 "$grandchild" 2>/dev/null; then
    kill -KILL "$grandchild" 2>/dev/null || true
    fail "the timed-out script left grandchild $grandchild running"
  fi

  # 0 keeps the historical unbounded behavior, so no existing caller changes.
  rc=0
  "$runner" --per-script-timeout-secs nope "$hang" >"$tmp/o2" 2>"$tmp/e2" || rc=$?
  [ "$rc" -eq 2 ] || fail "--per-script-timeout-secs with a non-number must be refused, got $rc"

  rm -rf "$tmp"
  pass "--per-script-timeout-secs turns a hung script into a bounded failure"
}

# A script killed outright (the per-script bound's KILL, an outer timeout) never
# runs its cleanup trap, so a stub it started outlives it. The runner sweeps the
# leftovers its fixture marker proves are the dead run's after each script.
test_runner_reaps_stubs_a_killed_script_left_behind() {
  local tmp repo runner leak stub_pid_file stub rc waited
  tmp=$(mktemp -d)
  repo="$tmp/repo"
  leak=tests/fm-leak-fixture.test.sh
  mkdir -p "$repo/tests"
  cp -R "$ROOT/bin" "$repo/bin"
  cp "$ROOT/tests/lib.sh" "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp "$repo/bin/fm-test-reap-orphans.sh" "$repo/bin/fm-test-reap-fixture.sh"
  cat > "$repo/bin/fm-test-reap-orphans.sh" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 0 ]; then set -- --tmpdir "${TMPDIR:?}"; fi
exec "$(dirname "${BASH_SOURCE[0]}")/fm-test-reap-fixture.sh" "$@"
SH
  chmod +x "$repo/bin/fm-test-reap-orphans.sh"
  runner="$repo/bin/fm-test-run.sh"
  stub_pid_file="$tmp/stub.pid"
  cat >"$repo/$leak" <<'SH'
#!/usr/bin/env bash
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
root=$(fm_test_tmproot fm-leak-fixture)
cat >"$root/stub.sh" <<'STUB'
#!/usr/bin/env bash
n=0
while [ ! -e "$1" ] && [ "$n" -lt $(( ${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120} * 20 )) ]; do
  sleep 0.05
  n=$((n + 1))
done
STUB
(
  bash "$root/stub.sh" "$root/release" >/dev/null 2>&1 &
  fm_test_record_process "$FM_LEAK_PIDFILE" "$!" || exit 1
) || exit 1
kill -KILL "$$"
SH
  chmod +x "$runner" "$repo/$leak"

  rc=0
  (cd "$repo" && FM_TEST_SKIP_ORPHAN_REAP=1 FM_LEAK_PIDFILE="$stub_pid_file" \
    TMPDIR="$tmp" "$runner" "$leak" >"$tmp/out" 2>"$tmp/err") || rc=$?
  [ "$rc" -ne 0 ] || fail "a script killed outright must fail the run: $(cat "$tmp/out")"
  [ -s "$stub_pid_file" ] || fail "the killed script never started its stub: $(cat "$tmp/out" "$tmp/err")"
  IFS=$'\t' read -r stub _ < "$stub_pid_file"
  waited=0
  while fm_test_process_alive "$stub_pid_file" /stub.sh && [ "$waited" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  if fm_test_process_alive "$stub_pid_file" /stub.sh; then
    fm_test_process_alive "$stub_pid_file" /stub.sh && kill -KILL "$FM_TEST_PROCESS_PID" 2>/dev/null || true
    fail "the runner left the killed script's stub $stub running"
  fi
  grep -Fq "reaped after $leak:" "$tmp/err" \
    || fail "the runner did not say what it reaped: $(cat "$tmp/err")"
  rm -rf "$tmp"
  pass "the runner reaps the stub a killed script left behind"
}

# A script that forks without bound must stop at its own limit instead of
# filling the user's process table for every other lane (the 2026-10-08
# fork-EAGAIN incident), so the runner starts each script under the per-tree
# process budget of bin/fm-proc-budget.sh. The fixture reports the limit it
# runs under; the runner's own limit is the comparison.
test_each_script_runs_under_a_process_budget() {
  local tmp repo fixture inherited seen expected count
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-budget.XXXXXX")
  repo="$tmp/repo"
  fixture=tests/fm-budget-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests" "$tmp/failing-ps" "$tmp/budget-ps"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-proc-budget.sh" "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$repo/$fixture" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture runs under limit $(ulimit -u)"
SH
  printf '#!/bin/sh\nexit 1\n' >"$tmp/failing-ps/ps"
  case "$(uname -s)" in
    Linux) count=$(set -o pipefail; ps -L -U "$(id -u)" -o lwp= | wc -l) || fail "cannot read the baseline task count" ;;
    *) count=$(set -o pipefail; ps -U "$(id -u)" -o pid= | wc -l) || fail "cannot read the baseline process count" ;;
  esac
  cat >"$tmp/budget-ps/ps" <<SH
#!/bin/sh
i=0
while [ "\$i" -lt "$count" ]; do
  echo "\$i"
  i=\$((i + 1))
done
SH
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/$fixture" "$tmp/failing-ps/ps" "$tmp/budget-ps/ps"
  inherited=$(ulimit -S -u)
  expected=$((count + 1500))
  case "$inherited" in
    ''|*[!0-9]*) ;;
    *) [ "$expected" -lt "$inherited" ] || expected=$inherited ;;
  esac

  PATH="$tmp/budget-ps:$PATH" "$repo/bin/fm-test-run.sh" "$fixture" >"$tmp/out" 2>"$tmp/err" \
    || fail "the budgeted run failed: $(cat "$tmp/out" "$tmp/err")"
  seen=$(sed -n 's/.*fixture runs under limit //p' "$tmp/out")
  case "$seen" in
    ''|*[!0-9]*) fail "the fixture did not report a numeric limit (got '$seen'): $(cat "$tmp/out")" ;;
  esac
  assert_equals "$expected" "$seen" "the script budget must be capped by its inherited limit"

  if PATH="$tmp/failing-ps:$PATH" "$repo/bin/fm-test-run.sh" "$fixture" >"$tmp/out4" 2>"$tmp/err4"; then
    fail "a runner with an unreadable process count must fail"
  fi
  assert_not_contains "$(cat "$tmp/out4" "$tmp/err4")" "fixture runs under limit" \
    "a failed budget must prevent fixture execution"
  assert_contains "$(cat "$tmp/out4" "$tmp/err4")" "cannot read the process count" \
    "a failed budget must report the wrapper's refusal"

  rm -rf "$tmp"
  pass "each script runs under a per-tree process budget"
}

# The duration regression this guard exists for: a suite whose scripts are all
# green but whose wall clock outgrew a fixed per-script bound. A healthy slow
# suite keeps working and its output keeps it alive; only silence is stopped.
# tests/fm-watch-triage.test.sh finishes in about 434s alone and about 698s
# under CI load, so the automatic --changed guard must leave progress alone
# while still stopping a genuinely hung script (upstream issue #3869).
test_changed_progress_guard_gives_slow_watcher_suites_headroom() {
  local tmp repo script rc
  tmp=$(mktemp -d)
  repo="$tmp/repo"
  script=tests/fm-watch-triage.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-duration.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$repo/$script" <<'SH'
#!/usr/bin/env bash
for tick in 1 2 3 4; do
  echo "tick $tick"
  sleep 1
done
echo "ok - healthy but slow watcher suite"
SH
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/$script"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  printf '\n' >>"$repo/$script"
  rc=0
  (cd "$repo" && FM_DURATION_NO_PROGRESS_SECS=5 FM_DURATION_FILE="$tmp/durations.jsonl" \
    bin/fm-test-run.sh --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "healthy progressing changed script must pass, got $rc: $(cat "$tmp/out" "$tmp/err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-watch-triage\.test\.sh exit=0 ' "$tmp/out" \
    || fail "the slow changed watcher script did not finish green: $(cat "$tmp/out")"
  rm -rf "$tmp"
  pass "the automatic --changed progress guard lets a slow suite that keeps producing output finish"
}

test_max_wall_ms_is_a_result_not_advice() {
  local tmp repo runner fast rc summary_duration budget_duration
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-budget.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  fast=tests/fm-budget-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$repo/$fast" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - budget fixture"
SH
  chmod +x "$runner" "$repo/$fast"

  # Comfortably inside budget: the run passes and states the budget it met.
  rc=0
  "$runner" --max-wall-ms 60000 "$fast" >"$tmp/under" 2>"$tmp/under.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "a run inside its budget must pass, got $rc: $(cat "$tmp/under.err")"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=60000 duration_ms=[0-9]+$' "$tmp/under" \
    || fail "an inside-budget run did not report the budget: $(cat "$tmp/under")"

  # Same green script, budget it cannot meet: the run must FAIL.
  rc=0
  "$runner" --max-wall-ms 500 "$fast" >"$tmp/over" 2>"$tmp/over.err" || rc=$?
  [ "$rc" -eq 1 ] || fail "an over-budget run must fail through the result path, got $rc"
  grep -Eq '^FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=[0-9]+$' "$tmp/over" \
    || fail "an over-budget run omitted its summary: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_SUMMARY_FAMILY .+$' "$tmp/over" \
    || fail "an over-budget run omitted its family summary: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_SLOWEST rank=1 .+$' "$tmp/over" \
    || fail "an over-budget run omitted its slowest result: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=500 duration_ms=[0-9]+$' "$tmp/over" \
    || fail "an over-budget run omitted its budget result: $(cat "$tmp/over")"
  summary_duration=$(awk '/^FM_TEST_SUMMARY / { for (i=1;i<=NF;i++) if ($i ~ /^duration_ms=/) { sub(/^duration_ms=/, "", $i); print $i } }' "$tmp/over")
  budget_duration=$(awk '/^FM_TEST_BUDGET / { for (i=1;i<=NF;i++) if ($i ~ /^duration_ms=/) { sub(/^duration_ms=/, "", $i); print $i } }' "$tmp/over")
  [ "$budget_duration" = "$summary_duration" ] \
    || fail "budget verdict used a different duration than the summary: $(cat "$tmp/over")"

  # A malformed budget is refused rather than silently ignored.
  rc=0
  "$runner" --max-wall-ms 0 "$fast" >"$tmp/bad" 2>"$tmp/bad.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "--max-wall-ms 0 must be refused (exit 2), got $rc"
  rc=0
  "$runner" --max-wall-ms nope "$fast" >"$tmp/bad2" 2>"$tmp/bad2.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "--max-wall-ms with a non-number must be refused (exit 2), got $rc"

  rm -rf "$tmp"
  pass "--max-wall-ms fails an over-budget run and refuses a malformed budget"
}

test_jobs_parallel_scheduler_and_failure_propagation() {
  local tmp repo runner evidence fake_bin a b c d rc begin_n end_n
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs-sched.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  evidence="$tmp/evidence"
  fake_bin="$tmp/fake-bin"
  a=tests/fm-brief.test.sh
  b=tests/fm-composer-lib.test.sh
  c=tests/fm-lint.test.sh
  d=tests/fm-supervision-instructions.test.sh
  mkdir -p "$repo/bin" "$repo/tests" "$evidence" "$fake_bin"
  cp "$RUNNER" "$runner"
  cp "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cat >"$fake_bin/stat" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "-c" ] && [ "$2" = "%a" ]; then
  printf '700\n'
  exit 0
fi
if [ "$1" = "-f" ] && [ "$2" = "%Lp" ]; then
  printf '  File: "%s"\n    ID: fake Namelen: 255 Type: ext2/ext3\n700\n' "$3"
  exit 0
fi
exit 1
SH
  # The slow fixture blocks on the replacement fixture's own signal rather than
  # a wall-clock sleep, so a loaded machine cannot let it finish first and turn
  # a correct scheduler into a failure. The bounded deadline is only there so a
  # scheduler that really does wait for the oldest worker still reports instead
  # of hanging.
  cat >"$repo/$a" <<'SH'
#!/usr/bin/env bash
if [ -n "${SCHED_WAIT_FOR_REPLACEMENT:-}" ]; then
  waited=0
  while [ ! -e "$SCHED_EVIDENCE/replacement-started" ] && [ "$waited" -lt 600 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done
fi
touch "$SCHED_EVIDENCE/slow-done"
echo "ok - slow fixture"
SH
  cat >"$repo/$b" <<'SH'
#!/usr/bin/env bash
echo "ok - fast fixture"
SH
  cat >"$repo/$c" <<'SH'
#!/usr/bin/env bash
# Read the evidence before releasing the slow fixture, so the release can never
# race ahead of the check it is being used to make.
if [ -e "$SCHED_EVIDENCE/slow-done" ]; then
  touch "$SCHED_EVIDENCE/replacement-started"
  echo "not ok - scheduler waited for oldest worker"
  exit 1
fi
touch "$SCHED_EVIDENCE/replacement-started"
echo "ok - replacement fixture started before slow fixture finished"
SH
  chmod +x "$runner" "$repo/$a" "$repo/$b" "$repo/$c" "$fake_bin/stat"
  rc=0
  PATH="$fake_bin:$PATH" SCHED_EVIDENCE="$evidence" SCHED_WAIT_FOR_REPLACEMENT=1 \
    "$runner" --jobs 2 --json "$tmp/timing.json" \
    "$a" "$b" "$c" >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || { cat "$tmp/out" "$tmp/err"; rm -rf "$tmp"; fail "jobs=2 must refill the first completed slot"; }
  begin_n=$(grep -c '^FM_TEST_BEGIN ' "$tmp/out" || true)
  end_n=$(grep -c '^FM_TEST_END ' "$tmp/out" || true)
  [ "$begin_n" -eq 3 ] || fail "expected 3 BEGIN markers, got $begin_n"
  [ "$end_n" -eq 3 ] || fail "expected 3 END markers, got $end_n"
  grep -q 'FM_TEST_SUMMARY total=3 failed=0' "$tmp/out" \
    || fail "summary missing for jobs run: $(grep FM_TEST_SUMMARY "$tmp/out")"
  python3 -c '
import json,sys
doc=json.load(open(sys.argv[1]))
assert doc["summary"]["total"]==3
assert doc["summary"]["failed"]==0
assert "jobs=2" in doc["selection"]
' "$tmp/timing.json" || { rm -rf "$tmp"; fail "jobs JSON artifact wrong"; }

  # Non-proven path is refused before any worker starts (no race masking).
  cat >"$tmp/fail.test.sh" <<'SH'
#!/usr/bin/env bash
echo "not ok - deliberate fail"
exit 1
SH
  chmod +x "$tmp/fail.test.sh"
  rc=0
  "$runner" --jobs 2 "$a" "$tmp/fail.test.sh" >"$tmp/out3" 2>"$tmp/err3" || rc=$?
  [ "$rc" -eq 2 ] || fail "jobs with non-proven fail fixture must refuse before run, got $rc"

  # Parallel failure propagation stays inside the private runner fixture.
  cat >"$repo/$b" <<'SH'
#!/usr/bin/env bash
echo "not ok - deliberate proven-set fail"
exit 1
SH
  chmod +x "$repo/$b"
  rc=0
  SCHED_EVIDENCE="$evidence" "$runner" --jobs 2 "$a" "$b" >"$tmp/out4" 2>"$tmp/err4" || rc=$?
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "jobs aggregate must be non-zero when a proven worker fails"; }
  grep -q 'FM_TEST_SUMMARY total=2 failed=1' "$tmp/out4" \
    || { rm -rf "$tmp"; fail "jobs failure summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out4")"; }

  cat >"$repo/$d" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found" >&2
exit 0
SH
  chmod +x "$repo/$d"
  rc=0
  "$runner" --jobs 2 --fail-on-gate-skip 'herdr not found' "$d" >"$tmp/out5" 2>"$tmp/err5" || rc=$?
  [ "$rc" -ne 0 ] || { rm -rf "$tmp"; fail "parallel stderr gate skip must hard-fail"; }
  grep -q 'FM_TEST_SUMMARY total=1 failed=1' "$tmp/out5" \
    || { rm -rf "$tmp"; fail "parallel stderr hard-fail summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out5")"; }

  "$runner" --jobs 2 "$d" >"$tmp/out6" 2>"$tmp/err6" \
    || { rm -rf "$tmp"; fail "ordinary parallel stderr gate skip must remain successful"; }
  grep -Eq '^FM_TEST_END .+ exit=0 duration_ms=[0-9]+ gate_skip=true$' "$tmp/out6" \
    || { rm -rf "$tmp"; fail "parallel stderr gate skip was not recorded"; }
  grep -q 'FM_TEST_SUMMARY total=1 failed=0 skipped_gate=1' "$tmp/out6" \
    || { rm -rf "$tmp"; fail "parallel stderr skip summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out6")"; }

  rm -rf "$tmp"
  pass "jobs scheduler runs proven scripts; failure propagates; non-proven refused"
}

test_herdr_ci_family_run_has_a_step_timeout() {
  # The required Herdr lane's hang tripwire is the family-run *step* bound, not
  # the 120-minute job cap. Parse the workflow as YAML so nested `with.name`
  # artifact keys cannot masquerade as the step contract.
  command -v ruby >/dev/null 2>&1 \
    || fail "ruby is required to parse .github/workflows/ci.yml as YAML"
  local json job_timeout step_timeout
  json=$(ruby -ryaml -rjson -e '
doc = YAML.load_file(ARGV[0])
job = doc.fetch("jobs").fetch("tests-herdr")
step = job.fetch("steps").find { |s|
  s.is_a?(Hash) && s["id"] == "run-real-herdr-family"
}
raise "missing family-run step" if step.nil?
raise "family-run step has no timeout-minutes" unless step.key?("timeout-minutes")
puts JSON.generate(
  "job_timeout" => job.fetch("timeout-minutes"),
  "step_timeout" => step.fetch("timeout-minutes")
)
' "$ROOT/.github/workflows/ci.yml") \
    || fail "could not parse tests-herdr timeouts from ci.yml"
  job_timeout=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["job_timeout"])' <<<"$json") \
    || fail "could not read job timeout from parsed workflow"
  step_timeout=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["step_timeout"])' <<<"$json") \
    || fail "could not read step timeout from parsed workflow"
  [ "$job_timeout" = 120 ] \
    || fail "tests-herdr job backstop must stay 120 minutes, got $job_timeout"
  [ "$step_timeout" = 60 ] \
    || fail "family-run step timeout must be 60 minutes, got $step_timeout"
  [ "$step_timeout" -lt "$job_timeout" ] \
    || fail "family-run step timeout must be below the job backstop"
  pass "Herdr CI family-run step times out at 60 min under a 120 min job backstop"
}

test_aggregate_json() {
  local tmp a b
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-aggjson.XXXXXX")
  cat >"$tmp/a.json" <<'JSON'
{
  "run_id": "a",
  "selection": "lane=portable-parallel-1",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:01:00Z",
  "summary": {"total": 1, "failed": 0, "skipped_gate": 0, "duration_ms": 1000},
  "scripts": [{"path": "tests/a.test.sh", "family": "pure-contract-unit", "duration_ms": 1000, "exit": 0, "gate_skip": false}]
}
JSON
  cat >"$tmp/b.json" <<'JSON'
{
  "run_id": "b",
  "selection": "lane=portable-serial",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:02:00Z",
  "summary": {"total": 2, "failed": 1, "skipped_gate": 0, "duration_ms": 2000},
  "scripts": [
    {"path": "tests/b.test.sh", "family": "afk", "duration_ms": 1500, "exit": 1, "gate_skip": false},
    {"path": "tests/c.test.sh", "family": "afk", "duration_ms": 500, "exit": 0, "gate_skip": false}
  ]
}
JSON
  out=$("$RUNNER" --aggregate-json "$tmp/out.json" "$tmp/a.json" "$tmp/b.json")
  assert_contains "$out" "FM_TEST_AGGREGATE lanes=2 total=3 failed=1" "aggregate summary line"
  python3 -c '
import json,sys
doc=json.load(open(sys.argv[1]))
assert doc["kind"]=="aggregate"
assert doc["summary"]["lanes"]==2
assert doc["summary"]["total"]==3
assert doc["summary"]["failed"]==1
assert doc["summary"]["critical_path_duration_ms"]==2000
assert len(doc["scripts"])==3
' "$tmp/out.json" || { rm -rf "$tmp"; fail "aggregate JSON shape wrong"; }
  rm -rf "$tmp"
  pass "aggregate-json merges lane timing artifacts"
}

fm_test_only

test_list_all_exact_suite_coverage
test_family_selection
test_single_script_selection
test_changed_file_selection_is_conservative
test_task_marker_refuses_the_primary_checkout
test_changed_runner_surfaces_select_their_family
test_shell_line_ending_policy_selects_runner_contract
test_changed_task_copy_lib_selects_retained_and_secondmate
test_changed_dependency_selection_and_unmapped_failure
test_changed_wake_classifier_selects_both_consumers
test_supervision_groups_share_coverage_and_changed_selection
test_changed_selection_reaches_suites_through_sourced_helper
test_captain_hold_groups_share_helper_changed_selection
test_partition_checks_judge_loss_and_duplication
test_teardown_groups_register_each_case_once
test_teardown_groups_share_helper_and_stay_selectable
test_changed_fleet_snapshot_selects_only_its_exact_ledger_consumer
test_changed_watch_helpers_select_runnable_consumers
test_changed_owners_of_the_moved_real_treehouse_cases_select_them
test_moved_real_treehouse_cases_follow_their_former_host
test_inherited_moved_script_runs_serially_under_explicit_jobs
test_changed_spawn_selects_picker_without_broadening_siblings
test_changed_status_owners_select_all_consuming_tests
test_changed_bin_reference_selects_per_script_not_per_family
test_changed_uses_bounded_automatic_concurrency
test_changed_progress_guard_keeps_delayed_gate_skip_and_calibration_hygiene
test_changed_parallel_guard_counts_low_cpu_script_output_as_progress
test_windows_posix_mode_emulation_does_not_fail_parallel_runs
test_changed_runs_unguarded_on_native_windows_bash
test_script_list_uses_bounded_automatic_concurrency
test_family_proofs_run_in_separate_concurrent_phases
test_empty_selection_emits_summary
test_timing_markers_and_json
test_aggregate_exit_behavior
test_gate_skip_accounting
test_gate_skip_reason_is_recorded
test_model_index_live_guard_accounting
test_a_run_that_ran_records_no_skip_reason
test_live_guards_expect_a_capability_skip_class
test_fail_on_gate_skip_token
test_exclude_family
test_list_scheduled_proven_isolated_uses_serial_weights
test_list_scheduled_non_lane_selections_use_serial_weights
test_portable_shard_union_and_coverage_guard
test_portable_parallel_lanes_stay_duration_balanced
test_portable_parallel_lanes_run_bounded_and_concurrently
test_portable_parallel_run_order_matches_list_scheduled
test_portable_serial_shards_partition_the_serial_lane
test_portable_serial_hint_coverage_is_reported_and_bounded
test_portable_serial_packing_budget_boundary
test_serial_shard_guard_holds_at_every_lane_size
test_serial_shard_generation_failure_is_not_a_partial_success
test_coverage_guard_passes_with_extra_scripts
test_coverage_guard_still_refuses_a_true_duplicate
test_portable_serial_shard_lane_refusals
test_jobs_requires_proven_isolated
test_jobs_admits_a_concurrent_safe_family
test_unmapped_new_test_never_inherits_family_concurrency
test_changed_shared_fixture_selects_its_readers
test_changed_omp_composer_captures_select_their_consumers
test_concurrent_runs_are_ordered_longest_first
test_per_script_timeout_bounds_a_hang
test_runner_reaps_stubs_a_killed_script_left_behind
test_each_script_runs_under_a_process_budget
test_changed_progress_guard_gives_slow_watcher_suites_headroom
test_max_wall_ms_is_a_result_not_advice
test_jobs_parallel_scheduler_and_failure_propagation
test_herdr_ci_family_run_has_a_step_timeout
test_aggregate_json

# The control-relaunch groups partition one suite: every case a
# group file defines is registered by that file or run as a command from another
# line of it (the omp adoption cases), and no case is registered by two groups.
test_control_relaunch_groups_partition_one_inventory() {
  assert_partition_exact control-relaunch array-nested control_relaunch_test_cases '' fm-control-relaunch fm-control-relaunch-recovery fm-control-relaunch-backends fm-control-relaunch-adopt fm-control-relaunch-provision fm-control-relaunch-real-treehouse fm-disk-floor-relaunch fm-control-rerecord-slot
  pass "the control-relaunch groups are a duplicate-free cover, each case registered by the file that defines it"
}

# The watch-triage cases live in tests/fm-watch-triage-helpers.sh and are called
# by tests/fm-watch-triage.test.sh and its four waits groups. Every case the
# helper defines must be called by exactly one of those five scripts, and every
# call must name a defined case, so a case moved between them is fine and a case
# called by none (or twice) is not.
test_watch_triage_waits_groups_partition_one_inventory() {
  assert_partition_exact watch-triage calls '' fm-watch-triage-helpers.sh fm-watch-triage fm-watch-triage-waits fm-watch-triage-waits-declared fm-watch-triage-waits-pauses fm-watch-triage-waits-away
  pass "the watch-triage scripts call each helper-defined case exactly once"
}

# Every new group must stay independently runnable and keep its lane coverage.
test_split_suites_stay_selectable_in_their_families() {
  local watcher backend group script listed
  local -a control_groups=(fm-control-relaunch fm-control-relaunch-recovery fm-control-relaunch-backends)
  local -a waits_groups=(fm-watch-triage-waits fm-watch-triage-waits-declared fm-watch-triage-waits-pauses fm-watch-triage-waits-away)
  watcher=$("$RUNNER" --list --family watcher-wake-lock)
  backend=$("$RUNNER" --list --family backend-dispatch)
  for group in "${waits_groups[@]}"; do
    script=$group.test.sh
    assert_contains "$watcher" "tests/$script" "the watcher-wake-lock family must keep $script"
    listed=$("$RUNNER" --list "tests/$script")
    [ "$listed" = "tests/$script" ] || fail "$script must be independently selectable: $listed"
  done
  for group in "${control_groups[@]}"; do
    script=$group.test.sh
    assert_contains "$backend" "tests/$script" "the backend-dispatch family must keep $script"
    listed=$("$RUNNER" --list "tests/$script")
    [ "$listed" = "tests/$script" ] || fail "$script must be independently selectable: $listed"
  done
  pass "every split group is independently selectable and keeps its lane family"
}

test_control_relaunch_groups_partition_one_inventory
test_watch_triage_waits_groups_partition_one_inventory
test_split_suites_stay_selectable_in_their_families

# The three fm-pr-merge groups partition one former suite: every case a group
# file defines is registered by that file, and no case is registered by two
# groups.
test_pr_merge_groups_partition_one_inventory() {
  assert_partition_exact fm-pr-merge array pr_merge_test_cases '' fm-pr-merge fm-pr-merge-forges fm-pr-merge-checks
  pass "the fm-pr-merge groups are a duplicate-free cover, each case registered by the file that defines it"
}

test_pr_merge_groups_partition_one_inventory

# The four fm-lint groups partition one former suite: every case a group file
# defines is registered by that file, and no case is registered by two groups.
test_fm_lint_groups_partition_one_inventory() {
  assert_partition_exact fm-lint array fm_lint_test_cases '' fm-lint fm-lint-policy fm-lint-slots fm-lint-report
  pass "the fm-lint groups are a duplicate-free cover, each case registered by the file that defines it"
}

test_fm_lint_groups_partition_one_inventory
