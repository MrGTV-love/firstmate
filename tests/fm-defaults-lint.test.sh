#!/usr/bin/env bash
# Behavior tests for bin/fm-defaults-lint.py and docs/defaults/registry.json.
#
# Invariant: any new or changed operational default (cap, retry back-off, slot
# count, ceiling, or opt-in gate) in bin/, .github/workflows/, or
# .no-mistakes.yaml fails unless ratified with matching value, owner_quote, and
# owner_date in docs/defaults/registry.json or covered by an unexpired approved
# inline exception. A time limit passes instead on a measurement that supports
# it, and never on one that shows real runs reaching it.
# Authority: D25, D28 in data/problem-statements/green-pr-merge-latency/decision-log.md
# and data/captain.md ("Agent-set defaults are void until the owner rules"); for
# time limits, data/captain-shared.md ("Time limits come from measurement").
# Boundary: bin/fm-defaults-lint.py run against disposable git repositories.
# shellcheck disable=SC2016 # Fixtures write literal ${VAR:-default} text into files.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-defaults-lint)
LINT="$ROOT/bin/fm-defaults-lint.py"

make_repo() {
  local dir="$TMP/$1"
  mkdir -p "$dir/bin" "$dir/docs/defaults" "$dir/.github/workflows"
  cat >"$dir/docs/defaults/registry.json" <<'JSON'
{
  "schema_version": 1,
  "system": "fixture",
  "defaults": []
}
JSON
  cat >"$dir/bin/sample.py" <<'PY'
#!/usr/bin/env python3
import os
PY
  git -C "$dir" init -q -b main
  git -C "$dir" add -A
  git -C "$dir" -c user.name=f -c user.email=f@example.invalid commit -q -m base
  git -C "$dir" checkout -q -b topic
  printf '%s\n' "$dir"
}

test_unratified_defaults_fail_across_python_shell_yaml() {
  local repo
  repo=$(make_repo unratified)
  cat >>"$repo/bin/sample.py" <<'PY'
MAX_FAIL_ROUNDS = int(os.environ.get("FM_PR_AUTO_REVIEW_MAX_FAIL_ROUNDS", "3") or 0)
ABSOLUTE_LIMIT = 6 * 3600
PY
  cat >"$repo/bin/sample.sh" <<'SH'
#!/usr/bin/env bash
FM_PR_SIZE_CEILING=3000
RETRY=${FM_CUSTOM_RETRY_SECS:-600}
SH
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
jobs:
  build:
    timeout-minutes: 60
YAML
  cat >"$repo/.no-mistakes.yaml" <<'YAML'
protected_paths:
  - .gitignore
YAML
  git -C "$repo" add -A
  git -C "$repo" -c user.name=f -c user.email=f@example.invalid commit -q -m "add agent-set defaults"

  local rc=0 out
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "unratified agent-set defaults must fail with 1 (rc=$rc): $out"
  for token in \
    "FM_PR_AUTO_REVIEW_MAX_FAIL_ROUNDS=3" \
    "ABSOLUTE_LIMIT=21600" \
    "FM_PR_SIZE_CEILING=3000" \
    "FM_CUSTOM_RETRY_SECS=600" \
    "timeout-minutes=60" \
    "protected_paths=configured"; do
    case "$out" in
      *"$token"*) ;;
      *) fail "defaults lint missed expected violation '$token': $out" ;;
    esac
  done
  pass "unratified defaults in Python, shell, workflow YAML, and .no-mistakes.yaml all fail"
}

test_ratified_default_passes_and_value_drift_or_agent_provenance_fails() {
  local repo
  repo=$(make_repo ratified)
  cat >>"$repo/bin/sample.py" <<'PY'
NO_PROGRESS_LIMIT = 900
PY
  cat >"$repo/docs/defaults/registry.json" <<'JSON'
{
  "schema_version": 1,
  "system": "fixture",
  "defaults": [
    {
      "id": "no-progress",
      "file": "bin/sample.py",
      "name": "NO_PROGRESS_LIMIT",
      "value": "900",
      "provenance": "owner-approved",
      "owner_quote": "keep the 15-minute no-progress stop",
      "owner_date": "2026-12-06"
    }
  ]
}
JSON
  git -C "$repo" add -A
  git -C "$repo" -c user.name=f -c user.email=f@example.invalid commit -q -m "add ratified default"
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "owner-ratified default with matching value must pass"

  # Changing the code value without updating the ratified registry fails.
  sed -i.bak 's/900/1800/' "$repo/bin/sample.py" && rm -f "$repo/bin/sample.py.bak"
  local rc=0 out
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "drifted value must fail (rc=$rc): $out"
  case "$out" in *"differs from owner-ratified value '900'"*) ;; *) fail "missing drift reason: $out" ;; esac

  # Setting provenance to agent-set fails registry validation.
  sed -i.bak 's/1800/900/' "$repo/bin/sample.py" && rm -f "$repo/bin/sample.py.bak"
  sed -i.bak 's/owner-approved/agent-set/' "$repo/docs/defaults/registry.json" && rm -f "$repo/docs/defaults/registry.json.bak"
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "agent-set provenance in registry must fail (rc=$rc): $out"
  case "$out" in *"provenance must be 'owner-set' or 'owner-approved'"*) ;; *) fail "missing provenance error: $out" ;; esac

  pass "owner-ratified default passes, value drift fails, and agent-set provenance fails"
}

test_inline_exception_honors_expiry() {
  local repo
  repo=$(make_repo inline)
  cat >>"$repo/bin/sample.py" <<'PY'
# defaults-lint: allow reason=temporary-probe expires=2026-12-31 approved-by=charles
TEMP_RETRY_LIMIT = 5
PY
  python3 "$LINT" --root "$repo" --base main --today 2026-12-06 >/dev/null \
    || fail "unexpired approved inline exception must pass"

  local rc=0 out
  out=$(python3 "$LINT" --root "$repo" --base main --today 2027-01-01 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expired inline exception must fail (rc=$rc): $out"
  case "$out" in *"expired on 2026-12-31"*) ;; *) fail "missing expiry message: $out" ;; esac

  pass "inline exception passes before expiry and fails once expired"
}

test_yaml_workflow_structural_context_prevents_swapping_timeouts() {
  local repo
  repo=$(make_repo yaml-ctx)
  cat >"$repo/docs/defaults/registry.json" <<'JSON'
{
  "schema_version": 1,
  "system": "fixture",
  "defaults": [
    {
      "id": "cancel-job",
      "file": ".github/workflows/ci.yml",
      "name": "timeout-minutes",
      "context": "jobs.cancel-on-failure",
      "value": "360",
      "provenance": "owner-approved",
      "owner_quote": "cancel watcher 360m backstop",
      "owner_date": "2026-12-07"
    },
    {
      "id": "matrix-job",
      "file": ".github/workflows/ci.yml",
      "name": "timeout-minutes",
      "context": "jobs.full-matrix",
      "value": "120",
      "provenance": "owner-approved",
      "owner_quote": "full-matrix 120m backstop",
      "owner_date": "2026-12-07"
    },
    {
      "id": "matrix-step",
      "file": ".github/workflows/ci.yml",
      "name": "timeout-minutes",
      "context": "jobs.full-matrix.steps",
      "value": "60",
      "provenance": "owner-approved",
      "owner_quote": "full-matrix 60m step tripwire",
      "owner_date": "2026-12-07"
    }
  ]
}
JSON
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
jobs:
  full-matrix:
    timeout-minutes: 120
    steps:
      - name: Run shard
        timeout-minutes: 60
        run: echo ok
  cancel-on-failure:
    timeout-minutes: 360
    steps:
      - run: echo cancel
YAML
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "structurally matched job and step timeouts must pass"

  # Swapping cancel-on-failure's 360 onto full-matrix must fail even if annotated.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
jobs:
  full-matrix:
    timeout-minutes: 360 # defaults-context: jobs.cancel-on-failure
    steps:
      - name: Run shard
        timeout-minutes: 60
        run: echo ok
YAML
  local rc=0 out
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "swapping 360 onto jobs.full-matrix must fail (rc=$rc): $out"
  case "$out" in *"structural context 'jobs.full-matrix'"*) ;; *) fail "missing structural context failure: $out" ;; esac
  pass "YAML workflow structural context binds each timeout to its exact job or step and rejects swapped values"
}

commit_all() {  # <repo> <message>
  git -C "$1" add -A
  git -C "$1" -c user.name=f -c user.email=f@example.invalid commit -q --allow-empty -m "$2"
}

lint() {  # <repo> [lint args...]; output in OUT, status in RC
  local repo=$1
  shift
  RC=0
  OUT=$(python3 "${LINT_UNDER_TEST:-$LINT}" --root "$repo" --base main --today 2026-12-12 "$@" 2>&1) || RC=$?
}

# A full note for value $1; later arguments override or drop (key=) fields.
note() {  # <value> [key=value...]
  local value=$1 date=2026-12-12 host=Mac-Studio margin=3 samples=1800 max stopped=0 runaway=stalled-read pair
  shift
  max=$(python3 -c 'import sys; from decimal import Decimal as D; print(format(D(sys.argv[1]) / 4, "f"))' "$value")
  for pair in "$@"; do
    case "$pair" in
      value=*) value=${pair#*=} ;; date=*) date=${pair#*=} ;; margin=*) margin=${pair#*=} ;;
      samples=*) samples=${pair#*=} ;; max=*) max=${pair#*=} ;; stopped=*) stopped=${pair#*=} ;;
      runaway=*) runaway=${pair#*=} ;;
    esac
  done
  printf '# measured: value=%s date=%s host=%s margin=%s' "$value" "$date" "$host" "$margin"
  [ -z "$samples" ] || printf ' samples=%s' "$samples"
  [ -z "$max" ] || printf ' max=%s' "$max"
  [ -z "$stopped" ] || printf ' stopped=%s' "$stopped"
  [ -z "$runaway" ] || printf ' runaway=%s' "$runaway"
  printf '\n'
}

shell_limit() {  # <repo> <note or empty> <assignment> -> a one-limit bin/sample.sh
  printf '#!/usr/bin/env bash\n%s\n%s\n' "$2" "$3" > "$1/bin/sample.sh"
}

expect_owner_message() {  # <label>
  [ "$RC" -eq 1 ] || fail "$1 must stay with the owner (rc=$RC): $OUT"
  case "$OUT" in *"obtain the owner's ruling"*) ;; *) fail "$1 must be refused with the owner message: $OUT" ;; esac
}

expect_measure_message() {  # <label> <reason fragment>
  [ "$RC" -eq 1 ] || fail "$1 must be refused (rc=$RC): $OUT"
  case "$OUT" in *"$2"*) ;; *) fail "$1 must be refused for '$2': $OUT" ;; esac
  case "$OUT" in *"samples=<runs> max=<slowest completed run> stopped=<runs a limit cut off, must be 0> runaway="*) ;; *) fail "$1 must show the note to write: $OUT" ;; esac
  case "$OUT" in *"obtain the owner's ruling"*) fail "$1 must not send the author to the owner: $OUT" ;; esac
}

write_all_routes() {  # <repo> <yes|no: include notes>
  local n5='' n60='' n30='' same=''
  if [ "$2" = yes ]; then n5=$(note 5); n60=$(note 60); n30=$(note 30); same="  $(note 5)"; fi
  printf '#!/usr/bin/env python3\nimport os\n%s\nREAD_TIMEOUT_SECS = 5\nSAME_LINE_TIMEOUT = 5%s\n%s\nENV = os.environ.get("FM_ENV_TIMEOUT", "5")\n' \
    "$n5" "$same" "$n5" > "$1/bin/sample.py"
  printf '#!/usr/bin/env bash\n%s\nSHELL_DEADLINE=5\n%s\nV=${FM_SHELL_DEFAULT_TIMEOUT:-5}\n' "$n5" "$n5" > "$1/bin/sample.sh"
  printf 'jobs:\n  build:\n    %s\n    timeout-minutes: 60\n    steps:\n      - run: echo ok\n        %s\n        timeout-minutes: 30\n' \
    "$n60" "$n30" > "$1/.github/workflows/ci.yml"
}

test_measured_time_limits_pass_without_the_owner() {
  local repo token
  repo=$(make_repo measured)
  write_all_routes "$repo" yes
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "every measured time limit must pass: $OUT"
  case "$OUT" in *"checked=7 "*) ;; *) fail "all seven routes must be judged: $OUT" ;; esac
  # The same notes satisfy the older measured-limit check, run as its own CLI.
  cp "$ROOT/bin/fm-duration.py" "$repo/bin/fm-duration.py"
  python3 - "$repo" <<'PY' || fail "a note that passes this lint must pass fm-duration.py check-literals"
import importlib.util, pathlib, sys
root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("d", root / "bin/fm-duration.py")
d = importlib.util.module_from_spec(spec); spec.loader.exec_module(d)
found = [x for n in ("sample.py", "sample.sh") for x in d.literals((root / "bin" / n).read_text())]
assert found and all(annotated for *_, annotated in found), found
PY
  rm -f "$repo/bin/fm-duration.py"
  write_all_routes "$repo" no
  lint "$repo"
  expect_measure_message "an unmeasured time limit" "it has no measurement"
  for token in READ_TIMEOUT_SECS=5 SAME_LINE_TIMEOUT=5 FM_ENV_TIMEOUT=5 SHELL_DEADLINE=5 FM_SHELL_DEFAULT_TIMEOUT=5 timeout-minutes=60 timeout-minutes=30; do
    case "$OUT" in *"$token"*) ;; *) fail "the unmeasured $token was not refused: $OUT" ;; esac
  done
  pass "measured time limits pass on every route, on the same or preceding line, and unmeasured ones are told to measure"
}

test_incomplete_or_false_measurements_are_refused() {
  local repo spec reason
  repo=$(make_repo evidence)
  while IFS='|' read -r spec reason; do
    [ -n "$spec" ] || continue
    # shellcheck disable=SC2086 # Each case is a list of field overrides.
    shell_limit "$repo" "$(note 12 $spec)" 'JOB_TIMEOUT=12'
    lint "$repo"
    expect_measure_message "a note with $spec" "$reason"
  done <<'CASES'
samples=|samples must be
samples=4|samples must be
samples=12.5|samples must be
samples=-9|samples must be
samples=²|samples must be
max=|max must be
max=0|max must be
max=nan|max must be
max=inf|max must be
max=1e3|max must be
stopped=|stopped must be
stopped=none|stopped must be
stopped=-1|stopped must be
runaway=|runaway must name
value=11|is for value=11
value=nan|is for value=nan
value=(12)|is for value=
margin=1|margin must be
margin=0.5|margin must be
margin=0|margin must be
margin=inf|margin must be
date=2026-12-13|date must be
date=2026-02-30|date must be
date=yesterday|value, date, host and margin
value=|value, date, host and margin
value=0|is for value=0
value=-12|is for value=-12
value=1.2e1|is for value=1.2e1
value=inf|is for value=inf
value=abc|is for value=abc
margin=|value, date, host and margin
margin=-3|margin must be
margin=abc|margin must be
margin=nan|margin must be
margin=3e0|margin must be
samples=abc|samples must be
samples=1e3|samples must be
max=-1|max must be
max=abc|max must be
max=1,5|max must be
stopped=0.5|stopped must be
stopped=1e0|stopped must be
stopped=abc|stopped must be
stopped=²|stopped must be
stopped=+0|stopped must be
CASES
  # A field given twice is ambiguous evidence, whichever value comes first.
  shell_limit "$repo" '# measured: value=12 date=2026-12-12 host=h margin=3 samples=76 max=3 stopped=0 stopped=75 runaway=stalled-read' 'JOB_TIMEOUT=12'
  lint "$repo"
  expect_measure_message "a note that repeats stopped" "repeats stopped"
  shell_limit "$repo" '# measured: value=12 date=2026-12-12 host=h margin=3 samples=76 max=3 max=0.5 stopped=0 runaway=stalled-read' 'JOB_TIMEOUT=12'
  lint "$repo"
  expect_measure_message "a note that repeats max" "repeats max"
  # Accepted edges: the fewest allowed samples, and the older notes' margin suffix.
  shell_limit "$repo" "$(note 12 samples=5 margin=3x)" 'JOB_TIMEOUT=12'
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "five samples and a 3x margin must pass: $OUT"
  # Exact arithmetic at the boundary.
  shell_limit "$repo" "$(note 0.3 max=0.1)" 'JOB_TIMEOUT=0.3'
  python3 - "$repo/bin/sample.py" "$(note 0.3 max=0.1)" <<'PY'
import sys
open(sys.argv[1], "w").write('#!/usr/bin/env python3\nimport os\n' + sys.argv[2] + '\nX = os.environ.get("FM_EDGE_TIMEOUT", "0.3")\n')
PY
  rm -f "$repo/bin/sample.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a limit exactly at margin x max must pass: $OUT"
  case "$OUT" in *"checked=1 "*) ;; *) fail "the fractional default must be judged: $OUT" ;; esac
  sed -i.bak -e 's/value=0.3/value=0.29/' -e 's/"0.3"/"0.29"/' "$repo/bin/sample.py" && rm -f "$repo/bin/sample.py.bak"
  lint "$repo"
  expect_measure_message "a limit just below margin x max" "progress detection"
  rm -f "$repo/bin/sample.py"
  git -C "$repo" checkout -q -- bin/sample.py
  shell_limit "$repo" "$(note 3 max=1.0000000000000000000000000000000000000001)" 'JOB_TIMEOUT=3'
  lint "$repo"
  expect_measure_message "a limit below its margin by less than default decimal precision" "progress detection"
  pass "incomplete, malformed, mismatched and unsupported measurements are refused with their reason, at exact boundaries"
}

test_decimal_constants_are_judged_like_any_other() {
  local repo
  repo=$(make_repo decimals)
  shell_limit "$repo" '' ''
  rm -f "$repo/bin/sample.sh"
  printf '#!/usr/bin/env python3\nCONNECT_TIMEOUT = 5.0\n' > "$repo/bin/sample.py"
  lint "$repo"
  expect_measure_message "an unmeasured decimal constant time limit" "it has no measurement"
  printf '#!/usr/bin/env python3\n%s\nCONNECT_TIMEOUT = 5.0\n' "$(note 5.0)" > "$repo/bin/sample.py"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a measured decimal constant must pass: $OUT"
  case "$OUT" in *"checked=1 "*) ;; *) fail "the decimal constant must be judged: $OUT" ;; esac
  printf '#!/usr/bin/env python3\nIDLE_FLOOR = 0.5\n' > "$repo/bin/sample.py"
  lint "$repo"
  expect_owner_message "a decimal non-time default"
  # An owner-ruled decimal value keeps its ruling against a measured change.
  repo=$(make_repo decimal-ruled)
  git -C "$repo" checkout -q main
  printf '#!/usr/bin/env python3\nCONNECT_TIMEOUT = 2.5\n' > "$repo/bin/sample.py"
  registry_with "$repo" bin/sample.py CONNECT_TIMEOUT 2.5 ''
  commit_all "$repo" "owner rules on 2.5"
  git -C "$repo" checkout -q -B topic
  printf '#!/usr/bin/env python3\n%s\nCONNECT_TIMEOUT = 5.0\n' "$(note 5.0)" > "$repo/bin/sample.py"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a measured change to an owner-ruled decimal must be refused: $OUT"
  case "$OUT" in *"differs from owner-ratified value '2.5'"*) ;; *) fail "missing the ruled decimal value: $OUT" ;; esac
  pass "decimal constants are judged: unmeasured refused, measured passed, other decimals and owner rulings kept"
}

test_limits_that_real_runs_reach_are_refused() {
  local repo
  repo=$(make_repo reached)
  # The recorded harm: 175 catch-up runs, 1 completed, 75 killed at 7200 s.
  shell_limit "$repo" "$(note 7200 max=7200 samples=76)" 'V=${FM_LANDING_LOOP_UPDATE_TIMEOUT:-7200}'
  lint "$repo"
  expect_measure_message "a limit real runs reach" "progress detection"
  shell_limit "$repo" "$(note 7200 max=1800 samples=76 stopped=75)" 'V=${FM_LANDING_LOOP_UPDATE_TIMEOUT:-7200}'
  lint "$repo"
  expect_measure_message "a limit measured from runs it cut off" "progress detection"
  shell_limit "$repo" "$(note 7200 max=1800 samples=76)" 'V=${FM_LANDING_LOOP_UPDATE_TIMEOUT:-7200}'
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "the same limit with real headroom and no cut-off runs must pass: $OUT"
  pass "a limit whose own evidence shows it stopping real work is refused and pointed to progress detection"
}

test_other_defaults_still_need_the_owner() {
  local repo name
  repo=$(make_repo others)
  for name in FM_X_RETRY_SECS FM_X_BACKOFF_SECS FM_X_MAX_INFLIGHT FM_X_MAX_FAIL_ROUNDS FM_X_INTERVAL_SECS \
    FM_X_COOLDOWN_SECS FM_PR_SIZE_CEILING FM_X_MAX_BYTES CLEANUP_LIMIT FM_TIMEOUT_CEILING_SECS \
    FM_TIMEOUT_FLOOR_SECS FM_MAX_TIMEOUT FM_TIMEOUT_BUDGET FM_RETRY_TIMEOUT FM_JOB_DURATION_SECS \
    REQUEST_TIMEOUT_RETRIES FM_TIMEOUT_ATTEMPTS FM_IN_FLIGHT_TIMEOUT FM_TIMEOUT_PARALLEL_WORKERS \
    FM_POLL_TIMEOUT_COUNT; do
    shell_limit "$repo" "$(note 12)" "$name=12"
    lint "$repo"
    expect_owner_message "$name with a measurement"
    case "$name:$OUT" in
      *_COOLDOWN_SECS:*"name it with TIMEOUT or DEADLINE"* | *_DURATION_SECS:*"name it with TIMEOUT or DEADLINE"*) ;;
      *_COOLDOWN_SECS:* | *_DURATION_SECS:*) fail "$name must say how to declare a time limit: $OUT" ;;
      *"name it with TIMEOUT or DEADLINE"*) fail "$name is not a duration-only name: $OUT" ;;
    esac
  done
  for name in FM_JOB_TIMEOUT_SECS FM_JOB_DEADLINE; do
    shell_limit "$repo" "$(note 12)" "$name=12"
    lint "$repo"
    [ "$RC" -eq 0 ] || fail "$name declares a time limit and must pass on its measurement: $OUT"
  done
  rm -f "$repo/bin/sample.sh"
  printf '%s\nci_timeout: 12\n' "$(note 12)" > "$repo/.no-mistakes.yaml"
  lint "$repo"
  expect_owner_message "a .no-mistakes.yaml knob with a measurement"
  pass "throttles, size caps, mixed names and unit-only names stay with the owner whatever they measured"
}

test_names_are_read_word_by_word_from_one_vocabulary() {
  local repo assignment
  repo=$(make_repo vocabulary)
  # A time unit is not a bound: MINUTES is read whole, never as MIN.
  shell_limit "$repo" "$(note 12)" "JOB_TIMEOUT_MINUTES=12"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a measured minutes-unit time limit must pass: $OUT"
  shell_limit "$repo" "" "JOB_TIMEOUT_MINUTES=12"
  lint "$repo"
  expect_measure_message "an unmeasured minutes-unit time limit" "it has no measurement"
  # A MIN bound and an owner-only word in every spelling stay with the owner.
  for assignment in 'JOB_TIMEOUT_MIN=12' 'SEND_RETRIES=${FM_AGY_REWAKE_SEND_RETRIES:-3}' \
    'FM_BEARINGS_IN_FLIGHT=${FM_BEARINGS_IN_FLIGHT:-20}' 'LOCK_TRIES=3' 'HTTP_WORKERS=4' \
    'V=${FM_TOOL_DOWNLOAD_ATTEMPTS:-3}'; do
    shell_limit "$repo" "$(note 12)" "$assignment"
    lint "$repo"
    expect_owner_message "$assignment with a measurement"
    shell_limit "$repo" "" "$assignment"
    lint "$repo"
    expect_owner_message "$assignment without a measurement"
  done
  # The head declares the number: a time limit's name ends in TIMEOUT or DEADLINE,
  # a unit or DEFAULT may follow, and a word before the head names what is bounded.
  for assignment in 'HTTP_CONNECT_TIMEOUT=12' 'FM_MINING_TIMEOUT=12' 'JOB_TIMEOUT_MINS=12' 'READ_TIMEOUT_MS=12' \
    'FM_X_TIMEOUT_SECS_DEFAULT=12' 'FM_X_DEADLINE_HOURS=12' 'HTTP_TIMEOUT_MICROSECONDS=12' 'HTTP_TIMEOUT_NS=12' \
    'FM_X_DEADLINE_WEEKS=12'; do
    shell_limit "$repo" "$(note 12)" "$assignment"
    lint "$repo"
    [ "$RC" -eq 0 ] || fail "$assignment declares a time limit and must pass measured: $OUT"
  done
  for assignment in 'FM_MINING_TIMEOUT=12' 'HTTP_TIMEOUT_MICROSECONDS=12'; do
    shell_limit "$repo" "" "$assignment"
    lint "$repo"
    expect_measure_message "an unmeasured $assignment" "it has no measurement"
  done
  # Qualifier words keep a TIMEOUT name with the owner, as owner words do.
  for assignment in 'FM_POLL_TIMEOUT=12' 'WORKER_TIMEOUT=12' 'FM_GRACE_TIMEOUT_SECS=12'; do
    shell_limit "$repo" "$(note 12)" "$assignment"
    lint "$repo"
    expect_owner_message "$assignment with a measurement"
  done
  # Any other last word, listed or not, means something else, and the refusal says how
  # to declare a time limit; a plural owner word before the head stays with the owner.
  for assignment in 'HTTP_TIMEOUT_CONNECT=12' 'HTTP_TIMEOUT_RECONNECTS=3' 'REQUEST_TIMEOUT_BACKOFFS=3' \
    'BACKOFFS_TIMEOUT=3' 'SEND_BACKOFFS=3'; do
    shell_limit "$repo" "$(note "${assignment#*=}")" "$assignment"
    lint "$repo"
    expect_owner_message "$assignment with a measurement"
    case "$assignment:$OUT" in
      *TIMEOUT_CONNECT=*:*"end its name in TIMEOUT or DEADLINE"* | *TIMEOUT_RECONNECTS=*:*"end its name in TIMEOUT or DEADLINE"*) ;;
      *TIMEOUT_CONNECT=*:* | *TIMEOUT_RECONNECTS=*:*) fail "$assignment must say how to declare a time limit: $OUT" ;;
    esac
    shell_limit "$repo" "" "$assignment"
    lint "$repo"
    expect_owner_message "$assignment without a measurement"
  done
  # A qualifier word alone names no default; next to TIMEOUT it keeps the name with the owner.
  shell_limit "$repo" "" "SLOT_DEFAULT=3"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a name with only a qualifier word is not a default: $OUT"
  case "$OUT" in *"checked=0 "*) ;; *) fail "SLOT_DEFAULT must not be judged: $OUT" ;; esac
  shell_limit "$repo" "$(note 12)" "FM_TIMEOUT_SLOT=12"
  lint "$repo"
  expect_owner_message "FM_TIMEOUT_SLOT with a measurement"
  pass "only a TIMEOUT or DEADLINE head declares a time limit: CONNECT_TIMEOUT, MINING_TIMEOUT and every listed unit (MINS, MS, MICROSECONDS, NS, WEEKS) pass, any other last word, MIN, qualifier and plural owner words stay with the owner"
}

test_a_note_belongs_to_its_own_declaration() {
  local repo dir
  repo=$(make_repo attribution)
  # A note on the line above counts only when that line is a standalone comment.
  printf '#!/usr/bin/env bash\nHTTP_CONNECT_TIMEOUT=5  %s\nHTTP_READ_TIMEOUT=5\n' "$(note 5)" >"$repo/bin/limit.sh"
  lint "$repo"
  expect_measure_message "a limit below another declaration's inline note" "it has no measurement"
  printf 'HTTP_CONNECT_TIMEOUT = 5  %s\nHTTP_READ_TIMEOUT = 5\n' "$(note 5)" >"$repo/bin/limit.py"
  rm -f "$repo/bin/limit.sh"
  lint "$repo"
  expect_measure_message "a Python limit below another declaration's inline note" "it has no measurement"
  rm -f "$repo/bin/limit.py"
  printf '#!/usr/bin/env bash\nrun() {\n    %s\n    HTTP_READ_TIMEOUT=5\n}\n' "$(note 5)" >"$repo/bin/limit.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "an indented standalone note on the line above must count: $OUT"
  rm -f "$repo/bin/limit.sh"
  # A workflow step's inline note does not carry to the next job's limit.
  dir="$repo/.github/workflows"
  mkdir -p "$dir"
  printf 'on: push\njobs:\n  a:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo a\n        timeout-minutes: 5  %s\n  b:\n    runs-on: ubuntu-latest\n    timeout-minutes: 5\n    steps:\n      - run: echo b\n' "$(note 5)" >"$dir/w.yml"
  lint "$repo"
  expect_measure_message "a workflow job below another context's note" "it has no measurement"
  printf 'on: push\njobs:\n  b:\n    runs-on: ubuntu-latest\n    %s\n    timeout-minutes: 5\n    steps:\n      - run: echo b\n' "$(note 5)" >"$dir/w.yml"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a standalone note above a workflow timeout must count: $OUT"
  pass "a note on the line above counts only as a standalone comment, never from another declaration or workflow context"
}

test_every_sensitive_word_of_the_old_list_is_still_judged() {
  local repo word name
  repo=$(make_repo kept)
  # origin/main's SENSITIVE_NAME words: each alone, and each owner word in its plural.
  for word in MAX MIN LIMIT CAP CEILING TIMEOUT RETRY BACKOFF INTERVAL SLOTS ROUNDS BUDGET CONCURRENCY INFLIGHT \
    TTL DEADLINE SECS SECONDS MINUTES FLOOR THRESHOLD PROTECTED \
    MAXES LIMITS CAPS CEILINGS RETRIES BACKOFFS INTERVALS BUDGETS FLOORS THRESHOLDS; do
    name="FM_X_$word"
    shell_limit "$repo" "$(note 3)" "$name=3"
    lint "$repo"
    case "$word" in
      TIMEOUT | DEADLINE) [ "$RC" -eq 0 ] || fail "$name declares a time limit and must pass measured: $OUT" ;;
      SECS | SECONDS | MINUTES)
        expect_owner_message "$name"
        case "$OUT" in *"name it with TIMEOUT or DEADLINE"*) ;; *) fail "$name must say how to declare a time limit: $OUT" ;; esac ;;
      *) expect_owner_message "$name" ;;
    esac
    case "$OUT" in *"checked=0 "*) fail "$name must be judged: $OUT" ;; esac
  done
  for name in HTTP_WORKERS FM_SEND_RETRIES FM_X_ATTEMPTS LOCK_TRIES FM_BEARINGS_IN_FLIGHT; do
    shell_limit "$repo" "$(note 3)" "$name=3"
    lint "$repo"
    expect_owner_message "standalone $name"
  done
  # Names whose only listed word is a qualifier are not judged, as on origin/main, with or without a note.
  for name in WORKER_LOCK_HELD SLOT_DEFAULT FM_JEV_ATTEMPT_CAPTURE FM_JOB_COOLDOWN FM_CACHE_SIZE FM_X_AGE FM_X_COUNT; do
    for with_note in "" "$(note 3)"; do
      shell_limit "$repo" "$with_note" "$name=3"
      lint "$repo"
      [ "$RC" -eq 0 ] || fail "$name is not judged, as on origin/main: $OUT"
      case "$OUT" in *"checked=0 "*) ;; *) fail "$name must not be judged: $OUT" ;; esac
    done
  done
  for name in FM_X_COOLDOWN_SECS FM_X_AGE_SECS; do
    shell_limit "$repo" "$(note 3)" "$name=3"
    lint "$repo"
    expect_owner_message "$name, judged through its unit"
  done
  pass "every word origin/main judged is still judged, alone and in its plural, and standalone retry, slot and in-flight counts stay with the owner"
}

registry_with() {  # <repo> [file name value context]...
  python3 - "$@" <<'PY'
import json, sys
repo, rest = sys.argv[1], sys.argv[2:]
rows = [dict(id="r%d" % i, file=rest[i], name=rest[i+1], value=rest[i+2], provenance="owner-approved",
             owner_quote="owner words for " + rest[i+2], owner_date="2026-12-06",
             **({"context": rest[i+3]} if rest[i+3] else {})) for i in range(0, len(rest), 4)]
json.dump(dict(schema_version=1, system="fixture", defaults=rows), open(repo + "/docs/defaults/registry.json", "w"), indent=1)
PY
}

test_renaming_a_ruled_limit_keeps_the_owners_route() {
  local repo
  repo=$(make_repo renamed)
  git -C "$repo" checkout -q main
  shell_limit "$repo" '' 'HTTP_CONNECT_TIMEOUT=5'
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT 5 ''
  commit_all "$repo" "owner rules on 5"
  git -C "$repo" checkout -q -B topic
  # Renamed with a new measured value, keeping and then deleting the old entry.
  shell_limit "$repo" "$(note 10)" 'HTTP_CONNECT_TIMEOUT_SECS=10'
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a renamed ruled limit must not pass on a measurement: $OUT"
  case "$OUT" in *"removes the owner-ruled limit HTTP_CONNECT_TIMEOUT in bin/sample.sh"*) ;; *) fail "missing the replacement reason: $OUT" ;; esac
  registry_with "$repo"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a renamed ruled limit with its entry deleted must not pass on a measurement: $OUT"
  case "$OUT" in *"removes the owner-ruled limit HTTP_CONNECT_TIMEOUT in bin/sample.sh"*) ;; *) fail "missing the replacement reason: $OUT" ;; esac
  # The owner's own routes still pass the replacement: an exact entry, or an unexpired exception.
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT_SECS 10 ''
  shell_limit "$repo" '' 'HTTP_CONNECT_TIMEOUT_SECS=10'
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a replacement with the owner's exact entry must pass: $OUT"
  registry_with "$repo"
  shell_limit "$repo" "$(note 10)" 'HTTP_CONNECT_TIMEOUT_SECS=10  # defaults-lint: allow reason=probe expires=2026-12-31 approved-by=charles'
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a replacement under an unexpired exception must pass: $OUT"
  # Controls: a new limit beside the kept ruled one, and one in another file, pass on a measurement.
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT 5 ''
  printf '#!/usr/bin/env bash\nHTTP_CONNECT_TIMEOUT=5\n%s\nHTTP_READ_TIMEOUT=10\n' "$(note 10)" >"$repo/bin/sample.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a new measured limit beside the kept ruled one must pass: $OUT"
  shell_limit "$repo" '' 'HTTP_CONNECT_TIMEOUT=5'
  printf '#!/usr/bin/env bash\n%s\nOTHER_TIMEOUT=10\n' "$(note 10)" >"$repo/bin/other.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a new measured limit in another file must pass when no ruled limit is removed: $OUT"
  # Moved to another file in the same change, keeping and then deleting the old entry.
  printf '#!/usr/bin/env bash\necho no limit here\n' >"$repo/bin/sample.sh"
  printf '#!/usr/bin/env bash\n%s\nHTTP_CONNECT_TIMEOUT_SECS=10\n' "$(note 10)" >"$repo/bin/other.sh"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a ruled limit moved to another file must not pass on a measurement: $OUT"
  case "$OUT" in *"removes the owner-ruled limit HTTP_CONNECT_TIMEOUT in bin/sample.sh"*) ;; *) fail "missing the cross-file reason: $OUT" ;; esac
  registry_with "$repo"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a ruled limit moved to another file with its entry deleted must not pass: $OUT"
  case "$OUT" in *"removes the owner-ruled limit HTTP_CONNECT_TIMEOUT in bin/sample.sh"*) ;; *) fail "missing the cross-file reason: $OUT" ;; esac
  rm -f "$repo/bin/other.sh"
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT 5 ''
  # The whole file renamed, the ruled line inside it unchanged, beside a new measured limit.
  shell_limit "$repo" '' 'HTTP_CONNECT_TIMEOUT=5'
  git -C "$repo" mv bin/sample.sh bin/renamed.sh
  printf '#!/usr/bin/env bash\n\nHTTP_CONNECT_TIMEOUT=5\n%s\nHTTP_READ_TIMEOUT=10\n' "$(note 10)" >"$repo/bin/renamed.sh"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a renamed file that carried a ruled limit must keep the change's new limits with the owner: $OUT"
  case "$OUT" in *"removes the owner-ruled limit HTTP_CONNECT_TIMEOUT in bin/sample.sh"*) ;; *) fail "missing the file-rename reason: $OUT" ;; esac
  git -C "$repo" mv bin/renamed.sh bin/sample.sh
  shell_limit "$repo" '' 'HTTP_CONNECT_TIMEOUT=5'
  # A workflow job renamed with its ruled timeout keeps the owner's route.
  repo=$(make_repo renamed-job)
  git -C "$repo" checkout -q main
  printf 'on: push\njobs:\n  build:\n    runs-on: ubuntu-latest\n    timeout-minutes: 30\n    steps:\n      - run: echo b\n' >"$repo/.github/workflows/w.yml"
  registry_with "$repo" .github/workflows/w.yml timeout-minutes 30 jobs.build
  commit_all "$repo" "owner rules on the build job"
  git -C "$repo" checkout -q -B topic
  printf 'on: push\njobs:\n  compile:\n    runs-on: ubuntu-latest\n    %s\n    timeout-minutes: 45\n    steps:\n      - run: echo b\n' "$(note 45)" >"$repo/.github/workflows/w.yml"
  registry_with "$repo"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a renamed ruled job must not pass on a measurement: $OUT"
  case "$OUT" in *"removes the owner-ruled limit timeout-minutes in .github/workflows/w.yml"*) ;; *) fail "missing the replacement reason for the job: $OUT" ;; esac
  # One of two declarations of a ruled name renamed, or a decoy copy kept beside the rename.
  repo=$(make_repo renamed-branch)
  git -C "$repo" checkout -q main
  printf '#!/usr/bin/env bash\nif [ "$(uname)" = Darwin ]; then\n  HTTP_CONNECT_TIMEOUT=5\nelse\n  HTTP_CONNECT_TIMEOUT=5\nfi\n' >"$repo/bin/sample.sh"
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT 5 ''
  commit_all "$repo" "owner rules on 5 in both branches"
  git -C "$repo" checkout -q -B topic
  printf '#!/usr/bin/env bash\nif [ "$(uname)" = Darwin ]; then\n  HTTP_CONNECT_TIMEOUT=5\nelse\n  %s\n  HTTP_CONNECT_TIMEOUT_SECS=10\nfi\n' "$(note 10)" >"$repo/bin/sample.sh"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "renaming one branch's ruled limit must not pass on a measurement: $OUT"
  case "$OUT" in *"removes the owner-ruled limit HTTP_CONNECT_TIMEOUT in bin/sample.sh"*) ;; *) fail "missing the branch reason: $OUT" ;; esac
  registry_with "$repo"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "renaming one branch's ruled limit with the entry deleted must not pass: $OUT"
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT 5 ''
  printf '#!/usr/bin/env bash\nif [ "$(uname)" = Darwin ]; then\n  HTTP_CONNECT_TIMEOUT=5\nelse\n  HTTP_CONNECT_TIMEOUT=5\nfi\n%s\nHTTP_READ_TIMEOUT=10\n' "$(note 10)" >"$repo/bin/sample.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a new measured limit beside both kept declarations must pass: $OUT"
  # One of two ruled step timeouts deleted, its place still declared by the other, beside a new measured job limit.
  repo=$(make_repo deleted-step)
  git -C "$repo" checkout -q main
  printf 'on: push\njobs:\n  build:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo a\n        timeout-minutes: 10\n      - run: echo b\n        timeout-minutes: 10\n' >"$repo/.github/workflows/w.yml"
  registry_with "$repo" .github/workflows/w.yml timeout-minutes 10 jobs.build.steps
  commit_all "$repo" "owner rules on the build steps"
  git -C "$repo" checkout -q -B topic
  printf 'on: push\njobs:\n  build:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo a\n        timeout-minutes: 10\n      - run: echo b\n  other:\n    runs-on: ubuntu-latest\n    %s\n    timeout-minutes: 20\n    steps:\n      - run: echo c\n' "$(note 20)" >"$repo/.github/workflows/w.yml"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "deleting one ruled step timeout must keep the change's new limits with the owner: $OUT"
  case "$OUT" in *"removes the owner-ruled limit timeout-minutes in .github/workflows/w.yml"*) ;; *) fail "missing the deleted-step reason: $OUT" ;; esac
  # A ruled limit named with LIMIT, not a time word, deleted and aliased to a new measured timeout.
  repo=$(make_repo ruled-limit-word)
  git -C "$repo" checkout -q main
  shell_limit "$repo" '' 'NO_PROGRESS_LIMIT=900'
  registry_with "$repo" bin/sample.sh NO_PROGRESS_LIMIT 900 ''
  commit_all "$repo" "owner rules on 900"
  git -C "$repo" checkout -q -B topic
  printf '#!/usr/bin/env bash\n%s\nJOB_TIMEOUT=1800\nNO_PROGRESS_LIMIT=$JOB_TIMEOUT\n' "$(note 1800)" >"$repo/bin/sample.sh"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a ruled LIMIT replaced by a measured timeout must not pass on the measurement: $OUT"
  case "$OUT" in *"removes the owner-ruled limit NO_PROGRESS_LIMIT in bin/sample.sh"*) ;; *) fail "missing the LIMIT replacement reason: $OUT" ;; esac
  registry_with "$repo"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a ruled LIMIT replaced with its entry deleted must not pass: $OUT"
  registry_with "$repo" bin/sample.sh NO_PROGRESS_LIMIT 900 ''
  printf '#!/usr/bin/env bash\nNO_PROGRESS_LIMIT=900\n%s\nJOB_TIMEOUT=1800\n' "$(note 1800)" >"$repo/bin/sample.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a new measured timeout beside the unchanged ruled LIMIT must pass: $OUT"
  # A ruled back-off edited in place with the owner's new entry keeps its count: an independent
  # measured timeout in the same change passes. Removing the ruled back-off closes the route.
  repo=$(make_repo ruled-backoff)
  git -C "$repo" checkout -q main
  shell_limit "$repo" '' 'RETRY_BACKOFF=5'
  registry_with "$repo" bin/sample.sh RETRY_BACKOFF 5 ''
  commit_all "$repo" "owner rules on a back-off of 5"
  git -C "$repo" checkout -q -B topic
  registry_with "$repo" bin/sample.sh RETRY_BACKOFF 8 ''
  printf '#!/usr/bin/env bash\nRETRY_BACKOFF=8\n%s\nJOB_TIMEOUT=1800\n' "$(note 1800)" >"$repo/bin/sample.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a ruled back-off edited in place under a new ruling must not hold a measured timeout: $OUT"
  printf '#!/usr/bin/env bash\n%s\nJOB_TIMEOUT=1800\n' "$(note 1800)" >"$repo/bin/sample.sh"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "removing a ruled back-off must close the measured route in that change: $OUT"
  case "$OUT" in *"removes the owner-ruled limit RETRY_BACKOFF in bin/sample.sh"*"in a change that removes no ruled limit"*) ;; *) fail "missing the removal reason and the split remedy: $OUT" ;; esac
  # The accepted boundary: a new measured limit beside an unchanged ruled line passes, however
  # it was written, since the snapshot cannot tell it from a rename that left a copy.
  repo=$(make_repo kept-line)
  git -C "$repo" checkout -q main
  shell_limit "$repo" '' 'HTTP_CONNECT_TIMEOUT=5'
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT 5 ''
  commit_all "$repo" "owner rules on 5"
  git -C "$repo" checkout -q -B topic
  printf '#!/usr/bin/env bash\n%s\nHTTP_CONNECT_TIMEOUT_SECS=10\nHTTP_CONNECT_TIMEOUT=5\n' "$(note 10)" >"$repo/bin/sample.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a new measured limit beside an unchanged ruled line must pass: $OUT"
  # A ruled job renamed with its timeout line unchanged loses its place, so the change's new limits go to the owner.
  repo=$(make_repo renamed-job-kept-line)
  git -C "$repo" checkout -q main
  printf 'on: push\njobs:\n  build:\n    runs-on: ubuntu-latest\n    timeout-minutes: 30\n    steps:\n      - run: echo b\n' >"$repo/.github/workflows/w.yml"
  registry_with "$repo" .github/workflows/w.yml timeout-minutes 30 jobs.build
  commit_all "$repo" "owner rules on the build job"
  git -C "$repo" checkout -q -B topic
  printf 'on: push\njobs:\n  compile:\n    runs-on: ubuntu-latest\n    timeout-minutes: 30\n    steps:\n      - run: echo b\n        %s\n        timeout-minutes: 45\n' "$(note 45)" >"$repo/.github/workflows/w.yml"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a renamed ruled job must keep the change's new limits with the owner: $OUT"
  case "$OUT" in *"removes the owner-ruled limit timeout-minutes in .github/workflows/w.yml"*) ;; *) fail "missing the moved-place reason: $OUT" ;; esac
  printf 'on: push\njobs:\n  build:\n    runs-on: ubuntu-latest\n    timeout-minutes: 30\n    steps:\n      - run: echo b\n        %s\n        timeout-minutes: 45\n' "$(note 45)" >"$repo/.github/workflows/w.yml"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a new measured step limit beside the kept ruled job must pass: $OUT"
  # A ruled file that exists but cannot be read refuses the measured route; an absent one counts zero.
  repo=$(make_repo unreadable-ruled)
  git -C "$repo" checkout -q main
  shell_limit "$repo" '' 'HTTP_CONNECT_TIMEOUT=5'
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT 5 '' bin/missing.sh OLD_TIMEOUT 5 ''
  commit_all "$repo" "owner rules on 5, and on a file the base lacks"
  git -C "$repo" checkout -q -B topic
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT 5 ''
  printf '#!/usr/bin/env bash\n%s\nOTHER_TIMEOUT=10\n' "$(note 10)" >"$repo/bin/other.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a ruled file the base lacks counts zero and must not hold a new measured limit: $OUT"
  local blob
  blob=$(git -C "$repo" rev-parse main:bin/sample.sh)
  rm -f "$repo/.git/objects/${blob:0:2}/${blob:2}"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "an unreadable ruled base file must refuse the measured route: $OUT"
  case "$OUT" in *"cannot count the owner's ruled defaults"*"bin/sample.sh at main"*) ;; *) fail "missing the unreadable-base reason: $OUT" ;; esac
  repo=$(make_repo unreadable-current)
  git -C "$repo" checkout -q main
  shell_limit "$repo" '' 'HTTP_CONNECT_TIMEOUT=5'
  registry_with "$repo" bin/sample.sh HTTP_CONNECT_TIMEOUT 5 ''
  commit_all "$repo" "owner rules on 5"
  git -C "$repo" checkout -q -B topic
  rm -f "$repo/bin/sample.sh"
  mkdir "$repo/bin/sample.sh"
  printf '#!/usr/bin/env bash\n%s\nOTHER_TIMEOUT=10\n' "$(note 10)" >"$repo/bin/other.sh"
  lint "$repo"
  [ "$RC" -ne 0 ] || fail "an unreadable current ruled file must refuse the measured route: $OUT"
  case "$OUT" in *"cannot count the owner's ruled defaults"*"bin/sample.sh"*) ;; *) fail "missing the unreadable-current reason: $OUT" ;; esac
  # A ruling whose limit the base already lacks is not removed by this change.
  repo=$(make_repo stale-ruling)
  git -C "$repo" checkout -q main
  shell_limit "$repo" '' 'echo none'
  registry_with "$repo" bin/sample.sh OLD_TIMEOUT 5 ''
  commit_all "$repo" "a ruling whose limit is already gone"
  git -C "$repo" checkout -q -B topic
  shell_limit "$repo" "$(note 10)" 'NEW_TIMEOUT=10'
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a ruling the base already lacks must not hold a new measured limit: $OUT"
  pass "a change that deletes a ruled line (renamed, moved to another file, one of two copies) or a ruled job's place keeps the measured route closed; a new limit beside an unchanged ruled line passes"
}

test_new_files_are_judged_untracked_or_staged() {
  local repo
  repo=$(make_repo new-files)
  printf '#!/usr/bin/env bash\nFM_X_TIMEOUT=5\n' >"$repo/bin/fresh.sh"
  lint "$repo"
  expect_measure_message "an untracked new file's unmeasured limit" "it has no measurement"
  git -C "$repo" add bin/fresh.sh
  lint "$repo"
  expect_measure_message "a staged new file's unmeasured limit" "it has no measurement"
  printf '#!/usr/bin/env bash\n%s\nFM_X_TIMEOUT=5\n' "$(note 5)" >"$repo/bin/fresh.sh"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a staged new file's measured limit must pass: $OUT"
  git -C "$repo" reset -q -- bin/fresh.sh
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "an untracked new file's measured limit must pass: $OUT"
  case "$OUT" in *"checked=0 "*) fail "the untracked file must be judged: $OUT" ;; esac
  # A tracked file with staged and unstaged changes is read as one working-tree snapshot.
  rm -f "$repo/bin/fresh.sh"
  shell_limit "$repo" "$(note 5)" 'FM_X_TIMEOUT=5'
  git -C "$repo" add bin/sample.sh
  shell_limit "$repo" "$(note 7)" 'FM_X_TIMEOUT=7'
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "an unstaged value with its unstaged note must pass: $OUT"
  shell_limit "$repo" "" 'FM_X_TIMEOUT=7'
  lint "$repo"
  expect_measure_message "an unstaged value whose note is only staged" "it has no measurement"
  git -C "$repo" reset -q -- bin/sample.sh
  pass "a new file's limits are judged whether it is untracked or staged, and staged and unstaged edits are one snapshot"
}

test_a_measurement_never_replaces_the_owners_ruling() {
  local repo
  repo=$(make_repo ruled)
  git -C "$repo" checkout -q main
  shell_limit "$repo" '' 'JOB_TIMEOUT=10'
  registry_with "$repo" bin/sample.sh JOB_TIMEOUT 10 ''
  commit_all "$repo" "owner rules on 10"
  git -C "$repo" checkout -q -B topic
  shell_limit "$repo" "$(note 20)" 'JOB_TIMEOUT=20'
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a measurement must not replace a ruled value: $OUT"
  case "$OUT" in *"differs from owner-ratified value '10'"*) ;; *) fail "missing the ruled value: $OUT" ;; esac
  registry_with "$repo"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "deleting the ruling in the same diff must not open the measured route: $OUT"
  case "$OUT" in *"the owner ruled on this limit"*) ;; *) fail "missing the deleted-ruling reason: $OUT" ;; esac
  # The owner's own route is unchanged, with or without a note.
  registry_with "$repo" bin/sample.sh JOB_TIMEOUT 20 ''
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a new owner entry beside a note must pass: $OUT"
  shell_limit "$repo" '' 'JOB_TIMEOUT=20'
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a new owner entry without a note must pass: $OUT"

  # Precedence: an owner entry or exception outranks disqualifying evidence.
  repo=$(make_repo precedence)
  local spec
  for spec in 'stopped=75' 'max=12'; do
    shell_limit "$repo" "$(note 12 "$spec")" 'JOB_TIMEOUT=12'
    registry_with "$repo" bin/sample.sh JOB_TIMEOUT 12 ''
    lint "$repo"
    [ "$RC" -eq 0 ] || fail "an exact owner entry must outrank $spec: $OUT"
    registry_with "$repo"
    lint "$repo"
    expect_measure_message "$spec without the owner entry" "progress detection"
    shell_limit "$repo" "$(note 12 "$spec")" 'JOB_TIMEOUT=12  # defaults-lint: allow reason=probe expires=2026-12-31 approved-by=charles'
    lint "$repo"
    [ "$RC" -eq 0 ] || fail "an unexpired exception must outrank $spec: $OUT"
  done
  shell_limit "$repo" "$(note 12)" 'JOB_TIMEOUT=12  # defaults-lint: allow reason=probe expires=2026-12-01 approved-by=charles'
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a measurement must not rescue an expired exception: $OUT"
  case "$OUT" in *"expired on 2026-12-01"*) ;; *) fail "missing the expiry reason: $OUT" ;; esac
  # A ruling added only in the working tree, for another value, also keeps the measured route closed.
  repo=$(make_repo worktree-ruling)
  shell_limit "$repo" "$(note 20)" 'JOB_TIMEOUT=20'
  registry_with "$repo" bin/sample.sh JOB_TIMEOUT 10 ''
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a working-tree ruling for another value must refuse a measured value: $OUT"
  case "$OUT" in *"differs from owner-ratified value '10'"*) ;; *) fail "missing the working-tree ruling reason: $OUT" ;; esac
  registry_with "$repo" bin/sample.sh JOB_TIMEOUT 20 ''
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a working-tree ruling for the same value must pass: $OUT"
  pass "a measurement never replaces or outranks the owner's ruling, even when the diff deletes it"
}

test_one_workflow_jobs_ruling_does_not_cover_another() {
  local repo
  repo=$(make_repo contexts)
  git -C "$repo" checkout -q main
  printf 'jobs:\n  ruled:\n    timeout-minutes: 120\n' > "$repo/.github/workflows/ci.yml"
  registry_with "$repo" .github/workflows/ci.yml timeout-minutes 120 jobs.ruled
  commit_all "$repo" "owner rules on one job"
  git -C "$repo" checkout -q -B topic
  printf 'jobs:\n  ruled:\n    timeout-minutes: 120\n  other:\n    %s\n    timeout-minutes: 60\n' "$(note 60)" > "$repo/.github/workflows/ci.yml"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a job the owner has not ruled on must pass on its measurement: $OUT"
  printf 'jobs:\n  ruled:\n    %s\n    timeout-minutes: 60\n' "$(note 60)" > "$repo/.github/workflows/ci.yml"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "the ruled job must keep its ruled value: $OUT"
  registry_with "$repo"
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "the ruled job must keep its value after its entry is deleted: $OUT"
  case "$OUT" in *"the owner ruled on this limit"*) ;; *) fail "missing the deleted scoped ruling: $OUT" ;; esac
  pass "a workflow job's ruling binds that job only, at the base ref too"
}

test_unreadable_evidence_or_rulings_refuse() {
  local repo copy real_git
  repo=$(make_repo unreadable)
  shell_limit "$repo" "$(note 12)" 'JOB_TIMEOUT=12'
  # fm-duration.py beside the lint is absent, then broken.
  copy="$TMP/lint-copy"
  mkdir -p "$copy"
  cp "${LINT_UNDER_TEST:-$LINT}" "$copy/fm-defaults-lint.py"
  LINT_UNDER_TEST="$copy/fm-defaults-lint.py" lint "$repo"
  expect_measure_message "a measurement without its checker" "cannot check the measurement"
  printf 'raise RuntimeError("broken")\n' > "$copy/fm-duration.py"
  LINT_UNDER_TEST="$copy/fm-defaults-lint.py" lint "$repo"
  expect_measure_message "a measurement with a broken checker" "cannot check the measurement"
  shell_limit "$repo" '' 'FM_X_MAX_INFLIGHT=1'
  LINT_UNDER_TEST="$copy/fm-defaults-lint.py" lint "$repo"
  expect_owner_message "a throttle with a broken checker"

  # A failing Git read of the base ruling.
  shell_limit "$repo" "$(note 12)" 'JOB_TIMEOUT=12'
  real_git=$(command -v git)
  mkdir -p "$TMP/failing-git"
  printf '#!/usr/bin/env bash\ncase " $* " in *" ls-tree "*) echo "fatal: fixture" >&2; exit 128 ;; esac\nexec %q "$@"\n' "$real_git" > "$TMP/failing-git/git"
  chmod +x "$TMP/failing-git/git"
  PATH="$TMP/failing-git:$PATH" lint "$repo"
  [ "$RC" -eq 1 ] || fail "an unreadable base ruling must refuse (rc=$RC): $OUT"
  case "$OUT" in *"cannot read the owner's rulings at the base"*) ;; *) fail "missing the unreadable-base reason: $OUT" ;; esac

  # A malformed registry at the base, repaired in the working tree.
  git -C "$repo" stash push -q --include-untracked
  git -C "$repo" checkout -q main
  printf '{"schema_version": 1, "defaults": {}}\n' > "$repo/docs/defaults/registry.json"
  commit_all "$repo" "malformed base registry"
  git -C "$repo" checkout -q -B topic
  registry_with "$repo"
  shell_limit "$repo" "$(note 12)" 'JOB_TIMEOUT=12'
  lint "$repo"
  [ "$RC" -eq 1 ] || fail "a malformed base registry must refuse (rc=$RC): $OUT"
  case "$OUT" in *"cannot read the owner's rulings at the base"*) ;; *) fail "missing the malformed-base reason: $OUT" ;; esac
  # The owner's routes come first and still pass with the base unreadable.
  registry_with "$repo" bin/sample.sh JOB_TIMEOUT 12 ''
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "an exact owner entry must pass with a malformed base registry: $OUT"
  registry_with "$repo"
  shell_limit "$repo" "$(note 12)" 'JOB_TIMEOUT=12  # defaults-lint: allow reason=probe expires=2026-12-31 approved-by=charles'
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "an unexpired exception must pass with a malformed base registry: $OUT"
  shell_limit "$repo" "$(note 12)" 'JOB_TIMEOUT=12'

  # A base that predates the registry holds no rulings.
  git -C "$repo" checkout -q -- docs/defaults/registry.json
  git -C "$repo" checkout -q main
  git -C "$repo" rm -q docs/defaults/registry.json
  commit_all "$repo" "base without a registry"
  git -C "$repo" checkout -q -B topic
  mkdir -p "$repo/docs/defaults"
  registry_with "$repo"
  lint "$repo"
  [ "$RC" -eq 0 ] || fail "a base without a registry has no rulings to protect: $OUT"
  pass "a measurement or base ruling that cannot be checked refuses, and an absent base registry does not"
}

test_head_option_is_gone() {
  local repo
  repo=$(make_repo head-option)
  lint "$repo" --head HEAD
  [ "$RC" -eq 2 ] || fail "--head must be refused as unknown (rc=$RC): $OUT"
  pass "--head, which judged a commit against the working tree's registry, is refused"
}

test_the_shared_pr_guard_uses_the_measurement() {
  local clone="$TMP/clone"
  git clone -q --no-local --depth 1 "file://$ROOT" "$clone" 2>/dev/null || git clone -q "$ROOT" "$clone"
  cp "$LINT" "$clone/bin/fm-defaults-lint.py"
  commit_all "$clone" "lint under test"
  printf '#!/usr/bin/env bash\nJOB_TIMEOUT=12\n' > "$clone/bin/fm-fixture-limit.sh"
  commit_all "$clone" "unmeasured"
  OUT=$(cd "$clone" && bash bin/fm-pr-guards.sh --base HEAD~1 2>&1) || true
  case "$OUT" in *"PR_GUARD defaults rc=1"*) ;; *) fail "the shared PR guard must refuse an unmeasured limit: $OUT" ;; esac
  printf '#!/usr/bin/env bash\n%s\nJOB_TIMEOUT=12\n' "$(note 12)" > "$clone/bin/fm-fixture-limit.sh"
  commit_all "$clone" "measured"
  OUT=$(cd "$clone" && bash bin/fm-pr-guards.sh --base HEAD~2 2>&1) || true
  case "$OUT" in *"PR_GUARD defaults rc=0"*) ;; *) fail "the shared PR guard must pass the measured limit: $OUT" ;; esac
  pass "bin/fm-pr-guards.sh refuses the unmeasured limit and passes the measured one"
}

fm_test_run_cases \
  test_unratified_defaults_fail_across_python_shell_yaml \
  test_ratified_default_passes_and_value_drift_or_agent_provenance_fails \
  test_inline_exception_honors_expiry \
  test_yaml_workflow_structural_context_prevents_swapping_timeouts \
  test_measured_time_limits_pass_without_the_owner \
  test_incomplete_or_false_measurements_are_refused \
  test_limits_that_real_runs_reach_are_refused \
  test_decimal_constants_are_judged_like_any_other \
  test_other_defaults_still_need_the_owner \
  test_names_are_read_word_by_word_from_one_vocabulary \
  test_every_sensitive_word_of_the_old_list_is_still_judged \
  test_a_note_belongs_to_its_own_declaration \
  test_renaming_a_ruled_limit_keeps_the_owners_route \
  test_new_files_are_judged_untracked_or_staged \
  test_a_measurement_never_replaces_the_owners_ruling \
  test_one_workflow_jobs_ruling_does_not_cover_another \
  test_unreadable_evidence_or_rulings_refuse \
  test_head_option_is_gone \
  test_the_shared_pr_guard_uses_the_measurement \
  -- "$@"
