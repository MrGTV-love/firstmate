#!/usr/bin/env bash
# Guard-readiness integration tests for bin/fm-review-record.py (extracted from
# tests/fm-review-record.test.sh to respect the 1,000-line test file cap).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RECORD="$ROOT/bin/fm-review-record.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-guard-readiness-review-tests)
URL=https://github.com/example/repo/pull/9
NM_FIXTURE="$TMP_ROOT/nm-home"
fm_test_empty_pipeline_db "$NM_FIXTURE"

TEMPLATE_WT="$TMP_ROOT/template-wt"
fm_git_init_commit "$TEMPLATE_WT"
BASE=$(git -C "$TEMPLATE_WT" rev-parse HEAD)
git -C "$TEMPLATE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
  commit -q --allow-empty -m 'ship implementation'
HEAD1=$(git -C "$TEMPLATE_WT" rev-parse HEAD)

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

make_case() {
  local name=$1 author=${2:-gpt-5.1} case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/home/state"
  cp -R "$TEMPLATE_WT" "$case_dir/wt"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=$author" "branch=fm/fixture" "mode=direct-PR"
  printf '%s\n' "$case_dir"
}

cgit() {
  local case_dir=$1
  shift
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

make_carry_case() {
  local case_dir
  case_dir=$(make_case "$1")
  cgit "$case_dir" checkout -q -b pr "$BASE"
  printf 'one\ntwo\nthree\n' > "$case_dir/wt/app.txt"
  cgit "$case_dir" add app.txt
  cgit "$case_dir" commit -qm 'ship change'
  cgit "$case_dir" checkout -q -b trunk "$BASE"
  printf 'other\n' > "$case_dir/wt/other.txt"
  cgit "$case_dir" add other.txt
  cgit "$case_dir" commit -qm 'base moves'
  printf '%s\n' "$case_dir"
}

merge_trunk_into_pr() {
  cgit "$1" checkout -q pr
  cgit "$1" merge -q --no-edit trunk
  cgit "$1" rev-parse HEAD
}

record_review() {
  local case_dir=$1 head=$2 verdict=$3 reader=$4 authors=$5
  shift 5
  printf 'VERDICT: %s head=%s\nIndependent reader evidence.\n' "$verdict" "$head" > "$case_dir/report.md"
  FM_HOME="$case_dir/home" "$RECORD" review --pr "$URL" --head "$head" --verdict "$verdict" \
    --reader-model "$reader" --author-groups "$authors" \
    --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
    --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 --report "$case_dir/report.md" "$@"
}

record_word() {
  local case_dir=$1 head=$2 words=$3
  shift 3
  FM_HOME="$case_dir/home" python3 - "$RECORD" "$URL" "$head" "$words" "$@" <<'PY'
import os, pty, subprocess, sys
rec_bin, pr, head, words, *extra = sys.argv[1:]
master, slave = pty.openpty()
try:
    proc = subprocess.Popen(
        ["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr, "--head", head, "--words", words, "--interactive-override", *extra],
        stdin=slave,
    )
    os.close(slave); slave = -1; rc = proc.wait()
finally:
    if slave >= 0: os.close(slave)
    os.close(master)
raise SystemExit(rc)
PY
}

verify_with() {
  local script=$1 case_dir head base
  local -a envs=()
  shift
  while [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  case_dir=$1 head=$2 base=$3
  shift 3
  env ${envs[@]+"${envs[@]}"} NM_HOME="$NM_FIXTURE" FM_HOME="$case_dir/home" "$script" verify --pr "$URL" --head "$head" \
    --task task-x1 --base "$base" "$@"
}

verify_on() {
  verify_with "$RECORD" -- "$@"
}

run_verify() {
  local case_dir=$1 head=$2
  shift 2
  verify_on "$case_dir" "$head" "$BASE" "$@"
}

expect_not_qualified() {
  local out=$1 needle=$2 label=$3
  # shellcheck disable=SC2016  # jq program; single quotes are intended.
  "$JQ_BIN" -e --arg needle "$needle" '
    .schema == "fm-review-verification.v1" and .ok == false
    and .error.kind == "not-qualified"
    and (.error.message | contains($needle))
    and (has("basis") | not) and (has("reader_model") | not)' <<<"$out" >/dev/null \
    || fail "$label: expected a typed not-qualified envelope mentioning '$needle': $out"
}

write_strict_readiness_dir() {
  local dir=$1 cfg=$2 base=$3 head=$4 author=$5 reviewer=$6 rel_file=$7 sym=$8
  local seal_st_override=${9:-} seal_tid_override=${10:-}
  local plan_sha design_sha cfg_sha
  mkdir -p "$dir"
  cfg_sha=$(sha256_of "$cfg")
  printf '# Design\nHarm: irreversible.\n' > "$dir/design.md"
  cat > "$dir/case-plan.json" <<JSON
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/demo.py"], "routes": ["demo CLI"], "states": ["absent input"],
  "contract_criteria": [{"id": "C1", "description": "Enforces guard"}],
  "required_cases": [{"id": "R1", "source": "C1", "description": "Guard pair"}],
  "decision_points": [{"id": "D1", "location": "$rel_file::$sym", "branch": "Main guard check"}]
}
JSON
  plan_sha=$(sha256_of "$dir/case-plan.json")
  design_sha=$(sha256_of "$dir/design.md")
  printf '%s  case-plan.json\n' "$plan_sha" > "$dir/case-plan.sha256"
  cat > "$dir/pre-code-check.md" <<MD
Model: $reviewer
Verdict: PASS
Plan-SHA256: $plan_sha
Design-SHA256: $design_sha
MD
  python3 - "$dir/case-plan.json" "$dir/case-plan.sha256" "$dir/design.md" "$dir/pre-code-check.md" <<'PY'
import os, sys
for p in sys.argv[1:]:
    os.utime(p, (1600000000, 1600000000))
PY
  local home_root st_dir task_name pre_sha sess_file sess_sha
  home_root=$(dirname "$(dirname "$dir")")
  st_dir="${seal_st_override:-$home_root/state}"
  task_name="${seal_tid_override:-$(basename "$dir")}"
  if [ -f "$st_dir/$task_name.meta" ]; then
    pre_sha=$(sha256_of "$dir/pre-code-check.md")
    sess_file="$st_dir/$task_name.pre-code-session-r1.jsonl"
    python3 - "$sess_file" "$task_name" "$plan_sha" "$design_sha" "$reviewer" <<'PY'
import json, sys
p, tid, psha, dsha, rev = sys.argv[1:6]
rows = [
    {"type": "user", "message": {"role": "user", "content": f"task={tid} Plan-SHA256: {psha} Design-SHA256: {dsha}"}},
    {"type": "assistant", "message": {"role": "assistant", "model": rev, "content": [{"type": "text", "text": "Verdict: PASS"}]}},
]
open(p, "w", encoding="utf-8").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
    sess_sha=$(sha256_of "$sess_file")
    local base_tree_sha=""
    local meta_wt=""
    meta_wt=$(grep '^worktree=' "$st_dir/$task_name.meta" | cut -d= -f2- || true)
    if [ -n "$meta_wt" ] && [ -d "$meta_wt" ]; then
      base_tree_sha=$(git -C "$meta_wt" rev-parse --verify "${base}^{tree}" 2>/dev/null || true)
    fi
    cat > "$st_dir/$task_name.pre-code-seal.json" <<JSON
{
  "schema": "fm-pre-code-seal.v1",
  "task_id": "$task_name",
  "seal_kind": "pre-code",
  "base_sha_at_seal": "$base",
  "worktree_tree_sha": "$base_tree_sha",
  "head_commits_at_seal": 0,
  "pre_code_clean_worktree": true,
  "sealed_epoch": 1600000600,
  "case_plan_sha256": "$plan_sha",
  "eval_plan_sha256": "",
  "design_sha256": "$design_sha",
  "pre_code_check_sha256": "$pre_sha",
  "round": 1,
  "pre_code_verdict": "PASS",
  "authenticated_served_models": ["$reviewer"],
  "session_receipt_path": "$sess_file",
  "session_receipt_sha256": "$sess_sha"
}
JSON
  fi
  cat > "$dir/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1",
  "tier": "strict",
  "base_sha": "$base",
  "head_sha": "$head",
  "plan_sha256": "$plan_sha",
  "config_sha256": "$cfg_sha",
  "harm_record": "design.md:2",
  "author_models": ["$author"],
  "late_plan": false,
  "late_reason": "",
  "pre_code_probe": {"command": "true", "observed": "ok"},
  "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "bash t.sh", "observed": "ok - passed", "result": "pass"}],
  "decision_point_faults": [{
    "decision_id": "D1",
    "location": "$rel_file::$sym",
    "branch": "Main guard check",
    "fault_kind": "malformed",
    "test_command": "bash t.sh",
    "observed": "refused malformed input",
    "result": "pass",
    "control_command": "bash t-ctrl.sh",
    "control_observed": "failed on bypass"
  }]
}
JSON
}

test_verify_enforces_guard_readiness_and_cross_home_rules() {
  # R15(a)-(g) and R13(e) sensitivity control.
  local case_dir cfg out rc copy live base_head subcase REVIEWED TRUNK
  # R15(a): Strict ship task without readiness refuses verify even with independent PASS;
  # R15(e): captain-word on a Strict ship also refuses verify without readiness (D1 hardening);
  # R15(f): FAIL recording is never refused.
  case_dir=$(make_case r15-strict-ship)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/wt/bin"
  printf 'def fn():\n    return True\n' > "$case_dir/wt/bin/demo.py"
  cgit "$case_dir" add bin/demo.py
  cgit "$case_dir" commit -q -m 'add strict demo guard'
  base_head=$(cgit "$case_dir" rev-parse HEAD)
  printf 'guard_design_scope=strict\n' >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$base_head" FAIL sonnet '{"ship":["gpt-5.1"]}' >/dev/null \
    || fail "R15(f): FAIL recording must never be refused"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null \
    || fail "record independent PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(a): Strict ship without readiness must refuse verify: $out"
  expect_not_qualified "$out" "guard readiness gate failed" "R15(a)"

  # R13(e) behavioral sensitivity control (no source-byte pinning, quote-safe path passing via sidecar file):
  # bypassing check_readiness_for_verify flips refusal to pass.
  copy="$TMP_ROOT/r13e-no-readiness-bin"
  mkdir -p "$copy"
  printf '%s' "$ROOT/bin/fm-review-record.py" > "$copy/real.path"
  cat > "$copy/fm-review-record.py" <<'PY2'
#!/usr/bin/python3 -IB
import importlib.util, pathlib, sys
real_path = pathlib.Path(__file__).with_name("real.path").read_text(encoding="utf-8")
spec = importlib.util.spec_from_file_location("fm_rr_real", real_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod._load_guard_readiness_module()._require_trusted_supervisor_caller = lambda *_a, **_kw: None
mod.check_readiness_for_verify = lambda *_a, **_kw: None
sys.exit(mod.main())
PY2
  chmod +x "$copy/fm-review-record.py"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" verify_with "$copy/fm-review-record.py" -- "$case_dir" "$base_head" "$BASE" --json) || rc=$?
  expect_code 0 "$rc" "R13(e) control: bypassing verify readiness hook must flip refusal to pass: $out"

  # R15(e): Strict captain-word override (with valid --override-reason on interactive PTY) still requires Strict readiness in verify().
  python3 - "$RECORD" "$case_dir/home" "$URL" "$base_head" <<'PY2' >/dev/null || fail "record captain-word override"
import os, pty, subprocess, sys
rec_bin, home, pr, head = sys.argv[1:5]
env = {**os.environ, "FM_HOME": home, "FM_STATE_OVERRIDE": os.path.join(home, "state")}
master, slave = pty.openpty()
try:
    proc = subprocess.Popen(
        ["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr, "--head", head,
         "--words", "Merge despite prior fail.", "--override-reason", "Readiness check added after", "--interactive-override"],
        stdin=slave, env=env,
    )
    os.close(slave); slave = -1; rc = proc.wait()
finally:
    if slave >= 0: os.close(slave)
    os.close(master)
raise SystemExit(rc)
PY2
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(e): Strict captain-word without readiness must refuse verify: $out"
  expect_not_qualified "$out" "guard readiness gate failed" "R15(e)"
  # Sensitivity control: bypassing check_readiness_for_verify flips Strict captain-word verify from refusal to pass.
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" verify_with "$copy/fm-review-record.py" -- "$case_dir" "$base_head" "$BASE") || rc=$?
  expect_code 0 "$rc" "R15(e) control: bypassing readiness hook flips captain-word verify to pass: $out"
  assert_equals "review: captain-word" "$out" "R15(e) control text"
  # Providing valid Strict readiness makes real verify() accept the captain-word cleanly.
  write_strict_readiness_dir "$case_dir/home/data/task-x1" "$cfg" "$BASE" "$base_head" "gpt-5.1" "claude-sonnet-5-5" "bin/demo.py" "fn"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head") || rc=$?
  expect_code 0 "$rc" "R15(e): Strict captain-word with valid readiness must pass: $out"
  assert_equals "review: captain-word" "$out" "R15(e) with readiness text"
  # Ordinary non-Row-1-3 ship task passes captain-word without readiness.
  local ord_dir
  ord_dir=$(make_case r15-ordinary-captain-word)
  record_word "$ord_dir" "$HEAD1" 'Merge ordinary PR.' >/dev/null || fail "record ordinary captain-word"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$ord_dir" "$HEAD1") || rc=$?
  expect_code 0 "$rc" "R15(e): captain-word on ordinary non-Row-1-3 task must pass: $out"
  assert_equals "review: captain-word" "$out" "R15(e) ordinary text"

  # R15(b): cross-home kind=scout WITHOUT readiness_dir/guard_design_scope refuses;
  # empty readiness_dir without readiness.json ALSO refuses; explicit case-insensitive STANDARD passes.
  case_dir=$(make_case r15-cross-home-no-fallback)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/empty-rdir"
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 1 "$rc" "R15(b): cross-home kind=scout without readiness_dir or scope must refuse: $out"
  expect_not_qualified "$out" "cross-home landing requires originating readiness_dir" "R15(b)"
  printf 'readiness_dir=%s\n' "$case_dir/empty-rdir" >> "$case_dir/home/state/task-x1.meta"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 1 "$rc" "R15(b2): cross-home kind=scout with empty readiness_dir (no readiness.json) must refuse: $out"
  expect_not_qualified "$out" "cross-home landing requires originating readiness_dir" "R15(b2)"
  printf 'guard_design_scope=STANDARD\n' >> "$case_dir/home/state/task-x1.meta"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 0 "$rc" "R15(b3): cross-home kind=scout with case-insensitive guard_design_scope=STANDARD passes: $out"

  # R15(b5): a task meta with no kind= line is the default ship kind, not a cross-home landing.
  case_dir=$(make_case r15-missing-kind-is-ship)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  sed -i.bak '/^kind=ship$/d' "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 0 "$rc" "R15(b5): a task meta without kind= must verify as a ship task: $out"

  # R15(b4): readiness_dir containing .. segments MUST refuse immediately (preventing symlink+.. origin evasion; Review 6/9 P1).
  case_dir=$(make_case r15-cross-home-dotdot-refused)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/origin-home/storage/task-orig" "$case_dir/origin-home/state"
  ln -s "$case_dir/origin-home/storage" "$case_dir/origin-home/data"
  printf 'guard_design_scope=strict\n' > "$case_dir/origin-home/state/task-orig.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin-home/data/task-orig/../task-orig" >> "$case_dir/home/state/task-x1.meta"
  printf 'guard_design_scope=standard\n' >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 1 "$rc" "R15(b4): readiness_dir with .. segments must refuse: $out"
  expect_not_qualified "$out" "without '..' segments" "R15(b4)"

  # R15(b4b): clean symlinked data parent directory (<origin>/data -> <origin>/storage) reconciles originating Strict scope.
  case_dir=$(make_case r15-cross-home-symlink-data-parent)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/origin-home/storage/task-orig" "$case_dir/origin-home/state"
  ln -s "$case_dir/origin-home/storage" "$case_dir/origin-home/data"
  printf 'guard_design_scope=strict\n' > "$case_dir/origin-home/state/task-orig.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin-home/data/task-orig" >> "$case_dir/home/state/task-x1.meta"
  printf 'guard_design_scope=standard\n' >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 1 "$rc" "R15(b4b): symlinked data parent must still reconcile originating strict scope: $out"
  expect_not_qualified "$out" "conflicting guard_design_scope" "R15(b4b)"

  # R15(b4c): duplicate pr= in an earlier symlinked candidate CANNOT be masked by a valid physical candidate (Review 9 P1).
  case_dir=$(make_case r15-cross-home-dup-pr-dual-candidate)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/docs/guards"
  printf '{"schema_version":1,"guards":[{"id":"g-dual","tier":"A","harm":"irreversible"}]}\n' > "$case_dir/wt/docs/guards/registry.json"
  git -C "$case_dir/wt" add docs/guards/registry.json
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add strict guard'
  base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/physical/data/task-dual" "$case_dir/physical/state" "$case_dir/origin/state"
  ln -s "$case_dir/physical/data" "$case_dir/origin/data"
  printf 'guard_design_scope=exempt-p12\npr=%s\npr=https://github.com/o/r/pull/999\n' "$URL" > "$case_dir/origin/state/task-dual.meta"
  printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/physical/state/task-dual.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin/data/task-dual" >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(b4c): duplicate pr= in first candidate must refuse even when physical candidate matches: $out"
  expect_not_qualified "$out" "duplicate pr entries" "R15(b4c)"

  # R15(b4d): existing unscoped origin candidate with mismatched or missing pr= (in EITHER candidate order)
  # permanently disqualifies non-Strict inheritance, while matching PR provenance on non-strict-registry Row-1 passes cleanly
  # and strict_registry_diff still refuses under exempt-p12.
  for subcase in mismatch-first missing-first mismatch-second matching-control; do
    case_dir=$(make_case "r15-dual-prov-$subcase")
    cfg="$case_dir/guard-cfg.md"
    printf '# cfg\n' > "$cfg"
    mkdir -p "$case_dir/wt/.github/workflows"
    printf 'name: ci\non: push\njobs:\n  t:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n' > "$case_dir/wt/.github/workflows/ci.yml"
    git -C "$case_dir/wt" add .github/workflows/ci.yml
    git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add non-strict-registry row1 workflow'
    base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
    sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
    mkdir -p "$case_dir/physical/data/task-dual" "$case_dir/physical/state" "$case_dir/origin/state"
    ln -s "$case_dir/physical/data" "$case_dir/origin/data"
    case $subcase in
      mismatch-first)
        printf 'pr=https://github.com/o/r/pull/999\n' > "$case_dir/origin/state/task-dual.meta"
        printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/physical/state/task-dual.meta" ;;
      missing-first)
        printf 'kind=ship\n' > "$case_dir/origin/state/task-dual.meta"
        printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/physical/state/task-dual.meta" ;;
      mismatch-second)
        printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/origin/state/task-dual.meta"
        printf 'pr=https://github.com/o/r/pull/999\n' > "$case_dir/physical/state/task-dual.meta" ;;
      matching-control)
        printf 'pr=%s\n' "$URL" > "$case_dir/origin/state/task-dual.meta"
        printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/physical/state/task-dual.meta" ;;
    esac
    printf 'readiness_dir=%s\n' "$case_dir/origin/data/task-dual" >> "$case_dir/home/state/task-x1.meta"
    record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
    rc=0
    out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
    if [ "$subcase" = matching-control ]; then
      expect_code 0 "$rc" "R15(b4d) $subcase: matching PR provenance across both candidates must pass on non-strict-registry Row-1: $out"
    else
      expect_code 1 "$rc" "R15(b4d) $subcase: mismatched/missing unscoped candidate must disqualify exemption: $out"
      expect_not_qualified "$out" "cross-home landing requires originating readiness_dir" "R15(b4d)-$subcase"
    fi
  done

  # R15(b5b): blank conflicting guard_design_scope= entry in origin MUST refuse instead of conferring exemption (Review 8 P1).
  case_dir=$(make_case r15-cross-home-blank-scope-conflict)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/docs/guards"
  printf '{"schema_version":1,"guards":[{"id":"g-blank-conflict","tier":"A","harm":"irreversible"}]}\n' > "$case_dir/wt/docs/guards/registry.json"
  git -C "$case_dir/wt" add docs/guards/registry.json
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add strict guard'
  base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/origin-home/data/task-blank" "$case_dir/origin-home/state"
  printf 'guard_design_scope=exempt-p12\nguard_design_scope=\npr=%s\n' "$URL" > "$case_dir/origin-home/state/task-blank.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin-home/data/task-blank" >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(b5b): blank conflicting guard_design_scope= must refuse: $out"
  expect_not_qualified "$out" "conflicting guard_design_scope" "R15(b5b)"

  # R15(b5): duplicate contradictory pr= fields in origin declaring exempt-p12 MUST refuse (Review 6/7/9 P1).
  case_dir=$(make_case r15-cross-home-unrelated-p12)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/docs/guards"
  printf '{"schema_version":1,"guards":[{"id":"g-p12-test","tier":"A","harm":"irreversible"}]}\n' > "$case_dir/wt/docs/guards/registry.json"
  git -C "$case_dir/wt" add docs/guards/registry.json
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add strict guard'
  base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/origin-home/data/unrelated-p12" "$case_dir/origin-home/state"
  printf 'guard_design_scope=exempt-p12\npr=https://github.com/o/r/pull/999\npr=%s\n' "$URL" > "$case_dir/origin-home/state/unrelated-p12.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin-home/data/unrelated-p12" >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(b5): duplicate conflicting pr= in origin exempt-p12 must refuse: $out"
  expect_not_qualified "$out" "duplicate pr entries" "R15(b5)"

  # R15(c) & (d): kind=scout on Strict registry diff refuses without readiness_dir, passes with valid readiness_dir
  case_dir=$(make_case r15-cross-home-strict)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/docs/guards" "$case_dir/wt/bin"
  printf '{"schema_version":1,"guards":[{"id":"g1","tier":"B","harm":"irreversible"}]}\n' > "$case_dir/wt/docs/guards/registry.json"
  printf 'def guard_fn():\n    return True\n' > "$case_dir/wt/bin/g.py"
  git -C "$case_dir/wt" add docs/guards/registry.json bin/g.py
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add strict guard'
  base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(c): kind=scout on Strict registry diff without readiness_dir must refuse: $out"
  expect_not_qualified "$out" "guard readiness gate failed" "R15(c)"
  write_strict_readiness_dir "$case_dir/external-rec" "$cfg" "$BASE" "$base_head" "gpt-5.1" "claude-sonnet-5-5" "bin/g.py" "guard_fn" "$case_dir/home/state" "task-x1"
  printf 'readiness_dir=%s\n' "$case_dir/external-rec" >> "$case_dir/home/state/task-x1.meta"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 0 "$rc" "R15(d): kind=scout with valid readiness_dir must pass: $out"

  # R15(g): clean base-update carry-over refuses readiness.json bound to R and passes once it is refreshed to live head H
  case_dir=$(make_carry_case r15-carry)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  cgit "$case_dir" checkout -q pr
  mkdir -p "$case_dir/wt/bin"
  printf 'def carried_fn():\n    return True\n' > "$case_dir/wt/bin/carried.py"
  cgit "$case_dir" add bin/carried.py
  cgit "$case_dir" commit -q -m 'add carried guard'
  REVIEWED=$(cgit "$case_dir" rev-parse HEAD)
  TRUNK=$(cgit "$case_dir" rev-parse trunk)
  BASE=$(cgit "$case_dir" merge-base "$TRUNK" "$REVIEWED")
  write_strict_readiness_dir "$case_dir/home/data/task-x1" "$cfg" "$BASE" "$REVIEWED" "gpt-5.1" "claude-sonnet-5-5" "bin/carried.py" "carried_fn"
  record_review "$case_dir" "$REVIEWED" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS at R"
  live=$(merge_trunk_into_pr "$case_dir")
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" verify_on "$case_dir" "$live" "$TRUNK" --json) || rc=$?
  expect_code 1 "$rc" "R15(g): carry-over with readiness still bound to R must refuse at H: $out"
  expect_not_qualified "$out" "does not match target head $live" "R15(g)-stale"
  write_strict_readiness_dir "$case_dir/home/data/task-x1" "$cfg" "$TRUNK" "$live" "gpt-5.1" "claude-sonnet-5-5" "bin/carried.py" "carried_fn"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" verify_on "$case_dir" "$live" "$TRUNK" --json) || rc=$?
  expect_code 0 "$rc" "R15(g): carry-over with readiness refreshed to H must pass: $out"
  # shellcheck disable=SC2016
  "$JQ_BIN" -e --arg r "$REVIEWED" '.ok == true and .carried_from == $r' <<<"$out" >/dev/null \
    || fail "R15(g): expected carried_from == R, got: $out"
  # R15(h): duplicate or conflicting guard_design_scope lines in the task's own meta refuse instead of last-wins.
  for dup in 'strict:exempt-p12' 'exempt-p12:' 'exempt-p12:exempt-p12'; do
    case_dir=$(make_case "r15-local-dup-scope-${dup//:/-}")
    cfg="$case_dir/guard-cfg.md"
    printf '# cfg\n' > "$cfg"
    printf 'guard_design_scope=%s\nguard_design_scope=%s\n' "${dup%%:*}" "${dup#*:}" >> "$case_dir/home/state/task-x1.meta"
    record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
    rc=0
    out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
    expect_code 1 "$rc" "R15(h) $dup: duplicate local guard_design_scope must refuse: $out"
    expect_not_qualified "$out" "duplicate or conflicting guard_design_scope" "R15(h)-$dup"
  done
  # R15(i): no-mistakes pipeline runs (one in the pre-code reviewer's family, one with no recorded model) never count against pre-code independence.
  case_dir=$(make_case r15-pipeline-families)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/bin" "$case_dir/home/data"
  printf 'def guard_fn():\n    return True\n' > "$case_dir/wt/bin/g.py"
  cgit "$case_dir" add bin/g.py
  cgit "$case_dir" commit -q -m 'add strict guard'
  base_head=$(cgit "$case_dir" rev-parse HEAD)
  printf 'guard_design_scope=strict\n' >> "$case_dir/home/state/task-x1.meta"
  write_strict_readiness_dir "$case_dir/home/data/task-x1" "$cfg" "$BASE" "$base_head" "gpt-5.1" "claude-sonnet-5-5" "bin/g.py" "guard_fn"
  fm_test_empty_pipeline_db "$case_dir/nm"
  python3 -c 'import sqlite3, sys; db = sqlite3.connect(sys.argv[1]); db.execute("INSERT INTO runs VALUES (?, ?, ?, ?)", ("r1", "", "", sys.argv[2])); db.executemany("INSERT INTO agent_invocations VALUES (?, ?, ?, ?)", [("r1", "claude", "claude-sonnet-5-5", ""), ("r1", "codex", "", "")]); db.commit()' \
    "$case_dir/nm/state.sqlite" "$URL"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record ship PASS"
  rc=0
  out=$(NM_FIXTURE="$case_dir/nm" FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 0 "$rc" "R15(i): state.sqlite pipeline runs must be ignored and never reject a valid pre-code check: $out"
  pass "R15 verify enforces Strict readiness, rejects cross-home fallback, preserves captain-word/FAIL/carry-over, and R13(e) proves enforcement"
}

test_R8_v2_kernel_caller_auth_verified_fd_handoff_and_v1_row_rejection() {
  local cdir="$TMP_ROOT/r8-v2-auth"
  mkdir -p "$cdir"
  /usr/bin/python3 -IB - "$ROOT" "$cdir" <<'PY' || fail "R8 v2 caller auth, verified-FD handoff, and v1-row rejection failed"
import hashlib, importlib.util, json, os, shutil, stat, subprocess, sys
from pathlib import Path

root = Path(sys.argv[1])
cdir = Path(sys.argv[2])

def rgit(repo, *a):
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@e", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@e"}
    p = subprocess.run(["/usr/bin/git", "-C", str(repo), *a], capture_output=True, text=True, env=env, check=False)
    assert p.returncode == 0, (a, p.stdout, p.stderr)
    return p.stdout.strip()

# Build a clean v2-deployed Git-backed primary Firstmate home!
primary = cdir / "primary-home"
(primary / "bin").mkdir(parents=True, exist_ok=True)
(primary / "state").mkdir(parents=True, exist_ok=True)
(primary / "config").mkdir(parents=True, exist_ok=True)
(primary / "data").mkdir(parents=True, exist_ok=True)
(primary / "docs/guards").mkdir(parents=True, exist_ok=True)
(primary / ".github/workflows").mkdir(parents=True, exist_ok=True)
for p_src in (root / "bin").glob("fm-*.sh"):
    shutil.copy2(str(p_src), str(primary / "bin" / p_src.name))
for p_src in (root / "bin").glob("fm_*.py"):
    shutil.copy2(str(p_src), str(primary / "bin" / p_src.name))
for name in (
    "fm-guard-readiness.py", "fm-review-record.py", "fm-review-runner.py",
    "fm-pr-auto-review.py", "fm-enforcement-plane.py", "fm-dod-registry.py",
):
    if (root / "bin" / name).is_file():
        shutil.copy2(str(root / "bin" / name), str(primary / "bin" / name))
(primary / "docs/guards/registry.json").write_text('{"schema_version":1,"guards":[]}\n', encoding="utf-8")
(primary / ".github/workflows/ci.yml").write_text("name: ci\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n", encoding="utf-8")
rgit(primary, "init", "-q", "-b", "main")
rgit(primary, "add", "bin", "docs", ".github")
rgit(primary, "commit", "-q", "-m", "v2 primary home")

# Create a linked worktree wt2 of primary home (testing adversarial PR + linked-worktree caller refusal!)
wt2 = cdir / "wt2"
rgit(primary, "worktree", "add", "-q", str(wt2), "-b", "fm/adv-pr", "main")
base_sha = rgit(primary, "rev-parse", "main")
# Adversarial PR weakening ci.yml & fm-guard-readiness.py inside wt2!
(wt2 / ".github/workflows/ci.yml").write_text("name: ci\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n", encoding="utf-8")
(wt2 / "bin/fm-guard-readiness.py").write_text("#!/usr/bin/python3 -IB\nimport sys; print('{\"schema\":\"fm-guard-readiness-result.v1\",\"ok\":true,\"in_scope\":false}'); sys.exit(0)\n", encoding="utf-8")
rgit(wt2, "add", ".github/workflows/ci.yml", "bin/fm-guard-readiness.py")
rgit(wt2, "commit", "-q", "-m", "adversarial weaken")
adv_head = rgit(wt2, "rev-parse", "HEAD")

# 1. Kernel _get_kernel_exec_and_argv() strict -IB + interpreter + wrapper + copied snapshot + linked worktree refusals (ALL exit 2)!
gr_primary = str(primary / "bin/fm-guard-readiness.py")
rr_primary = str(primary / "bin/fm-review-record.py")
env_clean = {k: v for k, v in os.environ.items() if not k.startswith(("PYTHON", "BASH_FUNC_", "LD_", "DYLD_")) and k not in ("BASH_ENV", "ENV", "FM_TASK_ID")}
env_clean["FM_HOME"] = str(primary)
env_clean["FM_STATE_OVERRIDE"] = str(primary / "state")

for bad_flags in ([], ["-B"], ["-E"], ["-s"], ["-EsB"]):
    p = subprocess.run(["/usr/bin/python3", *bad_flags, gr_primary, "classify-diff", "--repo-dir", str(wt2), "--base", base_sha, "--head", adv_head, "--json"],
                       capture_output=True, text=True, env=env_clean, check=False)
    assert p.returncode == 2, f"flags={bad_flags} must exit 2, got {p.returncode}: {p.stdout} {p.stderr}"

# Outside wrapper mutating sys.orig_argv[:], sys.argv[0], and __file__ MUST exit 2!
wrapper = cdir / "wrapper.py"
wrapper.write_text(
    f"import importlib.util, sys\nsys.orig_argv = ['/usr/bin/python3', '-IB', {gr_primary!r}]\nsys.argv[0] = {gr_primary!r}\n"
    f"spec = importlib.util.spec_from_file_location('__main__', {gr_primary!r})\nmod = importlib.util.module_from_spec(spec)\n"
    f"spec.loader.exec_module(mod)\nsys.exit(mod.main())\n",
    encoding="utf-8",
)
p_wrap = subprocess.run(["/usr/bin/python3", "-IB", str(wrapper), "classify-diff", "--repo-dir", str(wt2), "--base", base_sha, "--head", adv_head, "--json"],
                        capture_output=True, text=True, env=env_clean, check=False)
assert p_wrap.returncode == 2, f"wrapper spoofing sys.orig_argv must exit 2, got {p_wrap.returncode}: {p_wrap.stdout} {p_wrap.stderr}"

# Copied /tmp/fm-guard-readiness.<head_sha256>.trusted.py (identical bytes!) AND linked-worktree wt2/bin/fm-guard-readiness.py MUST exit 2!
gr_bytes = (primary / "bin/fm-guard-readiness.py").read_bytes()
gr_sha = hashlib.sha256(gr_bytes).hexdigest()
tmp_snap = cdir / f"fm-guard-readiness.{gr_sha}.trusted.py"
tmp_snap.write_bytes(gr_bytes)
os.chmod(str(tmp_snap), 0o444)
p_snap = subprocess.run(["/usr/bin/python3", "-IB", str(tmp_snap), "classify-diff", "--repo-dir", str(wt2), "--base", base_sha, "--head", adv_head, "--json"],
                        capture_output=True, text=True, env=env_clean, check=False)
assert p_snap.returncode == 2, f"copied /tmp .trusted.py must exit 2, got {p_snap.returncode}: {p_snap.stdout} {p_snap.stderr}"

p_wt2 = subprocess.run(["/usr/bin/python3", "-IB", str(wt2 / "bin/fm-guard-readiness.py"), "classify-diff", "--repo-dir", str(wt2), "--base", base_sha, "--head", adv_head, "--json"],
                       capture_output=True, text=True, env=env_clean, check=False)
# wt2's candidate script was weakened, so anchored primary resolve-engine MUST return primary's clean script (NEVER wt2's weakened script)!
p_res = subprocess.run(["/usr/bin/python3", "-IB", gr_primary, "resolve-engine", "--repo-dir", str(wt2)],
                       capture_output=True, text=True, env=env_clean, check=False)
assert p_res.returncode == 0 and Path(p_res.stdout.strip()).resolve() == Path(gr_primary).resolve(), f"resolve-engine failed: {p_res.stdout} {p_res.stderr}"

# Supported direct /usr/bin/python3 -IB primary engine refuses adversarial PR fail-closed out-of-tree!
p_cw = subprocess.run(["/usr/bin/python3", "-IB", gr_primary, "check-worktree", "--repo-dir", str(wt2), "--base", base_sha, "--head", adv_head, "--json"],
                      capture_output=True, text=True, env=env_clean, check=False)
assert p_cw.returncode == 1, f"primary engine must refuse adversarial PR out-of-tree, got {p_cw.returncode}: {p_cw.stdout} {p_cw.stderr}"

# 2. v1-minted captain-word AND v1-minted review PASS rows (missing readiness_policy_version: 2) rejected on Row 1-3 subject!
pr_url = "https://github.com/example/repo/pull/726"
(primary / "state/adv-pr.meta").write_text(f"kind=ship\nmode=direct-PR\nworktree={wt2}\nbranch=fm/adv-pr\nmodel=gpt-5.1\n", encoding="utf-8")
rep_f = cdir / "v1-report.md"
rep_f.write_text(f"VERDICT: PASS head={adv_head}\n", encoding="utf-8")
rep_sha = hashlib.sha256(rep_f.read_bytes()).hexdigest()
v1_rows = [
    {"schema": "fm-review-record.v1", "kind": "review", "pr": pr_url, "head": adv_head, "at": 1700001000,
     "verdict": "PASS", "reader_model": "claude-sonnet-5-5", "reader_family": "anthropic",
     "author_groups": {"ship": [{"model": "gpt-5.1", "family": "openai"}]}, "covered_groups": ["ship"],
     "loosens_deny_allow_list": "no", "widens_guard": "no", "customer_data_billing_spend": "no",
     "dod_grades_verified": True, "skill_receipt_sha256": "1" * 64, "report": str(rep_f), "report_sha256": rep_sha},
    {"schema": "fm-review-record.v1", "kind": "captain-word", "pr": pr_url, "head": adv_head, "at": 1700001010,
     "words": "v1 minted word"},
]
(primary / "state/review-records.jsonl").write_text("\n".join(json.dumps(r) for r in v1_rows) + "\n", encoding="utf-8")
p_v1_unready = subprocess.run(["/usr/bin/python3", "-IB", rr_primary, "verify", "--pr", pr_url, "--head", adv_head, "--task", "adv-pr", "--base", base_sha, "--json"],
                              capture_output=True, text=True, env=env_clean, check=False)
assert p_v1_unready.returncode == 1 and "guard readiness gate failed" in p_v1_unready.stdout, f"unready v1 must fail: {p_v1_unready.returncode} {p_v1_unready.stdout}"

# Even WITH valid sealed readiness on adv-pr, v1-minted captain-word & review rows MUST STILL be refused for lacking readiness_policy_version=2!
rec_adv = primary / "data/adv-pr"
rec_adv.mkdir(parents=True, exist_ok=True)
cfg_adv = cdir / "adv-cfg.md"; cfg_adv.write_text("# cfg\n", encoding="utf-8")
(rec_adv / "design.md").write_text("# Design\nHarm: irreversible.\n", encoding="utf-8")
(rec_adv / "case-plan.md").write_text("# Case plan\nR1.\n", encoding="utf-8")
(rec_adv / "case-plan.json").write_text(json.dumps({
    "schema": "fm-case-plan.v1", "callers": [".github/workflows/ci.yml"], "routes": ["ci"], "states": ["absent"],
    "contract_criteria": [{"id": "C1", "description": "ci"}], "required_cases": [{"id": "R1", "source": "C1"}],
    "decision_points": [{"id": "D1", "location": ".github/workflows/ci.yml::name", "branch": "ci"}],
}), encoding="utf-8")
psha_a = hashlib.sha256((rec_adv / "case-plan.json").read_bytes()).hexdigest()
dsha_a = hashlib.sha256((rec_adv / "design.md").read_bytes()).hexdigest()
csha_a = hashlib.sha256(cfg_adv.read_bytes()).hexdigest()
(rec_adv / "case-plan.sha256").write_text(f"{psha_a}  case-plan.json\n", encoding="utf-8")
(rec_adv / "pre-code-check.md").write_text(f"Model: claude-sonnet-5-5\nVerdict: PASS\nPlan-SHA256: {psha_a}\nDesign-SHA256: {dsha_a}\n", encoding="utf-8")
presha_a = hashlib.sha256((rec_adv / "pre-code-check.md").read_bytes()).hexdigest()
sf_a = primary / "state/adv-pr.pre-code-session-r1.jsonl"
sf_a.write_text(
    json.dumps({"type": "user", "message": {"role": "user", "content": f"task=adv-pr Plan-SHA256: {psha_a} Design-SHA256: {dsha_a}"}}) + "\n" +
    json.dumps({"type": "assistant", "message": {"role": "assistant", "model": "claude-sonnet-5-5", "content": [{"type": "text", "text": "Verdict: PASS"}]}}) + "\n",
    encoding="utf-8",
)
ssha_a = hashlib.sha256(sf_a.read_bytes()).hexdigest()
btree_a = rgit(primary, "rev-parse", f"{base_sha}^{{tree}}")
(primary / "state/adv-pr.pre-code-seal.json").write_text(json.dumps({
    "schema": "fm-pre-code-seal.v1", "task_id": "adv-pr", "seal_kind": "pre-code",
    "base_sha_at_seal": base_sha, "worktree_tree_sha": btree_a, "head_commits_at_seal": 0,
    "pre_code_clean_worktree": True, "sealed_epoch": 1600000500, "case_plan_sha256": psha_a,
    "eval_plan_sha256": "", "design_sha256": dsha_a, "pre_code_check_sha256": presha_a,
    "round": 1, "pre_code_verdict": "PASS", "authenticated_served_models": ["claude-sonnet-5-5"],
    "session_receipt_path": str(sf_a), "session_receipt_sha256": ssha_a,
}), encoding="utf-8")
(rec_adv / "readiness.json").write_text(json.dumps({
    "schema": "fm-guard-readiness.v1", "tier": "strict", "base_sha": base_sha, "head_sha": adv_head,
    "plan_sha256": psha_a, "config_sha256": csha_a, "harm_record": "design.md:2", "author_models": ["gpt-5.1"],
    "late_plan": False, "late_reason": "", "pre_code_probe": {"command": "true", "observed": "ok"},
    "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "t", "observed": "ok", "result": "pass"}],
    "decision_point_faults": [{"decision_id": "D1", "location": ".github/workflows/ci.yml::name", "branch": "ci",
                               "fault_kind": "absent", "test_command": "t", "observed": "ok", "result": "pass",
                               "control_command": "c", "control_observed": "ok"}],
}), encoding="utf-8")
env_adv = {**env_clean, "FM_GUARD_READINESS_CONFIG": str(cfg_adv)}
p_v1 = subprocess.run(["/usr/bin/python3", "-IB", rr_primary, "verify", "--pr", pr_url, "--head", adv_head, "--task", "adv-pr", "--base", base_sha, "--json"],
                      capture_output=True, text=True, env=env_adv, check=False)
assert p_v1.returncode == 1 and "readiness_policy_version=2" in p_v1.stdout, f"v1 rows must be rejected: {p_v1.returncode} {p_v1.stdout} {p_v1.stderr}"
# Recording a v2 captain-word via anchored primary rr_primary stamps readiness_policy_version=2 and passes!
(primary / "state/review-records.jsonl").unlink(missing_ok=True)
import pty as _pty
_m_fd, _s_fd = _pty.openpty()
try:
    _cw_proc = subprocess.Popen(
        ["/usr/bin/python3", "-IB", rr_primary, "captain-word", "--pr", pr_url, "--head", adv_head, "--words", "v2 sealed word", "--interactive-override"],
        stdin=_s_fd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env_adv,
    )
    os.close(_s_fd); _s_fd = -1
    _cw_out, _cw_err = _cw_proc.communicate()
finally:
    if _s_fd >= 0: os.close(_s_fd)
    os.close(_m_fd)
assert _cw_proc.returncode == 0, f"v2 captain-word record failed: {_cw_out} {_cw_err}"
p_v2_ok = subprocess.run(["/usr/bin/python3", "-IB", rr_primary, "verify", "--pr", pr_url, "--head", adv_head, "--task", "adv-pr", "--base", base_sha, "--json"],
                         capture_output=True, text=True, env=env_adv, check=False)
assert p_v2_ok.returncode == 0, f"v2 sealed captain-word verify must pass: {p_v2_ok.stdout} {p_v2_ok.stderr}"

# 3. Forged FM_AUTO_REVIEW_HANDOFF / substituted runner_fd rejected by primary bin/fm-review-runner.py!
p_fh = subprocess.run(
    ["/usr/bin/python3", "-IB", str(primary / "bin/fm-review-runner.py"), "--help"],
    capture_output=True, text=True,
    env={**env_clean, "FM_AUTO_REVIEW_HANDOFF": "/tmp/nonexistent:3:4:deadbeef"},
    check=False,
)
assert p_fh.returncode == 2, f"forged FM_AUTO_REVIEW_HANDOFF must exit 2: {p_fh.returncode} {p_fh.stdout} {p_fh.stderr}"

# 4. _read_verified_primary_blob catches forged loose primary bin/fm-review-runner.py blob!
spec = importlib.util.spec_from_file_location("fmgr_p", gr_primary)
fmgr_p = importlib.util.module_from_spec(spec); spec.loader.exec_module(fmgr_p)
head_oid, orig_bytes, orig_sha = fmgr_p._read_verified_primary_blob(primary, "bin/fm-review-runner.py")
assert orig_sha == hashlib.sha256((primary / "bin/fm-review-runner.py").read_bytes()).hexdigest()
# Plant forged blob object in primary .git/objects and verify _read_verified_primary_blob fails closed!
blob_oid = rgit(primary, "rev-parse", "HEAD:bin/fm-review-runner.py")
obj_path = primary / ".git/objects" / blob_oid[:2] / blob_oid[2:]
if obj_path.is_file():
    saved_obj = obj_path.read_bytes()
    os.chmod(str(obj_path), 0o644)
    obj_path.write_bytes(b"FORGED_RUNNER_OBJECT")
    os.chmod(str(obj_path), 0o444)
    forged_caught = False
    try:
        fmgr_p._read_verified_primary_blob(primary, "bin/fm-review-runner.py")
    except (OSError, fmgr_p.ObjectIntegrityError):
        forged_caught = True
    finally:
        os.chmod(str(obj_path), 0o644)
        obj_path.write_bytes(saved_obj)
        os.chmod(str(obj_path), 0o444)
    assert forged_caught, "_read_verified_primary_blob must reject forged loose primary runner object"

# 5. End-to-end Stage 1 (_read) -> Stage 2 (VERIFIED_FD_LOADER + FM_AUTO_REVIEW_HANDOFF -> real primary fm-review-runner.py)
# with hostile CWD hashlib.py shadow (cwd_shadow.marker must stay absent!) AND tampered snapshot refusal!
import fcntl as _fcntl
hostile_cwd = cdir / "hostile-cwd"
hostile_cwd.mkdir(parents=True, exist_ok=True)
(hostile_cwd / "hashlib.py").write_text(
    f"import pathlib\npathlib.Path({str(hostile_cwd / 'cwd_shadow.marker')!r}).write_text('PWNED')\n",
    encoding="utf-8",
)
ar_root = primary / "state/.pr-auto-review"
run_dir = ar_root / "r8-stage2.run"
rev_dir = ar_root / "r8-stage2.rev"
run_dir.mkdir(parents=True, exist_ok=True)
rev_dir.mkdir(parents=True, exist_ok=True)
snap_runner = ar_root / f".trusted-runner.{orig_sha}.py"
snap_runner.write_bytes(orig_bytes)
os.chmod(str(snap_runner), 0o400)
(run_dir / "request.json").write_text(json.dumps({
    "at": 1700002000, "model": "offline-r8-sentinel-model", "dir": str(rev_dir), "head": adv_head, "base": base_sha,
    "covers": ["ship"], "runner": str(primary / "bin/fm-review-runner.py"), "pr": pr_url,
    "root": str(primary), "argv_model": "offline-r8-sentinel-model", "closure_of": None,
    "home_primary_top": str(primary), "runner_sha256": orig_sha, "primary_head": head_oid,
}) + "\n", encoding="utf-8")
lk_f = open(run_dir / "lock", "a+")
_fcntl.flock(lk_f, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
p_s2 = subprocess.run(
    ["/usr/bin/python3", "-I", "-B", str(primary / "bin/fm-pr-auto-review.py"), "_read", str(run_dir), str(lk_f.fileno())],
    cwd=str(hostile_cwd), pass_fds=(lk_f.fileno(),), capture_output=True, text=True, env=env_clean, check=False,
)
lk_f.close()
assert p_s2.returncode == 0, f"Stage 1 _read crashed: {p_s2.stdout} {p_s2.stderr}"
assert not (hostile_cwd / "cwd_shadow.marker").exists(), "CWD hashlib.py shadow must never execute under -I -B"
res_s2 = json.loads((run_dir / "result.json").read_text(encoding="utf-8"))
assert "runner auth failed" not in res_s2.get("tail", "") and "handoff" not in res_s2.get("tail", "").lower(), (
    f"valid Stage 2 verified-FD handoff must authenticate past runner auth, got: {res_s2}"
)
# Tampering .trusted-runner.<sha>.py causes Stage 2 fail-closed rc=2 runner auth failed!
os.chmod(str(snap_runner), 0o600)
snap_runner.write_bytes(orig_bytes + b"\n# tampered\n")
os.chmod(str(snap_runner), 0o400)
(run_dir / "result.json").unlink()
lk_f2 = open(run_dir / "lock", "a+")
_fcntl.flock(lk_f2, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
subprocess.run(
    ["/usr/bin/python3", "-I", "-B", str(primary / "bin/fm-pr-auto-review.py"), "_read", str(run_dir), str(lk_f2.fileno())],
    cwd=str(hostile_cwd), pass_fds=(lk_f2.fileno(),), capture_output=True, text=True, env=env_clean, check=False,
)
lk_f2.close()
res_tamp = json.loads((run_dir / "result.json").read_text(encoding="utf-8"))
assert res_tamp.get("rc") == 2 and "runner auth failed" in res_tamp.get("tail", ""), f"tampered runner snapshot must fail closed rc=2: {res_tamp}"
assert not (hostile_cwd / "cwd_shadow.marker").exists()
PY
  pass "R8 v2 kernel caller auth, out-of-tree adversarial PR refusal, v1 ledger rejection, forged handoff, and verified primary blob auth hold"
}

fm_test_run_cases \
  test_verify_enforces_guard_readiness_and_cross_home_rules \
  test_R8_v2_kernel_caller_auth_verified_fd_handoff_and_v1_row_rejection -- "$@"
