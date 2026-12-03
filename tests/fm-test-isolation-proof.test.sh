#!/usr/bin/env bash
# Behavioral tests for the isolation-proof and test-run public interfaces.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The proof takes CPU passes: use a private pool and never inherit an outer runner's pass count.
unset FM_CPU_PASS_HELD
FM_CPU_POOL_DIR=$(fm_test_tmproot fm-isolation-proof-pool)
export FM_CPU_POOL_DIR

PROOF="$ROOT/bin/fm-test-isolation-proof.sh"
RUNNER="$ROOT/bin/fm-test-run.sh"

assert_present "$PROOF" "bin/fm-test-isolation-proof.sh is missing"
[ -x "$PROOF" ] || fail "bin/fm-test-isolation-proof.sh must be executable"

test_unknown_pool_is_refused() {
  local tmp rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-isolation-proof-pool.XXXXXX")
  set +e
  "$PROOF" --pool unknown-family --list >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "unknown --pool must be refused with exit 2, got $rc"
  [ ! -s "$tmp/out" ] || fail "unknown --pool unexpectedly listed candidates: $(cat "$tmp/out")"
  rm -rf "$tmp"
  pass "unknown candidate pools are refused"
}

test_family_pool_json_identifies_admission() {
  local tmp repo proof json admitted_json capped_json skipped_json rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-isolation-proof-json.XXXXXX")
  repo="$tmp/repo"
  proof="$repo/bin/fm-test-isolation-proof.sh"
  json="$tmp/proof.json"
  admitted_json="$tmp/admitted-proof.json"
  capped_json="$tmp/capped-proof.json"
  skipped_json="$tmp/skipped-proof.json"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$PROOF" "$proof"
  cat >"$repo/bin/fm-test-run.sh" <<'SH'
#!/usr/bin/env bash
if { [ "$1" = --list ] || [ "$1" = --list-scheduled ]; } && [ "$2" = --family ]; then
  case "$3" in
    fixture-family)
      printf '%s\n' tests/fm-proof-fixture-a.test.sh tests/fm-proof-fixture-b.test.sh
      exit 0
      ;;
    admitted-family)
      printf '%s\n' tests/fm-proof-slow.test.sh tests/fm-proof-fast.test.sh tests/fm-proof-replacement.test.sh
      exit 0
      ;;
    skipped-family)
      printf '%s\n' tests/fm-proof-skipped.test.sh
      exit 0
      ;;
  esac
fi
if [ "$1" = --list-concurrent-safe-families ]; then
  printf '%s\n' admitted-family skipped-family
  exit 0
fi
if [ "$1" = --concurrent-safe-family-jobs-max ]; then
  case "$2" in
    admitted-family|skipped-family)
      printf '2\n'
      exit 0
      ;;
  esac
fi
exit 2
SH
  for fixture in fm-proof-fixture-a.test.sh fm-proof-fixture-b.test.sh; do
    cat >"$repo/tests/$fixture" <<'SH'
#!/usr/bin/env bash
echo "ok - proof fixture"
SH
    chmod +x "$repo/tests/$fixture"
  done
  cat >"$repo/tests/fm-proof-slow.test.sh" <<'SH'
#!/usr/bin/env bash
waited=0
while [ ! -e "$PROOF_SCHED_EVIDENCE/replacement-started" ] && [ "$waited" -lt 200 ]; do
  sleep 0.05
  waited=$((waited + 1))
done
touch "$PROOF_SCHED_EVIDENCE/slow-done"
echo "ok - slow proof fixture"
SH
  cat >"$repo/tests/fm-proof-fast.test.sh" <<'SH'
#!/usr/bin/env bash
echo "ok - fast proof fixture"
SH
  cat >"$repo/tests/fm-proof-replacement.test.sh" <<'SH'
#!/usr/bin/env bash
if [ -e "$PROOF_SCHED_EVIDENCE/slow-done" ]; then
  echo "not ok - proof scheduler waited for oldest worker"
  exit 1
fi
touch "$PROOF_SCHED_EVIDENCE/replacement-started"
echo "ok - replacement proof fixture"
SH
  cat >"$repo/tests/fm-proof-skipped.test.sh" <<'SH'
#!/usr/bin/env bash
echo
echo "skip: herdr not found"
SH
  chmod +x "$proof" "$repo/bin/fm-test-run.sh" "$repo/tests/fm-proof-"*.test.sh
  set +e
  "$proof" --pool fixture-family --jobs 1 --json "$json" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "family pool proof fixture failed: $(cat "$tmp/out") $(cat "$tmp/err")"
  python3 -c '
import json, sys
artifact = json.load(open(sys.argv[1], encoding="utf-8"))
assert artifact["kind"] == "isolation-proof"
assert artifact["pool"] == "fixture-family"
assert artifact["fm_test_run_jobs_enabled"] is False
assert artifact["production_sharding_enabled"] is False
assert artifact["summary"]["total"] == 2
assert artifact["summary"]["failed"] == 0
' "$json" || fail "serial family pool artifact metadata is incorrect"
  set +e
  PROOF_SCHED_EVIDENCE="$tmp" "$proof" --pool admitted-family --jobs 2 --json "$admitted_json" >"$tmp/admitted.out" 2>"$tmp/admitted.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "admitted family proof fixture failed: $(cat "$tmp/admitted.out") $(cat "$tmp/admitted.err")"
  python3 -c '
import json, sys
artifact = json.load(open(sys.argv[1], encoding="utf-8"))
assert artifact["pool"] == "admitted-family"
assert artifact["concurrency"] == 2
assert artifact["fm_test_run_jobs_enabled"] is True
assert artifact["summary"]["total"] == 3
assert artifact["summary"]["failed"] == 0
' "$admitted_json" || fail "admitted family pool artifact metadata is incorrect"
  mkdir "$tmp/capped-evidence"
  set +e
  PROOF_SCHED_EVIDENCE="$tmp/capped-evidence" "$proof" --pool admitted-family --jobs 3 --json "$capped_json" >"$tmp/capped.out" 2>"$tmp/capped.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "over-cap family proof fixture failed: $(cat "$tmp/capped.out") $(cat "$tmp/capped.err")"
  python3 -c '
import json, sys
artifact = json.load(open(sys.argv[1], encoding="utf-8"))
assert artifact["pool"] == "admitted-family"
assert artifact["planned_concurrency"] == 3
assert 1 <= artifact["concurrency"] <= 3  # the peak the candidates reached, not the plan
assert artifact["fm_test_run_jobs_enabled"] is False
assert artifact["summary"]["failed"] == 0
' "$capped_json" || fail "over-cap family pool artifact metadata is incorrect"
  set +e
  "$proof" --pool skipped-family --jobs 2 --json "$skipped_json" >"$tmp/skipped.out" 2>"$tmp/skipped.err"
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "gate-skipped family proof must fail, got $rc"
  grep -Fq 'pool skipped-family candidate gate-skipped' "$tmp/skipped.err" \
    || fail "gate-skipped proof did not name its pool: $(cat "$tmp/skipped.err")"
  grep -Fq 'tests/fm-proof-skipped.test.sh: skip: herdr not found' "$tmp/skipped.err" \
    || fail "gate-skipped proof did not name its candidate and prerequisite: $(cat "$tmp/skipped.err")"
  python3 -c '
import json, sys
artifact = json.load(open(sys.argv[1], encoding="utf-8"))
assert artifact["pool"] == "skipped-family"
assert artifact["fm_test_run_jobs_enabled"] is False
assert artifact["summary"]["total"] == 1
assert artifact["summary"]["failed"] == 1
assert artifact["scripts"][0]["exit"] == 1
' "$skipped_json" || fail "gate-skipped family artifact was admitted"
  rm -rf "$tmp"
  pass "family pool JSON scopes jobs admission to proven concurrency"
}

test_list_candidates_nonempty_and_stable() {
  local listed count sorted
  listed=$("$PROOF" --list)
  [ -n "$listed" ] || fail "--list printed nothing"
  count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
  [ "$count" -ge 10 ] || fail "expected a bounded non-trivial candidate set, got $count"
  sorted=$(printf '%s\n' "$listed" | LC_ALL=C sort)
  [ "$listed" = "$sorted" ] || fail "--list must be sorted for a stable matrix"
  [ "$(printf '%s\n' "$listed" | uniq | wc -l | tr -d ' ')" = "$count" ] \
    || fail "--list must not duplicate candidates"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      tests/*.test.sh) [ -f "$ROOT/$line" ] || fail "listed missing script: $line" ;;
      *) fail "non-test candidate path: $line" ;;
    esac
  done <<<"$listed"
  pass "candidate --list is non-empty, sorted, unique, and real"
}

test_candidates_exclude_serial_classes() {
  local listed
  listed=$("$PROOF" --list)
  for banned in \
    tests/fm-test-isolation-proof.test.sh \
    tests/fm-backend-tmux-smoke.test.sh \
    tests/fm-watcher-lock.test.sh \
    tests/fm-wake-queue.test.sh \
    tests/fm-backend-herdr-smoke.test.sh \
    tests/fm-afk-inject-e2e.test.sh \
    tests/fm-pi-primary-live-e2e.test.sh \
    tests/fm-pr-check-security.test.sh \
    tests/fm-backend-cmux-smoke.test.sh; do
    printf '%s\n' "$listed" | grep -Fxq "$banned" \
      && fail "serial-class script must not be a parallel candidate: $banned"
  done
  pass "serial classes remain excluded from the parallel candidate set"
}

test_extra_hermetic_candidates_present() {
  local listed
  listed=$("$PROOF" --list)
  for want in \
    tests/fm-backend-herdr.test.sh \
    tests/fm-send-strict.test.sh \
    tests/fm-spawn-batch.test.sh \
    tests/fm-pr-merge.test.sh \
    tests/fm-review-diff.test.sh \
    tests/fm-x-mode.test.sh; do
    printf '%s\n' "$listed" | grep -Fxq "$want" \
      || fail "extra hermetic candidate missing: $want"
  done
  pass "audited fake-backend and stub-network extras are candidates"
}

test_list_exclusions_documents_reasons() {
  local out
  out=$("$PROOF" --list-exclusions)
  [ -n "$out" ] || fail "--list-exclusions printed nothing"
  printf '%s\n' "$out" | grep -Fq 'fm-watcher-lock.test.sh' \
    || fail "exclusions must document watcher-lock serial reason"
  printf '%s\n' "$out" | grep -Fq 'fm-watch-triage-waits.test.sh' \
    || fail "exclusions must document the watcher triage waits serial reason"
  printf '%s\n' "$out" | grep -Fq 'fm-backend-herdr-smoke.test.sh' \
    || fail "exclusions must document real-herdr serial reason"
  pass "exclusion list documents serial reasons"
}

test_family_map_labels_this_contract() {
  local fam safe safe_max
  fam=$("$RUNNER" --list --family pure-contract-unit)
  printf '%s\n' "$fam" | grep -Fq 'tests/fm-test-isolation-proof.test.sh' \
    || fail "fm-test-isolation-proof.test.sh must map to pure-contract-unit"
  safe=$("$RUNNER" --list-concurrent-safe-families)
  printf '%s\n' "$safe" | grep -Fxq watcher-wake-lock \
    || fail "runner must expose the admitted watcher concurrent-safe family"
  printf '%s\n' "$safe" | grep -Fxq pure-contract-unit \
    || fail "runner must expose the admitted contract-unit concurrent-safe family"
  safe_max=$("$RUNNER" --concurrent-safe-family-jobs-max watcher-wake-lock)
  [ "$safe_max" -eq 4 ] || fail "runner exposed the wrong watcher family worker cap: $safe_max"
  safe_max=$("$RUNNER" --concurrent-safe-family-jobs-max pure-contract-unit)
  [ "$safe_max" -eq 4 ] || fail "runner exposed the wrong contract-unit family worker cap: $safe_max"
  pass "isolation-proof contract test is family-mapped"
}

test_parallel_shards_consume_the_proven_set() {
  local proven shards
  proven=$("$PROOF" --list | LC_ALL=C sort -u)
  shards=$(
    {
      "$RUNNER" --list --lane portable-parallel-1
      "$RUNNER" --list --lane portable-parallel-2
    } | LC_ALL=C sort -u
  )
  [ "$proven" = "$shards" ] \
    || fail "portable parallel shards must equal isolation-proof --list exactly"
  pass "parallel shards consume the proven-isolated set only"
}

# A fixture repository names its branch, so a suite that resolves `main` gets
# the same answer wherever it runs. Without the pinned initial branch this
# fails on any host whose init.defaultBranch is still master.
test_fixture_repo_branch_is_pinned() {
  local root dir config branch
  root=$(fm_test_tmproot fm-fixture-branch-pin) || fail "could not create a fixture root"
  dir="$root/repo"
  config="$root/gitconfig"
  printf '[init]\n\tdefaultBranch = master\n' > "$config"
  GIT_CONFIG_GLOBAL="$config" fm_git_init_commit "$dir"
  branch=$(git -C "$dir" rev-parse --abbrev-ref HEAD)
  [ "$branch" = main ] \
    || fail "fixture repo branch follows init.defaultBranch instead of main: $branch"
  git -C "$dir" rev-parse main >/dev/null 2>&1 \
    || fail "fixture repo cannot resolve main"
  pass "fixture repositories pin their initial branch to main"
}

test_family_pool_candidates_exclude_inherited_other_family_scripts() {
  local fam listed moved
  for fam in standalone pr-forge backend-dispatch; do
    listed=$(bash "$PROOF" --pool "$fam" --list) || fail "--pool $fam --list failed"
    for moved in fm-spawn-real-treehouse.test.sh fm-spawn-acquisition-real-treehouse.test.sh fm-control-relaunch-real-treehouse.test.sh fm-teardown-pool-real-treehouse.test.sh; do
      assert_not_contains "$listed" "tests/$moved" \
        "isolation proof pool $fam must not pull in inherited $moved from family real-treehouse"
    done
  done
  listed=$(bash "$PROOF" --pool real-treehouse --list) || fail "--pool real-treehouse --list failed"
  assert_contains "$listed" "tests/fm-spawn-real-treehouse.test.sh" \
    "isolation proof pool real-treehouse still lists its own scripts"
  pass "family isolation proof pools stay within the named family and exclude inherited moved-case scripts"
}

test_without_python_candidates_come_from_the_manifest() {
  local tmp nopy repo tool rc
  if ! command -v jq >/dev/null 2>&1; then
    printf 'ok - no-python isolation proof fallback # SKIP jq not found\n'
    return 0
  fi
  tmp=$(fm_test_tmproot fm-isolation-proof-nopython) || fail "could not create a fixture root"
  nopy="$tmp/no-python"
  repo="$tmp/repo"
  mkdir -p "$nopy" "$repo/bin" "$repo/tests"
  for tool in bash dirname jq sort awk grep seq mktemp chmod rm mkdir cat date env sleep tr wc stat git tail; do
    ln -sf "$(type -P "$tool")" "$nopy/$tool"
  done

  [ "$(PATH="$nopy" "$PROOF" --list)" = "$("$PROOF" --list)" ] \
    || fail "without python3 --list must match the scheduler's proven-isolated set"
  [ "$(PATH="$nopy" "$PROOF" --pool pr-forge --list | LC_ALL=C sort)" = "$("$PROOF" --pool pr-forge --list | LC_ALL=C sort)" ] \
    || fail "without python3 a family pool must list the scheduler's family members"
  rc=0
  PATH="$nopy" "$PROOF" --pool unknown-family --list >"$tmp/unknown.out" 2>/dev/null || rc=$?
  [ "$rc" -eq 2 ] && [ ! -s "$tmp/unknown.out" ] || fail "without python3 an unknown --pool must still be refused, got $rc"

  cp "$PROOF" "$repo/bin/fm-test-isolation-proof.sh"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm_test_scheduler.py" "$repo/bin/fm_test_scheduler.py"
  for tool in a b serial; do
    printf '#!/usr/bin/env bash\necho "ok - %s"\n' "$tool" >"$repo/tests/fm-np-$tool.test.sh"
  done
  cat >"$repo/tests/manifest.json" <<'JSON'
{"schema_version": 1, "tests": {
  "tests/fm-np-a.test.sh": {"family": "np-fam", "proven_isolated": true},
  "tests/fm-np-b.test.sh": {"family": "np-fam", "proven_isolated": true},
  "tests/fm-np-serial.test.sh": {"family": "np-fam", "proven_isolated": false}}}
JSON
  rc=0
  PATH="$nopy" bash "$repo/bin/fm-test-isolation-proof.sh" --jobs 2 >"$tmp/run.out" 2>"$tmp/run.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "without python3 the proof must run its candidates, got $rc: $(cat "$tmp/run.err")"
  assert_grep 'FM_ISOLATION_SUMMARY total=2 failed=0 concurrency=1 ' "$tmp/run.out" \
    "without python3 the proof must run both proven candidates and claim no concurrency above one"
  grep -Fq 'tests/fm-np-serial.test.sh' "$tmp/run.out" && fail "without python3 the proof ran an unproven script"
  printf '#!/usr/bin/env bash\necho "ok - unlisted"\n' >"$repo/tests/fm-np-unlisted.test.sh"
  [ "$(PATH="$nopy" bash "$repo/bin/fm-test-isolation-proof.sh" --pool unclassified --list)" = tests/fm-np-unlisted.test.sh ] \
    || fail "without python3 the unclassified pool must include a test the manifest does not list"
  rm -f "$repo/tests/fm-np-unlisted.test.sh"
  rm -f "$repo/tests/fm-np-b.test.sh"
  rc=0
  PATH="$nopy" bash "$repo/bin/fm-test-isolation-proof.sh" --jobs 2 >"$tmp/gone.out" 2>"$tmp/gone.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "without python3 a declared candidate that is missing must refuse the proof, got $rc"
  assert_grep 'tests/fm-np-b.test.sh' "$tmp/gone.err" "the refusal must name the missing declared candidate"
  grep -Fq 'FM_ISOLATION_SUMMARY' "$tmp/gone.out" && fail "a proof with a missing declared candidate still reported a summary"
  printf '{"schema_version": 1, "tests": {' >"$repo/tests/manifest.json"
  rc=0
  PATH="$nopy" bash "$repo/bin/fm-test-isolation-proof.sh" --list >"$tmp/bad.out" 2>"$tmp/bad.err" || rc=$?
  [ "$rc" -ne 0 ] && [ ! -s "$tmp/bad.out" ] \
    || fail "without python3 a manifest jq cannot read must refuse the listing, got $rc: $(cat "$tmp/bad.out")"
  cat >"$repo/tests/manifest.json" <<'JSON'
{"schema_version": 1, "tests": {
  "tests/fm-np-a.test.sh": {"family": "np-fam", "proven_isolated": true},
  "tests/fm-np-serial.test.sh": {"family": "np-fam", "proven_isolated": "true"}}}
JSON
  rc=0
  PATH="$nopy" bash "$repo/bin/fm-test-isolation-proof.sh" --list >"$tmp/typed.out" 2>"$tmp/typed.err" || rc=$?
  [ "$rc" -ne 0 ] && [ ! -s "$tmp/typed.out" ] \
    || fail "without python3 a non-boolean proven_isolated must refuse the listing, got $rc: $(cat "$tmp/typed.out")"
  rc=0
  PATH="$nopy" bash "$repo/bin/fm-test-isolation-proof.sh" --jobs 2 >"$tmp/typed-run.out" 2>"$tmp/typed-run.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "without python3 a manifest the scheduler rejects must refuse the proof"
  grep -Fq 'FM_ISOLATION_SUMMARY' "$tmp/typed-run.out" && fail "a proof over a rejected manifest still reported a summary"
  local bad_case bad_json
  for bad_case in norm-dup raw-dup bad-sublane bad-weight float-weight bad-triggers bad-family bad-lane bad-lint-weight bad-rule-family bad-rule-test; do
    case "$bad_case" in
      norm-dup) bad_json='{"schema_version": 1, "tests": {"fm-np-a.test.sh": {"proven_isolated": true}, "tests/fm-np-a.test.sh": {"proven_isolated": false}}}' ;;
      raw-dup) bad_json='{"schema_version": 1, "tests": {"tests/fm-np-a.test.sh": {"proven_isolated": true}, "tests/fm-np-a.test.sh": {"proven_isolated": false}}}' ;;
      bad-sublane) bad_json='{"schema_version": 1, "tests": {"tests/fm-np-a.test.sh": {"proven_isolated": true, "portable_parallel_sublane": 3}}}' ;;
      bad-weight) bad_json='{"schema_version": 1, "tests": {"tests/fm-np-a.test.sh": {"proven_isolated": true, "weight_ms": -1}}}' ;;
      float-weight) bad_json='{"schema_version": 1, "tests": {"tests/fm-np-a.test.sh": {"proven_isolated": true, "lint_weight_ms": 1.5}}}' ;;
      bad-triggers) bad_json='{"schema_version": 1, "tests": {"tests/fm-np-a.test.sh": {"proven_isolated": true, "extra_triggers": [1]}}}' ;;
      bad-family) bad_json='{"schema_version": 1, "families": {"np-fam": {"jobs_max": 0}}, "tests": {"tests/fm-np-a.test.sh": {"family": "np-fam", "proven_isolated": true}}}' ;;
      bad-lane) bad_json='{"schema_version": 1, "lanes": {"portable_parallel": {"shards": 0}}, "tests": {"tests/fm-np-a.test.sh": {"proven_isolated": true}}}' ;;
      bad-lint-weight) bad_json='{"schema_version": 1, "lint_weights": {"bin/a.sh": -1}, "tests": {"tests/fm-np-a.test.sh": {"proven_isolated": true}}}' ;;
      bad-rule-family) bad_json='{"schema_version": 1, "families": {"np-fam": {"jobs_max": 1}}, "path_rules": [{"glob": "bin/*", "action": "families", "targets": ["missing"]}], "tests": {"tests/fm-np-a.test.sh": {"family": "np-fam", "proven_isolated": true}}}' ;;
      bad-rule-test) bad_json='{"schema_version": 1, "path_rules": [{"glob": "bin/*", "action": "tests", "targets": ["../bad.sh"]}], "tests": {"tests/fm-np-a.test.sh": {"proven_isolated": true}}}' ;;
    esac
    printf '%s\n' "$bad_json" >"$repo/tests/manifest.json"
    rc=0
    PATH="$nopy" bash "$repo/bin/fm-test-isolation-proof.sh" --list >"$tmp/$bad_case.out" 2>"$tmp/$bad_case.err" || rc=$?
    [ "$rc" -ne 0 ] && [ ! -s "$tmp/$bad_case.out" ] \
      || fail "without python3 manifest case $bad_case must be refused, got rc=$rc: $(cat "$tmp/$bad_case.out")"
  done

  local nopy_nojq stub_repo stub_json
  nopy_nojq="$tmp/no-python-no-jq"
  stub_repo="$tmp/stub-repo"
  stub_json="$tmp/stub-proof.json"
  mkdir -p "$nopy_nojq" "$stub_repo/bin" "$stub_repo/tests"
  for tool in bash dirname basename date awk grep sort mktemp chmod find stat cat seq sleep rm mkdir touch wc sed head tail cut id tr; do
    ln -sf "$(type -P "$tool")" "$nopy_nojq/$tool"
  done
  cp "$PROOF" "$stub_repo/bin/fm-test-isolation-proof.sh"
  cat >"$stub_repo/bin/fm-test-run.sh" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1:-}:${2:-}:${3:-}" in
  --list-scheduled:--family:fam) printf 'tests/fm-stub-a.test.sh\n' ;;
  --list-concurrent-safe-families::) printf 'fam\n' ;;
  --concurrent-safe-family-jobs-max:fam:) printf '4\n' ;;
  *) exit 2 ;;
esac
SH
  printf '#!/usr/bin/env bash\necho "ok - stub"\n' >"$stub_repo/tests/fm-stub-a.test.sh"
  chmod +x "$stub_repo/bin/fm-test-run.sh" "$stub_repo/tests/fm-stub-a.test.sh"
  rc=0
  PATH="$nopy_nojq" bash "$stub_repo/bin/fm-test-isolation-proof.sh" --pool fam --jobs 1 --json "$stub_json" >"$tmp/stub.out" 2>"$tmp/stub.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "without python3 or jq a stub runner proof must exit 0, got $rc: $(cat "$tmp/stub.err")"
  jq -e '.kind == "isolation-proof" and .pool == "fam" and .summary.total == 1 and .summary.failed == 0 and .fm_test_run_jobs_enabled == false and ([.scripts[].path] == ["tests/fm-stub-a.test.sh"])' "$stub_json" >/dev/null \
    || fail "no-python --json fallback emitted invalid artifact: $(cat "$stub_json" 2>/dev/null || true)"
  pass "without python3 the isolation proof lists candidates from tests/manifest.json and runs them"
}

test_unknown_pool_is_refused
test_without_python_candidates_come_from_the_manifest
test_family_pool_json_identifies_admission
test_list_candidates_nonempty_and_stable
test_candidates_exclude_serial_classes
test_extra_hermetic_candidates_present
test_list_exclusions_documents_reasons
test_family_map_labels_this_contract
test_parallel_shards_consume_the_proven_set
test_fixture_repo_branch_is_pinned
test_family_pool_candidates_exclude_inherited_other_family_scripts
