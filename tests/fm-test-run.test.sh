#!/usr/bin/env bash
# Contract tests for bin/fm-test-run.sh - thin execution runner over
# bin/fm_test_scheduler.py and tests/manifest.json.
#
# Declarative scheduling, LPT bin-packing, dependency scanning, and coverage
# validation are tested directly in tests/test_fm_test_scheduler.py. This suite
# verifies thin-runner execution concerns: primary-checkout and unproven
# concurrency guard refusals, progress/summary markers, keep-going exit codes,
# gate-skip handling, JSON/JUnit/aggregate artifact wiring, per-script timeouts,
# FM_CPU_PASS_HELD clamping, 0700 worker TMPDIR isolation, and the no-Python
# explicit-script fallback.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"
export FM_CPU_PASS_ALLOW_TEST_FIXTURE=1
export FM_CPU_PASS_TEST_CPUS=4
unset FM_CPU_PASS_HELD FM_CPU_PASS_TOKENS
FM_CPU_POOL_DIR=$(fm_test_tmproot fm-test-run-pool)
export FM_CPU_POOL_DIR

make_exec_fixture() {
  local repo=$1
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" \
    "$ROOT/bin/fm_test_scheduler.py" \
    "$ROOT/bin/fm-cpu-pass.sh" \
    "$ROOT/bin/fm-cpu-pass.py" \
    "$ROOT/bin/fm_cpu_semaphore.py" \
    "$ROOT/bin/fm_pipeline_admission.py" \
    "$ROOT/bin/fm-timeout-lib.sh" \
    "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm-cpu-pass.sh"

  cat >"$repo/tests/manifest.json" <<'JSON'
{
  "schema_version": 1,
  "lanes": {
    "portable_parallel": { "shards": 2, "jobs": 3, "effective_jobs": 3, "max_makespan_ms": 1200000 },
    "portable_serial": { "shards": 1, "default_weight_ms": 45000, "max_weight_ms": 1200000, "max_unhinted_percent": 15 },
    "portable_family_parallel": { "shards": 1, "jobs": 2, "default_weight_ms": 15000 },
    "real_herdr": { "shards": 1, "default_weight_ms": 30000 },
    "lint": { "default_weight_ms": 1000 }
  },
  "families": {
    "safe-fam": {
      "concurrent_safe": true,
      "jobs_max": 2,
      "phase": 10,
      "expected_gate_skip": "none",
      "default_lane": "portable_family_parallel"
    },
    "serial-fam": {
      "concurrent_safe": false,
      "jobs_max": 1,
      "phase": 100,
      "expected_gate_skip": "herdr",
      "default_lane": "portable_serial"
    }
  },
  "moved_treehouse_cases": [],
  "moved_treehouse_scripts": {
    "fm-iso-a.test.sh": "fm-moved.test.sh"
  },
  "tests": {
    "tests/fm-iso-a.test.sh": {
      "family": "safe-fam",
      "weight_ms": 10000,
      "parallel_weight_ms": 10000,
      "lint_weight_ms": 500,
      "proven_isolated": true,
      "portable_parallel_sublane": 1,
      "extra_triggers": []
    },
    "tests/fm-iso-b.test.sh": {
      "family": "safe-fam",
      "weight_ms": 10000,
      "parallel_weight_ms": 10000,
      "lint_weight_ms": 500,
      "proven_isolated": true,
      "portable_parallel_sublane": 2,
      "extra_triggers": []
    },
    "tests/fm-fam-c.test.sh": {
      "family": "safe-fam",
      "weight_ms": 10000,
      "lint_weight_ms": 500,
      "proven_isolated": false,
      "portable_parallel_sublane": null,
      "extra_triggers": []
    },
    "tests/fm-serial-only.test.sh": {
      "family": "serial-fam",
      "weight_ms": 20000,
      "lint_weight_ms": 500,
      "proven_isolated": false,
      "portable_parallel_sublane": null,
      "extra_triggers": []
    },
    "tests/fm-moved.test.sh": {
      "family": "serial-fam",
      "weight_ms": 15000,
      "lint_weight_ms": 500,
      "proven_isolated": false,
      "portable_parallel_sublane": null,
      "extra_triggers": []
    }
  },
  "lint_weights": {},
  "path_rules": []
}
JSON

  for s in fm-iso-a.test.sh fm-iso-b.test.sh fm-fam-c.test.sh fm-serial-only.test.sh fm-moved.test.sh; do
    printf '#!/usr/bin/env bash\necho "ok - %s"\n' "$s" >"$repo/tests/$s"
    chmod +x "$repo/tests/$s"
  done
}

test_python_scheduler_unit_suite() {
  python3 -m unittest discover -s "$ROOT/tests" -p "test_fm_test_scheduler.py" \
    || fail "test_fm_test_scheduler.py failed"
  pass "fm_test_scheduler unit and parity suite passes"
}

test_primary_checkout_guard_refuses_task_and_allows_linked_worktree() {
  local tmp primary wt out rc
  tmp=$(fm_test_tmproot fm-test-run-primary)
  primary="$tmp/primary"
  wt="$tmp/wt"
  make_exec_fixture "$primary"
  git -C "$primary" init -q -b main
  git -C "$primary" -c user.name=t -c user.email=t@x add .
  git -C "$primary" -c user.name=t -c user.email=t@x commit -qm init

  rc=0
  out=$(cd "$primary" && FM_TASK_ID=ship-123 bin/fm-test-run.sh tests/fm-iso-a.test.sh 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "expected exit 2 in primary checkout under FM_TASK_ID, got $rc: $out"
  assert_contains "$out" "refusing to run in the repository primary checkout" "missing primary-checkout refusal"

  # Read-only --list is allowed even when FM_TASK_ID is set.
  out=$(cd "$primary" && FM_TASK_ID=ship-123 bin/fm-test-run.sh --list tests/fm-iso-a.test.sh) \
    || fail "--list should succeed in primary checkout"
  assert_contains "$out" "tests/fm-iso-a.test.sh" "--list output mismatch"

  # Linked worktree is allowed under FM_TASK_ID.
  git -C "$primary" worktree add -q -b task-branch "$wt"
  out=$(cd "$wt" && FM_TASK_ID=ship-123 bin/fm-test-run.sh tests/fm-iso-a.test.sh 2>&1) \
    || fail "linked worktree execution failed under FM_TASK_ID: $out"
  assert_contains "$out" "FM_TEST_SUMMARY total=1 failed=0" "linked worktree summary missing"
  pass "primary-checkout guard refuses task execution in primary checkout and allows linked worktree"
}

test_unproven_concurrency_guard_refusals() {
  local tmp repo out rc
  tmp=$(fm_test_tmproot fm-test-run-concurrency-guards)
  repo="$tmp/repo"
  make_exec_fixture "$repo"

  # 1. Portable serial lane with --jobs > 1
  rc=0
  out=$(cd "$repo" && bin/fm-test-run.sh --lane portable-serial --jobs 2 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "portable-serial --jobs 2 expected exit 2, got $rc"
  assert_contains "$out" "--jobs 2 refused: portable serial lanes stay serial; use --jobs 1" "missing serial lane refusal"

  # 2. Unproven explicit script with --jobs > 1
  rc=0
  out=$(cd "$repo" && bin/fm-test-run.sh --jobs 2 tests/fm-serial-only.test.sh 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "unproven script --jobs 2 expected exit 2, got $rc"
  assert_contains "$out" "is not in the proven-isolated set" "missing unproven script refusal"

  # 3. Exceeding concurrent-safe family jobs_max (2)
  rc=0
  out=$(cd "$repo" && bin/fm-test-run.sh --family safe-fam --jobs 3 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "exceeding family jobs_max expected exit 2, got $rc"
  assert_contains "$out" "--jobs 3 refused: family safe-fam is proven only up to 2 concurrent workers" "missing family cap refusal"

  pass "all three unproven-concurrency guard refusal sites hold"
}

test_markers_keep_going_gate_skip_and_reports() {
  local tmp repo out rc
  tmp=$(fm_test_tmproot fm-test-run-markers)
  repo="$tmp/repo"
  make_exec_fixture "$repo"

  cat >"$repo/tests/fm-iso-a.test.sh" <<'SH'
#!/usr/bin/env bash
echo "not ok - seeded failure"
exit 1
SH
  cat >"$repo/tests/fm-serial-only.test.sh" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found on host"
exit 0
SH
  chmod +x "$repo/tests/fm-iso-a.test.sh" "$repo/tests/fm-serial-only.test.sh"

  rc=0
  out=$(cd "$repo" && bin/fm-test-run.sh \
    tests/fm-iso-a.test.sh tests/fm-iso-b.test.sh tests/fm-serial-only.test.sh \
    --max-wall-ms 600000 \
    --json "$tmp/run.json" \
    --junit-xml "$tmp/run.xml" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected aggregate exit 1 when one script fails, got $rc"
  assert_contains "$out" "FM_TEST_BEGIN " "missing FM_TEST_BEGIN"
  assert_contains "$out" "tests/fm-iso-b.test.sh exit=0" "runner stopped on first failure instead of keeping going"
  assert_contains "$out" "tests/fm-serial-only.test.sh exit=0" "skip script did not run"
  assert_contains "$out" "gate_skip=true" "gate skip not detected"
  assert_contains "$out" "FM_TEST_SUMMARY total=3 failed=1 skipped_gate=1" "summary counts wrong: $out"
  assert_contains "$out" "FM_TEST_SUMMARY_FAMILY family=safe-fam count=2" "family summary missing"
  assert_contains "$out" "FM_TEST_SLOWEST rank=1" "slowest ranking missing"
  assert_contains "$out" "FM_TEST_BUDGET max_wall_ms=600000" "budget marker missing"

  python3 - "$tmp/run.json" "$tmp/run.xml" <<'PY' || fail "JSON or JUnit artifact invalid"
import json, sys, xml.etree.ElementTree as ET
data = json.load(open(sys.argv[1], encoding="utf-8"))
s = data["summary"]
assert s["total"] == 3 and s["failed"] == 1 and s["skipped_gate"] == 1, data
root = ET.parse(sys.argv[2]).getroot()
assert root.attrib["tests"] == "3" and root.attrib["failures"] == "1" and root.attrib["skipped"] == "1"
PY

  (cd "$repo" && bin/fm-test-run.sh --aggregate-json "$tmp/agg.json" "$tmp/run.json") \
    || fail "--aggregate-json failed"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["summary"]["total"]==3' "$tmp/agg.json" \
    || fail "aggregate JSON totals wrong"

  # --fail-on-gate-skip turns matching skip token into a failure
  rc=0
  out=$(cd "$repo" && bin/fm-test-run.sh tests/fm-serial-only.test.sh --fail-on-gate-skip "herdr not found" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "--fail-on-gate-skip expected exit 1, got $rc"
  assert_contains "$out" "FM_TEST_SUMMARY total=1 failed=1" "--fail-on-gate-skip did not fail run"
  pass "runner emits lifecycle markers, keeps going past failures, detects gate skips, and writes JSON/JUnit/aggregate reports"
}

test_concurrent_worker_tmpdir_isolation_and_cpu_pass_clamping() {
  local tmp repo out rc
  tmp=$(fm_test_tmproot fm-test-run-workers)
  repo="$tmp/repo"
  make_exec_fixture "$repo"

  cat >"$repo/tests/fm-iso-a.test.sh" <<'SH'
#!/usr/bin/env bash
mode=$(stat -c %a "$TMPDIR" 2>/dev/null || /usr/bin/stat -f %Lp "$TMPDIR")
[ "$mode" = "700" ] || [ "$mode" = "0700" ] || { echo "bad TMPDIR mode $mode"; exit 1; }
echo "ok - worker TMPDIR=$TMPDIR mode=$mode"
SH
  cp "$repo/tests/fm-iso-a.test.sh" "$repo/tests/fm-iso-b.test.sh"
  chmod +x "$repo/tests/fm-iso-a.test.sh" "$repo/tests/fm-iso-b.test.sh"

  out=$(cd "$repo" && bin/fm-test-run.sh --proven-isolated --jobs 2 2>&1) \
    || fail "concurrent --proven-isolated --jobs 2 failed: $out"
  assert_contains "$out" "FM_TEST_SUMMARY total=2 failed=0" "concurrent summary wrong"

  # Automatic concurrency never exceeds a family's proven worker cap.
  python3 - "$repo/tests/manifest.json" <<'PY' || fail "could not extend the fixture manifest"
import json, sys
path = sys.argv[1]
data = json.load(open(path, encoding="utf-8"))
data["families"]["safe-fam"]["jobs_max"] = 1
for name in ("fm-fam-d.test.sh", "fm-fam-e.test.sh"):
    data["tests"]["tests/" + name] = dict(data["tests"]["tests/fm-fam-c.test.sh"])
json.dump(data, open(path, "w", encoding="utf-8"))
PY
  for s in fm-fam-c fm-fam-d fm-fam-e; do
    cat >"$repo/tests/$s.test.sh" <<'SH'
#!/usr/bin/env bash
mkdir "$RUN_PROBE_DIR/lock" 2>/dev/null || : >"$RUN_PROBE_DIR/overlap"
sleep 0.5
rmdir "$RUN_PROBE_DIR/lock" 2>/dev/null
echo "ok - family member"
SH
    chmod +x "$repo/tests/$s.test.sh"
  done
  mkdir -p "$tmp/probe"
  out=$(cd "$repo" && RUN_PROBE_DIR="$tmp/probe" bin/fm-test-run.sh \
    tests/fm-fam-c.test.sh tests/fm-fam-d.test.sh tests/fm-fam-e.test.sh 2>&1) \
    || fail "automatic family run failed: $out"
  assert_contains "$out" "FM_TEST_SUMMARY total=3 failed=0" "automatic family summary wrong"
  [ ! -e "$tmp/probe/overlap" ] || fail "family proven for one worker ran members together"

  # Clamping to FM_CPU_PASS_HELD=1 takes the serial path, which leases the one inherited token.
  for s in fm-iso-a fm-iso-b; do
    cat >"$repo/tests/$s.test.sh" <<'SH'
#!/usr/bin/env bash
echo "ok - held=$FM_CPU_PASS_HELD tokens=$FM_CPU_PASS_TOKENS;"
SH
  done
  mkdir -p "$tmp/tokens"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=1 FM_CPU_PASS_TOKENS="$tmp/tokens" \
    bin/fm-test-run.sh --proven-isolated --jobs 2 2>&1) || fail "clamped run failed: $out"
  assert_contains "$out" "reducing --jobs 2 to inherited FM_CPU_PASS_HELD=1" "missing clamping notice"
  assert_contains "$out" "FM_TEST_SUMMARY total=2 failed=0" "clamped summary wrong"
  assert_contains "$out" "ok - held=1 tokens=" "serial script lost its pass marker"
  case "$out" in
    *"tokens=$tmp/tokens;"*) fail "serial script ran on the reservation without leasing its token: $out" ;;
  esac

  # Malformed FM_CPU_PASS_HELD exits 125
  rc=0
  out=$(cd "$repo" && FM_CPU_PASS_HELD=bad bin/fm-test-run.sh tests/fm-iso-a.test.sh 2>&1) || rc=$?
  [ "$rc" -eq 125 ] || fail "malformed FM_CPU_PASS_HELD expected 125, got $rc"
  pass "concurrent workers run with private 0700 TMPDIR and clamp cleanly to FM_CPU_PASS_HELD"
}

test_per_script_timeout_and_no_python_fallback() {
  local tmp repo out rc nopy
  tmp=$(fm_test_tmproot fm-test-run-timeout-nopy)
  repo="$tmp/repo"
  make_exec_fixture "$repo"

  cat >"$repo/tests/fm-hang.test.sh" <<'SH'
#!/usr/bin/env bash
sleep 20
SH
  chmod +x "$repo/tests/fm-hang.test.sh"
  rc=0
  out=$(cd "$repo" && bin/fm-test-run.sh --per-script-timeout-secs 1 tests/fm-hang.test.sh 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "timed-out script expected exit 1, got $rc"
  assert_contains "$out" "tests/fm-hang.test.sh exit=124" "missing exit=124 timeout status"

  # Pure-Bash explicit-script fallback without python3 on PATH
  nopy="$tmp/nopy-bin"
  mkdir -p "$nopy"
  for dir in /usr/bin /bin /usr/sbin /sbin; do
    [ -d "$dir" ] || continue
    for cmd in "$dir"/*; do
      base=${cmd##*/}
      case "$base" in
        python*|pip*) continue ;;
      esac
      [ -e "$nopy/$base" ] || ln -s "$cmd" "$nopy/$base" 2>/dev/null || true
    done
  done
  out=$(cd "$repo" && PATH="$nopy" bin/fm-test-run.sh --jobs 1 tests/fm-serial-only.test.sh 2>&1) \
    || fail "no-Python --jobs 1 explicit script fallback failed: $out"
  assert_contains "$out" "tests/fm-serial-only.test.sh exit=0" "no-Python fallback did not execute script"
  assert_contains "$out" "FM_TEST_SUMMARY total=1 failed=0" "no-Python fallback summary wrong"

  rc=0
  out=$(cd "$repo" && PATH="$nopy" bin/fm-test-run.sh --jobs 1 --exclude-family serial-fam \
    tests/fm-serial-only.test.sh 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "no-Python --exclude-family expected exit 2, got $rc: $out"
  assert_contains "$out" "--exclude-family requires python3" "missing no-Python exclusion refusal"
  case "$out" in *"exit=0"*) fail "no-Python fallback ran an excluded selection: $out" ;; esac

  rm "$repo/bin/fm_test_scheduler.py"
  cp "$repo/tests/fm-iso-a.test.sh" "$repo/tests/fm-test-run.test.sh"
  rc=0
  out=$(cd "$repo" && bin/fm-test-run.sh --jobs 2 tests/fm-test-run.test.sh 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "--jobs 2 without the scheduler expected exit 2, got $rc: $out"
  assert_contains "$out" "--jobs 2 requires bin/fm_test_scheduler.py" "missing scheduler requirement"
  pass "per-script timeout terminates hung scripts with 124 and no-Python --jobs 1 explicit fallback works"
}

test_auto_concurrency_applies_each_family_batch_worker_limit() {
  local tmp repo out active_dir max_file peak
  tmp=$(fm_test_tmproot fm-test-run-batch-limit)
  repo="$tmp/repo"
  active_dir="$tmp/active"
  max_file="$tmp/max-concurrent"
  mkdir -p "$repo/bin" "$repo/tests" "$active_dir"
  cp "$RUNNER" \
    "$ROOT/bin/fm_test_scheduler.py" \
    "$ROOT/bin/fm-cpu-pass.sh" \
    "$ROOT/bin/fm-cpu-pass.py" \
    "$ROOT/bin/fm_cpu_semaphore.py" \
    "$ROOT/bin/fm_pipeline_admission.py" \
    "$ROOT/bin/fm-timeout-lib.sh" \
    "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm-cpu-pass.sh"

  cat >"$repo/tests/manifest.json" <<'JSON'
{
  "schema_version": 1,
  "lanes": {
    "portable_parallel": { "shards": 2, "jobs": 3, "effective_jobs": 3, "max_makespan_ms": 1200000 },
    "portable_serial": { "shards": 1, "default_weight_ms": 45000, "max_weight_ms": 1200000, "max_unhinted_percent": 15 },
    "portable_family_parallel": { "shards": 1, "jobs": 4, "default_weight_ms": 15000 },
    "real_herdr": { "shards": 1, "default_weight_ms": 30000 },
    "lint": { "default_weight_ms": 1000 }
  },
  "families": {
    "narrow-fam": {
      "concurrent_safe": true,
      "jobs_max": 2,
      "phase": 1,
      "expected_gate_skip": "none",
      "default_lane": "portable_family_parallel"
    },
    "wide-fam": {
      "concurrent_safe": true,
      "jobs_max": 4,
      "phase": 2,
      "expected_gate_skip": "none",
      "default_lane": "portable_family_parallel"
    }
  },
  "moved_treehouse_cases": [],
  "moved_treehouse_scripts": {},
  "tests": {
    "tests/fm-n1.test.sh": { "family": "narrow-fam", "weight_ms": 1000, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": [] },
    "tests/fm-n2.test.sh": { "family": "narrow-fam", "weight_ms": 1000, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": [] },
    "tests/fm-n3.test.sh": { "family": "narrow-fam", "weight_ms": 1000, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": [] },
    "tests/fm-n4.test.sh": { "family": "narrow-fam", "weight_ms": 1000, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": [] },
    "tests/fm-w1.test.sh": { "family": "wide-fam", "weight_ms": 1000, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": [] },
    "tests/fm-w2.test.sh": { "family": "wide-fam", "weight_ms": 1000, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": [] }
  },
  "lint_weights": {},
  "path_rules": []
}
JSON

  for n in 1 2 3 4; do
    cat >"$repo/tests/fm-n$n.test.sh" <<SH
#!/usr/bin/env bash
set -eu
marker="$active_dir/n$n"
: >"\$marker"
active() { find "$active_dir" -maxdepth 1 -type f | wc -l | tr -d ' '; }
tries=0
while [ "\$(active)" -lt 2 ] && [ "\$tries" -lt 50 ]; do
  sleep 0.1
  tries=\$((tries + 1))
done
sleep 0.3
count=\$(active)
printf '%s\n' "\$count" >>"$max_file"
rm -f "\$marker"
echo "ok - n$n count=\$count"
SH
    chmod +x "$repo/tests/fm-n$n.test.sh"
  done
  for w in 1 2; do
    printf '#!/usr/bin/env bash\necho "ok - w%s"\n' "$w" >"$repo/tests/fm-w$w.test.sh"
    chmod +x "$repo/tests/fm-w$w.test.sh"
  done

  mkdir -p "$tmp/cpus"
  printf '#!/usr/bin/env bash\necho 4\n' >"$tmp/cpus/getconf"
  chmod +x "$tmp/cpus/getconf"
  out=$(cd "$repo" && PATH="$tmp/cpus:$PATH" FM_CPU_PASS_HELD=4 bin/fm-test-run.sh \
    tests/fm-n1.test.sh tests/fm-n2.test.sh tests/fm-n3.test.sh tests/fm-n4.test.sh \
    tests/fm-w1.test.sh tests/fm-w2.test.sh 2>&1) \
    || fail "auto-concurrency batch-limit run failed: $out"
  assert_contains "$out" "FM_TEST_SUMMARY total=6 failed=0" "batch-limit run summary wrong"
  peak=$(sort -rn "$max_file" | head -n 1)
  assert_equals "2" "$peak" "narrow-fam must overlap up to exactly its jobs_max=2 workers ($out)"
  pass "auto-concurrency applies each family batch's emitted worker limit"
}

test_python_scheduler_unit_suite
test_primary_checkout_guard_refuses_task_and_allows_linked_worktree
test_unproven_concurrency_guard_refusals
test_markers_keep_going_gate_skip_and_reports
test_concurrent_worker_tmpdir_isolation_and_cpu_pass_clamping
test_per_script_timeout_and_no_python_fallback
test_auto_concurrency_applies_each_family_batch_worker_limit
