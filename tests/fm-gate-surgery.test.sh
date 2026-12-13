#!/usr/bin/env bash
# Behavior tests for Step 2 Gate Surgery (2A intake path narrowing, 2B monotonic
# .meta round counters + hard 2-round cap / tie-break / silent quarantine,
# 2C DoD tag auto-normalization, standard ship Contract Review NOT RUN acceptance,
# and deterministic evidence-manifest.json + Cold Verifier auto-staging).
# shellcheck disable=SC2016
set -euo pipefail

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

GATE="$ROOT/bin/fm-guard-readiness.py"
CHECK_CONTRACT="$ROOT/skills/define-done-and-grading/scripts/check_contract.py"
DOD_REG="$ROOT/bin/fm-dod-registry.py"
PREPUSH_BIN="$ROOT/bin/fm-prepush-check.sh"
SURGERY_TMP=$(fm_test_tmproot fm-gate-surgery)

_sgit() {
  local repo=$1; shift
  git -C "$repo" -c user.name='Tests' -c user.email='tests@example.invalid' "$@"
}

_sha256() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

_make_repo() {
  local repo=$1
  mkdir -p "$repo/bin" "$repo/docs/guards" "$repo/.github/workflows"
  _sgit "$repo" init -q -b main
  printf '# baseline\n' > "$repo/README.md"
  printf '{"schema_version":1,"guards":[]}\n' > "$repo/docs/guards/registry.json"
  printf 'name: ci\n' > "$repo/.github/workflows/ci.yml"
  _sgit "$repo" add README.md docs/guards/registry.json .github/workflows/ci.yml
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' _sgit "$repo" commit -q -m 'base'
  _sgit "$repo" update-ref refs/remotes/origin/main HEAD
  _sgit "$repo" checkout -q -b fm/surgery
}

_make_precode_claude() {
  local bin_dir=$1
  mkdir -p "$bin_dir"
  cat > "$bin_dir/claude" <<'SH'
#!/usr/bin/env bash
set -eu
prompt="" sid="" mdl=""
while [ $# -gt 0 ]; do
  case "$1" in
    -p) prompt=$2; shift 2 ;;
    --session-id) sid=$2; shift 2 ;;
    --model) mdl=$2; shift 2 ;;
    *) shift ;;
  esac
done
seq_file="${CLAUDE_CONFIG_DIR}/calls.log"
printf '%s\n' "${mdl}" >> "$seq_file"
printf '%s\n' "$prompt" > "${CLAUDE_CONFIG_DIR}/last-prompt.txt"
n=$(wc -l < "$seq_file" | tr -d ' ')
[ ! -f prior-pre-code-check.md ] || cp prior-pre-code-check.md "${CLAUDE_CONFIG_DIR}/prior.${n}.md"
mode=$(cat "${CLAUDE_CONFIG_DIR}/mode.${n}" 2>/dev/null || cat "${CLAUDE_CONFIG_DIR}/mode" 2>/dev/null || echo PASS)
round_hdr=$(cat "${CLAUDE_CONFIG_DIR}/force_round" 2>/dev/null || printf '%s\n' "$prompt" | sed -n '/leading headers:/,$p' | grep -m1 '^Round: ' || true)
mkdir -p "${CLAUDE_CONFIG_DIR}/projects/fake"
python3 - "${CLAUDE_CONFIG_DIR}/projects/fake/${sid}.jsonl" "$prompt" "$mdl" <<'PY'
import json, sys
out_p, prompt, model = sys.argv[1:4]
with open(out_p, "w", encoding="utf-8") as fh:
    fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": prompt}}) + "\n")
    fh.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "model": model, "content": [{"type": "text", "text": "ok"}]}}) + "\n")
PY
psha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' case-plan.json)
dsha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' design.md)
{
  printf 'Model: %s\n' "$mdl"
  [ -z "$round_hdr" ] || printf '%s\n' "$round_hdr"
  printf 'Verdict: %s\n' "$mode"
  printf 'Plan-SHA256: %s\n' "$psha"
  printf 'Design-SHA256: %s\n\n' "$dsha"
  if [ "$mode" = FAIL ]; then
    printf -- '- F1: missing boundary check on invalid state\n'
    printf -- '- CV-04: unhandled rollback branch\n'
  else
    printf 'Pre-code check cleared (%s).\n' "$mode"
  fi
} > pre-code-check.md
SH
  chmod +x "$bin_dir/claude"
}

test_2a_classify_intake_paths_and_flags_only() {
  local cdir="$SURGERY_TMP/s2a" repo="$SURGERY_TMP/s2a/repo" out
  local fgit="$SURGERY_TMP/s2a/fakegit" git_log="$SURGERY_TMP/s2a/git.log"
  mkdir -p "$cdir" "$fgit"
  _make_repo "$repo"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 99\n' "$git_log" > "$fgit/git" && chmod +x "$fgit/git"

  # 1. Prose mentioning guard, ratchet, hook, scorer with Scope: README.md -> rows: [] and 0 git calls.
  cat > "$cdir/prose.brief.md" <<'MD'
# Task
## Captain's intent
Document guard, ratchet, hook, scorer, and benchmark naming conventions across prose docs.
## Firstmate spec
Explain why the guard and ratchet scorer hook docs stay concise without touching runtime gates.
### Out of scope
Any runtime edit.
MD
  cat > "$cdir/prose.contract.md" <<'MD'
# Contract
- Scope: `README.md`.
MD
  : > "$git_log"
  out=$(PATH="$fgit:$PATH" python3 "$GATE" classify-intake \
    --brief "$cdir/prose.brief.md" --contract "$cdir/prose.contract.md" --repo-dir "$repo" --json)
  "$JQ_BIN" -e '.ok == true and (.rows | length == 0)' <<<"$out" >/dev/null \
    || fail "2A: prose mentioning guard/ratchet/hook/scorer must return rows:[], got: $out"
  [ ! -s "$git_log" ] || fail "2A: ordinary prose brief unexpectedly invoked git: $(cat "$git_log")"

  # 2. Paired real paths via --owned-path and Scope: classify strictly into guard / hook / eval.
  out=$(python3 "$GATE" classify-intake --brief "$cdir/prose.brief.md" --contract "$cdir/prose.contract.md" \
    --repo-dir "$repo" --owned-path docs/guards/registry.json --json)
  "$JQ_BIN" -e '.ok == true and .rows == ["guard"]' <<<"$out" >/dev/null \
    || fail "2A: owned_paths docs/guards/registry.json must classify as guard, got: $out"

  printf '# Contract\n- Scope: `.github/workflows/ci.yml`.\n' > "$cdir/ci.contract.md"
  out=$(python3 "$GATE" classify-intake --brief "$cdir/prose.brief.md" --contract "$cdir/ci.contract.md" --repo-dir "$repo" --json)
  "$JQ_BIN" -e '.ok == true and .rows == ["guard"]' <<<"$out" >/dev/null \
    || fail "2A: Scope .github/workflows/ci.yml must classify as guard, got: $out"

  printf '# Contract\n- Scope: `bin/fm-turnend-guard.sh`.\n' > "$cdir/turnend.contract.md"
  out=$(python3 "$GATE" classify-intake --brief "$cdir/prose.brief.md" --contract "$cdir/turnend.contract.md" --repo-dir "$repo" --json)
  "$JQ_BIN" -e '.ok == true and (.rows | index("guard") != null) and (.rows | index("hook") != null)' <<<"$out" >/dev/null \
    || fail "2A: Scope bin/fm-turnend-guard.sh must classify as guard+hook, got: $out"

  # 3. Explicit brief flags classify even with README.md scope.
  printf '# Task\n## Firstmate spec\nUpdate config with --eval-design and --hook-design.\n' > "$cdir/flags.brief.md"
  out=$(python3 "$GATE" classify-intake --brief "$cdir/flags.brief.md" --contract "$cdir/prose.contract.md" --repo-dir "$repo" --json)
  "$JQ_BIN" -e '.ok == true and .rows == ["eval","hook"]' <<<"$out" >/dev/null \
    || fail "2A: explicit brief flags must classify eval+hook, got: $out"

  # 4. Post-code diff backstop still classifies actual committed gate files.
  local base head
  base=$(_sgit "$repo" rev-parse HEAD)
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-turnend-guard.sh"
  _sgit "$repo" add bin/fm-turnend-guard.sh
  _sgit "$repo" commit -q -m 'add turnend guard'
  head=$(_sgit "$repo" rev-parse HEAD)
  out=$(python3 "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head" --json)
  "$JQ_BIN" -e '.ok == true and .rows == ["guard","hook"]' <<<"$out" >/dev/null \
    || fail "2A: classify-diff backstop failed: $out"
  pass "2A classify_intake narrows strictly to explicit brief flags and actual paths while classify_diff catches post-code diffs"
}

test_2b_pre_code_monotonic_rounds_cap_and_tiebreak() {
  local cdir="$SURGERY_TMP/s2b-pre" home="$SURGERY_TMP/s2b-pre/home" rec repo base claude_cfg claude_bin out rc psha
  cdir="$SURGERY_TMP/s2b-pre"
  home="$cdir/home"
  rec="$home/data/t-pre"
  repo="$cdir/repo"
  claude_cfg="$cdir/claude-cfg"
  claude_bin="$cdir/claude-bin"
  mkdir -p "$home/state" "$home/config" "$rec" "$claude_cfg"
  _make_repo "$repo"
  base=$(_sgit "$repo" rev-parse HEAD)
  cat > "$home/config/crew-dispatch.json" <<'JSON'
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"claude","model":"openai-codex/gpt-6.1-terra","effort":"high"}],"fallback":[{"harness":"claude","model":"deepseek/deepseek-v4-flash","effort":"high"}]}]}
JSON
  _make_precode_claude "$claude_bin"
  printf '# Design\nHarm: irreversible loss.\n' > "$rec/design.md"
  printf '# Contract\n- Scope: `bin/guard.py`.\n' > "$rec/contract.md"
  cat > "$rec/case-plan.json" <<'JSON'
{"schema":"fm-case-plan.v1","callers":["bin/guard.py"],"routes":["CLI"],"states":["absent"],"contract_criteria":[{"id":"C1","description":"rejects"}],"required_cases":[{"id":"R1","source":"C1"}],"decision_points":[{"id":"D1","location":"bin/guard.py::check","branch":"rejects"}]}
JSON
  psha=$(_sha256 "$rec/case-plan.json")
  printf '%s  case-plan.json\n' "$psha" > "$rec/case-plan.sha256"

  # Round 1 FAIL -> pre_code_rounds=1.
  printf 'FAIL\n' > "$claude_cfg/mode"
  out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-pre --author-models claude-opus-5-5 --json) \
    || fail "2B-pre R1 failed unexpectedly: $out"
  grep -qx 'pre_code_rounds=1' "$home/state/t-pre.meta" || fail "2B-pre R1 missing pre_code_rounds=1"

  # Delete pre-code-check.md, revise design, pass --round 1 -> MUST NOT reset counter; advances to pre_code_rounds=2 and includes Round 1 finding IDs.
  rm -f "$rec/pre-code-check.md" "$home/state/t-pre.pre-code-seal.json"
  printf '\nRevised note.\n' >> "$rec/design.md"
  out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-pre --author-models claude-opus-5-5 --round 1 --json) \
    || fail "2B-pre R2 failed unexpectedly: $out"
  grep -qx 'pre_code_rounds=2' "$home/state/t-pre.meta" || fail "2B-pre deleting pre-code-check.md reset counter!"
  grep -q 'F1' "$claude_cfg/last-prompt.txt" || fail "2B-pre R2 prompt missing Round 1 finding ID F1"
  grep -q 'CV-04' "$claude_cfg/last-prompt.txt" || fail "2B-pre R2 prompt missing Round 1 finding ID CV-04"
  grep -q 'CV-04: unhandled rollback branch' "$claude_cfg/prior.2.md" || fail "2B-pre R2 scratch missing staged prior-pre-code-check.md"

  # Even if a reviewer forces Round: 1/2 in output, pre_code_rounds never drops back to 1.
  printf 'Round: 1/2\n' > "$claude_cfg/force_round"
  rm -f "$claude_cfg/force_round"

  # Round > 2 after Round 2 FAIL -> auto selects unburned 3rd family (deepseek/deepseek-v4-flash) tie-break and PASS seals.
  printf 'PASS\n' > "$claude_cfg/mode"
  out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-pre --author-models claude-opus-5-5 --round 1 --json) \
    || fail "2B-pre tie-break PASS failed: $out"
  "$JQ_BIN" -e '.ok == true and .verdict == "PASS"' <<<"$out" >/dev/null || fail "2B-pre tie-break expected PASS seal: $out"
  grep -qx 'pre_code_rounds=3' "$home/state/t-pre.meta" || fail "2B-pre missing pre_code_rounds=3"
  grep -qx 'pre_code_tiebreak_used=1' "$home/state/t-pre.meta" || fail "2B-pre missing pre_code_tiebreak_used=1"
  [ "$(tail -n1 "$claude_cfg/calls.log")" = "deepseek/deepseek-v4-flash" ] || fail "2B-pre tie-break did not invoke 3rd family"

  # If no unburned 3rd family exists (or tie-break FAILs), quarantines deterministically with 0 extra model calls.
  local cdir2="$SURGERY_TMP/s2b-pre-q" home2="$SURGERY_TMP/s2b-pre-q/home" rec2 cfg2 calls_before calls_after
  rec2="$home2/data/t-preq"; cfg2="$cdir2/claude-cfg"
  mkdir -p "$home2/state" "$home2/config" "$rec2" "$cfg2"
  cp "$rec/design.md" "$rec/contract.md" "$rec/case-plan.json" "$rec/case-plan.sha256" "$rec2/"
  cat > "$home2/config/crew-dispatch.json" <<'JSON'
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"claude","model":"openai-codex/gpt-6.1-terra","effort":"high"}],"fallback":[]}]}
JSON
  printf 'FAIL\n' > "$cfg2/mode"
  CLAUDE_CONFIG_DIR="$cfg2" FM_HOME="$home2" FM_STATE_OVERRIDE="$home2/state" FM_CONFIG_OVERRIDE="$home2/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec2" --repo-dir "$repo" --base "$base" --task-id t-preq --author-models claude-opus-5-5 --json >/dev/null
  CLAUDE_CONFIG_DIR="$cfg2" FM_HOME="$home2" FM_STATE_OVERRIDE="$home2/state" FM_CONFIG_OVERRIDE="$home2/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec2" --repo-dir "$repo" --base "$base" --task-id t-preq --author-models claude-opus-5-5 --json >/dev/null
  calls_before=$(wc -l < "$cfg2/calls.log" | tr -d ' ')
  rc=0
  out=$(CLAUDE_CONFIG_DIR="$cfg2" FM_HOME="$home2" FM_STATE_OVERRIDE="$home2/state" FM_CONFIG_OVERRIDE="$home2/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec2" --repo-dir "$repo" --base "$base" --task-id t-preq --author-models claude-opus-5-5 --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "2B-pre round > 2 with no 3rd family must refuse/quarantine"
  "$JQ_BIN" -e '.quarantined == "quarantined:round-cap"' <<<"$out" >/dev/null || fail "2B-pre expected quarantined:round-cap JSON, got: $out"
  calls_after=$(wc -l < "$cfg2/calls.log" | tr -d ' ')
  expect_code "$calls_before" "$calls_after" "2B-pre quarantine must make 0 extra model calls"
  grep -qx 'quarantined_status=quarantined:round-cap' "$home2/state/t-preq.meta" || fail "2B-pre meta missing quarantined_status=quarantined:round-cap"

  # Concurrent meta_flock begin_pre_code_attempt yields distinct monotonic rounds and at most 1 tie-break.
  python3 - "$ROOT" "$home2/state" "$home2/config" <<'PY' || fail "2B-pre concurrent meta_flock race check failed"
import concurrent.futures, pathlib, sys
sys.path.insert(0, str(pathlib.Path(sys.argv[1]) / "bin"))
import fm_gate_rounds as gr
st, cfg = pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
(st / "t-conc.meta").write_text("", encoding="utf-8")
def call_once(_):
    return gr.begin_pre_code_attempt(st, "t-conc", cfg, ["claude-opus-5-5"], {"claude", "omp"})
with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
    res = list(ex.map(call_once, range(3)))
rounds = sorted(r["round_num"] for r in res if r["action"] != "quarantined")
assert rounds == [1, 2], f"expected distinct rounds [1,2], got {res}"
assert any(r["action"] == "quarantined" for r in res), f"3rd concurrent attempt must hit quarantine without tiebreak: {res}"
PY
  pass "2B pre-code check enforces monotonic .meta round counters, delta closure, 1 tie-break, and deterministic quarantine"
}

_surgery_wakes() { auto_count 'pr-review:task-x1' "$1/state/.wake-queue"; }

test_2b_post_code_cap_and_silent_quarantine() {
  # Test standard non-protected task with NO 3rd family -> quarantines right after Round 2 fail with 0 wakes, and sidecar deletion does not reset .meta.
  local case_dir wakes_r2
  case_dir=$(auto_case s2b-post-cap)
  cat > "$case_dir/home/config/crew-dispatch.json" <<JSON
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"$AUTO_TERRA"},{"harness":"claude","model":"$AUTO_SONNET"}],"fallback":[]}]}
JSON
  auto_mode "$case_dir" "$AUTO_SONNET" fail
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  grep -qx 'post_code_review_rounds=1' "$case_dir/state/task-x1.meta" || fail "2B-post R1 counter missing"
  auto_push "$case_dir"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  grep -qx 'post_code_review_rounds=2' "$case_dir/state/task-x1.meta" || fail "2B-post R2 counter missing"
  wakes_r2=$(_surgery_wakes "$case_dir")

  printf 'round3-attempt\n' > "$case_dir/wt/changed.txt"
  _sgit "$case_dir/wt" commit -q -am 'round 3 attempt'
  auto_publish_head "$case_dir" h3
  auto_step "$case_dir"
  expect_code 2 "$(auto_calls "$case_dir")" "2B-post no 3rd family: must make 0 calls past round 2"
  expect_code "$wakes_r2" "$(_surgery_wakes "$case_dir")" "2B-post quarantine must emit 0 Captain wakes"
  grep -qx 'quarantined_status=quarantined:round-cap' "$case_dir/state/task-x1.meta" || fail "2B-post meta missing quarantined_status"
  case $(auto_state "$case_dir") in "quarantined:round-cap"*) ;;
    *) fail "2B-post expected quarantined:round-cap state, got: $(auto_state "$case_dir")" ;; esac

  # Removing sidecar JSON does not reset .meta round counter or lift quarantine.
  rm -f "$case_dir/state/.pr-auto-review/task-x1.json"
  auto_step "$case_dir"
  expect_code 2 "$(auto_calls "$case_dir")" "2B-post deleting sidecar must not reset .meta round cap"
  expect_code "$wakes_r2" "$(_surgery_wakes "$case_dir")" "2B-post re-quarantine after sidecar delete must emit 0 wakes"
  pass "2B post-code orchestrator enforces hard 2-round cap, immutable .meta counters, and silent quarantine"
}

test_2c_dod_tag_normalization_and_ship_register() {
  local cdir="$SURGERY_TMP/s2c-dod" home="$SURGERY_TMP/s2c-dod/home" repo="$SURGERY_TMP/s2c-dod/repo" raw_c norm_c out rc
  mkdir -p "$home/state" "$home/config" "$home/data"
  _make_repo "$repo"

  raw_c="$cdir/variants.md"
  cat > "$raw_c" <<'MD'
# Acceptance contract: sample

## Request

REQUEST: "Normalize minor DoD tier variations on `README.md`."

## Context

CONTEXT: `README.md` exists in the repo.

## Definition Of Done

### Mandatory items

- **C1** Normalize bracket mandatory tag. [mandatory]
  - Basis: REQUEST requires `README.md` checks.
  - Expected: exit 0 on check.
  - Verify: run check command on `README.md`.
  - Edge/negative: nonzero exit fails.
  - Evidence: command log.
  - Authority: gate
- **C2** Normalize paren mandatory with trailing punctuation. (Mandatory).
  - Basis: REQUEST requires `README.md` checks.
  - Expected: exit 0.
  - Verify: run check on `README.md`.
  - Edge/negative: fail otherwise.
  - Evidence: command log.
  - Authority: gate
- **C3** Normalize missing tag under explicit Mandatory subheading.
  - Basis: REQUEST covers `README.md`.
  - Expected: exit 0.
  - Verify: run check on `README.md`.
  - Edge/negative: fail otherwise.
  - Evidence: command log.
  - Authority: gate

### Supporting items

- **S1** Normalize whitespace supporting tag. *( supporting )*:
  - Basis: optional check for `README.md`.
  - Expected: logged status.
  - Verify: inspect `README.md`.
  - Edge/negative: skipped cleanly.
  - Evidence: log file.
  - Authority: grader

## How You're Graded

Every mandatory criterion must pass.

## Contract Review
- Revision: r1
- Reviewer: none
- Exit and basis: NOT RUN - standard direct-PR ship task
- Budget: none
MD

  norm_c="$cdir/norm.md"
  python3 "$CHECK_CONTRACT" --normalize "$raw_c" > "$norm_c" || fail "2C --normalize failed"
  grep -q 'Normalize bracket mandatory tag\. \*(mandatory)\*$' "$norm_c" || fail "2C failed to normalize [mandatory]"
  grep -q 'trailing punctuation\. \*(mandatory)\*$' "$norm_c" || fail "2C failed to normalize (Mandatory)."
  grep -q 'Mandatory subheading\. \*(mandatory)\*$' "$norm_c" || fail "2C failed to supply *(mandatory)* under ### Mandatory items"
  grep -q 'whitespace supporting tag\. \*(supporting)\*$' "$norm_c" || fail "2C failed to normalize *( supporting )*:"

  # Standard ship registration (`--stage implementation`) accepts NOT RUN without --tier0 and auto-normalizes tags.
  FM_HOME="$home" python3 "$DOD_REG" register \
    --dod-id DOD-NORM-r1 --contract "$raw_c" --stage implementation --repo sample \
    --repo-root "$repo" --json > "$cdir/reg.json" \
    || fail "2C standard ship register should accept NOT RUN and normalize variants: $(cat "$cdir/reg.json" 2>/dev/null || true)"
  "$JQ_BIN" -e '.ok == true' <<<"$(cat "$cdir/reg.json")" >/dev/null || fail "2C register JSON not ok"

  # Design stage still requires Contract Review or --tier0.
  rc=0
  out=$(FM_HOME="$home" python3 "$DOD_REG" register \
    --dod-id DOD-DESIGN-r1 --contract "$raw_c" --stage design --repo sample \
    --repo-root "$repo" --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "2C design stage with NOT RUN and no --tier0 must still require review"
  assert_contains "$out" "CONTRACT_REVIEW_REQUIRED" "2C design stage refusal missing expected code"

  # Post-PR auto-review pack build handles [mandatory] tags without malformed-item hold!
  local case_dir
  case_dir=$(auto_case s2c-pack)
  auto_write_brief "$case_dir" $'### Mandatory items\n- **G1** Fixture check [mandatory]'
  auto_mode "$case_dir" "$AUTO_SONNET" pass
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "2C normalized [mandatory] contract should PASS and merge without malformed hold"
  pass "2C normalizes DoD tag variants, skips unnecessary pre-work review for standard ship tasks, and avoids false malformed holds"
}

test_2c_evidence_manifest_and_cold_verifier_staging() {
  local cdir="$SURGERY_TMP/s2c-ev" repo home rec cfg base head man_path m1 m2 fakebin
  repo="$cdir/repo"; home="$cdir/home"; rec="$cdir/home/data/t-ev"; cfg="$cdir/cfg.md"
  man_path="$rec/evidence-manifest.json"; fakebin="$cdir/bin"
  mkdir -p "$home/state" "$rec" "$fakebin"
  _make_repo "$repo"
  printf '#!/usr/bin/env bash\nprintf "PR_GUARD correct rc=0\\n"\nexit 0\n' > "$repo/bin/fm-fast-guards.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-lint.sh"
  chmod +x "$repo/bin/fm-fast-guards.sh" "$repo/bin/fm-lint.sh"
  base=$(_sgit "$repo" rev-parse main)
  printf 'print("app")\n' > "$repo/src.py"
  _sgit "$repo" add src.py
  _sgit "$repo" commit -q -m 'non-gate change'
  head=$(_sgit "$repo" rev-parse HEAD)
  printf '# cfg\n' > "$cfg"
  printf '# Contract\n- Scope: `src.py`.\n' > "$rec/contract.md"
  printf 'ran tests ok\n' > "$rec/records.md"
  printf '{"schema":"fm-pre-code-seal.v1"}\n' > "$home/state/t-ev.pre-code-seal.json"
  cat > "$fakebin/pre-commit" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/pre-commit"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/uv"; chmod +x "$fakebin/uv"

  (cd "$repo" && env -u FM_TASK_ID -u FM_HOME FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_TASK_ID=t-ev \
    FM_GUARD_READINESS_CONFIG="$cfg" PATH="$fakebin:$PATH" "$PREPUSH_BIN" --base origin/main --record-dir "$rec" >/dev/null 2>&1) \
    || fail "2C-ev fm-prepush-check.sh failed unexpectedly"
  [ -f "$man_path" ] || fail "2C-ev evidence-manifest.json was not written at $man_path"
  m1=$(_sha256 "$man_path")
  "$JQ_BIN" -e \
    --arg head "$head" --arg csha "$(_sha256 "$rec/contract.md")" --arg ssha "$(_sha256 "$home/state/t-ev.pre-code-seal.json")" \
    --arg rsha "$(_sha256 "$rec/records.md")" \
    '.schema == "fm-evidence-manifest.v1" and .head_sha == $head and .contract_sha256 == $csha and .pre_code_seal_sha256 == $ssha and .fast_guards_rc == 0 and .correct_lint_rc == 0 and .lint_rc == 0 and any(.staged_files[]; .path == "records.md" and .sha256 == $rsha)' \
    "$man_path" >/dev/null || fail "2C-ev manifest missing expected fields: $(cat "$man_path")"

  # Repeat green run produces byte-identical manifest.
  (cd "$repo" && env -u FM_TASK_ID -u FM_HOME FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_TASK_ID=t-ev \
    FM_GUARD_READINESS_CONFIG="$cfg" PATH="$fakebin:$PATH" "$PREPUSH_BIN" --base origin/main --record-dir "$rec" >/dev/null 2>&1)
  m2=$(_sha256 "$man_path")
  expect_code "$m1" "$m2" "2C-ev manifest must be deterministic across repeat runs"

  # Auto-staging puts evidence-manifest.json and pre-code-seal.json into Cold Verifier evidence/.
  local review_dir="$home/state/.pr-auto-review/t-ev.d/pack" scratch="$cdir/scratch"
  mkdir -p "$review_dir" "$scratch"
  printf '# Contract\n' > "$review_dir/contract.md"
  printf 'diff\n' > "$review_dir/pr.diff"
  printf 'ci\n' > "$review_dir/ci-evidence.md"
  python3 - "$ROOT" "$review_dir" "$head" "$scratch" "$repo" "$home" <<'PY' || fail "2C-ev staging did not stage manifest + seal into evidence/"
import pathlib, sys
root, rdir, head, scratch, repo, home = sys.argv[1:]
sys.path.insert(0, str(pathlib.Path(root) / "bin"))
import fm_review_staging as st
import fm_evidence_manifest as em
from types import SimpleNamespace
h = SimpleNamespace(home=pathlib.Path(home), data=pathlib.Path(home)/"data", state=pathlib.Path(home)/"state")
em.stage_cold_verifier_evidence(pathlib.Path(rdir), h, "t-ev", expected_head=head)
_, staged, extras = st.stage(pathlib.Path(rdir), "pr.diff", head, pathlib.Path(scratch), repo_root=repo, home=h, worktree=repo)
assert "evidence" in extras, extras
assert "evidence/evidence-manifest.json" in staged, list(staged)
assert "evidence/pre-code-seal.json" in staged, list(staged)
assert (pathlib.Path(rdir) / "evidence" / "evidence-manifest.json").is_file()
assert (pathlib.Path(rdir) / "evidence" / "pre-code-seal.json").is_file()
mismatch_dir = pathlib.Path(home) / "state" / ".pr-auto-review" / "t-ev.d" / "stale-pack"
mismatch_dir.mkdir(parents=True, exist_ok=True)
assert em.stage_cold_verifier_evidence(mismatch_dir, h, "t-ev", expected_head="0" * 40) == ["pre-code-seal.json"]
sym_rec = pathlib.Path(home) / "data" / "t-sym"
sym_rec.mkdir(parents=True, exist_ok=True)
(sym_rec / "evidence-manifest.json").symlink_to(pathlib.Path(home) / "data" / "t-ev" / "evidence-manifest.json")
sym_rdir = pathlib.Path(home) / "state" / ".pr-auto-review" / "t-sym.d" / "pack"
sym_rdir.mkdir(parents=True, exist_ok=True)
assert em.stage_cold_verifier_evidence(sym_rdir, h, "t-sym", expected_head=head) == []
PY

  # Subsequent failed guard run invalidates stale evidence-manifest.json.
  printf '#!/usr/bin/env bash\nexit 1\n' > "$repo/bin/fm-fast-guards.sh"
  chmod +x "$repo/bin/fm-fast-guards.sh"
  local fail_rc=0
  (cd "$repo" && env -u FM_TASK_ID -u FM_HOME FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_TASK_ID=t-ev \
    FM_GUARD_READINESS_CONFIG="$cfg" PATH="$fakebin:$PATH" "$PREPUSH_BIN" --base origin/main --record-dir "$rec" >/dev/null 2>&1) || fail_rc=$?
  [ "$fail_rc" -ne 0 ] || fail "2C-ev failing guard run must exit nonzero"
  [ ! -e "$man_path" ] || fail "2C-ev failing guard run left stale $man_path on disk"
  pass "2C emits deterministic evidence-manifest.json on green fm-prepush-check and auto-stages manifest + seal for Cold Verifier"
}

fm_test_run_cases \
  test_2a_classify_intake_paths_and_flags_only \
  test_2b_pre_code_monotonic_rounds_cap_and_tiebreak \
  test_2b_post_code_cap_and_silent_quarantine \
  test_2c_dod_tag_normalization_and_ship_register \
  test_2c_evidence_manifest_and_cold_verifier_staging \
  -- "$@"
