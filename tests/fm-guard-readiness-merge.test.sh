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

pr_merge_test_cases=(
test_auto_review_guard_readiness_gate
)
pr_merge_run "$@"
