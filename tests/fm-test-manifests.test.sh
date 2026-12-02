#!/usr/bin/env bash
# Contract tests for tests/manifest.json, bin/fm_test_scheduler.py coverage validation,
# and bin/fm-refresh-test-hints.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"
SCHEDULER="$ROOT/bin/fm_test_scheduler.py"
REFRESHER="$ROOT/bin/fm-refresh-test-hints.sh"

assert_present "$RUNNER" "bin/fm-test-run.sh is missing"
assert_present "$SCHEDULER" "bin/fm_test_scheduler.py is missing"
assert_present "$REFRESHER" "bin/fm-refresh-test-hints.sh is missing"
[ -x "$REFRESHER" ] || fail "bin/fm-refresh-test-hints.sh must be executable"

copy_manifest_repo() {
  local repo=$1 name
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$SCHEDULER" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" \
    "$ROOT/bin/fm-cpu-pass.py" "$ROOT/bin/fm_cpu_semaphore.py" "$ROOT/bin/fm_pipeline_admission.py" "$repo/bin/"
  cp "$ROOT/tests/manifest.json" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm-cpu-pass.sh"
  for name in "$ROOT"/tests/*.test.sh; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/${name##*/}"
  done
}

test_checked_out_manifest_passes_coverage() {
  local out
  out=$(FM_CPU_PASS_HELD=0 bash "$RUNNER" --check-coverage 2>&1) \
    || fail "the checked-out manifest must pass --check-coverage: $out"
  assert_contains "$out" "FM_TEST_COVERAGE ok" "coverage guard success marker for the checked-out manifest"
  pass "the checked-out manifest passes the coverage guard"
}

test_parallel_hint_contracts_fail_closed() {
  local tmp repo out first
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-parallel-contract.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  copy_manifest_repo "$repo"
  first=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --list --lane portable-parallel-1 | sed -n 1p)
  [ -n "$first" ] || fail "the portable-parallel-1 lane lists no member"

  # Single unhinted portable-parallel member must fail coverage.
  python3 - "$repo/tests/manifest.json" "$first" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
d = json.loads(p.read_text(encoding="utf-8"))
d["tests"][sys.argv[2]]["weight_ms"] = None
p.write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "a portable parallel member without a hint must fail --check-coverage: $out"
  fi
  assert_contains "$out" "have no portable-parallel hint" "unhinted refusal must explain why"

  # Removing all portable-parallel hints must fail coverage.
  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY'
import json, sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
for entry in d["tests"].values():
    if entry.get("proven_isolated"):
        entry["weight_ms"] = None
Path(sys.argv[2]).write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "portable parallel lanes with no hints must fail --check-coverage: $out"
  fi
  assert_contains "$out" "have no portable-parallel hint" "empty-parallel-hints refusal must explain why"

  # >5% imbalance between portable-parallel-1 and portable-parallel-2 must fail even under makespan budget.
  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" "$first" <<'PY'
import json, sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
for k, entry in d["tests"].items():
    if entry.get("portable_parallel_sublane") == 1:
        entry["weight_ms"] = 10000
    elif entry.get("portable_parallel_sublane") == 2:
        entry["weight_ms"] = 5000
Path(sys.argv[2]).write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "portable parallel lanes more than 5% apart must fail --check-coverage: $out"
  fi
  assert_contains "$out" "more than 5%" "imbalance refusal must explain why"

  pass "the coverage guard refuses unhinted or unbalanced portable parallel lanes"
}

test_manifest_validation_fails_closed() {
  local tmp repo out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-manifests.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  copy_manifest_repo "$repo"

  # Duplicate test key in JSON fails closed.
  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY'
import sys
from pathlib import Path
raw = Path(sys.argv[1]).read_text(encoding="utf-8")
needle = '"tests/fm-brief.test.sh": {'
dup = '"tests/fm-brief.test.sh": {"family": "pure-contract-unit", "weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": []},\n    ' + needle
assert needle in raw
Path(sys.argv[2]).write_text(raw.replace(needle, dup, 1), encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "duplicate JSON test entry must fail --check-coverage: $out"
  fi
  assert_contains "$out" "duplicate JSON key" "duplicate key refusal must explain why"

  # Non-Boolean proven_isolated ("false") fails closed on both coverage and listing/planning.
  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY'
import json, sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
d["tests"]["tests/fm-test-reap-orphans.test.sh"]["proven_isolated"] = "false"
Path(sys.argv[2]).write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "string proven_isolated='false' must fail --check-coverage: $out"
  fi
  assert_contains "$out" "proven_isolated must be a boolean" "non-boolean proven_isolated refusal must explain why"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --jobs 2 tests/fm-test-reap-orphans.test.sh 2>&1); then
    fail "string proven_isolated='false' must not authorize --jobs 2: $out"
  fi
  assert_contains "$out" "proven_isolated must be a boolean" "planning refusal must reject non-boolean proven_isolated"

  # Non-Boolean concurrent_safe ("false") fails closed.
  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY'
import json, sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
d["families"]["unclassified"]["concurrent_safe"] = "false"
Path(sys.argv[2]).write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --list-concurrent-safe-families 2>&1); then
    fail "string concurrent_safe='false' must fail --list-concurrent-safe-families: $out"
  fi
  assert_contains "$out" "concurrent_safe must be a boolean" "non-boolean concurrent_safe refusal must explain why"

  # Unknown family fails closed.
  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY'
import json, sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
d["tests"]["tests/fm-brief.test.sh"]["family"] = "bogus-family"
Path(sys.argv[2]).write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "unknown family must fail --check-coverage: $out"
  fi
  assert_contains "$out" "unknown family" "unknown family refusal must explain why"

  # Invalid path rule target fails closed (unknown family and non-test helper target).
  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY'
import json, sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
d["path_rules"].append({"glob": "bin/fm-x.sh", "action": "families", "targets": ["pure-contract-unt"]})
Path(sys.argv[2]).write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "path rule with unknown family target must fail --check-coverage: $out"
  fi
  assert_contains "$out" "invalid path rule" "unknown family path rule refusal must explain why"

  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY'
import json, sys
from pathlib import Path
d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
d["path_rules"].append({"glob": "bin/fm-x.sh", "action": "tests", "targets": ["lib.sh"]})
Path(sys.argv[2]).write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "path rule with non-test target must fail --check-coverage: $out"
  fi
  assert_contains "$out" "invalid path rule" "non-test path rule refusal must explain why"

  # Missing manifest.json fails closed.
  rm -f "$repo/tests/manifest.json"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "missing manifest.json must fail --check-coverage: $out"
  fi
  assert_contains "$out" "manifest not found" "missing manifest refusal must explain why"

  pass "tests/manifest.json fails closed on duplicate, non-Boolean, unknown-family, invalid-rule, and missing entries"
}

test_manifest_paths_and_changed_selection() {
  local tmp repo out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-manifest-paths.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  copy_manifest_repo "$repo"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"

  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  python3 - "$repo/tests/manifest.json" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
d = json.loads(p.read_text(encoding="utf-8"))
d["path_rules"].append({"glob": "bin/fm-custom-manifest.sh", "action": "tests", "targets": ["fm-brief.test.sh"]})
p.write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-custom-manifest.sh"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  printf '# tweak\n' >>"$repo/bin/fm-custom-manifest.sh"
  git -C "$repo" commit -q -am "touch custom script"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "custom path_rule selection failed"
  assert_contains "$out" "tests/fm-brief.test.sh" "custom path_rule must select mapped script"

  # Weight-only edit to a script with a moved-treehouse counterpart selects only that script.
  python3 - "$repo/tests/manifest.json" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
d = json.loads(p.read_text(encoding="utf-8"))
d["tests"]["tests/fm-spawn-pool-base-freshen.test.sh"]["weight_ms"] = 123456
p.write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  git -C "$repo" commit -q -am "weight-only edit"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "manifest weight-only --changed selection failed"
  assert_equals "tests/fm-spawn-pool-base-freshen.test.sh" "$out" \
    "weight-only manifest edit must select only the edited script and not its moved-treehouse counterpart"

  # Top-level path_rules change selects manifest and CI workflow suites.
  python3 - "$repo/tests/manifest.json" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
d = json.loads(p.read_text(encoding="utf-8"))
d["path_rules"].append({"glob": "bin/fm-custom-2.sh", "action": "tests", "targets": ["fm-brief.test.sh"]})
p.write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
PY
  git -C "$repo" commit -q -am "edit path_rules"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "manifest path_rules --changed selection failed"
  assert_contains "$out" "tests/fm-test-manifests.test.sh" "manifest rule change must select manifest suite"
  assert_contains "$out" "tests/fm-ci-workflow.test.sh" "manifest rule change must select CI workflow suite"

  pass "tests/manifest.json drives --changed selection and isolates weight-only edits"
}

make_refresh_fixture() {
  local repo=$1 name
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$REFRESHER" "$ROOT/bin/fm_test_scheduler.py" "$repo/bin/"
  cat >"$repo/bin/fm-test-run.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${0%/bin/*}/coverage-calls"
exit "${FAKE_COVERAGE_RC:-0}"
EOF
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm-refresh-test-hints.sh"
  for name in fm-brief fm-lint fm-gated fm-par; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/$name.test.sh"
  done
  cat >"$repo/tests/manifest.json" <<'EOF'
{
  "schema_version": 1,
  "lanes": {
    "portable_parallel": {"shards": 2, "jobs": 3, "effective_jobs": 3, "max_makespan_ms": 1200000},
    "portable_serial": {"shards": 1, "default_weight_ms": 45000, "max_weight_ms": 1200000, "max_unhinted_percent": 15}
  },
  "families": {
    "unclassified": {"concurrent_safe": false, "jobs_max": 1, "phase": 100, "expected_gate_skip": "none", "default_lane": "portable_serial"}
  },
  "tests": {
    "tests/fm-brief.test.sh": {"family": "unclassified", "weight_ms": 1000, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": []},
    "tests/fm-lint.test.sh": {"family": "unclassified", "weight_ms": 2000, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": []},
    "tests/fm-gated.test.sh": {"family": "unclassified", "weight_ms": 5000, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": []},
    "tests/fm-par.test.sh": {"family": "unclassified", "weight_ms": 3500, "proven_isolated": true, "portable_parallel_sublane": 1, "extra_triggers": []},
    "tests/fm-deleted-nonexistent.test.sh": {"family": "unclassified", "weight_ms": 3000, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": []}
  }
}
EOF
}

test_refresh_test_hints_script() {
  local tmp repo art manifest out rc before
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints-test.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  make_refresh_fixture "$repo"
  manifest="$repo/tests/manifest.json"
  art="$tmp/artifacts"
  mkdir -p "$art/run1" "$art/run2" "$art/run3"
  cat >"$art/run1/fm-test-timing-portable-serial-1.json" <<'EOF'
{
  "selection": "lane=portable-serial-1of14",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 1500, "exit": 0, "gate_skip": false},
    {"path": "tests/fm-lint.test.sh", "duration_ms": 99999, "exit": 1, "gate_skip": false},
    {"path": "tests/fm-gated.test.sh", "duration_ms": 12, "exit": 0, "gate_skip": true}
  ]
}
EOF
  cat >"$art/run2/fm-test-timing-portable-serial-1.json" <<'EOF'
{
  "selection": "lane=portable-serial-1of14",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 2400, "exit": 0, "gate_skip": false}
  ]
}
EOF
  cat >"$art/run3/fm-test-timing-pr-changed.json" <<'EOF'
{
  "selection": "changed:base=HEAD^1;exclude-family=real-herdr-gated",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 77777, "exit": 0, "gate_skip": false}
  ]
}
EOF
  cat >"$art/run1/fm-test-timing-portable-parallel-1.json" <<'EOF'
{
  "selection": "lane=portable-parallel-1;jobs=3",
  "scripts": [
    {"path": "tests/fm-par.test.sh", "duration_ms": 4000, "exit": 0, "gate_skip": false}
  ]
}
EOF
  cat >"$art/run3/fm-test-timing-portable-parallel-2.json" <<'EOF'
{
  "selection": "lane=portable-parallel-2",
  "scripts": [
    {"path": "tests/fm-par.test.sh", "duration_ms": 88888, "exit": 0, "gate_skip": false}
  ]
}
EOF

  for flag in "--hints-file $manifest" --no-check-coverage --no-prune --dry-run "--branch main"; do
    # shellcheck disable=SC2086
    if out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" $flag 2>&1); then
      fail "refresher must refuse the removed $flag option"
    fi
    assert_contains "$out" "unknown argument" "removed $flag option must be refused as unknown"
  done

  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) \
    || fail "refresh with passing coverage failed: $out"
  assert_equals "--check-coverage" "$(cat "$repo/coverage-calls")" "refresh must check coverage once"
  assert_contains "$out" "fm-refresh-test-hints: candidate_written=true" "refresh must report the written candidate"
  python3 - "$manifest" <<'PY' || fail "refreshed manifest weights wrong"
import json, sys
d = json.loads(open(sys.argv[1], encoding="utf-8").read())
t = d["tests"]
assert t["tests/fm-brief.test.sh"]["weight_ms"] == 2400, t["tests/fm-brief.test.sh"]
assert t["tests/fm-lint.test.sh"]["weight_ms"] == 2000, t["tests/fm-lint.test.sh"]
assert t["tests/fm-gated.test.sh"]["weight_ms"] == 5000, t["tests/fm-gated.test.sh"]
assert t["tests/fm-par.test.sh"]["weight_ms"] == 4000, t["tests/fm-par.test.sh"]
assert "tests/fm-deleted-nonexistent.test.sh" not in t, "deleted test was not pruned"
PY

  rc=0
  out=$(FAKE_COVERAGE_RC=1 bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "refresh must fail when refreshed manifest fails --check-coverage: $out"
  assert_contains "$out" "fm-refresh-test-hints: candidate_written=true" "coverage failure must still report written candidate"

  # Malformed manifest must fail without mutating file.
  printf '{"schema_version": 1, "tests": {"tests/fm-brief.test.sh": {"weight_ms": -5}}}\n' >"$manifest"
  before=$(cksum <"$manifest")
  rc=0
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "refresh must refuse invalid manifest weight_ms: $out"
  assert_equals "$before" "$(cksum <"$manifest")" "refused refresh must not rewrite invalid manifest"

  pass "bin/fm-refresh-test-hints.sh updates tests/manifest.json weight_ms from green lane samples and fails with coverage"
}

test_refresh_test_hints_from_github() {
  local tmp repo stub out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints-gh.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  make_refresh_fixture "$repo"
  stub="$tmp/stub"
  mkdir -p "$stub"
  cat >"$stub/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "run list") printf '%s\n' 101 102 ;;
  "run download")
    rid=$3 dir="" gate=false
    while [ "$#" -gt 0 ]; do
      [ "$1" = --dir ] && dir=$2
      shift
    done
    if [ "$rid" = "${GH_STUB_FAIL_RUN:-}" ]; then
      echo "stub download failure" >&2
      exit 1
    fi
    [ "$rid" = "${GH_STUB_SKIP_RUN:-}" ] && gate=true
    mkdir -p "$dir/fm-test-timing-portable-serial-1"
    printf '{"selection":"lane=portable-serial-1of14","scripts":[{"path":"tests/fm-brief.test.sh","duration_ms":%s,"exit":0,"gate_skip":%s}]}\n' \
      "${rid}0" "$gate" >"$dir/fm-test-timing-portable-serial-1/fm-test-timing-portable-serial-1.json"
    ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$stub/gh"

  out=$(PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github 2>&1) \
    || fail "--from-github without --repo failed: $out"
  assert_contains "$out" "branch=main runs=101 102" "--from-github must report the aggregated run IDs"
  assert_contains "$out" "used=2" "--from-github must aggregate every selected run"
  python3 - "$repo/tests/manifest.json" <<'PY' || fail "--from-github did not write slowest sample"
import json, sys
d = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert d["tests"]["tests/fm-brief.test.sh"]["weight_ms"] == 1020, d["tests"]["tests/fm-brief.test.sh"]
PY

  rc=0
  out=$(GH_STUB_FAIL_RUN=102 PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed run download must fail the refresh: $out"
  assert_contains "$out" "failed to download timing artifacts for run 102" "download refusal must name the run"
  if printf '%s\n' "$out" | grep -Fq 'candidate_written=true'; then
    fail "a refresh that fails before writing must not report a written candidate"
  fi

  rc=0
  out=$(GH_STUB_SKIP_RUN=101 PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a selected run with no usable timing record must fail the refresh: $out"
  assert_contains "$out" "no usable successful timing records for run(s): 101" "unusable-run refusal must name the run"

  pass "bin/fm-refresh-test-hints.sh --from-github reports provenance and requires usable timings from every selected run"
}

test_family_index_is_injective() {
  local tmp repo out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-family-index.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$SCHEDULER" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" \
    "$ROOT/bin/fm-cpu-pass.py" "$ROOT/bin/fm_cpu_semaphore.py" "$ROOT/bin/fm_pipeline_admission.py" "$repo/bin/"
  cp "$ROOT/tests/manifest.json" "$repo/tests/"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-brief.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm_brief.test.sh"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --family pure-contract-unit --list) \
    || fail "--family pure-contract-unit --list failed"
  assert_contains "$out" "tests/fm-brief.test.sh" "listed member must stay in its family"
  if printf '%s\n' "$out" | grep -Fxq 'tests/fm_brief.test.sh'; then
    fail "an unlisted fm_brief.test.sh must not inherit fm-brief.test.sh's family"
  fi
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --family unclassified --list) \
    || fail "--family unclassified --list failed"
  assert_contains "$out" "tests/fm_brief.test.sh" "an unlisted script must stay unclassified"

  pass "manifest family lookup keeps distinct basenames distinct"
}

test_manifest_checks_out_with_lf() {
  local attrs
  attrs=$(git -C "$ROOT" check-attr eol -- tests/manifest.json)
  assert_contains "$attrs" "tests/manifest.json: eol: lf" "tests/manifest.json must check out with LF"
  pass "tests/manifest.json is pinned to LF line endings"
}

test_checked_out_manifest_passes_coverage
test_parallel_hint_contracts_fail_closed
test_manifest_validation_fails_closed
test_manifest_paths_and_changed_selection
test_refresh_test_hints_script
test_refresh_test_hints_from_github
test_family_index_is_injective
test_manifest_checks_out_with_lf
