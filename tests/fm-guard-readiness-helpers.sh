#!/usr/bin/env bash
# Shared fixtures and test helpers for tests/fm-guard-readiness.test.sh.

rgit() {
  local repo=$1; shift
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

sha256_of() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

set_mtime() {
  python3 -c 'import os,sys; t=int(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$1" "$2"
}

expect_code() {
  local want=$1 got=$2 label=$3
  if [ "$got" -ne "$want" ]; then
    fail "$label: expected exit $want, got $got"
  fi
}

expect_ok() {
  local json=$1 want_scope=$2 label=$3
  # shellcheck disable=SC2016 # jq expression
  "$JQ_BIN" -e --argjson sc "$want_scope" '.schema == "fm-guard-readiness-result.v1" and .ok == true and .in_scope == $sc' <<<"$json" >/dev/null \
    || fail "$label: expected ok=true in_scope=$want_scope, got: $json"
}

rehash_plan() {
  local sha_mtime=${1:-1700000500} check_mtime=${2:-1700000600} jq_extra=${3:-} ps
  ps=$(sha256_of "$REC/case-plan.json")
  printf '%s  case-plan.json\n' "$ps" > "$REC/case-plan.sha256"
  sed -i.bak "s/^Plan-SHA256:.*/Plan-SHA256: $ps/" "$REC/pre-code-check.md"
  set_mtime "$REC/case-plan.sha256" "$sha_mtime"
  set_mtime "$REC/pre-code-check.md" "$check_mtime"
  # shellcheck disable=SC2016 # jq expression
  "$JQ_BIN" --arg p "$ps" ".plan_sha256 = \$p${jq_extra}" "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
}

expect_refused() {
  local json=$1 needle=$2 label=$3
  "$JQ_BIN" -e '.schema == "fm-guard-readiness-result.v1" and .ok == false' <<<"$json" >/dev/null \
    || fail "$label: expected ok=false, got: $json"
  if [ -n "$needle" ]; then
    printf '%s' "$json" | grep -qF "$needle" \
      || fail "$label: expected reason containing '$needle', got: $json"
  fi
}

make_ready_fixture() {
  local name=$1 scope_val=${2-strict}
  CASE_DIR="$TMP_ROOT/$name"
  REPO="$CASE_DIR/repo"
  REC="$CASE_DIR/record"
  CFG="$CASE_DIR/guard-design-skill.md"
  SCOPE_ARG="$scope_val"
  mkdir -p "$REPO/bin" "$REPO/docs/guards" "$REC"
  rgit "$REPO" init -q -b main
  printf '# baseline\n' > "$REPO/README.md"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[]}
JSON
  rgit "$REPO" add README.md docs/guards/registry.json
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' \
    rgit "$REPO" commit -q -m 'base commit'
  BASE=$(rgit "$REPO" rev-parse HEAD)

  printf '# guard-design fixture skill\n' > "$CFG"
  CFG_SHA=$(sha256_of "$CFG")

  cat > "$REC/design.md" <<'MD'
# Demo guard design
Harm: irreversible data loss if bypassed.
MD
  cat > "$REC/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/demo.py"], "routes": ["demo CLI"], "states": ["absent input"],
  "contract_criteria": [
    {"id": "C1", "description": "check_a rejects false"},
    {"id": "C2", "description": "check_b enforces strict bound"}
  ],
  "required_cases": [
    {"id": "R1", "source": "C1", "description": "check_a empty vs non-empty"},
    {"id": "R2", "source": "C2", "description": "check_b negative vs positive"}
  ],
  "decision_points": [
    {"id": "D1", "location": "bin/demo.py::check_a", "branch": "Rejects empty input"},
    {"id": "D2", "location": "bin/demo.py::check_b", "branch": "Rejects negative value"}
  ]
}
JSON
  PLAN_SHA=$(sha256_of "$REC/case-plan.json")
  DESIGN_SHA=$(sha256_of "$REC/design.md")
  printf '%s  case-plan.json\n' "$PLAN_SHA" > "$REC/case-plan.sha256"
  cat > "$REC/pre-code-check.md" <<MD
Model: openai-codex/gpt-6.1-terra
Verdict: PASS
Plan-SHA256: $PLAN_SHA
Design-SHA256: $DESIGN_SHA

Independent pre-code check passed.
MD
  set_mtime "$REC/case-plan.json" 1700000500
  set_mtime "$REC/case-plan.sha256" 1700000500
  set_mtime "$REC/design.md" 1700000500
  set_mtime "$REC/pre-code-check.md" 1700000600

  cat > "$REPO/bin/demo.py" <<'PY'
def check_a(x):
    return bool(x) and x != "bad"

def check_b(n):
    return isinstance(n, int) and n > 0
PY
  rgit "$REPO" add bin/demo.py
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' \
    rgit "$REPO" commit -q -m 'implement demo guard'
  HEAD=$(rgit "$REPO" rev-parse HEAD)

  cat > "$REC/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1",
  "tier": "strict",
  "base_sha": "$BASE",
  "head_sha": "$HEAD",
  "plan_sha256": "$PLAN_SHA",
  "config_sha256": "$CFG_SHA",
  "harm_record": "design.md:2",
  "author_models": ["claude-opus-5-5"],
  "late_plan": false,
  "late_reason": "",
  "pre_code_probe": {
    "command": "python3 bin/demo.py",
    "observed": "demo probe succeeded"
  },
  "criteria_trace": [
    {
      "id": "C1",
      "plan_row": "R1",
      "test_command": "bash tests/demo.test.sh test_a",
      "observed": "ok - empty rejected",
      "result": "pass"
    },
    {
      "id": "C2",
      "plan_row": "R2",
      "test_command": "bash tests/demo.test.sh test_b",
      "observed": "ok - negative rejected",
      "result": "pass"
    }
  ],
  "decision_point_faults": [
    {
      "decision_id": "D1",
      "location": "bin/demo.py::check_a",
      "branch": "Empty input refusal",
      "fault_kind": "absent",
      "test_command": "bash tests/demo.test.sh test_a_fault",
      "observed": "refused absent input",
      "result": "pass",
      "control_command": "bash tests/demo.test.sh test_a_ctrl",
      "control_observed": "bypassed assertion failed"
    },
    {
      "decision_id": "D2",
      "location": "bin/demo.py::check_b",
      "branch": "Negative count refusal",
      "fault_kind": "malformed",
      "test_command": "bash tests/demo.test.sh test_b_fault",
      "observed": "refused negative value",
      "result": "pass",
      "control_command": "bash tests/demo.test.sh test_b_ctrl",
      "control_observed": "bypassed assertion failed"
    }
  ]
}
JSON
}

run_gate() {
  local extra=("$@")
  local args=(/usr/bin/python3 -IB "$GATE" check --json --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --config-file "$CFG")
  if [ -n "${SCOPE_ARG:-}" ]; then
    args+=(--scope "$SCOPE_ARG")
  fi
  "${args[@]}" "${extra[@]}"
}
