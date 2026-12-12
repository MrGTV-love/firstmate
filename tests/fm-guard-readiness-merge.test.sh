#!/usr/bin/env bash
# Guard-readiness integration tests for bin/fm-pr-auto-review.py and
# bin/fm-pr-lib.sh (extracted from tests/fm-pr-merge.test.sh to respect the
# 1,000-line test file cap).
# Shared fixtures: tests/fm-pr-merge-helpers.sh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

AUTO_URL=https://github.com/example/repo/pull/9
AUTO_TERRA=openai-codex/gpt-6.1-terra
AUTO_SONNET='claude-sonnet-5-5[1m]'
AUTO_DEEPSEEK=deepseek/deepseek-v4-flash

auto_slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

auto_write_runner() {
  cat > "$1/fake-runner.sh" <<'SH'
#!/usr/bin/env bash
D=$1; URL=$2; H=$3; DIFF=$4; PROJECT=$5; MODEL=${6:-default}
C=$FM_AUTO_CASE
printf 'argv: %s|%s|%s|%s|%s|%s contract=%s ci=%s diff=%s\n' "$D" "$URL" "$H" "$DIFF" "$PROJECT" "$MODEL" \
  "$(wc -c < "$D/contract.md" | tr -d ' ')" "$(wc -c < "$D/ci-evidence.md" | tr -d ' ')" "$(wc -c < "$D/$DIFF" | tr -d ' ')" >> "$C/runner.calls"
slug=$(printf '%s' "$MODEL" | tr -c 'A-Za-z0-9._-' '_')
mode=$(cat "$C/runner/$slug.mode" 2>/dev/null || cat "$C/runner/default.mode" 2>/dev/null || echo pass)
word=PASS; case $mode in fail) word=FAIL ;; esac
{
  printf 'VERDICT: %s head=%s\n' "$word" "$H"
  printf 'Reader %s read the pack.\n' "$MODEL"
  printf -- '- Loosens a deny or allow list: no - fixture\n'
  printf -- '- Widens what a guard permits: no - fixture\n'
  printf -- '- Touches customer data, billing or spend: no - fixture\n'
  while read -r _tier _stage id; do printf 'DoD %s: Passed - fixture\n' "$id"; done < "$D/dod-items.txt"
  printf 'Protected class: no - fixture\n'
  printf 'VERDICT: %s\n' "$word"
} > "$D/review.md"
echo "served-model: $MODEL"
echo "rc=0 report=$D/review.md"
exit 0
SH
  chmod +x "$1/fake-runner.sh"
}

auto_publish_head() {
  git -C "$1/wt" push -q -f origin "HEAD:refs/pull/9/head"
  git -C "$1/wt" rev-parse HEAD > "$1/$2"
  write_github_live_json "$1" "$(cat "$1/$2")"
}
auto_push() {
  printf 'more\n' >> "$1/wt/changed.txt"
  git -C "$1/wt" commit -q -am 'ship change 2'
  auto_publish_head "$1" h2
}
auto_sha() { cat "$1/$2"; }

auto_case() {
  local name=$1 author=${2:-gpt-5.1-codex} case_dir
  case_dir=$(make_case "auto-$name")
  : > "$case_dir/explicit-review"
  fm_git_init_commit "$case_dir/project"
  git -C "$case_dir/project" branch -M main
  git -C "$case_dir/wt" checkout -q -B fm/fixture
  printf 'change\n' > "$case_dir/wt/changed.txt"
  git -C "$case_dir/wt" add changed.txt
  git -C "$case_dir/wt" commit -q -m 'ship change'
  git -C "$case_dir/wt" branch -f main "$(cat "$case_dir/github-base")"
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/wt" remote add origin "$case_dir/origin.git"
  git -C "$case_dir/wt" push -q origin main fm/fixture
  add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  : > "$case_dir/gh-axi.log"
  auto_publish_head "$case_dir" h1
  fm_write_meta "$case_dir/state/task-x1.meta" "window=fm-task-x1" "worktree=$case_dir/wt" \
    "project=$case_dir/project" "kind=ship" "model=$author" "branch=fm/fixture" "mode=no-mistakes" "pr=$AUTO_URL"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/runner"
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.')"
  mkdir -p "$case_dir/state/task-x1.inbox/handled"
  printf 'schema=fm-task-inbox.v1\nat=x\n--\nMain ruling fixture.\n' > "$case_dir/state/task-x1.inbox/handled/001.msg"
  cat > "$case_dir/home/config/crew-dispatch.json" <<JSON
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"$AUTO_TERRA"},{"harness":"claude","model":"$AUTO_SONNET"}],"fallback":[{"harness":"dsh","model":"$AUTO_DEEPSEEK"}]}]}
JSON
  auto_write_runner "$case_dir"
  auto_block_harnesses "$case_dir"
  printf '%s\n' "$case_dir/fake-runner.sh" > "$case_dir/home/config/review-runner"
  : > "$case_dir/runner.calls"
  printf '%s\n' "$case_dir"
}

auto_mode() { mkdir -p "$1/runner"; printf '%s\n' "$3" > "$1/runner/$(auto_slug "$2").mode"; }

auto_write_brief() {
  {
    printf '# Brief\n## Captain'\''s intent\nFixture intent.\n'
    [ $# -lt 2 ] || printf '\n## Definition Of Done (task)\n%s\n\n## How You'\''re Graded\nGraded by the fixture.\n' "$2"
  } > "$1/home/data/task-x1/brief.md"
}

auto_helper() {
  local case_dir=$1 verb=$2 saved=$PR_MERGE rc=0
  shift 2
  PR_MERGE=${AUTO_BIN:-$ROOT/bin}/fm-pr-auto-review.py
  FM_AUTO_CASE="$case_dir" FM_PR_AUTO_REVIEW_INTERVAL=0 \
    run_pr_merge "$case_dir" "$verb" "${AUTO_TASK:-task-x1}" > "$case_dir/helper.out" 2> "$case_dir/helper.err" || rc=$?
  PR_MERGE=$saved
  return "$rc"
}
auto_state() { auto_helper "$1" state; cat "$1/helper.out"; }
auto_step() {
  auto_helper "$1" step || fail "$1: the review step must exit 0: $(cat "$1/helper.err")"
}
auto_reads_returned() {  # <case_dir>: every requested read has a result or was killed
  local dir
  for dir in "$1"/state/.pr-auto-review/task-x1.d/*.run; do
    [ -f "$dir/request.json" ] && [ ! -f "$dir/result.json" ] && [ ! -f "$dir/killed" ] && return 1
  done
  return 0
}
auto_wait() {
  local case_dir=$1 dir
  local -a runs=()
  for dir in "$case_dir"/state/.pr-auto-review/task-x1.d/*.run; do [ ! -d "$dir" ] || runs+=(--progress-file "$dir"); done
  [ "${#runs[@]}" -gt 0 ] || return 0
  fm_test_wait_until "${runs[@]}" -- auto_reads_returned "$case_dir" || fail "$case_dir: a fake read never returned"
}
auto_count() { local n; n=$(grep -cF -- "$1" "$2" 2>/dev/null) || n=0; printf '%s' "${n:-0}"; }
auto_calls() { auto_count 'argv:' "$1/runner.calls"; }

auto_write_strict_readiness() {  # <case_dir> <cfg> <base> <head> <author_model> <reviewer_model>
  local case_dir=$1 cfg=$2 base=$3 head=$4 author=$5 reviewer=$6
  local rec="$case_dir/home/data/task-x1" plan_sha design_sha cfg_sha
  cfg_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$cfg")
  printf '# Design\nHarm: irreversible.\n' > "$rec/design.md"
  printf '# Case plan\nR1 covers C1.\n' > "$rec/case-plan.md"
  cat > "$rec/case-plan.json" <<JSON
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/demo.py"], "routes": ["demo CLI"], "states": ["absent input"],
  "contract_criteria": [{"id": "C1", "description": "Guard change tested"}],
  "required_cases": [{"id": "R1", "source": "C1", "description": "Fixture case"}],
  "decision_points": [{"id": "D1", "location": "changed.txt::change", "branch": "Fixture guard token"}]
}
JSON
  plan_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$rec/case-plan.json")
  design_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$rec/design.md")
  printf '%s  case-plan.json\n' "$plan_sha" > "$rec/case-plan.sha256"
  cat > "$rec/pre-code-check.md" <<MD
Model: $reviewer
Verdict: PASS
Plan-SHA256: $plan_sha
Design-SHA256: $design_sha

PRE_CODE_SECRET_SENTINEL
MD
  python3 - "$rec/case-plan.json" "$rec/case-plan.sha256" "$rec/design.md" "$rec/pre-code-check.md" <<'PY'
import os, sys
for p in sys.argv[1:]:
    os.utime(p, (1600000000, 1600000000))
PY
  cat > "$rec/readiness.json" <<JSON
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
  "pre_code_probe": {"command": "true", "observed": "READINESS_SECRET_SENTINEL"},
  "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "bash t.sh", "observed": "ok - passed", "result": "pass"}],
  "decision_point_faults": [{
    "decision_id": "D1",
    "location": "changed.txt::change",
    "branch": "Fixture guard token",
    "fault_kind": "malformed",
    "test_command": "bash t.sh",
    "observed": "refused malformed input",
    "result": "pass",
    "control_command": "bash t-ctrl.sh",
    "control_observed": "failed on bypass"
  }]
}
JSON
  local pre_sha sess_file sess_sha
  pre_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$rec/pre-code-check.md")
  sess_file="$case_dir/state/task-x1.pre-code-session-r1.jsonl"
  python3 - "$sess_file" "task-x1" "$plan_sha" "$design_sha" "$reviewer" <<'PY'
import json, sys
p, tid, psha, dsha, rev = sys.argv[1:6]
rows = [
    {"type": "user", "message": {"role": "user", "content": f"task={tid} Plan-SHA256: {psha} Design-SHA256: {dsha}"}},
    {"type": "assistant", "message": {"role": "assistant", "model": rev, "content": [{"type": "text", "text": "Verdict: PASS"}]}},
]
open(p, "w", encoding="utf-8").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
  sess_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$sess_file")
  cat > "$case_dir/state/task-x1.pre-code-seal.json" <<JSON
{
  "schema": "fm-pre-code-seal.v1",
  "task_id": "task-x1",
  "seal_kind": "pre-code",
  "base_sha_at_seal": "$base",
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
}

test_auto_review_guard_readiness_gate() {
  # R1, R2, R3, R11, R17(b), R17(c), R13(f) sensitivity control, hard-link alias, mtime, FIFO, and unreadable steering fail-closed.
  local case_dir cfg base h1 scenario contract rec explicit target want AUTO_BIN="" rc=0
  # R1 & R17(b): Strict meta scope without readiness holds; adding valid readiness clears hold and dispatches without leaking into contract.md.
  case_dir=$(auto_case gr-r1)
  cfg="$case_dir/guard-cfg.md"
  printf '# guard-design fixture\n' > "$cfg"
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.')"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "R1: Strict meta without readiness must dispatch 0 readers"
  case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed:"*) ;;
    *) fail "R1: expected readiness hold, got: $(auto_state "$case_dir")" ;; esac
  base=$(cat "$case_dir/github-base")
  h1=$(auto_sha "$case_dir" h1)
  auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "gpt-5.1-codex" "claude-sonnet-5-5"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "R17(b): fixing readiness artifacts must clear hold and dispatch reader"
  contract=$(cat "$case_dir"/state/.pr-auto-review/task-x1.d/*/contract.md)
  ! printf '%s' "$contract" | grep -qF 'READINESS_SECRET_SENTINEL' || fail "R1: readiness.json leaked into contract.md"
  ! printf '%s' "$contract" | grep -qF 'PRE_CODE_SECRET_SENTINEL' || fail "R1: pre-code-check.md leaked into contract.md"

  # No-mistakes pipeline runs (one in the pre-code reviewer's family, one with no recorded model) never count against pre-code independence.
  case_dir=$(auto_case gr-pipeline-families)
  cfg="$case_dir/guard-cfg.md"
  printf '# guard-design fixture\n' > "$cfg"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  auto_write_strict_readiness "$case_dir" "$cfg" "$(cat "$case_dir/github-base")" "$(auto_sha "$case_dir" h1)" "gpt-5.1-codex" "claude-sonnet-5-5"
  python3 -c 'import sqlite3, sys; db = sqlite3.connect(sys.argv[1]); db.execute("INSERT INTO runs VALUES (?, ?, ?, ?)", ("r1", "", "", sys.argv[2])); db.executemany("INSERT INTO agent_invocations VALUES (?, ?, ?, ?)", [("r1", "claude", "claude-sonnet-5-5", ""), ("r1", "codex", "", "")]); db.commit()' \
    "$case_dir/user-home/.no-mistakes/state.sqlite" "$AUTO_URL"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  auto_wait "$case_dir"
  case $(auto_state "$case_dir") in *"guard readiness"*) fail "pipeline families must not hold readiness: $(auto_state "$case_dir")" ;; esac
  [ "$(auto_calls "$case_dir")" -ge 1 ] || fail "pipeline families: expected a dispatched reader, got: $(auto_state "$case_dir")"

  # R2: non-guard, standard + bare case-plan.md, and exempt-p12 (even on read-only record dir!) all pass untouched.
  for scenario in non-guard standard-plan exempt-p12-readonly; do
    case_dir=$(auto_case "gr-r2-$scenario")
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    case $scenario in
      non-guard) ;;
      standard-plan)
        printf 'guard_design_scope=standard\n' >> "$case_dir/state/task-x1.meta"
        printf '# Standard plan\n' > "$case_dir/home/data/task-x1/case-plan.md" ;;
      exempt-p12-readonly)
        printf 'guard_design_scope=exempt-p12\n' >> "$case_dir/state/task-x1.meta"
        chmod 500 "$case_dir/home/data/task-x1" ;;
    esac
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    auto_wait "$case_dir"
    chmod 700 "$case_dir/home/data/task-x1"
    expect_code 1 "$(auto_calls "$case_dir")" "R2($scenario): out-of-scope task must dispatch normally"
  done

  # R3: Closure re-review (prior_fail present) is NOT blocked by pre-review readiness gate.
  case_dir=$(auto_case gr-r3-closure)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  auto_mode "$case_dir" "$AUTO_SONNET" fail
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"; auto_wait "$case_dir"; FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  auto_mode "$case_dir" "$AUTO_SONNET" pass
  auto_push "$case_dir"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 2 "$(auto_calls "$case_dir")" "R3: closure re-review must not be blocked by pre-review readiness gate"

  # R11: Corrupt stdout from fm-guard-readiness.py fails closed.
  case_dir=$(auto_case gr-r11-corrupt)
  AUTO_BIN="$case_dir/corrupt-bin"
  cp -R "$ROOT/bin" "$AUTO_BIN"
  cat > "$AUTO_BIN/fm-guard-readiness.py" <<'PY'
#!/usr/bin/env python3
print("not valid json")
PY
  chmod +x "$AUTO_BIN/fm-guard-readiness.py"
  auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "R11: corrupt readiness output must dispatch 0 readers"
  case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed: unparseable output"*) ;;
    *) fail "R11: expected fail-closed unparseable output hold, got: $(auto_state "$case_dir")" ;; esac
  AUTO_BIN=""

  # Duplicate or conflicting guard_design_scope lines in the task's own meta hold instead of resolving last-wins.
  for scenario in strict:exempt-p12 exempt-p12: standard:standard; do
    case_dir=$(auto_case "gr-dup-scope-${scenario//:/-}")
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    printf 'guard_design_scope=%s\nguard_design_scope=%s\n' "${scenario%%:*}" "${scenario#*:}" >> "$case_dir/state/task-x1.meta"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    expect_code 0 "$(auto_calls "$case_dir")" "duplicate local scope $scenario must dispatch 0 readers"
    case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed: task metadata has duplicate or conflicting guard_design_scope"*) ;;
      *) fail "duplicate local scope $scenario: expected hold, got: $(auto_state "$case_dir")" ;; esac
  done

  # R17(c) & R13(f): a mid-pack mutation of any watched readiness input (or a guard_design_scope flip) aborts dispatch with 0 readers.
  # File rows then restore the bytes and mtime and rerun with check_guard_readiness pinned to its first result,
  # so only the live pre-dispatch digest check can catch the mutation, and it must name the exact input key.
  for scenario in readiness flip-scope-strict case_plan_md case_plan case_plan_sha design config default-config; do
    case_dir=$(auto_case "gr-r17c-${scenario//_/-}")
    rec="$case_dir/home/data/task-x1"; cfg="$case_dir/guard-cfg.md"; explicit=$cfg
    if [ "$scenario" = default-config ]; then
      cfg="$case_dir/user-home/.agents/skills/guard-design/SKILL.md"; explicit=""; mkdir -p "${cfg%/*}"
    fi
    printf '# cfg\n' > "$cfg"
    base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1)
    case $scenario in
      readiness) target=$rec/readiness.json ;; case_plan_md) target=$rec/case-plan.md ;; case_plan) target=$rec/case-plan.json ;;
      case_plan_sha) target=$rec/case-plan.sha256 ;; design) target=$rec/design.md ;; *config) target=$cfg ;; *) target="" ;;
    esac
    if [ -n "$target" ]; then
      printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
      auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "gpt-5.1-codex" "claude-sonnet-5-5"
      cp -p "$target" "$case_dir/pristine"
    fi
    AUTO_BIN="$case_dir/toctou-bin"
    cp -R "$ROOT/bin" "$AUTO_BIN"
    mv "$AUTO_BIN/fm-review-diff.sh" "$AUTO_BIN/fm-review-diff.real.sh"
    cat > "$AUTO_BIN/fm-review-diff.sh" <<SH
#!/usr/bin/env bash
if [ -n "$target" ]; then
  printf ' ' >> "$target"
else
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
fi
exec "$AUTO_BIN/fm-review-diff.real.sh" "\$@"
SH
    chmod +x "$AUTO_BIN/fm-review-diff.sh"
    FM_GUARD_READINESS_CONFIG="$explicit" auto_step "$case_dir"
    expect_code 0 "$(auto_calls "$case_dir")" "R17(c) $scenario: mid-pack mutation must abort dispatch (0 readers)"
    want="held: review pack not built: guard readiness"
    case $(auto_state "$case_dir") in
      "$want"*) ;;
      *) fail "R17(c) $scenario: expected '$want' hold, got: $(auto_state "$case_dir")" ;;
    esac
    if [ "$scenario" = case_plan_md ]; then
      case $(auto_state "$case_dir") in
        *"inputs changed while the review pack was built"*|*"live data input case-plan.md changed after readiness snapshot was frozen"*) ;;
        *) fail "R17(c) $scenario: expected case-plan.md change hold, got: $(auto_state "$case_dir")" ;;
      esac
    fi
    if [ -n "$target" ]; then
      cp -p "$case_dir/pristine" "$target"
      # R13(f) behavioral sensitivity control (no source-byte pinning, quote-safe sibling path lookup):
      # pinning check_guard_readiness leaves only _verify_live_readiness_digests; also overriding it flips abort to dispatch.
      mv "$AUTO_BIN/fm-pr-auto-review.py" "$AUTO_BIN/fm-pr-auto-review.real.py"
      cat > "$AUTO_BIN/fm-pr-auto-review.py" <<'PY2'
#!/usr/bin/env python3
import importlib.util, pathlib, sys
real_path = pathlib.Path(__file__).with_name("fm-pr-auto-review.real.py")
spec = importlib.util.spec_from_file_location("fm_ar_real", real_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
orig_rg = mod.check_guard_readiness
first_res = []
def stable_rg(*args, **kwargs):
    if not first_res:
        first_res.append(orig_rg(*args, **kwargs))
    return first_res[0]
mod.check_guard_readiness = stable_rg
if not pathlib.Path(__file__).with_name("keep-live").exists():
    mod._verify_live_readiness_digests = lambda *_a, **_kw: None
sys.exit(mod.main(sys.argv))
PY2
      chmod +x "$AUTO_BIN/fm-pr-auto-review.py"
      [ "$scenario" = readiness ] || : > "$AUTO_BIN/keep-live"
      FM_GUARD_READINESS_CONFIG="$explicit" auto_step "$case_dir"
      if [ "$scenario" = readiness ]; then
        auto_wait "$case_dir"
        expect_code 1 "$(auto_calls "$case_dir")" "R13(f) control: bypassing readiness freshness check must flip abort to dispatch"
      else
        expect_code 0 "$(auto_calls "$case_dir")" "R17(c) $scenario pinned: live digest check must abort dispatch (0 readers)"
        want="held: review pack not built: guard readiness inputs changed before dispatch: ${scenario#default-}"
        [ "$(auto_state "$case_dir")" = "$want" ] || fail "R17(c) $scenario pinned: expected '$want', got: $(auto_state "$case_dir")"
      fi
    fi
    AUTO_BIN=""
  done
  # Hard-link brief alias via contract= pointer must be refused by (st_dev, st_ino) check (Review 4 Finding 3).
  case_dir=$(auto_case gr-hardlink-alias)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/home/data/dod"
  cat > "$case_dir/home/data/task-x1/brief.md" <<MD
# Task
## Definition Of Done (task)
contract=$case_dir/home/data/dod/alias.md
## How You're Graded
Graded.
MD
  ln "$case_dir/home/data/task-x1/brief.md" "$case_dir/home/data/dod/alias.md"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "hard-link DoD alias to brief.md must refuse pack build (0 readers)"
  case $(auto_state "$case_dir") in "held: review pack not built: contract source missing:"*"cannot alias brief.md"*) ;;
    *) fail "expected hard-link brief alias hold, got: $(auto_state "$case_dir")" ;; esac

  # Post-second-check readiness truncation AND pre-code-check.md mtime-only mutation both abort before Popen.
  for mut_kind in truncate-readiness touch-mtime; do
    case_dir=$(auto_case "gr-post-$mut_kind")
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1)
    printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
    auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "gpt-5.1-codex" "claude-sonnet-5-5"
    AUTO_BIN="$case_dir/post-bin"
    cp -R "$ROOT/bin" "$AUTO_BIN"
    mv "$AUTO_BIN/fm-guard-readiness.py" "$AUTO_BIN/fm-guard-readiness.real.py"
    cat > "$AUTO_BIN/fm-guard-readiness.py" <<SH
#!/usr/bin/env python3
import os, subprocess, sys
from pathlib import Path
res = subprocess.run([sys.executable, "$AUTO_BIN/fm-guard-readiness.real.py", *sys.argv[1:]], capture_output=True, text=True)
cnt_file = Path("$case_dir/c.count")
n = int(cnt_file.read_text()) + 1 if cnt_file.exists() else 1
cnt_file.write_text(str(n))
if n == 2:
    if "$mut_kind" == "truncate-readiness":
        Path("$case_dir/home/data/task-x1/readiness.json").write_text("")
    else:
        os.utime("$case_dir/home/data/task-x1/pre-code-check.md", (1900000000, 1900000000))
sys.stdout.write(res.stdout)
sys.stderr.write(res.stderr)
sys.exit(res.returncode)
SH
    chmod +x "$AUTO_BIN/fm-guard-readiness.py"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    expect_code 0 "$(auto_calls "$case_dir")" "post-check $mut_kind must abort dispatch (0 readers)"
    case $(auto_state "$case_dir") in "held: review pack not built: guard readiness inputs changed before dispatch"*) ;;
      *) fail "post-check $mut_kind: expected pre-dispatch live digest hold, got: $(auto_state "$case_dir")" ;; esac
    AUTO_BIN=""
  done

  # Out-of-scope task with a FIFO at optional case-plan.json must NOT hang and dispatches normally.
  case_dir=$(auto_case gr-fifo-nonblock)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  mkfifo "$case_dir/home/data/task-x1/case-plan.json"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "FIFO at optional case-plan.json on out-of-scope task must not hang or block dispatch"

  # Unreadable steering message fails closed (raises instead of silently omitting ruling; Review 4 P1).
  if [ "$(id -u)" -ne 0 ]; then
    case_dir=$(auto_case gr-unreadable-msg)
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    mkdir -p "$case_dir/state/task-x1.inbox"
    printf 'header\n--\nRuling text\n' > "$case_dir/state/task-x1.inbox/001.msg"
    chmod 000 "$case_dir/state/task-x1.inbox/001.msg"
    rc=0
    FM_GUARD_READINESS_CONFIG="$cfg" auto_helper "$case_dir" step || rc=$?
    chmod 600 "$case_dir/state/task-x1.inbox/001.msg"
    if [ "$rc" -eq 0 ]; then
      fail "unreadable steering message must fail closed (nonzero exit)"
    fi
    expect_code 0 "$(auto_calls "$case_dir")" "unreadable steering message must never dispatch reader"
  fi

  # Unreadable existing implicit DoD (data/dod/<task>.md) OR unsearchable parent dir (chmod 000 data/dod) fails closed (Review 6/7 P1).
  if [ "$(id -u)" -ne 0 ]; then
    case_dir=$(auto_case gr-unreadable-implicit-dod)
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    mkdir -p "$case_dir/home/data/dod"
    printf 'Mandatory implicit criterion.\n' > "$case_dir/home/data/dod/task-x1.md"
    chmod 000 "$case_dir/home/data/dod/task-x1.md"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    chmod 600 "$case_dir/home/data/dod/task-x1.md"
    expect_code 0 "$(auto_calls "$case_dir")" "unreadable implicit DoD must hold pack (0 readers)"
    case $(auto_state "$case_dir") in "held: review pack not built: contract source missing:"*"dod/task-x1.md is unreadable"*) ;;
      *) fail "expected unreadable implicit DoD hold, got: $(auto_state "$case_dir")" ;; esac

    case_dir=$(auto_case gr-unsearchable-dod-parent)
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    mkdir -p "$case_dir/home/data/dod"
    printf 'Mandatory implicit criterion.\n' > "$case_dir/home/data/dod/task-x1.md"
    chmod 000 "$case_dir/home/data/dod"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    chmod 700 "$case_dir/home/data/dod"
    expect_code 0 "$(auto_calls "$case_dir")" "unsearchable implicit DoD parent dir must hold pack (0 readers)"
    case $(auto_state "$case_dir") in "held: review pack not built: contract source missing:"*"dod/task-x1.md is unreadable"*) ;;
      *) fail "expected unsearchable implicit DoD parent hold, got: $(auto_state "$case_dir")" ;; esac

    # Regular file at optional data/dod (NotADirectoryError) leaves valid inline DoD accepted (Review 8 P2).
    case_dir=$(auto_case gr-file-at-dod-parent)
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    printf 'not a dir\n' > "$case_dir/home/data/dod"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"; auto_wait "$case_dir"
    expect_code 1 "$(auto_calls "$case_dir")" "regular file at optional data/dod must not break inline DoD dispatch"
  fi

  # Registered-PR metadata parser (bin/fm-pr-lib.sh) accepts spawn-time guard_design_scope= recorded before pr= (pre-PR allowlist untouched).
  local meta_probe="$TMP_ROOT/meta-scope-probe.meta" scope_val
  for scope_val in strict standard exempt-p12 STRICT " STRICT "; do
    printf 'kind=ship\nguard_design_scope=%s\npr=https://github.com/o/r/pull/42\n' "$scope_val" > "$meta_probe"
    # shellcheck disable=SC2016 # positional params expand in the child shell.
    bash -c '. "$1/bin/fm-pr-lib.sh" && fm_pr_metadata_identity_parse "$2"' _ "$ROOT" "$meta_probe" \
      || fail "fm_pr_metadata_identity_parse must accept spawn-time guard_design_scope=$scope_val before pr="
  done

  # Single-open FD identity check: swapping a distinct contract to a hard link to brief.md right at os.open is caught by fstat(fd) (Review 5 P1).
  case_dir=$(auto_case gr-dod-swap-fd)
  printf 'Explicit DoD text.\n' > "$case_dir/home/data/explicit-dod.md"
  auto_write_brief "$case_dir" "contract=$case_dir/home/data/explicit-dod.md"
  python3 - "$ROOT/bin/fm-pr-auto-review.py" "$case_dir/home" "$case_dir/state" "$case_dir/home/data" "$case_dir/home/data/explicit-dod.md" "$case_dir/home/data/task-x1/brief.md" <<'PY' || fail "FD-level brief alias swap must be rejected"
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("fm_ar", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
os.environ["FM_HOME"] = sys.argv[2]
os.environ["FM_STATE_OVERRIDE"] = sys.argv[3]
os.environ["FM_DATA_OVERRIDE"] = sys.argv[4]
home = mod.Home()
dod_path, brief_path = sys.argv[5], sys.argv[6]
orig_open = os.open
swapped = [False]
def swap_on_dod_open(path, *args, **kwargs):
    if not swapped[0] and os.path.realpath(path) == os.path.realpath(dod_path):
        swapped[0] = True
        os.unlink(dod_path)
        os.link(brief_path, dod_path)
    return orig_open(path, *args, **kwargs)
os.open = swap_on_dod_open
try:
    _text, absent, _sha = mod.contract_text_with_brief(home, "task-x1")
finally:
    os.open = orig_open
if not swapped[0]:
    raise SystemExit("interposition did not trigger")
if not any("cannot alias brief.md" in item for item in absent):
    raise SystemExit(f"expected alias refusal, got absent={absent}")
PY

  # A pre-recorded cross-family PASS outside kernel-denied readiness-verified/ stays held even once readiness.json exists;
  # a supervisor-committed snapshot PASS in state/task-x1.readiness-verified/ auto-merges cleanly with 0 extra readers.
  case_dir=$(auto_case gr-prerecorded-strict claude-opus-4-6)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1)
  printf 'VERDICT: PASS head=%s\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - routine\nVERDICT: PASS\n' \
    "$h1" > "$case_dir/ext-pass.md"
  review_record_command "$case_dir" review --pr "$AUTO_URL" --head "$h1" --verdict PASS --reader-model gpt-5.4 \
    --author-groups '{"ship":["claude-opus-4-6"]}' --covered-groups '["ship"]' --loosens-deny-allow-list no \
    --widens-guard no --customer-data-billing-spend no --dod-grades-verified \
    --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 \
    --report "$case_dir/ext-pass.md" >/dev/null || fail "prerecorded strict: could not record PASS"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "prerecorded strict hold without readiness must dispatch 0 readers"
  case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed:"*) ;;
    *) fail "prerecorded strict hold expected readiness hold, got: $(auto_state "$case_dir")" ;; esac
  auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "claude-opus-4-6" "gpt-5.4"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "uncommitted external PASS must still dispatch 0 readers and refuse merge"
  case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed:"*) ;;
    *) fail "uncommitted external PASS expected readiness hold even with readiness.json, got: $(auto_state "$case_dir")" ;; esac

  case_dir=$(auto_case gr-prerecorded-committed claude-opus-4-6)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1)
  auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "claude-opus-4-6" "gpt-5.4"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/home/data" \
    FM_PR_GH_BIN="$case_dir/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" FM_TEST_GH_VIEW_CURRENT="$case_dir/github-view-current.json" \
    FM_TEST_GH_HEAD="$case_dir/github-head" FM_TEST_GH_LOG="$case_dir/gh.log" PATH="$case_dir/fakebin:$PATH" \
    python3 - "$ROOT" "$case_dir" "$cfg" "$base" "$h1" "$AUTO_URL" <<'PY' || fail "failed to commit supervisor PASS fixture"
import importlib.util, json, os, sys
from pathlib import Path
root, cdir, cfg, base, h1, url = sys.argv[1:7]
spec = importlib.util.spec_from_file_location("ar", os.path.join(root, "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
meta = ar.read_meta(home, "task-x1")
side = ar.Sidecar(home, "task-x1", url)
snap = ar.verify_non_repair_readiness(home, "task-x1", url, h1, base, side, meta, freeze=True)
assert snap["ok"] and snap["in_scope"], snap
nonce, snap_sha = snap["snapshot_nonce"], snap["snapshot_sha256"]
rep_path = home.state / "task-x1.readiness-verified" / h1 / f"review-gpt-5.4-{nonce}.md"
rep_bytes = (
    f"VERDICT: PASS head={h1}\n"
    f"<!-- verified-snapshot: {snap_sha} nonce={nonce} -->\n"
    "- Loosens a deny or allow list: no\n"
    "- Widens what a guard permits: no\n"
    "- Touches customer data, billing or spend: no\n"
    "Protected class: no - routine\n"
    "VERDICT: PASS\n"
).encode("utf-8")
ok_tx, status_tx, detail_tx = ar._commit_snapshot_pass_review(
    home, "task-x1", url, h1, base, meta["worktree"], snap, rep_path, rep_bytes,
    lambda fp: [[
        sys.executable, os.path.join(root, "bin/fm-review-record.py"), "review",
        "--pr", url, "--head", h1, "--verdict", "PASS", "--reader-model", "gpt-5.4",
        "--author-groups", json.dumps({"ship": ["claude-opus-4-6"]}),
        "--covered-groups", json.dumps(["ship"]), "--report", fp,
        "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
        "--dod-grades-verified", "--skill-receipt-sha256", "1" * 64,
    ]]
)
assert ok_tx, (status_tx, detail_tx)
PY
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "supervisor-committed strict merge after readiness must still dispatch 0 additional readers"
  [ "$(auto_state "$case_dir")" = "merged $AUTO_URL" ] \
    || fail "supervisor-committed strict merge expected merged, got: $(auto_state "$case_dir")"

  pass "R1/R2/R3/R11/R17(b,c)/R13(f) auto-review readiness gate, exemptions, closure preservation, fail-closed and TOCTOU hold"
}

test_zero_diff_and_symbolic_head_shortcircuit() {
  local case_dir cdir base h1 wt out rc ls_n reg_n rev_n cfg real_git
  real_git=$(command -v git)
  case_dir=$(auto_case gr-zero-diff claude-opus-4-6)
  base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1); wt="$case_dir/wt"
  cdir="$TMP_ROOT/gr-zero-matrix"; mkdir -p "$cdir" "$cdir/wrapbin" "$cdir/faildiff" "$cdir/failtree"
  cfg="$cdir/guard-cfg.md"; printf '# cfg\n' > "$cfg"

  # 1. C1/C2: Wrapper logging all git subcommands around fm_fake_ship_review_history symbolic-SHA fixture.
  cat > "$cdir/wrapbin/git" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GIT_CALLS"
exec "$FM_TEST_NEXT_GIT" "$@"
SH
  chmod +x "$cdir/wrapbin/git"
  : > "$cdir/git.calls"
  out=$(PATH="$cdir/wrapbin:$case_dir/fakebin:$BASE_PATH" FM_TEST_GIT_CALLS="$cdir/git.calls" \
    FM_TEST_NEXT_GIT="$case_dir/fakebin/git" \
    python3 "$ROOT/bin/fm-guard-readiness.py" classify-diff \
      --repo-dir "$wt" --base 0000000000000000000000000000000000000000 --head "$h1" --json) || fail "C1 symbolic classify-diff failed: $out"
  "$JQ_BIN" -e '.ok == true and (.rows | length) == 0 and .strict_registry_diff == false' >/dev/null <<<"$out" \
    || fail "C1 unexpected classify-diff json: $out"
  ls_n=$(grep -c 'ls-tree' "$cdir/git.calls" || true); reg_n=$(grep -c 'docs/guards/registry.json' "$cdir/git.calls" || true)
  expect_code 0 "$ls_n" "C1 zero-diff classify-diff must run 0 ls-tree calls"
  expect_code 0 "$reg_n" "C1 zero-diff classify-diff must run 0 registry diff calls"

  : > "$cdir/git.calls"
  out=$(PATH="$cdir/wrapbin:$case_dir/fakebin:$BASE_PATH" FM_TEST_GIT_CALLS="$cdir/git.calls" \
    FM_TEST_NEXT_GIT="$case_dir/fakebin/git" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    python3 "$ROOT/bin/fm-guard-readiness.py" check --auto --json \
      --record-dir "$case_dir/home/data/task-x1" --repo-dir "$wt" \
      --base 0000000000000000000000000000000000000000 --head "$h1") || fail "C1/C2 symbolic check --auto failed: $out"
  "$JQ_BIN" -e '.ok == true and .in_scope == false' >/dev/null <<<"$out" || fail "C1/C2 unexpected check --auto: $out"
  ls_n=$(grep -c 'ls-tree' "$cdir/git.calls" || true); rev_n=$(grep -c '\^{tree}' "$cdir/git.calls" || true)
  expect_code 0 "$ls_n" "C1 check --auto zero-diff must run 0 ls-tree calls"
  expect_code 0 "$rev_n" "C2 out-of-scope check --auto must run 0 head^{tree} calls"

  # Real equal commits (HEAD..HEAD) also short-circuit with 0 ls-tree / registry diff calls; legacy verify passes.
  : > "$cdir/git.calls"
  out=$(PATH="$cdir/wrapbin:$BASE_PATH" FM_TEST_GIT_CALLS="$cdir/git.calls" FM_TEST_NEXT_GIT="$real_git" \
    python3 "$ROOT/bin/fm-guard-readiness.py" classify-diff --repo-dir "$wt" --base "$h1" --head "$h1" --json) \
    || fail "C1 real equal-commit classify-diff failed: $out"
  ls_n=$(grep -c 'ls-tree' "$cdir/git.calls" || true); reg_n=$(grep -c 'docs/guards/registry.json' "$cdir/git.calls" || true)
  expect_code 0 "$ls_n" "C1 equal-commit classify-diff must run 0 ls-tree calls"
  expect_code 0 "$reg_n" "C1 equal-commit classify-diff must run 0 registry diff calls"

  local sym_dir sym_err
  sym_dir=$(make_case gr-sym-legacy)
  printf 'VERDICT: PASS head=%s\nProtected class: no - routine\nVERDICT: PASS\n' "$FJ_HEAD" > "$cdir/sym-pass.md"
  review_record_command "$sym_dir" review --pr "$FJ_URL" --head "$FJ_HEAD" --verdict PASS --reader-model "$AUTO_SONNET" \
    --author-groups '{"all":["gpt-5.1-codex"]}' --loosens-deny-allow-list no --widens-guard no \
    --customer-data-billing-spend no --dod-grades-verified \
    --skill-receipt-sha256 "1111111111111111111111111111111111111111111111111111111111111111" \
    --report "$cdir/sym-pass.md" >/dev/null || fail "C2 record review failed"
  : > "$cdir/git.calls"
  sym_err=$(PATH="$cdir/wrapbin:$sym_dir/fakebin:$BASE_PATH" FM_TEST_GIT_CALLS="$cdir/git.calls" \
    FM_TEST_NEXT_GIT="$sym_dir/fakebin/git" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_HOME="$sym_dir/home" FM_STATE_OVERRIDE="$sym_dir/state" \
    python3 "$ROOT/bin/fm-review-record.py" verify --pr "$FJ_URL" --head "$FJ_HEAD" --task task-x1 \
      --base 0000000000000000000000000000000000000000 2>&1) || fail "C2 symbolic verify failed: $sym_err"
  rev_n=$(grep -c '\^{tree}' "$cdir/git.calls" || true)
  expect_code 0 "$rev_n" "C2 symbolic fm-review-record.py verify must run 0 head^{tree} calls"

  # C1 negative: failing git diff shim (rc=128, empty stdout) fails closed in classify-diff and check --auto.
  printf '#!/usr/bin/env bash\nREAL_GIT=%q\n' "$real_git" > "$cdir/faildiff/git"
  cat >> "$cdir/faildiff/git" <<'SH'
if [ "${GIT_NO_REPLACE_OBJECTS:-}" = 1 ] && [ "${3:-} ${4:-}" = "diff --name-only" ]; then echo "fatal: diff error" >&2; exit 128; fi
exec "$REAL_GIT" "$@"
SH
  chmod +x "$cdir/faildiff/git"
  rc=0; out=$(PATH="$cdir/faildiff:$BASE_PATH" python3 "$ROOT/bin/fm-guard-readiness.py" classify-diff --repo-dir "$wt" --base "$base" --head "$h1" --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && case $out in *"git diff failed"*) ;; *) fail "C1 expected git diff failed, got: $out" ;; esac
  rc=0; out=$(PATH="$cdir/faildiff:$BASE_PATH" FM_GUARD_READINESS_CONFIG="$cfg" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    python3 "$ROOT/bin/fm-guard-readiness.py" check --auto --json --record-dir "$case_dir/home/data/task-x1" --repo-dir "$wt" --base "$base" --head "$h1" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C1 check --auto must fail closed on failing git diff: $out"

  # 2. C1 Row 1-3 unready diffs, C2 custody/dangling-symlink/direct verify_readiness_snapshot, and C5 D3 shared-worktree matrix.
  python3 - "$ROOT" "$cdir" "$cfg" "$AUTO_URL" "$AUTO_SONNET" <<'PY' || fail "zero-diff/C2/C5 Python regression matrix failed"
import importlib.util, json, os, shutil, subprocess, sys
root, cdir, cfg, url, sonnet = sys.argv[1:6]
spec = importlib.util.spec_from_file_location("gr", os.path.join(root, "bin/fm-guard-readiness.py"))
gr = importlib.util.module_from_spec(spec); spec.loader.exec_module(gr)

def run_git(repo, *a):
    p = subprocess.run(["git", "-C", str(repo), *a], capture_output=True, text=True, check=False)
    assert p.returncode == 0, (a, p.stdout, p.stderr)
    return p.stdout.strip()

def mkrepo(path, fname, content="ok\n"):
    os.makedirs(path, exist_ok=True)
    run_git(path, "init", "-q", "-b", "main")
    run_git(path, "config", "user.name", "fmtest")
    run_git(path, "config", "user.email", "fmtest@example.invalid")
    open(os.path.join(path, "README.md"), "w").write("base\n")
    run_git(path, "add", "README.md")
    run_git(path, "commit", "-q", "-m", "base")
    b = run_git(path, "rev-parse", "HEAD")
    full = os.path.join(path, fname)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    open(full, "w").write(content)
    run_git(path, "add", fname)
    run_git(path, "commit", "-q", "-m", "chg")
    h = run_git(path, "rev-parse", "HEAD")
    return b, h

def run_check(repo, rec, st, base, head, home=None, task_id=None, auto=True, extra_args=()):
    env = {k: v for k, v in os.environ.items() if k not in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_TASK_ID")}
    env["FM_GUARD_READINESS_CONFIG"] = cfg
    if home: env["FM_HOME"] = home
    if st: env["FM_STATE_OVERRIDE"] = st
    cmd = [sys.executable, os.path.join(root, "bin/fm-guard-readiness.py"), "check",
           *(["--auto"] if auto else []), "--json", "--config-file", cfg,
           "--record-dir", rec, "--repo-dir", repo, "--base", base, "--head", head]
    if task_id: cmd += ["--task-id", task_id]
    cmd.extend(extra_args)
    p = subprocess.run(cmd, capture_output=True, text=True, env=env, check=False)
    return p.returncode, p.stdout + p.stderr

# C1 negative: non-empty Row 1, Row 2, and Row 3 diffs without readiness.json must fail closed.
for row_i, rel in enumerate((".github/workflows/ci.yml", "evals/score.py", ".claude/hooks.json"), 1):
    rp = os.path.join(cdir, f"row{row_i}")
    rb, rh = mkrepo(rp, rel, "{}\n" if rel.endswith(".json") else "name: x\n")
    hm = os.path.join(cdir, f"row{row_i}-home")
    os.makedirs(os.path.join(hm, "state"), exist_ok=True); os.makedirs(os.path.join(hm, "data", f"t-r{row_i}"), exist_ok=True)
    open(os.path.join(hm, "state", f"t-r{row_i}.meta"), "w").write(f"kind=ship\nworktree={rp}\n")
    rc, out = run_check(rp, os.path.join(hm, "data", f"t-r{row_i}"), os.path.join(hm, "state"), rb, rh, home=hm)
    assert rc != 0, f"Row {row_i} diff {rel} passed without readiness: {out}"

# C2 custody: active strict task with PR + PASS row & NO .readiness-verified fails with custody error;
# out-of-scope task WITH .readiness-verified (dangling symlink, missing snapshot, bad head^{tree}) fails closed.
rp2 = os.path.join(cdir, "c2-custody"); cb, ch = mkrepo(rp2, "docs/note.md", "hi\n")
hm2 = os.path.join(cdir, "c2-home"); st2 = os.path.join(hm2, "state"); rec2 = os.path.join(hm2, "data", "t-c2")
os.makedirs(st2, exist_ok=True); os.makedirs(rec2, exist_ok=True)
open(os.path.join(st2, "t-c2.meta"), "w").write(f"kind=ship\nworktree={rp2}\nguard_design_scope=strict\npr={url}\n")
open(os.path.join(st2, "review-records.jsonl"), "w").write(json.dumps({"kind": "review", "pr": url, "head": ch, "verdict": "PASS"}) + "\n")
# Build valid strict readiness.json + seal for real commit rp2 using direct check helper fixtures:
import hashlib, time
cfg_sha = hashlib.sha256(open(cfg, "rb").read()).hexdigest()
open(os.path.join(rec2, "design.md"), "w").write("# Design\nHarm: x\n")
open(os.path.join(rec2, "case-plan.md"), "w").write("# Plan\n")
plan = {"schema": "fm-case-plan.v1", "callers": ["a"], "routes": ["b"], "states": ["c"],
        "contract_criteria": [{"id": "C1", "description": "d"}], "required_cases": [{"id": "R1", "source": "C1"}],
        "decision_points": [{"id": "D1", "location": "docs/note.md::hi", "branch": "hi"}]}
open(os.path.join(rec2, "case-plan.json"), "w").write(json.dumps(plan))
psha = hashlib.sha256(open(os.path.join(rec2, "case-plan.json"), "rb").read()).hexdigest()
dsha = hashlib.sha256(open(os.path.join(rec2, "design.md"), "rb").read()).hexdigest()
open(os.path.join(rec2, "case-plan.sha256"), "w").write(f"{psha}  case-plan.json\n")
open(os.path.join(rec2, "pre-code-check.md"), "w").write(f"Model: {sonnet}\nVerdict: PASS\nPlan-SHA256: {psha}\nDesign-SHA256: {dsha}\n")
for fn in ("case-plan.json", "case-plan.sha256", "design.md", "pre-code-check.md"):
    os.utime(os.path.join(rec2, fn), (1600000000, 1600000000))
presha = hashlib.sha256(open(os.path.join(rec2, "pre-code-check.md"), "rb").read()).hexdigest()
sf = os.path.join(st2, "t-c2.pre-code-session-r1.jsonl")
open(sf, "w").write(json.dumps({"type": "user", "message": {"role": "user", "content": f"t-c2 {psha} {dsha}"}}) + "\n" +
                    json.dumps({"type": "assistant", "message": {"role": "assistant", "model": sonnet, "content": [{"type": "text", "text": "PASS"}]}}) + "\n")
open(os.path.join(st2, "t-c2.pre-code-seal.json"), "w").write(json.dumps({
    "schema": "fm-pre-code-seal.v1", "task_id": "t-c2", "seal_kind": "pre-code", "base_sha_at_seal": cb,
    "head_commits_at_seal": 0, "pre_code_clean_worktree": True, "sealed_epoch": 1600000000,
    "case_plan_sha256": psha, "eval_plan_sha256": "", "design_sha256": dsha, "pre_code_check_sha256": presha,
    "round": 1, "pre_code_verdict": "PASS", "authenticated_served_models": [sonnet],
    "session_receipt_path": sf, "session_receipt_sha256": hashlib.sha256(open(sf, "rb").read()).hexdigest()}))
open(os.path.join(rec2, "readiness.json"), "w").write(json.dumps({
    "schema": "fm-guard-readiness.v1", "tier": "strict", "base_sha": cb, "head_sha": ch, "plan_sha256": psha,
    "config_sha256": cfg_sha, "harm_record": "design.md:2", "author_models": ["google/gemini-3.1-pro"], "late_plan": False, "late_reason": "",
    "pre_code_probe": {"command": "true", "observed": "ok"},
    "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "true", "observed": "ok", "result": "pass"}],
    "decision_point_faults": [{"decision_id": "D1", "location": "docs/note.md::hi", "branch": "hi", "fault_kind": "absent",
                               "test_command": "true", "observed": "ok", "result": "pass", "control_command": "false", "control_observed": "fail"}]}))
rc, out = run_check(rp2, rec2, st2, cb, ch, home=hm2, auto=True)
assert rc != 0 and "readiness-verified custody error" in out, f"C2(b) expected custody error, got ({rc}): {out}"

# C2(c): out-of-scope task WITH .readiness-verified (dangling symlink, missing snapshot, bad head^{tree}) fails closed.
st_oos = os.path.join(cdir, "oos-home", "state"); rec_oos = os.path.join(cdir, "oos-home", "data", "t-oos")
os.makedirs(st_oos, exist_ok=True); os.makedirs(rec_oos, exist_ok=True)
open(os.path.join(st_oos, "t-oos.meta"), "w").write(f"kind=ship\nworktree={rp2}\n")
rv_oos = os.path.join(st_oos, "t-oos.readiness-verified")
os.symlink(os.path.join(cdir, "nonexistent-rv-target"), rv_oos)
rc, out = run_check(rp2, rec_oos, st_oos, cb, ch, home=os.path.join(cdir, "oos-home"), auto=True)
assert rc != 0 and "readiness-verified custody error" in out, f"C2(c) dangling symlink must fail: {out}"
os.unlink(rv_oos); os.makedirs(rv_oos)
rc, out = run_check(rp2, rec_oos, st_oos, cb, ch, home=os.path.join(cdir, "oos-home"), auto=True)
assert rc != 0 and "missing frozen readiness snapshot" in out, f"C2(c) missing snapshot must fail: {out}"
bad_ctx = {"state_dir": gr.Path(st_oos), "task_id": "t-oos"}
res_bad_tree = gr.verify_readiness_snapshot(bad_ctx, rp2, gr.Path(rec_oos), cb, cb, "deadbeef" * 5, set(), {})
assert res_bad_tree == ["cannot resolve surface_tree_sha at head"], res_bad_tree

# C2(d) & R5 direct verify_readiness_snapshot checks.
assert gr.verify_readiness_snapshot({"state_dir": None, "task_id": "t"}, rp2, gr.Path(rec_oos), cb, cb, "deadbeef" * 5, {"guard"}, {}) == []
assert gr.verify_readiness_snapshot({"state_dir": gr.Path(st_oos), "task_id": ""}, rp2, gr.Path(rec_oos), cb, cb, "deadbeef" * 5, {"guard"}, {}) == []
assert gr.verify_readiness_snapshot({"state_dir": None, "task_id": "t"}, rp2, gr.Path(rec_oos), cb, cb, "deadbeef" * 5, {"guard"}, {}, freeze_path=os.path.join(cdir, "s.json")) == ["cannot resolve surface_tree_sha at head"]
assert gr.verify_readiness_snapshot({"state_dir": gr.Path(st2), "task_id": "t-c2"}, rp2, gr.Path(rec2), cb, cb, "deadbeef" * 5, {"guard"}, {}) == ["cannot resolve surface_tree_sha at head"]
assert gr.verify_readiness_snapshot({"state_dir": gr.Path(st_oos), "task_id": "t-oos-pre"}, rp2, gr.Path(rec_oos), cb, cb, ch, {"guard"}, {}) == []

# C5 (D3): shared-worktree positives & negatives (without --require-scope).
from pathlib import Path as _P
sh_repo = os.path.join(cdir, "shared-repo"); sb, sh = mkrepo(sh_repo, "docs/a.md", "hi\n")
row1_repo = os.path.join(cdir, "shared-r1"); r1b, r1h = mkrepo(row1_repo, ".github/workflows/ci.yml", "name: z\n")
def setup_home(tag, files, repo=sh_repo):
    h = os.path.join(cdir, f"d3-{tag}"); st = os.path.join(h, "state")
    shutil.rmtree(h, ignore_errors=True); os.makedirs(st, exist_ok=True)
    for k, body in files.items():
        os.makedirs(os.path.join(h, "data", k), exist_ok=True)
        open(os.path.join(st, f"{k}.meta"), "w").write(body.format(repo=repo))
    return h, st

h, st = setup_home("pos", {"t1": "kind=ship\nworktree={repo}\n", "t2": "kind=ship\nworktree={repo}\n", "td": "kind=docs\nworktree={repo}\n"})
for probe in ("t1", "t2"):
    rc, out = run_check(sh_repo, os.path.join(h, "data", probe), st, sb, sh, home=h)
    assert rc == 0, f"D3 positive {probe} failed: {out}"
h1, st1 = setup_home("docs-r1", {"t1": "kind=ship\nworktree={repo}\n", "td": "kind=docs\nworktree={repo}\n"}, repo=row1_repo)
rc, out = run_check(row1_repo, os.path.join(h1, "data", "td"), st1, r1b, r1h, home=h1)
assert rc != 0 and "readiness.json" in out, f"docs probe on Row 1 diff must fail custody: {out}"

for seg in (".pool", ".treehouse"):
    ph = os.path.join(cdir, f"conf-{seg[1:]}"); pwt = os.path.join(ph, seg, "slot1")
    os.makedirs(os.path.join(ph, "state"), exist_ok=True); os.makedirs(os.path.join(ph, "data", "a"), exist_ok=True)
    pb, phead = mkrepo(pwt, "docs/p.md", "p\n")
    open(os.path.join(ph, "state", "a.meta"), "w").write(f"kind=ship\nworktree={pwt}\n")
    open(os.path.join(ph, "state", "b.meta"), "w").write(f"kind=ship\nworktree={pwt}\n")
    rc, out = run_check(pwt, os.path.join(ph, "data", "a"), os.path.join(ph, "state"), pb, phead, home=ph, task_id="a")
    assert rc != 0 and "multiple state/*.meta entries claim worktree" in out, f"{seg} collision failed: {out}"

ch_a, st_a = setup_home("cross-a", {"a": "kind=ship\nworktree={repo}\n"})
ch_b, st_b = setup_home("cross-b", {"b": "kind=ship\nworktree={repo}\n"})
rc, out = run_check(sh_repo, os.path.join(ch_b, "data", "b"), None, sb, sh, home=ch_a)
assert rc != 0, f"cross-home collision must fail: {out}"

neg_cases = [
    ("scout", {"a": "kind=scout\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\n"}, "a", "multiple state/*.meta"),
    ("r1-std", {"a": "kind=ship\nworktree={repo}\nguard_design_scope=standard\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r1-p12", {"a": "kind=ship\nworktree={repo}\nguard_design_scope=exempt-p12\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r1-omit", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("docs-strict", {"a": "kind=docs\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r2-std", {"a": "kind=ship\nworktree={repo}\neval_design_scope=standard\n", "b": "kind=ship\nworktree={repo}\neval_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r2-omit", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\neval_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r3-omit", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\nhook_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r3-xrow", {"a": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n", "b": "kind=ship\nworktree={repo}\nhook_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("p12-ship", {"a": "kind=ship\nworktree={repo}\nguard_design_scope=exempt-p12\n", "b": "kind=ship\nworktree={repo}\n"}, "a", "multiple state/*.meta"),
    ("dup-key", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\nguard_design_scope=standard\n"}, "a", "has duplicate or conflicting"),
]
for tag, files, ptid, msg in neg_cases:
    nh, nst = setup_home(tag, files)
    rc, out = run_check(sh_repo, os.path.join(nh, "data", ptid), nst, sb, sh, home=nh)
    assert rc != 0 and msg in out, f"C5 negative {tag} expected {msg!r}, got ({rc}): {out}"

# Empty probe_tid on >1 meta and symlinked meta.
eh, est = setup_home("empty-probe", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\n"})
rec_plain = os.path.join(eh, "plain-rec"); os.makedirs(rec_plain, exist_ok=True)
rc, out = run_check(sh_repo, rec_plain, est, sb, sh, home=eh)
assert rc != 0 and "multiple state/*.meta" in out, f"empty probe_tid must fail: {out}"

sh_sym, sst_sym = setup_home("sym", {"a": "kind=ship\nworktree={repo}\n"})
sym_t = os.path.join(sh_sym, "target.meta"); open(sym_t, "w").write(f"kind=ship\nworktree={sh_repo}\n")
os.symlink(sym_t, os.path.join(sst_sym, "b.meta"))
rc, out = run_check(sh_repo, os.path.join(sh_sym, "data", "a"), sst_sym, sb, sh, home=sh_sym)
assert rc != 0 and "must not be a symlink" in out, f"symlink co-resident must fail: {out}"
sh_sym2, sst_sym2 = setup_home("sym-probe", {"b": "kind=ship\nworktree={repo}\n"})
os.makedirs(os.path.join(sh_sym2, "data", "a"), exist_ok=True)
os.symlink(os.path.join(cdir, "dangling-meta-target"), os.path.join(sst_sym2, "a.meta"))
rc, out = run_check(sh_repo, os.path.join(sh_sym2, "data", "a"), sst_sym2, sb, sh, home=sh_sym2)
assert rc != 0 and "must not be a symlink" in out, f"symlink probe_tid must fail: {out}"

# Unreadable chmod 000 checks (root-uid-safe).
if os.geteuid() != 0:
    uh, ust = setup_home("unr-pos", {"a": "kind=ship\nworktree={repo}\n", "r9": "kind=docs\nworktree={repo}\n"})
    os.chmod(os.path.join(ust, "r9.meta"), 0o000)
    try:
        rc, out = run_check(sh_repo, os.path.join(uh, "data", "a"), ust, sb, sh, home=uh)
        assert rc == 0, f"unrelaxed ship alongside unreadable r9.meta must pass (r9-reads parity): {out}"
    finally:
        os.chmod(os.path.join(ust, "r9.meta"), 0o600)

    for tag, pmeta in (("probe", "kind=ship\nworktree={repo}\n"), ("scout", "kind=scout\nworktree={repo}\n"),
                       ("std", "kind=ship\nworktree={repo}\nguard_design_scope=standard\n"),
                       ("p12", "kind=ship\nworktree={repo}\nguard_design_scope=exempt-p12\n"),
                       ("docs", "kind=docs\nworktree={repo}\n")):
        chm, cst = setup_home(f"unr-{tag}", {"a": pmeta, "locked": "kind=ship\nworktree={repo}\n"})
        target_m = os.path.join(cst, ("a.meta" if tag == "probe" else "locked.meta"))
        os.chmod(target_m, 0o000)
        try:
            rc, out = run_check(sh_repo, os.path.join(chm, "data", "a"), cst, sb, sh, home=chm)
            assert rc != 0 and "unavailable" in out and os.path.basename(target_m) in out, f"chmod000 {tag} failed ({rc}): {out}"
        finally:
            os.chmod(target_m, 0o600)
else:
    print("note - skipped chmod 000 checks under uid 0", file=sys.stderr)
PY

  pass "C1/C2/C5 zero-diff short-circuit, snapshot custody deferral, and shared-worktree matrix hold"
}

test_strict_captain_word_readiness_gate() {
  local case_dir cfg base h1 ts_c rc ctrl_bin
  case_dir=$(auto_case gr-cw-strict)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1)
  ts_c=$(git -C "$case_dir/wt" show -s --format=%ct "$h1")

  python3 - "$ROOT/bin/fm-review-record.py" "$case_dir" "$AUTO_URL" "$h1" "$((ts_c + 50))" <<'PY' || fail "PTY captain-word setup failed"
import os, pty, subprocess, sys
rec_bin, case_dir, url, head, at_ts = sys.argv[1:6]
m, s = pty.openpty()
env = {
    **os.environ,
    "FM_HOME": f"{case_dir}/home",
    "FM_STATE_OVERRIDE": f"{case_dir}/state",
    "NM_HOME": f"{case_dir}/user-home/.no-mistakes",
}
try:
    p = subprocess.Popen(
        [sys.executable, rec_bin, "captain-word", "--pr", url, "--head", head,
         "--words", "Strict merge word.", "--interactive-override", "--at", at_ts],
        stdin=s, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
    )
    os.close(s); s = -1; out, err = p.communicate()
finally:
    if s >= 0: os.close(s)
    os.close(m)
assert p.returncode == 0, out + err
PY

  # Without readiness.json, fm-review-record verify MUST refuse strict task even with valid captain-word!
  rc=0
  FM_GUARD_READINESS_CONFIG="$cfg" review_record_command "$case_dir" verify --pr "$AUTO_URL" --head "$h1" > "$case_dir/cw-noread.out" 2>&1 || rc=$?
  expect_code 1 "$rc" "RC-D1-F2a: verify on strict captain-word without readiness must refuse: $(cat "$case_dir/cw-noread.out")"
  assert_grep 'guard readiness gate failed' "$case_dir/cw-noread.out" "RC-D1-F2a refusal did not name readiness gate"

  # Auto-review step also stays held (0 readers, 0 merges).
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "strict captain-word without readiness must dispatch 0 readers"
  expect_code 0 "$(auto_merges "$case_dir")" "strict captain-word without readiness must never merge"

  # Writing Strict readiness artifacts clears verify -> PASSES (captain-word)!
  auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "gpt-5.1-codex" "claude-sonnet-5-5"
  FM_GUARD_READINESS_CONFIG="$cfg" review_record_command "$case_dir" verify --pr "$AUTO_URL" --head "$h1" > "$case_dir/cw-read-ok.out" 2>&1 \
    || fail "strict captain-word with valid readiness must pass verify: $(cat "$case_dir/cw-read-ok.out")"
  assert_grep 'review: captain-word' "$case_dir/cw-read-ok.out" "verify with readiness did not return captain-word"

  # RC-D1-F2a single-fault sensitivity control: bypassing check_readiness_for_verify flips verify without readiness from 1 -> 0.
  rm -f "$case_dir/home/data/task-x1/readiness.json"
  ctrl_bin="$case_dir/ctrl-f2a/bin"
  mkdir -p "$ctrl_bin"
  python3 - "$ROOT/bin" "$ctrl_bin" <<'PY' || fail "RC-D1-F2a control setup failed"
import os, pathlib, sys
src_bin, dst_bin = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
orig = (src_bin / "fm-review-record.py").read_text(encoding="utf-8")
sig = "def check_readiness_for_verify(home, task, base, head, derived_families, pr=\"\"):"
assert sig in orig, "missing check_readiness_for_verify anchor"
(dst_bin / "fm-review-record.py").write_text(orig.replace(sig, sig + "\n    return", 1), encoding="utf-8")
(dst_bin / "fm-review-record.py").chmod(0o755)
for item in src_bin.iterdir():
    if item.name != "fm-review-record.py" and not (dst_bin / item.name).exists():
        os.symlink(item, dst_bin / item.name)
PY
  rc=0
  NM_HOME="$case_dir/user-home/.no-mistakes" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_GUARD_READINESS_CONFIG="$cfg" "$ctrl_bin/fm-review-record.py" verify \
    --pr "$AUTO_URL" --head "$h1" --task task-x1 --base "$base" > "$case_dir/cw-ctrl.out" 2>&1 || rc=$?
  expect_code 0 "$rc" "RC-D1-F2a single-fault control bypassing check_readiness_for_verify should exit 0: $(cat "$case_dir/cw-ctrl.out")"
  pass "RC-D1-F2a Strict captain-word verify refuses absent readiness, clears on valid readiness, and flips on single-fault bypass"
}

test_same_head_retire_and_stale_run_custody() {
  [ "$(id -u)" -ne 0 ] || fail "B2 chmod/custody checks require non-root uid"
  local cfg="$TMP_ROOT/b2-cfg.md" cdir
  printf '# cfg\n' > "$cfg"
  cdir="$TMP_ROOT/b2-suite"
  rm -rf "$cdir"
  mkdir -p "$cdir"

  # 1. RC-B2-same-head-incomplete-and-fail-retry:
  # 1a) Runner failure (rc=1 -> M1 burns -> state=failed, outcome=None) + updating records.md & readiness.json -> M2 dispatches & merges via auto_step!
  local c_fail base h1
  c_fail=$(auto_case b2-fail-retry gpt-5.1-codex)
  base=$(cat "$c_fail/github-base"); h1=$(auto_sha "$c_fail" h1)
  printf 'guard_design_scope=strict\nyolo=on\n' >> "$c_fail/state/task-x1.meta"
  auto_write_strict_readiness "$c_fail" "$cfg" "$base" "$h1" "gpt-5.1-codex" "$AUTO_SONNET"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$c_fail/fail-once.sh"
  cat > "$c_fail/fake-runner.sh" <<'SH'
#!/usr/bin/env bash
D=$1; URL=$2; H=$3; DIFF=$4; PROJECT=$5; MODEL=${6:-default}
C=$FM_AUTO_CASE
printf 'argv: %s|%s\n' "$H" "$MODEL" >> "$C/runner.calls"
if [ "$(wc -l < "$C/runner.calls" | tr -d ' ')" -eq 1 ]; then
  echo "simulated runner failure" >&2
  exit 1
fi
{
  printf 'VERDICT: PASS head=%s\n' "$H"
  printf -- '- Loosens a deny or allow list: no - ok\n'
  printf -- '- Widens what a guard permits: no - ok\n'
  printf -- '- Touches customer data, billing or spend: no - ok\n'
  while read -r _t _s id; do printf 'DoD %s: Passed - ok\n' "$id"; done < "$D/dod-items.txt"
  printf 'Protected class: no - ok\nVERDICT: PASS\n'
} > "$D/review.md"
printf '{"type":"assistant","message":{"role":"assistant","model":"%s"}}\n' "$MODEL" > "$D/session-record.jsonl"
echo "served-model: $MODEL"
exit 0
SH
  chmod +x "$c_fail/fake-runner.sh"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$c_fail"; auto_wait "$c_fail"
  [ -f "$c_fail/state/task-x1.readiness-verified/$h1.json" ] || fail "B2 runner-fail setup missing H1.json"
  expect_code 1 "$(auto_calls "$c_fail")" "B2 runner-fail Round 1 expected 1 call"
  # After M1 finishes exiting 1 and BEFORE next auto_step collects+dispatches M2, update records.md & readiness.json -> M2 retires S1/P1 & promotes S2/P2!
  printf 'Updated records after runner fail.\n' > "$c_fail/home/data/task-x1/records.md"
  "$JQ_BIN" '.pre_code_probe.observed = "updated-after-fail"' "$c_fail/home/data/task-x1/readiness.json" > "$c_fail/r.tmp"
  mv "$c_fail/r.tmp" "$c_fail/home/data/task-x1/readiness.json"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$c_fail"; auto_wait "$c_fail"
  [ "$(auto_calls "$c_fail")" -eq 2 ] || fail "B2 same-head runner-fail retry after readiness update must dispatch M2 (calls=$(auto_calls "$c_fail"), state=$(auto_state "$c_fail"))"
  grep -q 'updated-after-fail' "$c_fail/state/task-x1.readiness-verified/$h1.pack/readiness.json" \
    || fail "B2 re-freeze did not promote updated readiness.json into H1.pack"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$c_fail"
  [ "$(auto_merges "$c_fail")" -eq 1 ] || fail "B2 same-head runner-fail retry must complete merge (merges=$(auto_merges "$c_fail"), state=$(auto_state "$c_fail"), helper=$(cat "$c_fail/helper.err"))"

  # 1b) INCOMPLETE verdict + records.md/readiness.json update -> request_read retires & re-freezes + untouched D1 & Note 6 + 2..6 + 13 fault controls:
  python3 - "$ROOT" "$cdir" "$cfg" "$AUTO_URL" "$AUTO_TERRA" "$AUTO_SONNET" "$AUTO_DEEPSEEK" <<'PY' || fail "B2 python custody matrix and 13 fault controls failed"
import fcntl, hashlib, importlib.util, json, os, pathlib, shutil, signal, subprocess, sys

root = pathlib.Path(sys.argv[1])
cdir = pathlib.Path(sys.argv[2])
cfg = pathlib.Path(sys.argv[3])
url, terra, sonnet, deepseek = sys.argv[4:8]

spec_ar = importlib.util.spec_from_file_location("ar_orig", str(root / "bin/fm-pr-auto-review.py"))
ar_orig = importlib.util.module_from_spec(spec_ar); spec_ar.loader.exec_module(ar_orig)
cfg_sha = hashlib.sha256(cfg.read_bytes()).hexdigest()

def clean_env(home, gh_bin, extra=None):
    env = {k: v for k, v in os.environ.items() if k not in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_TASK_ID")}
    env.update({
        "FM_HOME": str(home), "FM_STATE_OVERRIDE": str(home / "state"),
        "FM_DATA_OVERRIDE": str(home / "data"), "FM_CONFIG_OVERRIDE": str(home / "config"),
        "FM_PR_GH_BIN": str(gh_bin), "FM_GUARD_READINESS_CONFIG": str(cfg),
        "FM_PR_AUTO_REVIEW_INTERVAL": "0",
        "PATH": f"{pathlib.Path(gh_bin).parent}:{env.get('PATH', '')}",
    })
    if extra:
        env.update(extra)
    return env

def set_proc_env(env_dict):
    saved = {k: os.environ.get(k) for k in set(env_dict) | {"FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_PR_GH_BIN", "FM_GUARD_READINESS_CONFIG", "PATH"}}
    for k, v in env_dict.items():
        os.environ[k] = v
    return saved

def restore_proc_env(saved):
    for k, v in saved.items():
        if v is None: os.environ.pop(k, None)
        else: os.environ[k] = v

def rgit(repo, *args, epoch=1600001000):
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update({
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Firstmate Tests", "GIT_AUTHOR_EMAIL": "tests@example.invalid",
        "GIT_COMMITTER_NAME": "Firstmate Tests", "GIT_COMMITTER_EMAIL": "tests@example.invalid",
        "GIT_AUTHOR_DATE": f"{epoch} +0000", "GIT_COMMITTER_DATE": f"{epoch} +0000",
    })
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=True, env=env).stdout.strip()

def build_b2_case(tag, authors=None, scope="strict", pre_reviewer=None, pre_reviewers=None, ship_model="gpt-5.1-codex"):
    d = cdir / tag; shutil.rmtree(d, ignore_errors=True)
    home = d / "home"; st = home / "state"; rec = home / "data" / "task-b2"
    wt = d / "wt"; origin = d / "origin.git"; fb = d / "fakebin"
    for p in (st, home / "config", rec, wt, fb): p.mkdir(parents=True, exist_ok=True)
    rgit(wt, "init", "-q", "-b", "main", epoch=1600000100)
    (wt / "README.md").write_text("seed\n", encoding="utf-8")
    rgit(wt, "add", "README.md", epoch=1600000100); rgit(wt, "commit", "-q", "-m", "seed", epoch=1600000100)
    base = rgit(wt, "rev-parse", "HEAD")
    rgit(wt, "checkout", "-q", "-B", "fm/b2")
    (wt / ".github/workflows").mkdir(parents=True, exist_ok=True)
    (wt / ".github/workflows/ci.yml").write_text("name: b2\n", encoding="utf-8")
    rgit(wt, "add", ".github/workflows/ci.yml", epoch=1600001000); rgit(wt, "commit", "-q", "-m", "h1", epoch=1600001000)
    if authors and len(authors) >= 2:
        (wt / "pipeline.txt").write_text("pipe\n", encoding="utf-8")
        rgit(wt, "add", "pipeline.txt", epoch=1600001050)
        env2 = {
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Firstmate Tests", "GIT_AUTHOR_EMAIL": "tests@example.invalid",
            "GIT_COMMITTER_NAME": "Firstmate Tests", "GIT_COMMITTER_EMAIL": "tests@example.invalid",
            "GIT_AUTHOR_DATE": "1600001050 +0000", "GIT_COMMITTER_DATE": "1600001050 +0000",
        }
        subprocess.run(["git", "-C", str(wt), "commit", "-q", "-m", "pipe"], check=True, env=env2)
    h1 = rgit(wt, "rev-parse", "HEAD")
    subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
    rgit(wt, "remote", "add", "origin", str(origin))
    rgit(wt, "push", "-q", "origin", "main", "fm/b2")
    rgit(wt, "push", "-q", "-f", "origin", "HEAD:refs/pull/9/head")

    pre_revs = list(pre_reviewers) if pre_reviewers else [pre_reviewer or sonnet]
    (rec / "design.md").write_text("# Design\nHarm: irreversible.\n", encoding="utf-8")
    (rec / "contract.md").write_text("# Contract\n- Scope: `.github/workflows/ci.yml`, `pipeline.txt`.\n\n### Mandatory items\n- **C1** Item one *(mandatory)*\n", encoding="utf-8")
    (rec / "brief.md").write_text(f"# Brief\n\n## Definition Of Done (task)\ncontract={rec / 'contract.md'}\n\n## How You're Graded\nGraded.\n", encoding="utf-8")
    plan_doc = {"schema": "fm-case-plan.v1", "callers": [".github/workflows/ci.yml"], "routes": ["r"], "states": ["s"],
                "contract_criteria": [{"id": "C1", "description": "ok"}], "required_cases": [{"id": "R1", "source": "C1", "description": "ok"}],
                "decision_points": [{"id": "D1", "location": ".github/workflows/ci.yml::name", "branch": "ok"}]}
    (rec / "case-plan.json").write_text(json.dumps(plan_doc), encoding="utf-8")
    psha = hashlib.sha256((rec / "case-plan.json").read_bytes()).hexdigest()
    dsha = hashlib.sha256((rec / "design.md").read_bytes()).hexdigest()
    (rec / "case-plan.sha256").write_text(f"{psha}  case-plan.json\n", encoding="utf-8")
    model_lines = "\n".join(f"Model: {m}" for m in pre_revs)
    (rec / "pre-code-check.md").write_text(f"{model_lines}\nRound: 1/2\nVerdict: PASS\nPlan-SHA256: {psha}\nDesign-SHA256: {dsha}\n", encoding="utf-8")
    for fn in ("case-plan.json", "case-plan.sha256", "design.md", "pre-code-check.md"):
        os.utime(rec / fn, (1600000000, 1600000000))
    pre_sha = hashlib.sha256((rec / "pre-code-check.md").read_bytes()).hexdigest()
    sf = st / "task-b2.pre-code-session-r1.jsonl"
    sf_rows = [json.dumps({"type": "user", "message": {"role": "user", "content": f"task-b2 Plan-SHA256: {psha} Design-SHA256: {dsha}"}})]
    sf_rows.extend(json.dumps({"type": "assistant", "message": {"role": "assistant", "model": m, "content": [{"type": "text", "text": "PASS"}]}}) for m in pre_revs)
    sf.write_text("\n".join(sf_rows) + "\n", encoding="utf-8")
    (st / "task-b2.pre-code-seal.json").write_text(json.dumps({
        "schema": "fm-pre-code-seal.v1", "task_id": "task-b2", "seal_kind": "pre-code", "base_sha_at_seal": base,
        "head_commits_at_seal": 0, "pre_code_clean_worktree": True, "sealed_epoch": 1600000500,
        "case_plan_sha256": psha, "eval_plan_sha256": "", "design_sha256": dsha, "pre_code_check_sha256": pre_sha,
        "round": 1, "pre_code_verdict": "PASS", "authenticated_served_models": pre_revs,
        "session_receipt_path": str(sf), "session_receipt_sha256": hashlib.sha256(sf.read_bytes()).hexdigest(),
    }), encoding="utf-8")
    (rec / "readiness.json").write_text(json.dumps({
        "schema": "fm-guard-readiness.v1", "tier": "strict", "base_sha": base, "head_sha": h1,
        "plan_sha256": psha, "config_sha256": cfg_sha, "harm_record": "design.md:2", "author_models": authors or [ship_model],
        "late_plan": False, "late_reason": "", "pre_code_probe": {"command": "true", "observed": "initial"},
        "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "t", "observed": "ok", "result": "pass"}],
        "decision_point_faults": [{"decision_id": "D1", "location": ".github/workflows/ci.yml::name", "branch": "ok", "fault_kind": "absent",
                                   "test_command": "t", "observed": "ok", "result": "pass", "control_command": "c", "control_observed": "fail"}],
    }), encoding="utf-8")
    csha = hashlib.sha256((rec / "contract.md").read_bytes()).hexdigest()
    (st / "task-b2.meta").write_text(
        f"kind=ship\nmode=direct-PR\nyolo=on\nmodel={ship_model}\nbranch=fm/b2\nworktree={wt}\nproject={wt}\nguard_design_scope={scope}\npr={url}\ncontract={rec / 'contract.md'}@{csha}\n",
        encoding="utf-8",
    )
    (home / "config/crew-dispatch.json").write_text(json.dumps({
        "rules": [{"when": "Isolated independent quality review of a specific pull request",
                   "use": [{"harness": "omp", "model": terra}, {"harness": "claude", "model": sonnet}],
                   "fallback": [{"harness": "dsh", "model": deepseek}]}]
    }), encoding="utf-8")
    runner = d / "fake-runner.sh"
    runner.write_text(
        "#!/usr/bin/env bash\n"
        "D=$1; H=$3; MODEL=${6:-default}\n"
        "C=$FM_B2_CASE\n"
        "printf 'argv:%s|%s\\n' \"$H\" \"$MODEL\" >> \"$C/runner.calls\"\n"
        "MODE=$(cat \"$C/mode\" 2>/dev/null || echo pass)\n"
        "W=PASS; [ \"$MODE\" = incomplete ] && W=INCOMPLETE\n"
        "{\n"
        "  printf 'VERDICT: %s head=%s\\n' \"$W\" \"$H\"\n"
        "  printf -- '- Loosens a deny or allow list: no - ok\\n'\n"
        "  printf -- '- Widens what a guard permits: no - ok\\n'\n"
        "  printf -- '- Touches customer data, billing or spend: no - ok\\n'\n"
        "  while read -r _t _s id; do printf 'DoD %s: Passed - ok\\n' \"$id\"; done < \"$D/dod-items.txt\"\n"
        "  printf 'Protected class: no - ok\\nVERDICT: %s\\n' \"$W\"\n"
        "} > \"$D/review.md\"\n"
        "printf '{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"model\":\"%s\"}}\\n' \"$MODEL\" > \"$D/session-record.jsonl\"\n"
        "echo \"served-model: $MODEL\"\n"
        "exit 0\n",
        encoding="utf-8",
    )
    runner.chmod(0o755)
    (home / "config/review-runner").write_text(str(runner) + "\n", encoding="utf-8")
    gh_head_f = d / "gh-head"; gh_head_f.write_text(h1, encoding="utf-8")
    gh_bin = fb / "gh"
    gh_bin.write_text(
        f"#!/usr/bin/env python3\n"
        f"import json, sys\n"
        f"h = open({str(gh_head_f)!r}).read().strip()\n"
        f"if len(sys.argv) >= 3 and sys.argv[1] == 'pr' and sys.argv[2] == 'view':\n"
        f"    print(json.dumps({{'state': 'OPEN', 'isDraft': False, 'mergeStateStatus': 'CLEAN', 'headRefOid': h, 'baseRefOid': {base!r}, 'baseRefName': 'main', 'title': 'T', 'body': 'B', 'labels': [], 'mergeable': 'MERGEABLE', 'statusCheckRollup': []}}))\n"
        f"    sys.exit(0)\n"
        f"if len(sys.argv) >= 2 and sys.argv[1] == 'api':\n"
        f"    if 'branches/main' in ' '.join(sys.argv):\n"
        f"        print(json.dumps({{'protected': False}}))\n"
        f"    else:\n"
        f"        print('[]')\n"
        f"    sys.exit(0)\n"
        f"sys.exit(0)\n",
        encoding="utf-8",
    )
    gh_bin.chmod(0o755)
    return d, home, st, rec, wt, base, h1, gh_bin, runner

def wait_runs(home):
    rd = home.root / "task-b2.d"
    if not rd.exists():
        return
    for rdir in sorted(rd.glob("*.run")):
        if not (rdir / "request.json").exists():
            continue
        with open(rdir / "lock", "a+") as lf:
            fcntl.flock(lf, fcntl.LOCK_EX)
            fcntl.flock(lf, fcntl.LOCK_UN)
        assert (rdir / "result.json").exists(), f"missing result.json after lock release in {rdir}"

def in_case_env(d, home, gh_bin, extra=None):
    e = clean_env(home, gh_bin, {"FM_B2_CASE": str(d), **(extra or {})})
    return set_proc_env(e)

# 1b) INCOMPLETE retry + updated data/<task>/{records.md, readiness.json} + full collect -> verify -> direct commit
d1b, hm1b, st1b, rec1b, wt1b, b1b, h1_1b, gh1b, _ = build_b2_case("inc-retry")
(d1b / "mode").write_text("incomplete\n", encoding="utf-8")
sv = in_case_env(d1b, hm1b, gh1b)
try:
    h_obj = ar_orig.Home(); s_obj = ar_orig.Sidecar(h_obj, "task-b2", url); meta_obj = ar_orig.read_meta(h_obj, "task-b2")
    view = ar_orig.gh_view(url); plan = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
    assert ar_orig.request_read(h_obj, "task-b2", url, h1_1b, b1b, s_obj, meta_obj, view, plan, sonnet, ["ship"]) is None
    wait_runs(h_obj)
    assert not ar_orig.collect(h_obj, "task-b2", url, h1_1b, b1b, s_obj, meta_obj)
    assert s_obj.head(h1_1b)["attempts"][sonnet]["state"] == "returned"
    # Update records.md AND readiness.json on SAME head H1 and retry via request_read:
    (rec1b / "records.md").write_text("Updated evidence for retry.\n", encoding="utf-8")
    rd1b = json.loads((rec1b / "readiness.json").read_text()); rd1b["pre_code_probe"]["observed"] = "retried-inc"
    (rec1b / "readiness.json").write_text(json.dumps(rd1b), encoding="utf-8")
    (d1b / "mode").write_text("pass\n", encoding="utf-8")
    err_ret = ar_orig.request_read(h_obj, "task-b2", url, h1_1b, b1b, s_obj, meta_obj, view, plan, deepseek, ["ship"])
    assert err_ret is None, err_ret
    wait_runs(h_obj)
    assert "retried-inc" in (st1b / f"task-b2.readiness-verified/{h1_1b}.pack/readiness.json").read_text()
    assert not ar_orig.collect(h_obj, "task-b2", url, h1_1b, b1b, s_obj, meta_obj)
    assert (st1b / f"task-b2.readiness-verified/{h1_1b}.committed.json").exists()
    pv = subprocess.run([sys.executable, str(root / "bin/fm-review-record.py"), "verify", "--pr", url, "--head", h1_1b, "--task", "task-b2", "--base", b1b, "--json"],
                        capture_output=True, text=True, check=False)
    assert pv.returncode == 0, pv.stdout
finally:
    restore_proc_env(sv)

# 1c) Untouched direct test_D1 flow preserves snap + Note 6 skip-removal verification!
d1c, hm1c, st1c, rec1c, wt1c, b1c, h1_1c, gh1c, _ = build_b2_case("d1-preserve")
sv = in_case_env(d1c, hm1c, gh1c)
try:
    hc = ar_orig.Home(); sc = ar_orig.Sidecar(hc, "task-b2", url); mc = ar_orig.read_meta(hc, "task-b2")
    vc = ar_orig.gh_view(url); pc = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
    snap_d1 = ar_orig.verify_non_repair_readiness(hc, "task-b2", url, h1_1c, b1c, sc, mc, author_families={"openai"}, freeze=True)
    assert snap_d1["ok"]
    assert ar_orig.request_read(hc, "task-b2", url, h1_1c, b1c, sc, mc, vc, pc, sonnet, ["ship"]) is None
    wait_runs(hc)
    assert hashlib.sha256(pathlib.Path(snap_d1["snapshot_path"]).read_bytes()).hexdigest() == snap_d1["snapshot_sha256"]
    # Note 6 check: on a fresh D1 flow (attempts={}), removing only_if_stale_or_retried skip rotates snap_sha so snap_d1m mismatches!
    d1n, hmn, stn, recn, wtn, bn, h1n, ghn, _ = build_b2_case("d1-n6-mut")
    sv_n = in_case_env(d1n, hmn, ghn)
    try:
        src_ar = (root / "bin/fm-pr-auto-review.py").read_text(encoding="utf-8").replace("BIN = Path(__file__).resolve().parent", f"BIN = Path({str(root / 'bin')!r})", 1)
        src_cust = (root / "bin/fm_readiness_custody.py").read_text(encoding="utf-8")
        old_n6 = "                    if (\n                        only_if_stale_or_retried"
        assert src_cust.count(old_n6) == 1
        cust_n6_p = d1n / "cust_n6.py"
        cust_n6_p.write_text(src_cust.replace(old_n6, "                    if (\n                        False and only_if_stale_or_retried", 1), encoding="utf-8")
        mut_n6_p = d1n / "ar_n6.py"
        mut_n6_p.write_text(src_ar.replace("CUSTODY_PATH = None", f"CUSTODY_PATH = Path({str(cust_n6_p)!r})", 1), encoding="utf-8")
        sp_n6 = importlib.util.spec_from_file_location("ar_n6", str(mut_n6_p)); m_n6 = importlib.util.module_from_spec(sp_n6); sp_n6.loader.exec_module(m_n6); m_n6.BIN = ar_orig.BIN
        hcn = m_n6.Home(); scn = m_n6.Sidecar(hcn, "task-b2", url); mcn = m_n6.read_meta(hcn, "task-b2")
        vcn = m_n6.gh_view(url); pcn = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
        snap_d1m = m_n6.verify_non_repair_readiness(hcn, "task-b2", url, h1n, bn, scn, mcn, author_families={"openai"}, freeze=True)
        assert snap_d1m["ok"]
        err_n6 = m_n6.request_read(hcn, "task-b2", url, h1n, bn, scn, mcn, vcn, pcn, sonnet, ["ship"])
        assert err_n6 is None, err_n6
        wait_runs(hcn)
        assert hashlib.sha256(pathlib.Path(snap_d1m["snapshot_path"]).read_bytes()).hexdigest() != snap_d1m["snapshot_sha256"], "Note 6 failed"
    finally:
        restore_proc_env(sv_n)
finally:
    restore_proc_env(sv)

# 2. RC-B2-closure-r3-and-multireader-preserve
d2, hm2, st2, rec2, wt2, b2, h1_2, gh2, _ = build_b2_case("r3-and-multi")
sv = in_case_env(d2, hm2, gh2)
try:
    h2o = ar_orig.Home(); s2o = ar_orig.Sidecar(h2o, "task-b2", url); m2o = ar_orig.read_meta(h2o, "task-b2")
    v2o = ar_orig.gh_view(url); p2o = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
    snap2 = ar_orig.verify_non_repair_readiness(h2o, "task-b2", url, h1_2, b2, s2o, m2o, freeze=True)
    assert snap2["ok"] and snap2["snapshot_sha256"]
    # Hold readiness.lock via ack/release pipes + pass prior_fail -> R3 skips retirement and dispatches!
    (d2 / "pfail.md").write_text("VERDICT: FAIL\nblocker\n", encoding="utf-8")
    ack_r, ack_w = os.pipe(); rel_r, rel_w = os.pipe()
    p_l2 = subprocess.Popen(
        [sys.executable, "-c",
         "import fcntl, os, sys; f=open(sys.argv[1],'a+'); fcntl.flock(f,fcntl.LOCK_EX); "
         "os.write(int(sys.argv[2]), b'OK'); os.close(int(sys.argv[2])); os.read(int(sys.argv[3]), 1)",
         str(h2o.root / "task-b2.readiness.lock"), str(ack_w), str(rel_r)],
        pass_fds=(ack_w, rel_r),
    )
    os.close(ack_w); os.close(rel_r)
    assert os.read(ack_r, 2) == b"OK"; os.close(ack_r)
    try:
        err_r3 = ar_orig.request_read(
            h2o, "task-b2", url, h1_2, b2, s2o, m2o, v2o, p2o, sonnet, ["ship"],
            prior_fail={"head": "0" * 40, "report": str(d2 / "pfail.md")},
        )
        assert err_r3 is None, f"R3 closure must bypass retirement & lock: {err_r3}"
    finally:
        os.close(rel_w)
        assert p_l2.wait() == 0
    wait_runs(h2o)
    assert hashlib.sha256(pathlib.Path(snap2["snapshot_path"]).read_bytes()).hexdigest() == snap2["snapshot_sha256"]
finally:
    restore_proc_env(sv)

# 2b) Multi-reader split-coverage preserves H1.json + H1.committed.json across Reader 2 dispatch -> collect -> verify -> merge:
d2m, hm2m, st2m, rec2m, wt2m, b2m, h1_2m, gh2m, _ = build_b2_case("multi-reader", pre_reviewers=[deepseek, "google/gemini-3.1-pro"], ship_model="custom/opaque-author")
(hm2m / "config/crew-dispatch.json").write_text(json.dumps({
    "rules": [{"when": "Isolated independent quality review of a specific pull request",
               "use": [{"harness": "omp", "model": terra}, {"harness": "claude", "model": sonnet}],
               "fallback": []}]
}), encoding="utf-8")
sv = in_case_env(d2m, hm2m, gh2m)
try:
    hm_m = ar_orig.Home(); s_m = ar_orig.Sidecar(hm_m, "task-b2", url); m_m = ar_orig.read_meta(hm_m, "task-b2")
    v_m = ar_orig.gh_view(url)
    pl1, pl1_err = ar_orig.author_plan(hm_m, "task-b2", url, h1_2m, b2m)
    assert pl1 is not None and not pl1_err, pl1_err
    req1_err = ar_orig.request_read(hm_m, "task-b2", url, h1_2m, b2m, s_m, m_m, v_m, pl1, terra, ["ship"])
    assert req1_err is None, req1_err
    wait_runs(hm_m)
    assert ar_orig.collect(hm_m, "task-b2", url, h1_2m, b2m, s_m, m_m) is False
    snap_p_m = st2m / f"task-b2.readiness-verified/{h1_2m}.json"
    comm_p_m = st2m / f"task-b2.readiness-verified/{h1_2m}.committed.json"
    assert snap_p_m.is_file() and comm_p_m.is_file()
    s_sha_before = hashlib.sha256(snap_p_m.read_bytes()).hexdigest()
    c_before = json.loads(comm_p_m.read_text(encoding="utf-8"))["entries"]
    assert len(c_before) == 1
    # Reader 2 covers remaining required family while committed authorization exists -> reuses H1.json & preserves Entry 1!
    (rec2m / "records.md").write_text("Reader 2 note without changing readiness snapshot.\n", encoding="utf-8")
    pl2, pl2_err = ar_orig.author_plan(hm_m, "task-b2", url, h1_2m, b2m)
    assert pl2 is not None and pl2.get("uncovered"), (pl2, pl2_err)
    req2_err = ar_orig.request_read(hm_m, "task-b2", url, h1_2m, b2m, s_m, m_m, v_m, pl2, sonnet, ["ship"])
    assert req2_err is None, req2_err
    wait_runs(hm_m)
    assert hashlib.sha256(snap_p_m.read_bytes()).hexdigest() == s_sha_before
    assert ar_orig.collect(hm_m, "task-b2", url, h1_2m, b2m, s_m, m_m) is False
    c_after = json.loads(comm_p_m.read_text(encoding="utf-8"))["entries"]
    assert len(c_after) == 2 and c_after[0] == c_before[0], (c_before, c_after)
    pv_m = subprocess.run([sys.executable, str(root / "bin/fm-review-record.py"), "verify", "--pr", url, "--head", h1_2m, "--task", "task-b2", "--base", b2m, "--json"],
                          capture_output=True, text=True, check=False)
    assert pv_m.returncode == 0, pv_m.stdout + pv_m.stderr
finally:
    restore_proc_env(sv)

# 3. RC-B2-retire-refuses-active-reader-and-busy-lock
d3, hm3, st3, rec3, wt3, b3, h1_3, gh3, _ = build_b2_case("retire-active")
sv = in_case_env(d3, hm3, gh3)
try:
    h3o = ar_orig.Home(); s3o = ar_orig.Sidecar(h3o, "task-b2", url); m3o = ar_orig.read_meta(h3o, "task-b2")
    snap3 = ar_orig.verify_non_repair_readiness(h3o, "task-b2", url, h1_3, b3, s3o, m3o, freeze=True); assert snap3["ok"]
    rv3 = st3 / "task-b2.readiness-verified"; sp3 = rv3 / f"{h1_3}.json"; pk3 = rv3 / f"{h1_3}.pack"
    # 3a) Busy _ReadinessLock
    ar3, aw3 = os.pipe(); rr3, rw3 = os.pipe()
    p3 = subprocess.Popen(
        [sys.executable, "-c",
         "import fcntl, os, sys; f=open(sys.argv[1],'a+'); fcntl.flock(f,fcntl.LOCK_EX); "
         "os.write(int(sys.argv[2]), b'OK'); os.close(int(sys.argv[2])); os.read(int(sys.argv[3]), 1)",
         str(h3o.root / "task-b2.readiness.lock"), str(aw3), str(rr3)],
        pass_fds=(aw3, rr3),
    )
    os.close(aw3); os.close(rr3); assert os.read(ar3, 2) == b"OK"; os.close(ar3)
    try:
        r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h3o, "task-b2", url, h1_3, s3o, refresh_fn=None)
        assert r_err and "readiness lock busy" in r_err and sp3.exists() and pk3.exists(), r_err
    finally:
        os.close(rw3); p3.wait()
    # 3b) side is None
    r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h3o, "task-b2", url, h1_3, None, refresh_fn=None)
    assert r_err and "valid sidecar state" in r_err and sp3.exists(), r_err
    # 3c) attempt state == requested
    s3o.head(h1_3)["attempts"][sonnet] = {"state": "requested", "at": 1600001000, "dir": str(h3o.root / "task-b2.d/fake"), "covers": ["ship"]}
    r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h3o, "task-b2", url, h1_3, s3o, refresh_fn=None)
    assert r_err and "attempt stays requested" in r_err and sp3.exists(), r_err
    # 3d) orphan/sibling worker holding <H1[:12]>-other.run/lock with empty sidecar attempts!
    s3o.head(h1_3)["attempts"].clear()
    sib_dir = h3o.root / "task-b2.d" / f"{h1_3[:12]}-other.run"; sib_dir.mkdir(parents=True, exist_ok=True)
    ar3d, aw3d = os.pipe(); rr3d, rw3d = os.pipe()
    p3d = subprocess.Popen(
        [sys.executable, "-c",
         "import fcntl, os, sys; f=open(sys.argv[1],'a+'); fcntl.flock(f,fcntl.LOCK_EX); "
         "os.write(int(sys.argv[2]), b'OK'); os.close(int(sys.argv[2])); os.read(int(sys.argv[3]), 1)",
         str(sib_dir / "lock"), str(aw3d), str(rr3d)],
        pass_fds=(aw3d, rr3d),
    )
    os.close(aw3d); os.close(rr3d); assert os.read(ar3d, 2) == b"OK"; os.close(ar3d)
    try:
        r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h3o, "task-b2", url, h1_3, s3o, refresh_fn=None)
        assert r_err and "another reader holds" in r_err and sp3.exists() and pk3.exists(), r_err
    finally:
        os.close(rw3d); p3d.wait()
finally:
    restore_proc_env(sv)

# 4. RC-B2-retire-refuses-pass-tx-corrupt-and-symlink + Note 3 (.retire-backup) + L2 concurrency barrier
d4, hm4, st4, rec4, wt4, b4, h1_4, gh4, _ = build_b2_case("retire-guards")
sv = in_case_env(d4, hm4, gh4)
try:
    h4o = ar_orig.Home(); s4o = ar_orig.Sidecar(h4o, "task-b2", url); m4o = ar_orig.read_meta(h4o, "task-b2")
    snap4 = ar_orig.verify_non_repair_readiness(h4o, "task-b2", url, h1_4, b4, s4o, m4o, freeze=True); assert snap4["ok"]
    rv4 = st4 / "task-b2.readiness-verified"; sp4 = rv4 / f"{h1_4}.json"; pk4 = rv4 / f"{h1_4}.pack"
    # 4a) pending, revoked, Note 3 leftover .retire-backup, missing-snap committed markers
    for m_name, is_dir, substr in (
        (f"{h1_4}.pending.n1.json", False, "pending uncommitted"),
        (f"{h1_4}.revoked.json", False, "revoked readiness"),
        (f".{h1_4}.retire-backup.99.abcd.tmp", True, "interrupted readiness retirement backup"),
    ):
        mp4 = rv4 / m_name
        if is_dir: mp4.mkdir()
        else: mp4.write_text("{}", encoding="utf-8")
        r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h4o, "task-b2", url, h1_4, s4o, refresh_fn=None)
        assert r_err and substr in r_err and sp4.exists(), (m_name, r_err)
        assert ar_orig._ensure_rv_clean_for_head(h4o, "task-b2", h1_4) is not None
        if is_dir: mp4.rmdir()
        else: mp4.unlink()
    # Missing-snap committed marker:
    saved_s4 = sp4.read_bytes(); os.chmod(sp4, 0o600); sp4.unlink()
    cm4 = rv4 / f"{h1_4}.committed.json"; cm4.write_text("{}", encoding="utf-8")
    r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h4o, "task-b2", url, h1_4, s4o, refresh_fn=None)
    assert r_err and "without snapshot" in r_err, r_err
    cm4.unlink(); sp4.write_bytes(saved_s4); os.chmod(sp4, 0o444)

    # 4b) Corrupt ledger + symlink ledger
    led4 = st4 / "review-records.jsonl"
    led4.write_text("{corrupt json\n", encoding="utf-8")
    r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h4o, "task-b2", url, h1_4, s4o, refresh_fn=None)
    assert r_err and "corrupt review ledger" in r_err and sp4.exists(), r_err
    led4.unlink()
    (d4 / "sym-led").write_text("", encoding="utf-8"); os.symlink(d4 / "sym-led", led4)
    r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h4o, "task-b2", url, h1_4, s4o, refresh_fn=None)
    assert r_err and sp4.exists(), r_err
    led4.unlink()

    # 4c) Non-repair PASS row in ledger
    rep4 = d4 / "pass4.md"
    rep4.write_text(f"VERDICT: PASS head={h1_4}\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - ok\nVERDICT: PASS\n")
    subprocess.run([sys.executable, str(root / "bin/fm-review-record.py"), "review", "--pr", url, "--head", h1_4,
                    "--verdict", "PASS", "--reader-model", sonnet, "--author-groups", json.dumps({"ship": ["gpt-5.1-codex"]}),
                    "--covered-groups", json.dumps(["ship"]), "--report", str(rep4),
                    "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
                    "--dod-grades-verified", "--skill-receipt-sha256", "3" * 64], check=True, capture_output=True)
    r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h4o, "task-b2", url, h1_4, s4o, refresh_fn=None)
    assert r_err and "after PASS was recorded" in r_err and sp4.exists(), r_err
    led4.unlink()

    # 4d) Symlinked nested file inside pack caught via O_NOFOLLOW os.scandir(dir_fd), symlinked H1.json, symlinked rv_dir
    sub4 = pk4 / "sub"; sub4.mkdir()
    os.symlink(str(d4), str(sub4 / "evil"))
    r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h4o, "task-b2", url, h1_4, s4o, refresh_fn=None)
    assert r_err and "readiness pack custody error" in r_err and (sub4 / "evil").is_symlink(), r_err
    (sub4 / "evil").unlink(); sub4.rmdir()

    # 4e) Positive L2 LOCK_EX continuity inside refresh_fn (nonblocking probe raises BlockingIOError!)
    rec_mod = ar_orig.load_record_module()
    l2_held_seen = []
    def probe_l2(bname=""):
        with open(st4 / "review-records.jsonl", "a+") as lf:
            try:
                fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                l2_held_seen.append(True)
            else:
                l2_held_seen.append(False)
                fcntl.flock(lf, fcntl.LOCK_UN)
        return ar_orig.verify_non_repair_readiness(h4o, "task-b2", url, h1_4, b4, s4o, m4o, author_families={"openai"}, freeze=True, _ignore_retire_backup=bname)
    r_err, res_l2 = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h4o, "task-b2", url, h1_4, s4o, refresh_fn=probe_l2)
    assert not r_err and res_l2 and res_l2["ok"] and l2_held_seen == [True], (r_err, res_l2, l2_held_seen)
finally:
    restore_proc_env(sv)

# 5. RC-B2-retire-rollback-and-direct-retire
d5, hm5, st5, rec5, wt5, b5, h1_5, gh5, _ = build_b2_case("rollback-direct")
sv = in_case_env(d5, hm5, gh5)
try:
    h5o = ar_orig.Home(); s5o = ar_orig.Sidecar(h5o, "task-b2", url); m5o = ar_orig.read_meta(h5o, "task-b2")
    snap5 = ar_orig.verify_non_repair_readiness(h5o, "task-b2", url, h1_5, b5, s5o, m5o, freeze=True); assert snap5["ok"]
    rv5 = st5 / "task-b2.readiness-verified"; sp5 = rv5 / f"{h1_5}.json"; pk5 = rv5 / f"{h1_5}.pack"
    orig_s5_bytes = sp5.read_bytes(); orig_p5_bytes = (pk5 / "readiness.json").read_bytes()
    # Corrupt readiness.json -> rollback restores S1 (0o444) and P1 intact with zero leftover .retire-backup!
    (rec5 / "readiness.json").write_text("{corrupt", encoding="utf-8")
    def fail_refresh(bname=""):
        return ar_orig.verify_non_repair_readiness(h5o, "task-b2", url, h1_5, b5, s5o, m5o, freeze=True, _ignore_retire_backup=bname)
    err5, res5 = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h5o, "task-b2", url, h1_5, s5o, refresh_fn=fail_refresh)
    assert err5 and not (res5 and res5.get("ok")), (err5, res5)
    assert sp5.read_bytes() == orig_s5_bytes and (sp5.stat().st_mode & 0o777) == 0o444
    assert (pk5 / "readiness.json").read_bytes() == orig_p5_bytes
    assert not list(rv5.glob(f".{h1_5}.retire-backup*"))
    # Direct refresh_fn=None cleans S1 & P1 cleanly!
    err5_dir, res5_dir = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h5o, "task-b2", url, h1_5, s5o, refresh_fn=None)
    assert err5_dir is None and res5_dir is None and not sp5.exists() and not pk5.exists()
finally:
    restore_proc_env(sv)

# 6. RC-B2-reused-run-stale-and-lock-first-status
d6, hm6, st6, rec6, wt6, b6, h1_6, gh6, run6 = build_b2_case("stale-run-lockfirst")
# Custom runner supporting ack/gate pipes (live worker hold) and kill-before-result (crash on reused .run):
run6.write_text(
    "#!/usr/bin/env bash\n"
    "D=$1; H=$3; MODEL=${6:-default}\n"
    "C=$FM_B2_CASE\n"
    "MODE=$(cat \"$C/mode\" 2>/dev/null || echo pass)\n"
    "if [ \"$MODE\" = hold ]; then\n"
    "  echo OK > \"$C/ack.fifo\"\n"
    "  read _ < \"$C/gate.fifo\"\n"
    "  exit 0\n"
    "fi\n"
    "if [ \"$MODE\" = crash ]; then\n"
    "  kill -9 $PPID 2>/dev/null || true\n"
    "  exit 0\n"
    "fi\n"
    "exit 0\n",
    encoding="utf-8",
)
run6.chmod(0o755)
sv = in_case_env(d6, hm6, gh6)
try:
    h6o = ar_orig.Home(); s6o = ar_orig.Sidecar(h6o, "task-b2", url); m6o = ar_orig.read_meta(h6o, "task-b2")
    v6o = ar_orig.gh_view(url); p6o = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
    slug_s = ar_orig.slug(sonnet)
    rev6 = h6o.root / "task-b2.d" / f"{h1_6[:12]}-{slug_s}"
    run6_d = rev6.parent / f"{rev6.name}.run"
    rev6.mkdir(parents=True, exist_ok=True); run6_d.mkdir(parents=True, exist_ok=True)
    # 6a) Live worker holding .run/lock with pre-existing result.json -> read_status returns 'running'!
    (run6_d / "result.json").write_text(json.dumps({"rc": 0, "served_models": [sonnet], "report": str(rev6 / "review.md")}), encoding="utf-8")
    os.mkfifo(d6 / "ack.fifo"); os.mkfifo(d6 / "gate.fifo")
    (d6 / "mode").write_text("hold\n", encoding="utf-8")
    assert ar_orig.request_read(h6o, "task-b2", url, h1_6, b6, s6o, m6o, v6o, p6o, sonnet, ["ship"]) is None
    with open(d6 / "ack.fifo", "r", encoding="utf-8") as af:
        assert af.read().strip() == "OK"
    # Pre-existing result.json was ALSO unlinked before Popen! Let's write one NOW while lock is held to prove read_status probes lock BEFORE result.json!
    (run6_d / "result.json").write_text(json.dumps({"rc": 0, "served_models": [sonnet], "report": str(rev6 / "review.md")}), encoding="utf-8")
    assert ar_orig.read_status(s6o.head(h1_6)["attempts"][sonnet]) == "running"
    with open(d6 / "gate.fifo", "w", encoding="utf-8") as gf:
        gf.write("go\n")
    wait_runs(h6o)

    # 6b) Reused uncommitted .run with stale PASS result.json + .tmp + review.md + session-record.jsonl + runner crash -> clean unlink & zero PASS!
    stale_sess = '{"type":"assistant","message":{"role":"assistant","model":"%s"}}\n' % sonnet
    stale_sess_sha = hashlib.sha256(stale_sess.encode("utf-8")).hexdigest()
    (rev6 / "session-record.jsonl").write_text(stale_sess, encoding="utf-8")
    (rev6 / "review.md").write_text(
        f"VERDICT: PASS head={h1_6}\n- Loosens a deny or allow list: no - ok\n- Widens what a guard permits: no - ok\n"
        "- Touches customer data, billing or spend: no - ok\nDoD C1: Passed - ok\nProtected class: no - ok\nVERDICT: PASS\n",
        encoding="utf-8",
    )
    (run6_d / ".result.json.99.tmp").write_text("stale", encoding="utf-8")
    (run6_d / "result.json").write_text(json.dumps({"rc": 0, "served_models": [sonnet], "tail": "", "report": str(rev6 / "review.md"), "skill_receipt_sha256": stale_sess_sha}), encoding="utf-8")
    (d6 / "mode").write_text("crash\n", encoding="utf-8")
    s6o.head(h1_6)["attempts"].clear(); s6o.save()
    assert ar_orig.request_read(h6o, "task-b2", url, h1_6, b6, s6o, m6o, v6o, p6o, sonnet, ["ship"]) is None
    with open(run6_d / "lock", "a+") as lf6:
        fcntl.flock(lf6, fcntl.LOCK_EX)
        fcntl.flock(lf6, fcntl.LOCK_UN)
    assert not (run6_d / "result.json").exists()
    assert not list(run6_d.glob(".result.json.*.tmp"))
    assert not (rev6 / "review.md").exists()
    assert not (rev6 / "session-record.jsonl").exists()
    assert ar_orig.collect(h6o, "task-b2", url, h1_6, b6, s6o, m6o) is False
    assert s6o.head(h1_6)["attempts"][sonnet]["state"] == "failed"
    assert not (st6 / "review-records.jsonl").exists() or "PASS" not in (st6 / "review-records.jsonl").read_text()
finally:
    restore_proc_env(sv)

# 7. ALL 13 Unmasked 1-to-1 Single-Fault Sensitivity Controls (RC-B2-fault-*)
orig_ar_src = (root / "bin/fm-pr-auto-review.py").read_text(encoding="utf-8").replace("BIN = Path(__file__).resolve().parent", f"BIN = Path({str(root / 'bin')!r})", 1)
orig_cust_src = (root / "bin/fm_readiness_custody.py").read_text(encoding="utf-8")
def load_ar_mutant(tag, replacements):
    src = orig_ar_src
    for old, new in replacements:
        assert src.count(old) == 1, f"{tag}: expected count==1 for {old!r}, got {src.count(old)}"
        src = src.replace(old, new, 1)
    mp = cdir / f"ar_mut_{tag}.py"
    mp.write_text(src, encoding="utf-8")
    sp = importlib.util.spec_from_file_location(f"ar_mut_{tag}", str(mp))
    mod = importlib.util.module_from_spec(sp); sp.loader.exec_module(mod); mod.BIN = ar_orig.BIN
    return mod

def load_ar_custody_mutant(tag, replacements):
    csrc = orig_cust_src
    for old, new in replacements:
        assert csrc.count(old) == 1, f"{tag}: expected custody count==1 for {old!r}, got {csrc.count(old)}"
        csrc = csrc.replace(old, new, 1)
    cp = cdir / f"cust_mut_{tag}.py"
    cp.write_text(csrc, encoding="utf-8")
    ar_src = orig_ar_src.replace("CUSTODY_PATH = None", f"CUSTODY_PATH = Path({str(cp)!r})", 1)
    mp = cdir / f"ar_mut_{tag}.py"
    mp.write_text(ar_src, encoding="utf-8")
    sp = importlib.util.spec_from_file_location(f"ar_mut_{tag}", str(mp))
    mod = importlib.util.module_from_spec(sp); sp.loader.exec_module(mod); mod.BIN = ar_orig.BIN
    return mod

# M1: RC-B2-fault-call-site-scope
ar_m1 = load_ar_mutant("b2_m1", [(
    "            retire_err, snap_first = _retire_uncommitted_head_snapshot_before_new_read(\n"
    "                home,\n                task,\n                url,\n                sha,\n                side,\n                refresh_fn=_refresh_readiness,\n                exclude_run_dir=run_dir,\n                only_if_stale_or_retried=True,\n            )",
    "            retire_err, snap_first = None, _refresh_readiness(\"\")",
)])
dm1, hm_m1, st_m1, rec_m1, _, b_m1, h1_m1, gh_m1, _ = build_b2_case("m1-scope")
(dm1 / "mode").write_text("incomplete\n", encoding="utf-8")
sv = in_case_env(dm1, hm_m1, gh_m1)
try:
    h_o = ar_orig.Home(); s_o = ar_orig.Sidecar(h_o, "task-b2", url); m_o = ar_orig.read_meta(h_o, "task-b2")
    v_o = ar_orig.gh_view(url); p_o = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
    assert ar_orig.request_read(h_o, "task-b2", url, h1_m1, b_m1, s_o, m_o, v_o, p_o, sonnet, ["ship"]) is None
    wait_runs(h_o); ar_orig.collect(h_o, "task-b2", url, h1_m1, b_m1, s_o, m_o)
    rd_m1 = json.loads((rec_m1 / "readiness.json").read_text()); rd_m1["pre_code_probe"]["observed"] = "changed-m1"
    (rec_m1 / "readiness.json").write_text(json.dumps(rd_m1), encoding="utf-8")
    err_m1 = ar_m1.request_read(ar_m1.Home(), "task-b2", url, h1_m1, b_m1, ar_m1.Sidecar(h_o, "task-b2", url), m_o, v_o, p_o, terra, ["ship"])
    assert err_m1 and "changed after readiness snapshot was frozen" in err_m1, err_m1
finally:
    restore_proc_env(sv)

# M2: RC-B2-fault-closure-preserves-prior-snap
ar_m2 = load_ar_mutant("b2_m2", [(
    "            if not snap_first or not snap_first[\"ok\"]:\n                return snap_first[\"error\"] if isinstance(snap_first, dict) else \"guard readiness check failed\"",
    "            if not snap_first or not snap_first[\"ok\"]:\n                return snap_first[\"error\"] if isinstance(snap_first, dict) else \"guard readiness check failed\"\n"
    "        else:\n            r_cls, _ = _retire_uncommitted_head_snapshot_before_new_read(home, task, url, sha, side, refresh_fn=None)\n"
    "            if r_cls:\n                return r_cls",
)])
dm2, hm_m2, st_m2, _, _, b_m2, h1_m2, gh_m2, _ = build_b2_case("m2-closure")
(dm2 / "pf.md").write_text("VERDICT: FAIL\nbad\n", encoding="utf-8")
sv = in_case_env(dm2, hm_m2, gh_m2)
try:
    h_o = ar_orig.Home(); s_o = ar_orig.Sidecar(h_o, "task-b2", url); m_o = ar_orig.read_meta(h_o, "task-b2")
    v_o = ar_orig.gh_view(url); p_o = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
    assert ar_orig.verify_non_repair_readiness(h_o, "task-b2", url, h1_m2, b_m2, s_o, m_o, freeze=True)["ok"]
    a2r, a2w = os.pipe(); r2r, r2w = os.pipe()
    p_m2 = subprocess.Popen(
        [sys.executable, "-c",
         "import fcntl, os, sys; f=open(sys.argv[1],'a+'); fcntl.flock(f,fcntl.LOCK_EX); "
         "os.write(int(sys.argv[2]), b'OK'); os.close(int(sys.argv[2])); os.read(int(sys.argv[3]), 1)",
         str(h_o.root / "task-b2.readiness.lock"), str(a2w), str(r2r)],
        pass_fds=(a2w, r2r),
    )
    os.close(a2w); os.close(r2r); assert os.read(a2r, 2) == b"OK"; os.close(a2r)
    try:
        err_m2 = ar_m2.request_read(ar_m2.Home(), "task-b2", url, h1_m2, b_m2, s_o, m_o, v_o, p_o, sonnet, ["ship"], prior_fail={"head": "0" * 40, "report": str(dm2 / "pf.md")})
        assert err_m2 and "readiness lock busy" in err_m2, err_m2
    finally:
        os.close(r2w); p_m2.wait()
finally:
    restore_proc_env(sv)

# Helper to create fresh frozen H1 for M3..M11:
def fresh_frozen_case(tag):
    df, hf, sf, rf, wf, bf, h1f, gf, runner_f = build_b2_case(tag)
    svf = in_case_env(df, hf, gf)
    ho = ar_orig.Home(); so = ar_orig.Sidecar(ho, "task-b2", url); mo = ar_orig.read_meta(ho, "task-b2")
    sn = ar_orig.verify_non_repair_readiness(ho, "task-b2", url, h1f, bf, so, mo, freeze=True); assert sn["ok"]
    rv = sf / "task-b2.readiness-verified"
    return df, hf, sf, rf, wf, bf, h1f, gf, runner_f, svf, ho, so, mo, rv, rv / f"{h1f}.json", rv / f"{h1f}.pack"

# M3: RC-B2-fault-lock-fail-closed
ar_m3 = load_ar_custody_mutant("b2_m3", [(
    "        if rlock.busy:\n            return \"readiness lock busy: another pass holds readiness.lock\", None",
    "        if False and rlock.busy:\n            return \"readiness lock busy: another pass holds readiness.lock\", None",
)])
_, _, _, _, _, _, h1_m3, _, _, sv, ho, so, _, _, sp_m3, _ = fresh_frozen_case("m3-lock")
try:
    a3r, a3w = os.pipe(); r3r, r3w = os.pipe()
    p_m3 = subprocess.Popen(
        [sys.executable, "-c",
         "import fcntl, os, sys; f=open(sys.argv[1],'a+'); fcntl.flock(f,fcntl.LOCK_EX); "
         "os.write(int(sys.argv[2]), b'OK'); os.close(int(sys.argv[2])); os.read(int(sys.argv[3]), 1)",
         str(ho.root / "task-b2.readiness.lock"), str(a3w), str(r3r)],
        pass_fds=(a3w, r3r),
    )
    os.close(a3w); os.close(r3r); assert os.read(a3r, 2) == b"OK"; os.close(a3r)
    try:
        err_m3, _ = ar_m3._retire_uncommitted_head_snapshot_before_new_read(ar_m3.Home(), "task-b2", url, h1_m3, so, refresh_fn=None)
        assert err_m3 is None and not sp_m3.exists(), (err_m3, sp_m3.exists())
    finally:
        os.close(r3w); p_m3.wait()
finally:
    restore_proc_env(sv)

# M4: RC-B2-fault-active-requested-attempt
ar_m4 = load_ar_custody_mutant("b2_m4", [("        if any(isinstance(a, dict) and a.get(\"state\") == \"requested\" for a in attempts.values()):", "        if False:")])
_, _, _, _, _, _, h1_m4, _, _, sv, ho, so, _, _, sp_m4, _ = fresh_frozen_case("m4-req")
try:
    so.head(h1_m4)["attempts"][sonnet] = {"state": "requested", "at": 1600001000, "dir": str(ho.root / "task-b2.d/fake"), "covers": ["ship"]}
    err_m4, _ = ar_m4._retire_uncommitted_head_snapshot_before_new_read(ar_m4.Home(), "task-b2", url, h1_m4, so, refresh_fn=None)
    assert err_m4 is None and not sp_m4.exists()
finally:
    restore_proc_env(sv)

# M5: RC-B2-fault-active-runlock-probe
ar_m5 = load_ar_custody_mutant("b2_m5", [("        for run_cand in sorted(task_runs_dir.glob(f\"{sha[:12]}-*.run\")):", "        for run_cand in []:")])
_, _, _, _, _, _, h1_m5, _, _, sv, ho, so, _, _, sp_m5, _ = fresh_frozen_case("m5-runlock")
try:
    sib5 = ho.root / "task-b2.d" / f"{h1_m5[:12]}-orphan.run"; sib5.mkdir(parents=True, exist_ok=True)
    a5r, a5w = os.pipe(); r5r, r5w = os.pipe()
    p_m5 = subprocess.Popen(
        [sys.executable, "-c",
         "import fcntl, os, sys; f=open(sys.argv[1],'a+'); fcntl.flock(f,fcntl.LOCK_EX); "
         "os.write(int(sys.argv[2]), b'OK'); os.close(int(sys.argv[2])); os.read(int(sys.argv[3]), 1)",
         str(sib5 / "lock"), str(a5w), str(r5r)],
        pass_fds=(a5w, r5r),
    )
    os.close(a5w); os.close(r5r); assert os.read(a5r, 2) == b"OK"; os.close(a5r)
    try:
        err_m5, _ = ar_m5._retire_uncommitted_head_snapshot_before_new_read(ar_m5.Home(), "task-b2", url, h1_m5, so, refresh_fn=None)
        assert err_m5 is None and not sp_m5.exists()
    finally:
        os.close(r5w); p_m5.wait()
finally:
    restore_proc_env(sv)

# M6: RC-B2-fault-no-tx-markers
ar_m6 = load_ar_custody_mutant("b2_m6", [("        if list(rv_dir.glob(f\"{sha}.pending.*.json\")):", "        if False:")])
_, _, _, _, _, _, h1_m6, _, _, sv, ho, so, _, rv6m, sp_m6, _ = fresh_frozen_case("m6-tx")
try:
    (rv6m / f"{h1_m6}.pending.n1.json").write_text("{}", encoding="utf-8")
    err_m6, _ = ar_m6._retire_uncommitted_head_snapshot_before_new_read(ar_m6.Home(), "task-b2", url, h1_m6, so, refresh_fn=None)
    assert err_m6 is None and not sp_m6.exists()
finally:
    restore_proc_env(sv)

# M7: RC-B2-fault-ledger-corrupt-failclosed
ar_m7 = load_ar_custody_mutant("b2_m7", [(
    "                    except (record.RecordError, OSError, ValueError) as exc:\n                        return f\"guard readiness gate failed: cannot retire snapshot with corrupt review ledger: {exc}\", None",
    "                    except (record.RecordError, OSError, ValueError):\n                        rows = []",
)])
_, _, st7m, _, _, _, h1_m7, _, _, sv, ho, so, _, _, sp_m7, _ = fresh_frozen_case("m7-corrupt")
try:
    (st7m / "review-records.jsonl").write_text("{corrupt\n", encoding="utf-8")
    err_m7, _ = ar_m7._retire_uncommitted_head_snapshot_before_new_read(ar_m7.Home(), "task-b2", url, h1_m7, so, refresh_fn=None)
    assert err_m7 is None and not sp_m7.exists()
finally:
    restore_proc_env(sv)

# M8: RC-B2-fault-ledger-pass-guard
ar_m8 = load_ar_custody_mutant("b2_m8", [("                    if any(r.get(\"kind\") == \"review\" and r.get(\"head\") == sha and r.get(\"verdict\") == \"PASS\" and not r.get(\"repair_lane\") for r in rows):", "                    if False:")])
dm8, _, _, _, _, _, h1_m8, _, _, sv, ho, so, _, _, sp_m8, _ = fresh_frozen_case("m8-pass")
try:
    rp8 = dm8 / "p8.md"; rp8.write_text(f"VERDICT: PASS head={h1_m8}\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - ok\nVERDICT: PASS\n")
    subprocess.run([sys.executable, str(root / "bin/fm-review-record.py"), "review", "--pr", url, "--head", h1_m8,
                    "--verdict", "PASS", "--reader-model", sonnet, "--author-groups", json.dumps({"ship": ["gpt-5.1-codex"]}),
                    "--covered-groups", json.dumps(["ship"]), "--report", str(rp8),
                    "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
                    "--dod-grades-verified", "--skill-receipt-sha256", "4" * 64], check=True, capture_output=True)
    err_m8, _ = ar_m8._retire_uncommitted_head_snapshot_before_new_read(ar_m8.Home(), "task-b2", url, h1_m8, so, refresh_fn=None)
    assert err_m8 is None and not sp_m8.exists()
finally:
    restore_proc_env(sv)

# M9: RC-B2-fault-refreeze-ledger-lock (release L2 BEFORE moving H1.json & calling refresh_fn; concurrent child across pipe writes PASS while H1.json already unlinked!)
ar_m9 = load_ar_custody_mutant("b2_m9", [(
    "                with record.ledger(True, home.home) as fd:\n"
    "                    try:\n"
    "                        _, rows = record.newest(fd, record.canonical_pr(url))\n"
    "                    except (record.RecordError, OSError, ValueError) as exc:\n"
    "                        return f\"guard readiness gate failed: cannot retire snapshot with corrupt review ledger: {exc}\", None\n"
    "                    if any(r.get(\"kind\") == \"review\" and r.get(\"head\") == sha and r.get(\"verdict\") == \"PASS\" and not r.get(\"repair_lane\") for r in rows):\n"
    "                        return f\"cannot retire readiness snapshot for {sha[:12]} after PASS was recorded\", None\n"
    "                    if (\n"
    "                        only_if_stale_or_retried\n"
    "                        and refresh_fn is not None\n"
    "                        and has_snap\n"
    "                        and not attempts\n"
    "                        and snapshot_is_fresh_for_retry(home, task, sha, snap_path, pack_dir, snapshot_digest_fn)\n"
    "                    ):\n"
    "                        return None, _run_refresh(\"\")\n"
    "                    backup_dir = rv_dir / f\".{sha}.retire-backup.{os.getpid()}.{secrets.token_hex(4)}.tmp\"",
    "                with record.ledger(True, home.home) as fd:\n"
    "                    try:\n"
    "                        _, rows = record.newest(fd, record.canonical_pr(url))\n"
    "                    except (record.RecordError, OSError, ValueError) as exc:\n"
    "                        return f\"guard readiness gate failed: cannot retire snapshot with corrupt review ledger: {exc}\", None\n"
    "                    if any(r.get(\"kind\") == \"review\" and r.get(\"head\") == sha and r.get(\"verdict\") == \"PASS\" and not r.get(\"repair_lane\") for r in rows):\n"
    "                        return f\"cannot retire readiness snapshot for {sha[:12]} after PASS was recorded\", None\n"
    "                    if (\n"
    "                        only_if_stale_or_retried\n"
    "                        and refresh_fn is not None\n"
    "                        and has_snap\n"
    "                        and not attempts\n"
    "                        and snapshot_is_fresh_for_retry(home, task, sha, snap_path, pack_dir, snapshot_digest_fn)\n"
    "                    ):\n"
    "                        return None, _run_refresh(\"\")\n"
    "                if True:\n"
    "                    backup_dir = rv_dir / f\".{sha}.retire-backup.{os.getpid()}.{secrets.token_hex(4)}.tmp\"",
)])
dm9, hm9_d, st9_d, _, _, b_m9, h1_m9, _, _, sv, ho, so, mo, _, sp_m9, _ = fresh_frozen_case("m9-l2lock")
try:
    rp9 = dm9 / "p9.md"; rp9.write_text(f"VERDICT: PASS head={h1_m9}\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - ok\nVERDICT: PASS\n")
    go_r, go_w = os.pipe(); done_r, done_w = os.pipe()
    p_child = subprocess.Popen(
        [sys.executable, "-c",
         "import fcntl, os, subprocess, sys; "
         "os.read(int(sys.argv[1]), 2); "
         "assert not os.path.exists(sys.argv[5]); "
         "lf=open(sys.argv[6],'a+'); fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB); fcntl.flock(lf, fcntl.LOCK_UN); lf.close(); "
         "subprocess.run([sys.executable, sys.argv[3], 'review', '--pr', sys.argv[4], '--head', sys.argv[7], '--verdict', 'PASS', "
         "'--reader-model', sys.argv[8], '--author-groups', '{\"ship\":[\"gpt-5.1-codex\"]}', '--covered-groups', '[\"ship\"]', "
         "'--report', sys.argv[9], '--loosens-deny-allow-list', 'no', '--widens-guard', 'no', '--customer-data-billing-spend', 'no', "
         "'--dod-grades-verified', '--skill-receipt-sha256', '5'*64], check=True); "
         "os.write(int(sys.argv[2]), b'OK')",
         str(go_r), str(done_w), str(root / "bin/fm-review-record.py"), url, str(sp_m9),
         str(st9_d / "review-records.jsonl"), h1_m9, sonnet, str(rp9)],
        pass_fds=(go_r, done_w), stderr=subprocess.PIPE, text=True,
    )
    os.close(go_r); os.close(done_w)
    def mut_l2_refresh(bname=""):
        os.write(go_w, b"GO"); os.close(go_w)
        assert os.read(done_r, 2) == b"OK"; os.close(done_r)
        return ar_m9.verify_non_repair_readiness(ar_m9.Home(), "task-b2", url, h1_m9, b_m9, so, mo, author_families={"openai"}, freeze=True, _ignore_retire_backup=bname)
    err_m9, res_m9 = ar_m9._retire_uncommitted_head_snapshot_before_new_read(ar_m9.Home(), "task-b2", url, h1_m9, so, refresh_fn=mut_l2_refresh)
    _, p_err9 = p_child.communicate()
    assert p_child.returncode == 0, p_err9
    assert err_m9 is None and res_m9 and res_m9["ok"]
    assert "PASS" in (st9_d / "review-records.jsonl").read_text()  # retired & re-froze while PASS row written outside L2!
finally:
    restore_proc_env(sv)

# M10: RC-B2-fault-pack-symlink-custody
ar_m10 = load_ar_custody_mutant("b2_m10", [("            pack_err = scan_tree_no_symlinks(pack_dir)", "            pack_err = None")])
dm10, _, _, _, _, _, h1_m10, _, _, sv, _, so, _, _, sp_m10, pk_m10 = fresh_frozen_case("m10-packsym")
try:
    sub10 = pk_m10 / "sub"; sub10.mkdir(); os.symlink(str(dm10), str(sub10 / "evil"))
    err_m10, _ = ar_m10._retire_uncommitted_head_snapshot_before_new_read(ar_m10.Home(), "task-b2", url, h1_m10, so, refresh_fn=None)
    assert err_m10 is None and not pk_m10.exists() and not sp_m10.exists()
finally:
    restore_proc_env(sv)

# M11: RC-B2-fault-rollback-on-refreeze-failure
ar_m11 = load_ar_custody_mutant("b2_m11", [(
    "                    try:\n"
    "                        if has_snap:\n"
    "                            os.replace(snap_path, backup_dir / \"snap.json\")\n"
    "                            moved_snap = True\n"
    "                        if has_pack:\n"
    "                            os.replace(pack_dir, backup_dir / \"pack\")\n"
    "                            moved_pack = True",
    "                    try:\n"
    "                        if has_snap:\n"
    "                            os.chmod(snap_path, 0o600)\n"
    "                            snap_path.unlink()\n"
    "                        if has_pack:\n"
    "                            chmod_rmtree_no_symlinks(pack_dir)",
)])
_, _, _, rec_m11, _, b_m11, h1_m11, _, _, sv, ho, so, mo, _, sp_m11, pk_m11 = fresh_frozen_case("m11-rollback")
try:
    (rec_m11 / "readiness.json").write_text("{corrupt", encoding="utf-8")
    err_m11, _ = ar_m11._retire_uncommitted_head_snapshot_before_new_read(
        ar_m11.Home(), "task-b2", url, h1_m11, so,
        refresh_fn=lambda b="": ar_m11.verify_non_repair_readiness(ar_m11.Home(), "task-b2", url, h1_m11, b_m11, so, mo, freeze=True, _ignore_retire_backup=b),
    )
    assert err_m11 and not sp_m11.exists() and not pk_m11.exists()
finally:
    restore_proc_env(sv)

# M12: RC-B2-fault-stale-result-cleanup
ar_m12 = load_ar_mutant("b2_m12", [(
    "        for stale_p in (\n"
    "            run_dir / \"result.json\",\n"
    "            *sorted(run_dir.glob(\".result.json.*.tmp\")),\n"
    "            review_dir / \"review.md\",\n"
    "            review_dir / \"session-record.jsonl\",\n"
    "        ):\n"
    "            if os.path.lexists(str(stale_p)) and not os.path.isdir(str(stale_p)):\n"
    "                stale_p.unlink(missing_ok=True)",
    "        for stale_p in ():\n            pass",
)])
dm12, hm_m12, st_m12, _, _, b_m12, h1_m12, gh_m12, run_m12 = build_b2_case("m12-stale")
run_m12.write_text("#!/usr/bin/env bash\nkill -9 $PPID 2>/dev/null || true\nexit 0\n", encoding="utf-8")
run_m12.chmod(0o755)
sv = in_case_env(dm12, hm_m12, gh_m12)
try:
    h_o = ar_m12.Home(); s_o = ar_m12.Sidecar(h_o, "task-b2", url); m_o = ar_m12.read_meta(h_o, "task-b2")
    v_o = ar_orig.gh_view(url); p_o = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
    rev12 = h_o.root / "task-b2.d" / f"{h1_m12[:12]}-{ar_orig.slug(sonnet)}"
    run12_d = rev12.parent / f"{rev12.name}.run"
    rev12.mkdir(parents=True, exist_ok=True); run12_d.mkdir(parents=True, exist_ok=True)
    ss12 = '{"type":"assistant","message":{"role":"assistant","model":"%s"}}\n' % sonnet
    ss12_sha = hashlib.sha256(ss12.encode("utf-8")).hexdigest()
    (rev12 / "session-record.jsonl").write_text(ss12, encoding="utf-8")
    (rev12 / "review.md").write_text(
        f"VERDICT: PASS head={h1_m12}\n- Loosens a deny or allow list: no - ok\n- Widens what a guard permits: no - ok\n"
        "- Touches customer data, billing or spend: no - ok\nDoD C1: Passed - ok\nProtected class: no - ok\nVERDICT: PASS\n",
        encoding="utf-8",
    )
    (run12_d / "result.json").write_text(json.dumps({"rc": 0, "served_models": [sonnet], "tail": "", "report": str(rev12 / "review.md"), "skill_receipt_sha256": ss12_sha}), encoding="utf-8")
    (dm12 / "mode").write_text("crash\n", encoding="utf-8")
    assert ar_m12.request_read(h_o, "task-b2", url, h1_m12, b_m12, s_o, m_o, v_o, p_o, sonnet, ["ship"]) is None
    with open(run12_d / "lock", "a+") as lf12:
        fcntl.flock(lf12, fcntl.LOCK_EX); fcntl.flock(lf12, fcntl.LOCK_UN)
    assert ar_m12.collect(h_o, "task-b2", url, h1_m12, b_m12, s_o, m_o) is False
    assert s_o.head(h1_m12)["attempts"][sonnet]["state"] == "recorded" and "PASS" in (st_m12 / "review-records.jsonl").read_text()
finally:
    restore_proc_env(sv)

# M13: RC-B2-fault-read-status-lock-first
ar_m13 = load_ar_mutant("b2_m13", [(
    "    try:\n"
    "        with open(adir / \"lock\", \"a+\") as lock:\n"
    "            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
    "            # Probe worker lock before inspecting result.json so stale outputs in a reused .run dir never look finished.\n"
    "            return \"done\" if (adir / \"result.json\").exists() else \"the read ended without a result\"",
    "    if (adir / \"result.json\").exists():\n        return \"done\"\n    try:\n"
    "        with open(adir / \"lock\", \"a+\") as lock:\n"
    "            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
    "            return \"the read ended without a result\"",
)])
dm13, hm_m13, _, _, _, _, h1_m13, gh_m13, _ = build_b2_case("m13-lockfirst")
rev13 = hm_m13.root if hasattr(hm_m13, "root") else (hm_m13 / "state/.pr-auto-review")
run13_d = (hm_m13 / "state/.pr-auto-review/task-b2.d" / f"{h1_m13[:12]}-{ar_orig.slug(sonnet)}.run")
run13_d.mkdir(parents=True, exist_ok=True)
(run13_d / "result.json").write_text("{}", encoding="utf-8")
a13r, a13w = os.pipe(); r13r, r13w = os.pipe()
p_m13 = subprocess.Popen(
    [sys.executable, "-c",
     "import fcntl, os, sys; f=open(sys.argv[1],'a+'); fcntl.flock(f,fcntl.LOCK_EX); "
     "os.write(int(sys.argv[2]), b'OK'); os.close(int(sys.argv[2])); os.read(int(sys.argv[3]), 1)",
     str(run13_d / "lock"), str(a13w), str(r13r)],
    pass_fds=(a13w, r13r),
)
os.close(a13w); os.close(r13r); assert os.read(a13r, 2) == b"OK"; os.close(a13r)
try:
    att13 = {"dir": str(run13_d.parent / f"{h1_m13[:12]}-{ar_orig.slug(sonnet)}")}
    assert ar_orig.read_status(att13) == "running"
    assert ar_m13.read_status(att13) == "done"
finally:
    os.close(r13w); p_m13.wait()
PY
  pass "B2 same-head INCOMPLETE/fail retry, R3 & multi-reader preserve, rollback, L2 concurrency, stale cleanup, and 13 fault controls hold"
}

pr_merge_test_cases=(
test_auto_review_guard_readiness_gate
test_zero_diff_and_symbolic_head_shortcircuit
test_strict_captain_word_readiness_gate
test_same_head_retire_and_stale_run_custody
)
pr_merge_run "$@"
