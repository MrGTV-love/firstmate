#!/usr/bin/env bash
# Behavior tests for bin/fm-test-run.sh's known-flake retry
# (tests/manifests/flaky.tsv; the runner header's "Known-flake retry").
#
# Each case runs a copy of the runner inside a fixture repository whose
# fixture scripts count their own attempts, so a retry is observed from the
# script's side rather than from the runner's own report.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"
assert_present "$RUNNER" "bin/fm-test-run.sh is missing"

TMP_ROOT=$(fm_test_tmproot fm-test-run-flaky)
unset FM_CPU_PASS_HELD FM_TEST_SLOT_HELD
export FM_CPU_POOL_DIR="$TMP_ROOT/pool" FM_TEST_SLOT_DIR="$TMP_ROOT/slots"
export FM_TEST_KEY_SLOTS=4

SIGNATURE="race: the watcher did not release 'its' lock"
LIVE_EXPIRY=2999-12-31
EXPIRED_EXPIRY=2000-01-01

# make_repo <repo>: a runner copy with the slot gate and CPU pass helpers, an
# empty known-flake manifest, and two fixture scripts admitted by a family with
# a recorded concurrent proof so --jobs can run them side by side.
make_repo() {
  local repo=$1
  mkdir -p "$repo/bin" "$repo/tests" "$repo/state"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  printf '# fixture\n' >"$repo/tests/manifests/flaky.tsv"
  printf 'fm-flaky-a.test.sh\nfm-flaky-b.test.sh\n' >>"$repo/tests/manifests/families/standalone.tests"
}

# write_script <repo> <name> <first-output> <first-exit> <later-output> <later-exit>
# The script prints and exits with the first pair on its first attempt and the
# later pair on every attempt after that, counting attempts in state/<name>.
write_script() {
  local repo=$1 name=$2
  printf '%s\n' "$3" >"$repo/state/$name.first"
  printf '%s\n' "$5" >"$repo/state/$name.later"
  printf '#!/usr/bin/env bash\nstate=%q\nfirst_exit=%q\nlater_exit=%q\n' \
    "$repo/state/$name" "$4" "$6" >"$repo/tests/$name.test.sh"
  cat >>"$repo/tests/$name.test.sh" <<'SH'
n=$(cat "$state" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" >"$state"
if [ "$n" -eq 1 ]; then
  cat "$state.first"
  exit "$first_exit"
fi
cat "$state.later"
exit "$later_exit"
SH
  chmod +x "$repo/tests/$name.test.sh"
}

# flaky_row <repo> <basename> <expiry> <signature>
flaky_row() {
  printf '%s\t%s\t%s\t%s\n' "$2" "$3" "$4" "fixture evidence" >>"$1/tests/manifests/flaky.tsv"
}

attempts() {  # <repo> <name>
  cat "$1/state/$2" 2>/dev/null || echo 0
}

# run_runner <repo> <tag> [runner args...]: sets RC; output in <repo>/<tag>.{out,err}.
run_runner() {
  local repo=$1 tag=$2
  shift 2
  RC=0
  (cd "$repo" && bash bin/fm-test-run.sh "$@") >"$repo/$tag.out" 2>"$repo/$tag.err" || RC=$?
}

# json_check <json> <script> <python expression over record r>
json_check() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
rows = [r for r in doc["scripts"] if r["path"] == sys.argv[2]]
assert len(rows) == 1, doc["scripts"]
r = rows[0]
assert eval(sys.argv[3]), (sys.argv[3], r)
PY
}

test_listed_matching_flake_is_retried_once_and_passes() {
  local repo mode
  for mode in serial concurrent; do
    repo="$TMP_ROOT/pass-$mode"
    make_repo "$repo"
    write_script "$repo" fm-flaky-a "not ok - $SIGNATURE (pid 41)" 1 "ok - fm-flaky-a settled" 0
    write_script "$repo" fm-flaky-b "ok - fm-flaky-b steady" 0 "ok - fm-flaky-b steady" 0
    flaky_row "$repo" fm-flaky-a.test.sh "$LIVE_EXPIRY" "$SIGNATURE"
    if [ "$mode" = serial ]; then
      run_runner "$repo" run --jobs 1 --json "$repo/timing.json" tests/fm-flaky-a.test.sh tests/fm-flaky-b.test.sh
    else
      run_runner "$repo" run --jobs 2 --json "$repo/timing.json" tests/fm-flaky-a.test.sh tests/fm-flaky-b.test.sh
    fi
    [ "$RC" -eq 0 ] || fail "$mode: a listed flake that passes on retry must pass the run, got $RC: $(cat "$repo/run.out" "$repo/run.err")"
    assert_equals 2 "$(attempts "$repo" fm-flaky-a)" "$mode: the listed flake must run exactly twice"
    assert_equals 1 "$(attempts "$repo" fm-flaky-b)" "$mode: a passing script must run once"
    assert_grep "FM_TEST_FLAKE_RETRY script=tests/fm-flaky-a.test.sh first_exit=1 expiry=$LIVE_EXPIRY signature=$SIGNATURE" \
      "$repo/run.out" "$mode: the retry marker must name the script, first exit, expiry, and signature"
    assert_equals 1 "$(grep -c '^FM_TEST_FLAKE_RETRY ' "$repo/run.out")" "$mode: only the retried script gets a marker"
    grep -Eq '^FM_TEST_END .+ tests/fm-flaky-a\.test\.sh exit=0 ' "$repo/run.out" \
      || fail "$mode: the retried script's result must be the retry's exit: $(grep FM_TEST_END "$repo/run.out")"
    assert_grep "not ok - $SIGNATURE (pid 41)" "$repo/run.out" "$mode: the first attempt's output must stay visible"
    assert_grep "ok - fm-flaky-a settled" "$repo/run.out" "$mode: the retry's output must be visible"
    assert_grep "FM_TEST_SUMMARY total=2 failed=0" "$repo/run.out" "$mode: the summary must count the retried script once, as passed"
    json_check "$repo/timing.json" tests/fm-flaky-a.test.sh \
      'r["retried"] is True and r["first_exit"] == 1 and r["exit"] == 0 and isinstance(r["cpu_ms"], int)' \
      || fail "$mode: the artifact must record the retry"
    json_check "$repo/timing.json" tests/fm-flaky-b.test.sh 'r["retried"] is False and r["first_exit"] is None' \
      || fail "$mode: an unretried record must carry retried false and first_exit null"
    if [ "$mode" = concurrent ]; then
      python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["selection"].endswith(";jobs=2")' "$repo/timing.json" \
        || fail "concurrent: the run did not use two workers"
    fi
  done
  pass "a listed flake whose first failure carries its signature is retried once, passes, and is reported in serial and concurrent runs"
}

test_listed_script_with_another_failure_is_not_retried() {
  local repo="$TMP_ROOT/mismatch"
  make_repo "$repo"
  write_script "$repo" fm-flaky-a "not ok - a different regression" 1 "ok - would have passed" 0
  flaky_row "$repo" fm-flaky-a.test.sh "$LIVE_EXPIRY" "$SIGNATURE"
  run_runner "$repo" run --json "$repo/timing.json" tests/fm-flaky-a.test.sh
  [ "$RC" -ne 0 ] || fail "a listed script failing without its signature must fail the run"
  assert_equals 1 "$(attempts "$repo" fm-flaky-a)" "a non-matching failure must not be retried"
  assert_no_grep FM_TEST_FLAKE_RETRY "$repo/run.out" "a non-matching failure must print no retry marker"
  json_check "$repo/timing.json" tests/fm-flaky-a.test.sh 'r["retried"] is False and r["first_exit"] is None and r["exit"] == 1' \
    || fail "a non-matching failure must be recorded as an unretried failure"
  pass "a listed script whose failure lacks its signature fails without a retry"
}

test_unlisted_failure_is_not_retried() {
  local repo="$TMP_ROOT/unlisted"
  make_repo "$repo"
  write_script "$repo" fm-flaky-a "not ok - $SIGNATURE" 1 "ok - would have passed" 0
  flaky_row "$repo" fm-flaky-b.test.sh "$LIVE_EXPIRY" "$SIGNATURE"
  run_runner "$repo" run tests/fm-flaky-a.test.sh
  [ "$RC" -ne 0 ] || fail "an unlisted failure must fail the run even when it prints a listed signature"
  assert_equals 1 "$(attempts "$repo" fm-flaky-a)" "an unlisted failure must not be retried"
  assert_no_grep FM_TEST_FLAKE_RETRY "$repo/run.out" "an unlisted failure must print no retry marker"

  # The manifest names the repository's own tests/<basename>; a same-named copy elsewhere is unlisted.
  flaky_row "$repo" fm-flaky-a.test.sh "$LIVE_EXPIRY" "$SIGNATURE"
  mkdir -p "$repo/elsewhere"
  rm -f "$repo/state/fm-flaky-a"
  cp "$repo/tests/fm-flaky-a.test.sh" "$repo/elsewhere/fm-flaky-a.test.sh"
  run_runner "$repo" outside "$repo/elsewhere/fm-flaky-a.test.sh"
  [ "$RC" -ne 0 ] || fail "a same-named script outside tests/ must not inherit the listed retry"
  assert_equals 1 "$(attempts "$repo" fm-flaky-a)" "a same-named script outside tests/ must not be retried"
  pass "an unlisted failure, including a same-named copy outside tests/, fails without a retry"
}

test_expired_entry_is_not_retried_and_does_not_fail_alone() {
  local repo="$TMP_ROOT/expired"
  make_repo "$repo"
  write_script "$repo" fm-flaky-a "not ok - $SIGNATURE" 1 "ok - would have passed" 0
  write_script "$repo" fm-flaky-b "ok - fm-flaky-b steady" 0 "ok - fm-flaky-b steady" 0
  flaky_row "$repo" fm-flaky-a.test.sh "$EXPIRED_EXPIRY" "$SIGNATURE"
  flaky_row "$repo" fm-flaky-b.test.sh "$EXPIRED_EXPIRY" "$SIGNATURE"
  run_runner "$repo" run tests/fm-flaky-a.test.sh
  [ "$RC" -ne 0 ] || fail "an expired entry must let the failure stand"
  assert_equals 1 "$(attempts "$repo" fm-flaky-a)" "an expired entry must not retry"
  assert_no_grep FM_TEST_FLAKE_RETRY "$repo/run.out" "an expired entry must print no retry marker"
  assert_grep "known-flake entry for tests/fm-flaky-a.test.sh expired on $EXPIRED_EXPIRY" "$repo/run.err" \
    "an expired entry must say why the failure was not retried"
  assert_equals 1 "$(grep -c 'expired on' "$repo/run.err")" "the expiry note must be one line"

  run_runner "$repo" green tests/fm-flaky-b.test.sh
  [ "$RC" -eq 0 ] || fail "an expired entry for a passing script must not fail the run: $(cat "$repo/green.err")"
  assert_no_grep "expired on" "$repo/green.err" "a passing script's expired entry needs no note"
  pass "an expired entry retries nothing, says so on a failure, and never fails a run by itself"
}

test_listed_flake_failing_twice_fails() {
  local repo="$TMP_ROOT/twice"
  make_repo "$repo"
  write_script "$repo" fm-flaky-a "not ok - $SIGNATURE" 1 "not ok - $SIGNATURE again" 3
  flaky_row "$repo" fm-flaky-a.test.sh "$LIVE_EXPIRY" "$SIGNATURE"
  run_runner "$repo" run --json "$repo/timing.json" tests/fm-flaky-a.test.sh
  [ "$RC" -ne 0 ] || fail "a listed flake that fails its retry must fail the run"
  assert_equals 2 "$(attempts "$repo" fm-flaky-a)" "a listed flake must be retried at most once"
  assert_grep "FM_TEST_FLAKE_RETRY script=tests/fm-flaky-a.test.sh first_exit=1 " "$repo/run.out" \
    "the failed retry must still be visible"
  grep -Eq '^FM_TEST_END .+ tests/fm-flaky-a\.test\.sh exit=3 ' "$repo/run.out" \
    || fail "the result must be the retry's exit: $(grep FM_TEST_END "$repo/run.out")"
  json_check "$repo/timing.json" tests/fm-flaky-a.test.sh 'r["retried"] is True and r["first_exit"] == 1 and r["exit"] == 3' \
    || fail "the artifact must record the failed retry"
  pass "a listed flake that fails twice fails with the retry's exit"
}

test_coverage_guard_checks_manifest_shape_not_dates() {
  local repo="$TMP_ROOT/coverage" out
  make_repo "$repo"
  write_script "$repo" fm-flaky-a "ok" 0 "ok" 0
  flaky_row "$repo" fm-flaky-a.test.sh "$EXPIRED_EXPIRY" "$SIGNATURE"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --check-coverage 2>&1) || true
  case "$out" in
    *"known-flake manifest"*) fail "an expired but well-formed row must not trip the coverage guard: $out" ;;
  esac
  printf 'fm-flaky-a.test.sh\t2027-1-2\t%s\tnote\n' "$SIGNATURE" >"$repo/tests/manifests/flaky.tsv"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --check-coverage 2>&1) \
    && fail "a malformed expiry must fail --check-coverage"
  assert_contains "$out" "malformed known-flake manifest" "a malformed expiry must be named"
  printf 'fm-flaky-missing.test.sh\t%s\t%s\tnote\n' "$LIVE_EXPIRY" "$SIGNATURE" >"$repo/tests/manifests/flaky.tsv"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --check-coverage 2>&1) \
    && fail "a row naming a missing test must fail --check-coverage"
  assert_contains "$out" "known-flake manifest names a missing test: fm-flaky-missing.test.sh" "a missing test must be named"
  pass "the coverage guard refuses a malformed known-flake row but not an expired one"
}

test_listed_matching_flake_is_retried_once_and_passes
test_listed_script_with_another_failure_is_not_retried
test_unlisted_failure_is_not_retried
test_expired_entry_is_not_retried_and_does_not_fail_alone
test_listed_flake_failing_twice_fails
test_coverage_guard_checks_manifest_shape_not_dates
