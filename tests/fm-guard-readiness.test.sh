#!/usr/bin/env bash
# Tests for bin/fm-guard-readiness.py: Strict-tier pre-review guard readiness
# validation (scope, registry trigger, hashes, timing, pre-code different-family
# check, full criteria/decision-point trace, fail-closed handling, inputs_sha256,
# and sensitivity controls).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATE="$ROOT/bin/fm-guard-readiness.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-guard-readiness-tests)

sha256_of() {
  python3 - "$1" <<'PY'
import hashlib, sys
print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())
PY
}

set_mtime() {  # <path> <epoch>
  python3 - "$1" "$2" <<'PY'
import os, sys
t = int(sys.argv[2])
os.utime(sys.argv[1], (t, t))
PY
}

rgit() {  # <repo> <args...>
  local repo=$1
  shift
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

# Build a complete passing Strict fixture in $TMP_ROOT/<name>.
# Sets globals: CASE_DIR REPO REC CFG BASE HEAD
make_ready_fixture() {  # <name> [scope-line]
  local name=$1 scope_line=${2-'Guard-design scope: strict'}
  local plan_sha design_sha cfg_sha
  CASE_DIR="$TMP_ROOT/$name"
  REPO="$CASE_DIR/repo"
  REC="$CASE_DIR/rec"
  CFG="$CASE_DIR/guard-design-skill.md"
  mkdir -p "$REPO/bin" "$REPO/docs/guards" "$REC"
  printf '# guard-design fixture config\n' > "$CFG"
  cfg_sha=$(sha256_of "$CFG")

  rgit "$REPO" init -q -b main
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"existing","tier":"C","harm":"reversible"}]}
JSON
  cat > "$REPO/bin/demo.py" <<'PY'
def check_a(x):
    return bool(x)
PY
  rgit "$REPO" add docs/guards/registry.json bin/demo.py
  GIT_AUTHOR_DATE='1700000100 +0000' GIT_COMMITTER_DATE='1700000100 +0000' \
    rgit "$REPO" commit -q -m 'base commit'
  BASE=$(rgit "$REPO" rev-parse HEAD)

  cat > "$REC/brief.md" <<MD
# Task
## Captain's intent
Implement the demo guard cleanly.
## Firstmate spec
$scope_line
## Definition Of Done (task)
All criteria pass.
MD
  cat > "$REC/design.md" <<'MD'
# Demo guard design
Harm: irreversible data loss if bypassed.
MD
  cat > "$REC/case-plan.md" <<'MD'
# Case plan: demo

## Contract criteria

| ID | Criterion |
|---|---|
| C1 | check_a rejects false |
| C2 | check_b enforces strict bound |

## Decision points

| Decision ID | Location | Branch |
|---|---|---|
| D1 | `bin/demo.py::check_a` | Rejects empty input |
| D2 | `bin/demo.py::check_b` | Rejects negative value |

## Required cases

| Row | Source | Case |
|---|---|---|
| R1 | C1 | check_a empty vs non-empty |
| R2 | C2 | check_b negative vs positive |
MD
  plan_sha=$(sha256_of "$REC/case-plan.md")
  design_sha=$(sha256_of "$REC/design.md")
  printf '%s  case-plan.md\n' "$plan_sha" > "$REC/case-plan.sha256"
  cat > "$REC/pre-code-check.md" <<MD
Model: openai-codex/gpt-6.1-terra
Verdict: PASS
Plan-SHA256: $plan_sha
Design-SHA256: $design_sha

Independent pre-code check passed.
MD
  # Pre-code timestamps strictly before the feature commit author date (1700001000).
  set_mtime "$REC/case-plan.md" 1700000500
  set_mtime "$REC/case-plan.sha256" 1700000500
  set_mtime "$REC/design.md" 1700000500
  set_mtime "$REC/pre-code-check.md" 1700000600

  cat > "$REPO/bin/demo.py" <<'PY'
def check_a(x):
    return bool(x) and x != "bad"

def check_b(n):
    return n >= 0
PY
  rgit "$REPO" add bin/demo.py
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' \
    rgit "$REPO" commit -q -m 'implement demo guard'
  HEAD=$(rgit "$REPO" rev-parse HEAD)

  write_readiness "$REC/readiness.json" "$BASE" "$HEAD" "$plan_sha" "$cfg_sha"
}

write_readiness() {  # <out> <base> <head> <plan_sha> <cfg_sha>
  cat > "$1" <<JSON
{
  "schema": "fm-guard-readiness.v1",
  "tier": "strict",
  "base_sha": "$2",
  "head_sha": "$3",
  "plan_sha256": "$4",
  "config_sha256": "$5",
  "harm_record": "design.md:2",
  "author_models": ["gemini-4-neon"],
  "late_plan": false,
  "late_reason": "",
  "pre_code_probe": {
    "command": "python3 bin/demo.py",
    "observed": "exit 0"
  },
  "criteria_trace": [
    {"id": "C1", "plan_row": "R1", "test_command": "bash test.sh r1", "observed": "ok - r1 passed", "result": "pass"},
    {"id": "C2", "plan_row": "R2", "test_command": "bash test.sh r2", "observed": "ok - r2 passed", "result": "pass"}
  ],
  "decision_point_faults": [
    {
      "decision_id": "D1",
      "location": "bin/demo.py::check_a",
      "branch": "Rejects empty input",
      "fault_kind": "malformed",
      "test_command": "bash test.sh d1",
      "result": "pass",
      "control_command": "bash test.sh d1-ctrl",
      "control_observed": "failed when check_a bypassed"
    },
    {
      "decision_id": "D2",
      "location": "bin/demo.py::check_b",
      "branch": "Rejects negative value",
      "fault_kind": "absent",
      "test_command": "bash test.sh d2",
      "result": "pass",
      "control_command": "bash test.sh d2-ctrl",
      "control_observed": "failed when check_b bypassed"
    }
  ]
}
JSON
}

run_gate() {  # <extra flags...>
  python3 "$GATE" check --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" \
    --brief "$REC/brief.md" --config-file "$CFG" --json "$@"
}

expect_ok() {  # <json> <expected_in_scope> <label>
  local out=$1 want_scope=$2 label=$3
  "$JQ_BIN" -e --argjson sc "$want_scope" \
    '.schema == "fm-guard-readiness-result.v1" and .ok == true and .in_scope == $sc and (.inputs_sha256 | length == 64)' \
    <<<"$out" >/dev/null || fail "$label: expected ok=true in_scope=$want_scope, got: $out"
}

expect_refused() {  # <json> <needle> <label>
  local out=$1 needle=$2 label=$3
  "$JQ_BIN" -e --arg n "$needle" \
    '.schema == "fm-guard-readiness-result.v1" and .ok == false and (.reasons | map(contains($n)) | any)' \
    <<<"$out" >/dev/null || fail "$label: expected ok=false mentioning '$needle', got: $out"
}

test_valid_strict_fixture_passes_and_emits_inputs_sha() {
  local out rc=0 out2
  make_ready_fixture valid
  out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "valid strict fixture must pass: $out"
  expect_ok "$out" true "valid strict"
  out2=$(python3 "$GATE" check --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" \
    --brief "$REC/brief.md" --config-file "$CFG" --auto) || rc=$?
  expect_code 0 "$rc" "human output must pass"
  assert_equals "guard-readiness: ready" "$out2" "human output"
  pass "valid Strict fixture passes in JSON and text modes"
}

test_scope_conflicts_and_invalid_tokens_refuse() {
  local out rc
  # R4: both strict and standard -> refuse
  make_ready_fixture r4-both
  printf '\nGuard-design scope: standard\n' >> "$REC/brief.md"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "conflicting scope must refuse"
  expect_refused "$out" "conflicting" "r4 conflicting"

  # R4: bogus token -> refuse
  make_ready_fixture r4-bogus 'Guard-design scope: bogus'
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "invalid scope token must refuse"
  expect_refused "$out" "unrecognized value" "r4 bogus"

  # R4: standard brief while diff adds irreversible guard -> refuse
  make_ready_fixture r4-std-vs-reg 'Guard-design scope: standard'
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"existing","tier":"C","harm":"reversible"},{"id":"new-strict","tier":"B","harm":"irreversible"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' \
    rgit "$REPO" commit -q -m 'add irreversible guard'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "standard vs irreversible registry diff must refuse"
  expect_refused "$out" "conflicting scope" "r4 standard vs registry"

  # Fenced (including nested 3-backtick inside 4-backtick) and Captain's intent lines must NOT trigger scope
  make_ready_fixture r4-ignored
  rm -f "$REC/readiness.json"
  cat > "$REC/brief.md" <<'MD'
# Task
## Captain's intent
Guard-design scope: strict
## Firstmate spec
````markdown
```text
example
```
Guard-design scope: strict
````
Ordinary non-guard work.
MD
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "4-backtick fenced and Captain's intent strict lines must stay out of scope: $out"
  expect_ok "$out" false "r4 ignored"

  # Indented 4-space code block with ```` / ``` / indented ## Captain's intent must NOT hide real Strict scope (D1)
  make_ready_fixture r4-indented-fence ''
  rm -f "$REC/readiness.json"
  cat > "$REC/brief.md" <<'MD'
# Task
## Firstmate spec

    ````
    ## Captain's intent
    ```

Guard-design scope: strict
MD
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "indented 4-space code markers and indented Captain's intent heading must not hide real Guard-design scope: strict"
  expect_refused "$out" "readiness.json unavailable" "r4 indented fence"

  # List-nested 4-space fenced exempt-p12 example must NOT exempt a Strict registry diff (Round 3 P1)
  make_ready_fixture r4-nested-list-p12 ''
  rm -f "$REC/readiness.json"
  cat > "$REC/brief.md" <<'MD'
# Task
## Firstmate spec
- Example:
  - Snippet:
    ```text
    Guard-design scope: exempt-p12
    ```
MD
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"nested-strict","tier":"B","harm":"irreversible"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' \
    rgit "$REPO" commit -q -m 'add strict guard with nested list example'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "list-nested fenced exempt-p12 must NOT exempt a Strict registry diff"
  expect_refused "$out" "readiness.json unavailable" "r4 nested list p12"

  # Empty Guard-design scope: must refuse fail-closed (Finding 4)
  make_ready_fixture r4-empty-scope 'Guard-design scope:'
  rm -f "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "empty Guard-design scope line must refuse"
  expect_refused "$out" "has no value" "r4 empty scope"

  # Duplicate guard IDs / missing harm or tier in registry.json must refuse fail-closed (Finding 4)
  make_ready_fixture r4-dup-reg ''
  rm -f "$REC/readiness.json"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"dup","tier":"B","harm":"irreversible"},{"id":"dup","tier":"C","harm":"reversible"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' \
    rgit "$REPO" commit -q -m 'duplicate guard id'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "duplicate guard id in registry.json must refuse"
  expect_refused "$out" "duplicate guard id" "r4 dup reg"

  make_ready_fixture r4-missing-harm-reg ''
  rm -f "$REC/readiness.json"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"g-valid-first","tier":"B","harm":"irreversible"},{"id":"g-missing-harm","tier":"B"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' \
    rgit "$REPO" commit -q -m 'valid strict guard followed by missing harm classification'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "registry guard missing harm AFTER a valid Strict guard must still refuse fail-closed"
  expect_refused "$out" "missing or invalid harm" "r4 missing harm order-independent"

  # Malformed inventory rows (outer pipe, missing trailing pipe, double leading pipe, #bad, and list-nested fenced example table) must refuse (Finding 5)
  for bad_row_kind in bad-id no-trailing-pipe untraced-no-trailing double-leading-pipe hash-id nested-fenced-table; do
    make_ready_fixture "r4-row-$bad_row_kind"
    python3 - "$REC/case-plan.md" "$bad_row_kind" <<'PY'
import sys
p, kind = sys.argv[1], sys.argv[2]
t = open(p).read()
orig = t
if kind == "bad-id":
    t = t.replace("| C2 | check_b enforces strict bound |", "| C2 | check_b enforces strict bound |\n| bad id | malformed row |")
elif kind == "no-trailing-pipe":
    t = t.replace("| C2 | check_b enforces strict bound |", "| C2 | check_b enforces strict bound |\n| bad id | uncovered criterion")
elif kind == "untraced-no-trailing":
    t = t.replace("| C2 | check_b enforces strict bound |", "| C2 | check_b enforces strict bound |\n| C3 | uncovered criterion")
elif kind == "double-leading-pipe":
    t = t.replace("| R2 | C2 | check_b negative vs positive |", "| R2 | C2 | check_b negative vs positive |\n||R1|uncovered case|")
elif kind == "hash-id":
    t = t.replace("| C2 | check_b enforces strict bound |", "| C2 | check_b enforces strict bound |\n#bad | malformed hash id row")
elif kind == "nested-fenced-table":
    t = t.replace(
        "## Contract criteria\n\n| ID | Criterion |\n|---|---|\n| C1 | check_a rejects false |\n| C2 | check_b enforces strict bound |",
        "## Contract criteria\n\n- Example:\n    ```markdown\n    | ID | Criterion |\n    |---|---|\n    | C1 | fake |\n    | C2 | fake |\n    ```\n\n| ID | Criterion |\n|---|---|\n| C1 | check_a rejects false |\n| C2 | check_b enforces strict bound |\n| C3 | real untraced criterion |"
    )
assert t != orig, f"needle missing for {kind}"
open(p, "w").write(t)
PY
    local ps_bad
    ps_bad=$(sha256_of "$REC/case-plan.md")
    printf '%s  case-plan.md\n' "$ps_bad" > "$REC/case-plan.sha256"
    sed -i.bak "s/^Plan-SHA256:.*/Plan-SHA256: $ps_bad/" "$REC/pre-code-check.md"
    set_mtime "$REC/case-plan.sha256" 1700000500
    set_mtime "$REC/pre-code-check.md" 1700000600
    "$JQ_BIN" --arg p "$ps_bad" '.plan_sha256 = $p' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
    rc=0; out=$(run_gate --auto) || rc=$?
    expect_code 1 "$rc" "row shape $bad_row_kind must refuse"
    if [ "$bad_row_kind" = "untraced-no-trailing" ] || [ "$bad_row_kind" = "nested-fenced-table" ]; then
      expect_refused "$out" "omits declared contract criteria: C3" "r4 $bad_row_kind"
    else
      expect_refused "$out" "has invalid ID" "r4 $bad_row_kind"
    fi
  done
  pass "R4 scope conflicts, indented fences, empty/invalid tokens, registry validation, and table row boundaries hold"
}

test_hash_missing_symlink_and_config_digest_refuse() {
  local out rc
  # R5: modified case-plan.md
  make_ready_fixture r5-plan-drift
  printf '\nextra line\n' >> "$REC/case-plan.md"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "modified case-plan.md must refuse"
  expect_refused "$out" "does not match" "r5 plan drift"

  # R5: missing case-plan.sha256
  make_ready_fixture r5-missing-sha
  rm -f "$REC/case-plan.sha256"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "missing case-plan.sha256 must refuse"
  expect_refused "$out" "case-plan.sha256" "r5 missing sha"

  # R5: symlinked readiness.json
  make_ready_fixture r5-symlink-readiness
  mv "$REC/readiness.json" "$CASE_DIR/real-readiness.json"
  ln -s "$CASE_DIR/real-readiness.json" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "symlinked readiness.json must refuse"
  expect_refused "$out" "readiness.json" "r5 symlink readiness"

  # R5: symlinked case-plan.md
  make_ready_fixture r5-symlink-plan
  mv "$REC/case-plan.md" "$CASE_DIR/real-plan.md"
  ln -s "$CASE_DIR/real-plan.md" "$REC/case-plan.md"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "symlinked case-plan.md must refuse"
  expect_refused "$out" "case-plan.md" "r5 symlink plan"

  # R5: mismatched config file digest
  make_ready_fixture r5-config-drift
  printf 'edited skill\n' >> "$CFG"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "config digest drift must refuse"
  expect_refused "$out" "config_sha256" "r5 config drift"

  # R5: unreadable / missing explicit config file
  make_ready_fixture r5-config-missing
  rm -f "$CFG"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "missing config file must refuse"
  expect_refused "$out" "config file" "r5 config missing"
  pass "R5 hash mismatch, missing files, symlinks, and config digest mismatches all refuse"
}

test_timing_rebase_unrelated_base_and_strict_pre_code_no_waiver() {
  local out rc new_sha new_head
  # R6(a): late case-plan.sha256 with late_plan=false -> refuse
  make_ready_fixture r6-late-plan
  set_mtime "$REC/case-plan.sha256" 1700002000
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "late case-plan.sha256 with late_plan=false must refuse"
  expect_refused "$out" "postdates the earliest commit" "r6a"

  # R6(b): late_plan=true without reason or plan disclosure -> refuse
  "$JQ_BIN" '.late_plan = true' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "late_plan without reason/disclosure must refuse"
  expect_refused "$out" "late_reason" "r6b"

  # R6(c): late_plan=true with reason AND disclosure in case-plan.md -> pass
  printf '\nLate plan disclosure: reconstructed after recovery.\n' >> "$REC/case-plan.md"
  new_sha=$(sha256_of "$REC/case-plan.md")
  printf '%s  case-plan.md\n' "$new_sha" > "$REC/case-plan.sha256"
  set_mtime "$REC/case-plan.sha256" 1700002000
  sed -i.bak "s/^Plan-SHA256:.*/Plan-SHA256: $new_sha/" "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  "$JQ_BIN" --arg p "$new_sha" '.plan_sha256 = $p | .late_plan = true | .late_reason = "reconstructed after recovery"' \
    "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "late_plan with reason + disclosure must pass: $out"
  expect_ok "$out" true "r6c"

  # R6(f): late pre-code-check.md ALWAYS refuses even when late_plan=true
  set_mtime "$REC/pre-code-check.md" 1700002500
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "late pre-code-check.md must ALWAYS refuse"
  expect_refused "$out" "pre-code-check.md postdates" "r6f"

  # R6(d) & (e): unrelated earlier commit on base does NOT cause false-late, and rebased commit preserves author epoch
  make_ready_fixture r6-rebase
  rgit "$REPO" checkout -q -b feat "$HEAD"
  rgit "$REPO" checkout -q -B main "$BASE"
  printf 'unrelated\n' > "$REPO/unrelated.txt"
  rgit "$REPO" add unrelated.txt
  # Earlier author date on base than our artifacts (1700000200 < 1700000500)!
  GIT_AUTHOR_DATE='1700000200 +0000' GIT_COMMITTER_DATE='1700003000 +0000' \
    rgit "$REPO" commit -q -m 'unrelated base commit'
  BASE=$(rgit "$REPO" rev-parse HEAD)
  rgit "$REPO" checkout -q feat
  GIT_COMMITTER_DATE='1700004000 +0000' rgit "$REPO" rebase -q main
  new_head=$(rgit "$REPO" rev-parse HEAD)
  HEAD=$new_head
  "$JQ_BIN" --arg b "$BASE" --arg h "$HEAD" '.base_sha = $b | .head_sha = $h' \
    "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "rebased branch + earlier unrelated base commit must pass: $out"
  expect_ok "$out" true "r6d+e"
  pass "R6 timing, late-plan disclosure, strict no-waiver pre-code-check, rebase, and unrelated base commit hold"
}

test_pre_code_check_family_verdict_digests_and_authors() {
  local out rc plan_sha design_sha
  # R7(a): same family -> refuse
  make_ready_fixture r7-same-fam
  sed -i.bak 's/^Model:.*/Model: gemini-4-pro/' "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "same family reviewer must refuse"
  expect_refused "$out" "outside all known author families" "r7a"

  # R7(b): unknown reviewer model -> refuse
  make_ready_fixture r7-unk-rev
  sed -i.bak 's/^Model:.*/Model: mystery-model-9/' "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unknown reviewer model must refuse"
  expect_refused "$out" "has unknown family" "r7b"

  # R7(c): Verdict: FAIL -> refuse
  make_ready_fixture r7-fail-verdict
  sed -i.bak 's/^Verdict:.*/Verdict: FAIL/' "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "Verdict: FAIL must refuse"
  expect_refused "$out" "expected PASS or PASS WITH NOTES" "r7c"

  # R7(d): duplicate contradictory Verdict -> refuse
  make_ready_fixture r7-dup-verdict
  printf '\nVerdict: FAIL\n' >> "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "duplicate Verdict header must refuse"
  expect_refused "$out" "conflicting Verdict headers" "r7d"

  # R7(e): stale Design-SHA256 -> refuse
  make_ready_fixture r7-design-drift
  printf '\nchanged design\n' >> "$REC/design.md"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "stale Design-SHA256 must refuse"
  expect_refused "$out" "Design-SHA256" "r7e"

  # R7(f): omitted derived author family -> refuse
  make_ready_fixture r7-derived-author
  rc=0; out=$(run_gate --auto --derived-author-families openai,google) || rc=$?
  expect_code 1 "$rc" "reviewer matching derived author family must refuse"
  expect_refused "$out" "omits derived author family" "r7f"

  # R7(g) & (i): unknown author with 1 reviewer refuses; with 2 distinct known families passes
  make_ready_fixture r7-unknown-author
  "$JQ_BIN" '.author_models = ["mystery-author-1"]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unknown author with 1 reviewer must refuse"
  expect_refused "$out" "two distinct known pre-code reviewer families" "r7g"
  plan_sha=$(sha256_of "$REC/case-plan.md")
  design_sha=$(sha256_of "$REC/design.md")
  cat > "$REC/pre-code-check.md" <<MD
Model: openai-codex/gpt-6.1-terra
Model: claude-opus-5-5
Verdict: PASS WITH NOTES
Plan-SHA256: $plan_sha
Design-SHA256: $design_sha

Two distinct known families reviewed this plan.
MD
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "unknown author with 2 distinct known families and PASS WITH NOTES must pass: $out"
  expect_ok "$out" true "r7h+i"
  pass "R7 pre-code check family, verdict, plan+design digests, derived authors, and unknown-author rule hold"
}

test_criteria_trace_full_inventory() {
  local out rc
  # R8(a): empty criteria_trace
  make_ready_fixture r8-empty
  "$JQ_BIN" '.criteria_trace = []' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "empty criteria_trace must refuse"
  expect_refused "$out" "criteria_trace" "r8a"

  # R8(b): result != pass
  make_ready_fixture r8-fail-res
  "$JQ_BIN" '.criteria_trace[0].result = "fail"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "failing criterion must refuse"
  expect_refused "$out" "must be 'pass'" "r8b"

  # R8(c)+(d): omitted criterion / row
  make_ready_fixture r8-omit
  "$JQ_BIN" '.criteria_trace = [.criteria_trace[0]]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "omitted criterion/row must refuse"
  expect_refused "$out" "omits declared" "r8cd"

  # R8(e): undeclared plan_row
  make_ready_fixture r8-undeclared
  "$JQ_BIN" '.criteria_trace += [{"id":"C1","plan_row":"R99","test_command":"bash t","observed":"ok","result":"pass"}]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "undeclared plan_row must refuse"
  expect_refused "$out" "undeclared plan_row" "r8e"

  # R8(f): duplicate (id, plan_row)
  make_ready_fixture r8-dup
  "$JQ_BIN" '.criteria_trace += [.criteria_trace[0]]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "duplicate (id, plan_row) must refuse"
  expect_refused "$out" "duplicate" "r8f"
  pass "R8 full contract criteria and required-case inventory reconciliation holds"
}

test_decision_point_faults_full_inventory_and_git_symbols() {
  local out rc
  # R9(a): empty
  make_ready_fixture r9-empty
  "$JQ_BIN" '.decision_point_faults = []' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "empty decision_point_faults must refuse"

  # R9(b): invalid fault_kind
  make_ready_fixture r9-kind
  "$JQ_BIN" '.decision_point_faults[0].fault_kind = "magic"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "invalid fault_kind must refuse"
  expect_refused "$out" "fault_kind" "r9b"

  # R9(c): missing control_observed
  make_ready_fixture r9-ctrl
  "$JQ_BIN" '.decision_point_faults[0].control_observed = ""' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "empty control_observed must refuse"
  expect_refused "$out" "control_observed" "r9c"

  # R9(d): omitted sibling decision_id
  make_ready_fixture r9-omit
  "$JQ_BIN" '.decision_point_faults = [.decision_point_faults[0]]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "omitted decision_id must refuse"
  expect_refused "$out" "omits declared decision" "r9d"

  # R9(e): undeclared decision_id
  make_ready_fixture r9-undec
  "$JQ_BIN" '.decision_point_faults += [(.decision_point_faults[0] | .decision_id = "D99")]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "undeclared decision_id must refuse"
  expect_refused "$out" "undeclared decision_id" "r9e"

  # R9(f): location mismatch
  make_ready_fixture r9-loc
  "$JQ_BIN" '.decision_point_faults[0].location = "bin/demo.py::check_b"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "mismatched location must refuse"
  expect_refused "$out" "does not match declared" "r9f"

  # R9(g): symbol absent from head blob
  make_ready_fixture r9-nosym
  sed -i.bak 's/bin\/demo\.py::check_b/bin\/demo.py::nonexistent_fn/' "$REC/case-plan.md"
  local ps
  ps=$(sha256_of "$REC/case-plan.md")
  printf '%s  case-plan.md\n' "$ps" > "$REC/case-plan.sha256"
  sed -i.bak "s/^Plan-SHA256:.*/Plan-SHA256: $ps/" "$REC/pre-code-check.md"
  set_mtime "$REC/case-plan.sha256" 1700000500
  set_mtime "$REC/pre-code-check.md" 1700000600
  "$JQ_BIN" --arg p "$ps" '.plan_sha256 = $p | .decision_point_faults[1].location = "bin/demo.py::nonexistent_fn"' \
    "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "absent symbol at head must refuse"
  expect_refused "$out" "symbol 'nonexistent_fn' not found" "r9g"
  pass "R9 decision-point branch fault reconciliation and head blob symbol verification hold"
}

test_unreadable_git_or_json_fails_closed() {
  local out rc
  # R10: unreachable head
  make_ready_fixture r10-git
  rc=0; out=$(python3 "$GATE" check --record-dir "$REC" --repo-dir "$REPO" \
    --base "$BASE" --head 1111111111111111111111111111111111111111 --brief "$REC/brief.md" --config-file "$CFG" --json) || rc=$?
  expect_code 1 "$rc" "unreachable head must refuse"
  expect_refused "$out" "not reachable" "r10 unreachable"

  # R10: empty commit range on in-scope task
  rc=0; out=$(python3 "$GATE" check --record-dir "$REC" --repo-dir "$REPO" \
    --base "$HEAD" --head "$HEAD" --brief "$REC/brief.md" --config-file "$CFG" --auto --json) || rc=$?
  expect_code 1 "$rc" "empty range on strict task must refuse"
  expect_refused "$out" "is empty" "r10 empty range"

  # R10: malformed JSON
  printf '{broken\n' > "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "malformed JSON must refuse"
  expect_refused "$out" "readiness.json unavailable or invalid" "r10 json"

  # R10: unreadable readiness.json
  if [ "$(id -u)" != 0 ]; then
    make_ready_fixture r10-perm
    chmod 000 "$REC/readiness.json"
    rc=0; out=$(run_gate --auto) || rc=$?
    chmod 644 "$REC/readiness.json"
    expect_code 1 "$rc" "chmod 000 readiness.json must refuse"
    expect_refused "$out" "readiness.json unavailable or invalid" "r10 perm"
  fi
  pass "R10 unreachable git commits, empty strict range, malformed JSON, and unreadable readiness fail closed"
}

test_crlf_case_and_unknown_schema() {
  local out rc
  make_ready_fixture r12-crlf
  rm -f "$REC/readiness.json"
  python3 - "$REC/brief.md" <<'PY'
import sys
open(sys.argv[1], "wb").write(b"# Task\r\n## Firstmate spec\r\nguard-design scope: STRICT (harm: data loss)\r\n")
PY
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "CRLF mixed-case STRICT must enforce and refuse when readiness missing"
  expect_refused "$out" "readiness.json" "r12 crlf"

  make_ready_fixture r12-schema
  "$JQ_BIN" '.schema = "fm-guard-readiness.v2"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unknown schema must refuse"
  expect_refused "$out" "fm-guard-readiness.v1" "r12 schema"
  pass "R12 CRLF/case normalization enforces and unknown schema fails closed"
}

test_registry_strict_diff_triggers_automatically() {
  local out rc
  # R16(a): unmarked brief + no readiness.json + irreversible guard added -> refuse in_scope=true
  make_ready_fixture r16-irrev ''
  rm -f "$REC/readiness.json"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"existing","tier":"C","harm":"reversible"},{"id":"new-irrev","tier":"B","harm":"irreversible"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001200 +0000' GIT_COMMITTER_DATE='1700001200 +0000' \
    rgit "$REPO" commit -q -m 'add irreversible guard'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unmarked irreversible guard addition must refuse"
  expect_refused "$out" "readiness.json" "r16a"
  "$JQ_BIN" -e '.in_scope == true' <<<"$out" >/dev/null || fail "r16a must be in_scope=true: $out"

  # R16(b): exempt-p12 allows
  printf 'Guard-design scope: exempt-p12\n' >> "$REC/brief.md"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "exempt-p12 must allow: $out"
  expect_ok "$out" false "r16b"

  # R16(c): adding reversible tier-C guard without marker stays out of scope
  make_ready_fixture r16-rev ''
  rm -f "$REC/readiness.json"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"existing","tier":"C","harm":"reversible"},{"id":"new-rev","tier":"C","harm":"reversible"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001200 +0000' GIT_COMMITTER_DATE='1700001200 +0000' \
    rgit "$REPO" commit -q -m 'add reversible tier-C guard'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "reversible tier-C guard stays out of scope: $out"
  expect_ok "$out" false "r16c"
  pass "R16 unmarked Strict registry diff triggers automatically, exempt-p12 exempts, reversible tier-C stays out of scope"
}

test_freshness_and_inputs_sha256_covers_all_inputs() {
  local out rc s0 s1
  make_ready_fixture r17a
  # Stale head_sha
  "$JQ_BIN" '.head_sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "stale head_sha must refuse"
  expect_refused "$out" "head_sha" "r17a head"

  # Stale base_sha
  make_ready_fixture r17a-base
  "$JQ_BIN" '.base_sha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "stale base_sha must refuse"
  expect_refused "$out" "base_sha" "r17a base"

  # inputs_sha256 changes on mutation of default guard-design/SKILL.md too
  make_ready_fixture r17a-default-cfg
  local fake_home="$CASE_DIR/fake-home"
  mkdir -p "$fake_home/.agents/skills/guard-design"
  printf 'default skill v1\n' > "$fake_home/.agents/skills/guard-design/SKILL.md"
  local dsha
  dsha=$(sha256_of "$fake_home/.agents/skills/guard-design/SKILL.md")
  "$JQ_BIN" --arg c "$dsha" '.config_sha256 = $c' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  out=$(HOME="$fake_home" python3 "$GATE" check --record-dir "$REC" --repo-dir "$REPO" \
    --base "$BASE" --head "$HEAD" --brief "$REC/brief.md" --auto --json) || fail "default cfg must pass: $out"
  s0=$("$JQ_BIN" -r '.inputs_sha256' <<<"$out")
  printf 'default skill v2\n' > "$fake_home/.agents/skills/guard-design/SKILL.md"
  rc=0; out=$(HOME="$fake_home" python3 "$GATE" check --record-dir "$REC" --repo-dir "$REPO" \
    --base "$BASE" --head "$HEAD" --brief "$REC/brief.md" --auto --json) || rc=$?
  expect_code 1 "$rc" "mutated default guard-design/SKILL.md must fail config_sha256"
  s1=$("$JQ_BIN" -r '.inputs_sha256' <<<"$out")
  [ "$s0" != "$s1" ] || fail "inputs_sha256 must change when default guard-design/SKILL.md changes"
  pass "R17a freshness bindings and inputs_sha256 coverage (including default config) hold"
}

test_sensitivity_controls_prove_enforcement() {
  # R13: plant controlled faults in disposable copies and prove each protection flips.
  local fault_bin out rc
  fault_bin="$TMP_ROOT/fault-bin"
  mkdir -p "$fault_bin"
  cp "$ROOT/bin/fm-review-record.py" "$fault_bin/fm-review-record.py"

  # (a) Bypass scope check -> Strict brief missing readiness falsely passes
  make_ready_fixture r13a
  rm -f "$REC/readiness.json"
  cp "$GATE" "$fault_bin/gate-a.py"
  python3 - "$fault_bin/gate-a.py" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read()
needle = 'in_scope = (scope_token == "strict") or has_readiness or reg_strict'
assert t.count(needle) == 1
open(p, "w").write(t.replace(needle, 'in_scope = False'))
PY
  rc=0; out=$(python3 "$fault_bin/gate-a.py" check --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --brief "$REC/brief.md" --config-file "$CFG" --auto --json) || rc=$?
  expect_code 0 "$rc" "R13(a) control: bypassing scope check must flip refusal to pass: $out"

  # (b) Bypass hash check -> modified case-plan.md falsely passes
  make_ready_fixture r13b
  printf '\ntampered\n' >> "$REC/case-plan.md"
  cp "$GATE" "$fault_bin/gate-b.py"
  python3 - "$fault_bin/gate-b.py" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read()
for needle in (
    'elif actual_sha and recorded != actual_sha:',
    'elif actual_sha and declared_sha != actual_sha:',
    'elif expected_plan_sha and plan_shas[0] != expected_plan_sha:',
):
    assert t.count(needle) == 1, f"needle not found: {needle}"
    t = t.replace(needle, 'elif False:')
open(p, "w").write(t)
PY
  rc=0; out=$(python3 "$fault_bin/gate-b.py" check --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --brief "$REC/brief.md" --config-file "$CFG" --auto --json) || rc=$?
  expect_code 0 "$rc" "R13(b) control: bypassing hash check must flip refusal to pass: $out"

  # (c) Bypass family check -> same-family pre-code check falsely passes
  make_ready_fixture r13c
  sed -i.bak 's/^Model:.*/Model: gemini-4-pro/' "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  cp "$GATE" "$fault_bin/gate-c.py"
  python3 - "$fault_bin/gate-c.py" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read()
needle = 'qualifying = reviewer_families - known_author_families'
assert t.count(needle) == 1
open(p, "w").write(t.replace(needle, 'qualifying = reviewer_families'))
PY
  rc=0; out=$(python3 "$fault_bin/gate-c.py" check --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --brief "$REC/brief.md" --config-file "$CFG" --auto --json) || rc=$?
  expect_code 0 "$rc" "R13(c) control: bypassing family check must flip refusal to pass: $out"

  # (d) Bypass omitted-decision-branch check -> omitted D2 falsely passes
  make_ready_fixture r13d
  "$JQ_BIN" '.decision_point_faults = [.decision_point_faults[0]]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  cp "$GATE" "$fault_bin/gate-d.py"
  python3 - "$fault_bin/gate-d.py" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read()
needle = 'missing = [did for did in declared if did not in covered]'
assert t.count(needle) == 1
open(p, "w").write(t.replace(needle, 'missing = []'))
PY
  rc=0; out=$(python3 "$fault_bin/gate-d.py" check --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --brief "$REC/brief.md" --config-file "$CFG" --auto --json) || rc=$?
  expect_code 0 "$rc" "R13(d) control: bypassing omitted-branch check must flip refusal to pass: $out"

  pass "R13 sensitivity controls prove scope, hash, family, and omitted-branch protections actively enforce"
}

fm_test_run_cases \
  test_valid_strict_fixture_passes_and_emits_inputs_sha \
  test_scope_conflicts_and_invalid_tokens_refuse \
  test_hash_missing_symlink_and_config_digest_refuse \
  test_timing_rebase_unrelated_base_and_strict_pre_code_no_waiver \
  test_pre_code_check_family_verdict_digests_and_authors \
  test_criteria_trace_full_inventory \
  test_decision_point_faults_full_inventory_and_git_symbols \
  test_unreadable_git_or_json_fails_closed \
  test_crlf_case_and_unknown_schema \
  test_registry_strict_diff_triggers_automatically \
  test_freshness_and_inputs_sha256_covers_all_inputs \
  test_sensitivity_controls_prove_enforcement -- "$@"
