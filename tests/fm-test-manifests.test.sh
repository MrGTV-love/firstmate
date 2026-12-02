#!/usr/bin/env bash
# Contract tests for tests/manifest.json, bin/fm_test_scheduler.py coverage and
# changed-path selection, and bin/fm-refresh-test-hints.sh.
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

copy_runner_runtime() {
  local repo=$1
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$SCHEDULER" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" \
    "$ROOT/bin/fm_cpu_semaphore.py" "$ROOT/bin/fm_pipeline_admission.py" \
    "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm-cpu-pass.sh"
}

test_checked_out_manifests_pass_coverage() {
  local out
  out=$(FM_CPU_PASS_HELD=0 bash "$RUNNER" --check-coverage 2>&1) \
    || fail "the checked-out manifest must pass --check-coverage: $out"
  assert_contains "$out" "FM_TEST_COVERAGE ok" "coverage guard success marker for the checked-out manifest"
  pass "the checked-out manifest passes the coverage guard"
}

test_parallel_hint_contracts_fail_closed() {
  local tmp repo name out first
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-parallel-contract.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  copy_runner_runtime "$repo"
  cp "$ROOT/tests/manifest.json" "$repo/tests/manifest.json"
  mkdir -p "$repo/docs/guards"
  cp "$ROOT/docs/guards/retired.json" "$repo/docs/guards/retired.json"
  for name in "$ROOT"/tests/*.test.sh; do
    : >"$repo/tests/${name##*/}"
  done
  first=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --list --lane portable-parallel-1 | sed -n 1p)
  [ -n "$first" ] || fail "the portable-parallel-1 lane lists no member"

  python3 - "$repo/tests/manifest.json" "$first" <<'PY' || fail "fixture manifest edit failed"
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
doc = json.loads(p.read_text(encoding="utf-8"))
doc["tests"][sys.argv[2]]["weight_ms"] = None
p.write_text(json.dumps(doc), encoding="utf-8")
PY
  if out=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "a portable parallel member without a hint must fail --check-coverage: $out"
  fi
  assert_contains "$out" "have no portable-parallel hint" "unhinted refusal must explain why"

  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY' || fail "fixture manifest edit failed"
import json, sys
from pathlib import Path
doc = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
for entry in doc["tests"].values():
    if entry.get("portable_parallel_sublane") in (1, 2):
        entry["weight_ms"] = None
Path(sys.argv[2]).write_text(json.dumps(doc), encoding="utf-8")
PY
  if out=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "portable parallel lanes with no hints must fail --check-coverage: $out"
  fi
  assert_contains "$out" "have no portable-parallel hint" "empty-hint refusal must explain why"

  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" "$first" <<'PY' || fail "fixture manifest edit failed"
import json, sys
from pathlib import Path
doc = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
doc["tests"][sys.argv[3]]["weight_ms"] = 10000000
Path(sys.argv[2]).write_text(json.dumps(doc), encoding="utf-8")
PY
  if out=$(env -i PATH="$PATH" HOME="${HOME:-/}" TMPDIR="${TMPDIR:-/tmp}" FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "portable parallel lanes more than 5% apart must fail --check-coverage: $out"
  fi
  assert_contains "$out" "more than 5%" "imbalance refusal must explain why"

  pass "the coverage guard refuses unhinted or unbalanced portable parallel lanes"
}

test_manifest_validation_fails_closed() {
  local tmp repo out name
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-manifests.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  copy_runner_runtime "$repo"
  mkdir -p "$repo/docs/guards"
  cp "$ROOT/docs/guards/retired.json" "$repo/docs/guards/retired.json"
  for name in "$ROOT"/tests/*.test.sh; do
    : >"$repo/tests/${name##*/}"
  done

  # Missing manifest fails closed.
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "missing tests/manifest.json must fail --check-coverage"
  fi
  assert_contains "$out" "manifest not found" "missing manifest refusal must explain why"

  # Malformed JSON fails closed.
  printf '{not-json\n' >"$repo/tests/manifest.json"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "malformed tests/manifest.json must fail --check-coverage"
  fi
  assert_contains "$out" "invalid manifest" "malformed JSON refusal must explain why"

  # Unknown family fails closed.
  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY' || fail "fixture manifest edit failed"
import json, sys
from pathlib import Path
doc = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
doc["tests"]["tests/fm-brief.test.sh"]["family"] = "bogus-family"
Path(sys.argv[2]).write_text(json.dumps(doc), encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "unknown family in tests/manifest.json must fail --check-coverage"
  fi
  assert_contains "$out" "unknown family" "unknown family refusal must explain why"

  # Duplicate normalized test key fails closed.
  python3 - "$ROOT/tests/manifest.json" "$repo/tests/manifest.json" <<'PY' || fail "fixture manifest edit failed"
import json, sys
from pathlib import Path
doc = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
doc["tests"]["fm-brief.test.sh"] = dict(doc["tests"]["tests/fm-brief.test.sh"])
Path(sys.argv[2]).write_text(json.dumps(doc), encoding="utf-8")
PY
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "duplicate normalized test key must fail --check-coverage"
  fi
  assert_contains "$out" "duplicate manifest test key" "duplicate key refusal must explain why"

  # Unregistered disk test fails closed.
  cp "$ROOT/tests/manifest.json" "$repo/tests/manifest.json"
  : >"$repo/tests/fm-unregistered-extra.test.sh"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "unregistered disk test must fail --check-coverage"
  fi
  assert_contains "$out" "missing from manifest.tests" "unregistered test refusal must explain why"

  pass "tests/manifest.json fails closed on missing, malformed, unknown-family, duplicate, and unregistered entries"
}

test_manifest_paths_and_changed_selection() {
  local tmp repo out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-manifest-paths.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  copy_runner_runtime "$repo"
  mkdir -p "$repo/.pi/extensions"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-brief.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-test-manifests.test.sh"
  chmod +x "$repo/tests/"*.test.sh

  cat >"$repo/tests/manifest.json" <<'JSON'
{
  "schema_version": 1,
  "lanes": {
    "portable_parallel": { "shards": 2, "jobs": 3, "effective_jobs": 3, "max_makespan_ms": 1200000 },
    "portable_serial": { "shards": 1, "default_weight_ms": 45000, "max_weight_ms": 1200000, "max_unhinted_percent": 15 },
    "portable_family_parallel": { "shards": 1, "jobs": 3, "default_weight_ms": 15000 },
    "real_herdr": { "shards": 1, "default_weight_ms": 30000 },
    "lint": { "default_weight_ms": 1000 }
  },
  "families": {
    "pure-contract-unit": {
      "concurrent_safe": true,
      "jobs_max": 4,
      "phase": 1,
      "expected_gate_skip": "none",
      "default_lane": "portable_family_parallel"
    }
  },
  "moved_treehouse_cases": [],
  "moved_treehouse_scripts": {},
  "tests": {
    "tests/fm-brief.test.sh": {
      "family": "pure-contract-unit",
      "weight_ms": 1000,
      "lint_weight_ms": 100,
      "proven_isolated": false,
      "portable_parallel_sublane": null,
      "extra_triggers": ["bin/fm-custom-manifest.sh"]
    },
    "tests/fm-test-manifests.test.sh": {
      "family": "pure-contract-unit",
      "weight_ms": 1000,
      "lint_weight_ms": 100,
      "proven_isolated": false,
      "portable_parallel_sublane": null,
      "extra_triggers": []
    }
  },
  "lint_weights": {},
  "path_rules": []
}
JSON

  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-custom-manifest.sh"
  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  printf '# tweak\n' >>"$repo/bin/fm-custom-manifest.sh"
  git -C "$repo" commit -q -am "touch custom script"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "extra_triggers selection failed"
  assert_contains "$out" "tests/fm-brief.test.sh" "extra_triggers rule must select mapped script"

  # A new dot-prefixed runtime extension path without mapping must fail closed instead of stripping its leading dot.
  printf 'export const x = 1;\n' >"$repo/.pi/extensions/new.ts"
  git -C "$repo" add .pi/extensions/new.ts
  git -C "$repo" commit -q -m "add unmapped dot-prefixed extension"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list 2>&1); then
    fail "unmapped .pi/extensions/new.ts must fail --changed selection: $out"
  fi
  assert_contains "$out" "no changed-test mapping for source path: .pi/extensions/new.ts" \
    "dot-prefixed source path refusal must preserve leading dot"

  pass "tests/manifest.json drives --changed selection and refuses unmapped dot-prefixed paths"
}

make_refresh_fixture() {
  local repo=$1 name
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$REFRESHER" "$repo/bin/"
  cat >"$repo/bin/fm-test-run.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${0%/bin/*}/coverage-calls"
exit "${FAKE_COVERAGE_RC:-0}"
EOF
  chmod +x "$repo/bin/fm-test-run.sh"
  for name in fm-brief fm-lint fm-gated fm-par; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/$name.test.sh"
  done
  cat >"$repo/tests/manifest.json" <<'JSON'
{
  "schema_version": 1,
  "lanes": {
    "portable_parallel": { "shards": 2, "jobs": 3, "effective_jobs": 3, "max_makespan_ms": 1200000 },
    "portable_serial": { "shards": 1, "default_weight_ms": 45000, "max_weight_ms": 1200000, "max_unhinted_percent": 15 },
    "portable_family_parallel": { "shards": 1, "jobs": 3, "default_weight_ms": 15000 },
    "real_herdr": { "shards": 1, "default_weight_ms": 30000 },
    "lint": { "default_weight_ms": 1000 }
  },
  "families": {
    "pure-contract-unit": { "concurrent_safe": true, "jobs_max": 4, "phase": 1, "expected_gate_skip": "none", "default_lane": "portable_family_parallel" },
    "afk": { "concurrent_safe": false, "jobs_max": 1, "phase": 100, "expected_gate_skip": "none", "default_lane": "portable_serial" }
  },
  "moved_treehouse_cases": [],
  "moved_treehouse_scripts": {},
  "tests": {
    "tests/fm-brief.test.sh": { "family": "afk", "weight_ms": 1000, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": [] },
    "tests/fm-lint.test.sh": { "family": "afk", "weight_ms": 2000, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": [] },
    "tests/fm-gated.test.sh": { "family": "afk", "weight_ms": 5000, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": [] },
    "tests/fm-par.test.sh": { "family": "pure-contract-unit", "weight_ms": 3000, "lint_weight_ms": 100, "proven_isolated": true, "portable_parallel_sublane": 1, "extra_triggers": [] }
  },
  "lint_weights": {},
  "path_rules": []
}
JSON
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
    {"path": "tests/fm-gated.test.sh", "duration_ms": 12, "exit": 0, "gate_skip": true},
    {"path": "tests/fm-unregistered.test.sh", "duration_ms": 4321, "exit": 0, "gate_skip": false}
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
    {"path": "tests/fm-par.test.sh", "duration_ms": 4000, "exit": 0, "gate_skip": false},
    {"path": "tests/fm-brief.test.sh", "duration_ms": 66666, "exit": 0, "gate_skip": false}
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

  python3 - "$manifest" <<'PY' || fail "refreshed manifest weights are wrong"
import json, sys
from pathlib import Path
doc = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
t = doc["tests"]
assert t["tests/fm-brief.test.sh"]["weight_ms"] == 2400, t["tests/fm-brief.test.sh"]
assert t["tests/fm-lint.test.sh"]["weight_ms"] == 2000, t["tests/fm-lint.test.sh"]
assert t["tests/fm-gated.test.sh"]["weight_ms"] == 5000, t["tests/fm-gated.test.sh"]
assert t["tests/fm-par.test.sh"]["weight_ms"] == 4000, t["tests/fm-par.test.sh"]
assert "tests/fm-unregistered.test.sh" not in t
PY

  rc=0
  out=$(FAKE_COVERAGE_RC=1 bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "refresh must fail when refreshed manifest fails --check-coverage: $out"
  assert_contains "$out" "fm-refresh-test-hints: candidate_written=true" "a coverage failure must still report written candidate"

  printf '{broken\n' >"$manifest"
  before=$(cksum <"$manifest")
  rc=0
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "refresh must refuse a malformed manifest.json: $out"
  assert_contains "$out" "malformed manifest" "malformed manifest refusal must explain why"
  assert_equals "$before" "$(cksum <"$manifest")" "a refused refresh must not rewrite a malformed manifest"

  make_refresh_fixture "$repo"
  python3 - "$manifest" <<'PY' || fail "could not build the duplicate-key manifest fixture"
import sys
from pathlib import Path

path = Path(sys.argv[1])
anchor = '    "tests/fm-brief.test.sh": {'
text = path.read_text(encoding="utf-8")
assert text.count(anchor) == 1
dup = anchor + ' "family": "afk", "weight_ms": 7, "lint_weight_ms": 100, "proven_isolated": false, "portable_parallel_sublane": null, "extra_triggers": ["bin/only-here.sh"] },\n'
path.write_text(text.replace(anchor, dup + anchor), encoding="utf-8")
PY
  before=$(cksum <"$manifest")
  rc=0
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "refresh must refuse a manifest with duplicate JSON keys: $out"
  assert_contains "$out" "duplicate key" "duplicate JSON key refusal must explain why"
  assert_equals "$before" "$(cksum <"$manifest")" "a refused refresh must not rewrite a manifest with duplicate JSON keys"

  pass "bin/fm-refresh-test-hints.sh updates weight_ms in tests/manifest.json from matching lane samples and fails closed on malformed or duplicate-key manifests"
}

test_refresh_test_hints_follows_scheduler_lanes_and_lane_aliases() {
  local tmp repo art out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints-lanes.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  make_refresh_fixture "$repo"
  python3 - "$repo/tests/manifest.json" <<'PY' || fail "fixture manifest edit failed"
import json, sys
path = sys.argv[1]
doc = json.load(open(path, encoding="utf-8"))
del doc["families"]["pure-contract-unit"]["default_lane"]
doc["families"]["real-herdr-gated"] = {"concurrent_safe": False, "jobs_max": 1, "phase": 100, "expected_gate_skip": "none"}
base = doc["tests"]["tests/fm-brief.test.sh"]
doc["tests"]["tests/fm-fam.test.sh"] = dict(base, family="pure-contract-unit")
doc["tests"]["tests/fm-herdr.test.sh"] = dict(base, family="real-herdr-gated")
json.dump(doc, open(path, "w", encoding="utf-8"))
PY
  art="$tmp/artifacts"
  mkdir -p "$art"
  cat >"$art/family.json" <<'EOF'
{"selection": "lane=portable_family_parallel_1of1;jobs=3", "scripts": [
  {"path": "tests/fm-fam.test.sh", "duration_ms": 3333, "exit": 0, "gate_skip": false},
  {"path": "tests/fm-brief.test.sh", "duration_ms": 55555, "exit": 0, "gate_skip": false}]}
EOF
  cat >"$art/herdr.json" <<'EOF'
{"selection": "lane=real-herdr-2of3", "scripts": [
  {"path": "tests/fm-herdr.test.sh", "duration_ms": 4444, "exit": 0, "gate_skip": false}]}
EOF
  cat >"$art/serial.json" <<'EOF'
{"selection": "lane=portable_serial", "scripts": [
  {"path": "tests/fm-brief.test.sh", "duration_ms": 1234, "exit": 0, "gate_skip": false},
  {"path": "tests/fm-fam.test.sh", "duration_ms": 66666, "exit": 0, "gate_skip": false}]}
EOF
  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) \
    || fail "refresh from alias-spelled lane reports failed: $out"
  assert_equals "3333 4444 1234" \
    "$(python3 -c 'import json,sys; t=json.load(open(sys.argv[1]))["tests"]; print(*(t["tests/fm-%s.test.sh" % n]["weight_ms"] for n in ("fam", "herdr", "brief")))' "$repo/tests/manifest.json")" \
    "weights must follow the scheduler's lane for each test under every accepted lane spelling"
  pass "bin/fm-refresh-test-hints.sh matches samples to the scheduler's lane and accepts the runner's lane aliases"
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
printf '%s|%s\n' "$(pwd -P)" "$*" >>"$GH_STUB_LOG"
case "$1 $2" in
  "repo view") printf 'stub-owner/stub-repo\n' ;;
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

  export GH_STUB_LOG="$tmp/gh.log"
  mkdir -p "$tmp/elsewhere"
  out=$(cd "$tmp/elsewhere" && PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github 2>&1) \
    || fail "--from-github without --repo failed: $out"
  assert_contains "$out" "source repo=stub-owner/stub-repo branch=main runs=101 102" \
    "--from-github must report the resolved repository and the aggregated run IDs"
  assert_equals "$(cd "$repo" && pwd -P)" "$(sed -n 's/|repo view .*//p' "$GH_STUB_LOG")" \
    "the default repository must be resolved from the refreshed checkout, not the caller's directory"
  assert_equals "3" "$(grep -cE '\|run (list|download 10[12]) --repo stub-owner/stub-repo ' "$GH_STUB_LOG")" \
    "run listing and every download must name the resolved repository"
  assert_contains "$out" "used=2" "--from-github must aggregate every selected run"
  assert_equals "1020" \
    "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tests"]["tests/fm-brief.test.sh"]["weight_ms"])' "$repo/tests/manifest.json")" \
    "--from-github must write the slowest sample across the selected runs"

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
  copy_runner_runtime "$repo"
  cp "$ROOT/tests/manifest.json" "$repo/tests/manifest.json"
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

  pass "manifest lookup keeps distinct basenames distinct"
}

test_checked_out_manifests_pass_coverage
test_parallel_hint_contracts_fail_closed
test_manifest_validation_fails_closed
test_manifest_paths_and_changed_selection
test_refresh_test_hints_script
test_refresh_test_hints_follows_scheduler_lanes_and_lane_aliases
test_refresh_test_hints_from_github
test_family_index_is_injective
