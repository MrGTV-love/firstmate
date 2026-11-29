#!/usr/bin/env bash
# Round-4 live drive of the real bin/fm-pr-merge.sh (the merge choke point) in the
# repo's disposable merge sandbox (tests/fm-pr-merge-helpers.sh: temp FM_HOME/state,
# gh/gh-axi forge mocks on PATH, empty or seeded no-mistakes pipeline DB).
# Usage: r3-live-pr-merge-drive.sh <worktree>
set -u
WT=$1
# shellcheck source=/dev/null
. "$WT/tests/fm-pr-merge-helpers.sh"
URL=https://github.com/example/repo/pull/4242
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
CFG="$TMP_ROOT/guard-cfg.md"; echo '# cfg' > "$CFG"
export FM_GUARD_READINESS_CONFIG="$CFG"

mcase() { # name extra-meta-lines...
  local name=$1; shift
  C=$(make_case "r3-$name")
  printf 'def gate_fn(x):\n    return bool(x)\n' > "$C/wt/g.py"
  git -C "$C/wt" add g.py; git -C "$C/wt" commit -q -m 'guard implementation'
  git -C "$C/wt" update-ref refs/remotes/origin/fm/fixture "$(git -C "$C/wt" rev-parse HEAD)"
  HEAD=$(git -C "$C/wt" rev-parse HEAD); BASE=$(cat "$C/github-base")
  add_gh_mocks "$C" "$HEAD"
  [ "$#" -gt 0 ] && printf '%s\n' "$@" >> "$C/state/task-x1.meta"
}
readiness() { # [pre-code reviewer model]
  local d="$C/home/data/task-x1" ps; mkdir -p "$d"
  cat > "$d/case-plan.json" <<'JSON'
{"schema":"fm-case-plan.v1","callers":["bin/fm-pr-merge.sh"],"routes":["merge"],"states":["ready"],
 "contract_criteria":[{"id":"C1","description":"gate"}],
 "required_cases":[{"id":"R1","source":"C1","description":"pair"}],
 "decision_points":[{"id":"D1","location":"g.py::gate_fn","branch":"main check"}]}
JSON
  ps=$(sha "$d/case-plan.json"); printf '%s  case-plan.json\n' "$ps" > "$d/case-plan.sha256"
  printf 'Model: %s\nVerdict: PASS\nPlan-SHA256: %s\n' "${1:-claude-sonnet-5-5}" "$ps" > "$d/pre-code-check.md"
  python3 -c 'import os,sys;[os.utime(p,(1600000000,1600000000)) for p in sys.argv[1:]]' "$d/case-plan.json" "$d/case-plan.sha256" "$d/pre-code-check.md"
  cat > "$d/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$BASE","head_sha":"$HEAD","plan_sha256":"$ps",
 "config_sha256":"$(sha "$CFG")","harm_record":"case-plan.json:1","author_models":["gpt-5.1-codex"],"late_plan":false,"late_reason":"",
 "pre_code_probe":{"command":"true","observed":"ok"},
 "criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t","observed":"ok","result":"pass"}],
 "decision_point_faults":[{"decision_id":"D1","location":"g.py::gate_fn","branch":"main check","fault_kind":"malformed",
   "test_command":"t","observed":"refused","result":"pass","control_command":"c","control_observed":"failed on bypass"}]}
JSON
}
merge() { # label
  local rc=0
  run_pr_merge "$C" task-x1 "$URL" > "$C/stdout" 2> "$C/stderr" || rc=$?
  printf '\n### %s\nmeta scope lines: %s\n$ bin/fm-pr-merge.sh task-x1 %s\nexit=%s\nforge merge command issued: %s\nstderr (guard/verify lines):\n%s\n' "$1" \
    "$(grep guard_design_scope "$C/state/task-x1.meta" | tr '\n' ' ')" "$URL" "$rc" \
    "$(grep -q 'pr merge' "$C/gh.log" 2>/dev/null && echo yes || echo no)" \
    "$(grep -iE 'guard readiness|readiness|review:|error' "$C/stderr" | head -5)"
}

mcase m1 guard_design_scope=strict; merge "M1 Strict task, independent PASS review, NO readiness files"
mcase m2 guard_design_scope=strict; readiness; merge "M2 Strict task with valid readiness record"
mcase m3 guard_design_scope=exempt-p12; merge "M3 exempt-p12 task, no readiness files"
mcase m4 guard_design_scope=strict; readiness; printf '\nVerdict: FAIL\n' >> "$C/home/data/task-x1/pre-code-check.md"
python3 -c 'import os,sys;os.utime(sys.argv[1],(1600000000,1600000000))' "$C/home/data/task-x1/pre-code-check.md"
merge "M4 Strict task, pre-code-check has an unfenced Verdict: FAIL body line"
mcase m5; merge "M5 ordinary task, no scope, no readiness, no registry change"
mcase m6 guard_design_scope=strict; readiness; printf '\n```text\nVerdict: FAIL\n```\n' >> "$C/home/data/task-x1/pre-code-check.md"
python3 -c 'import os,sys;os.utime(sys.argv[1],(1600000000,1600000000))' "$C/home/data/task-x1/pre-code-check.md"
merge "M6 Strict task, pre-code-check has Verdict: FAIL inside a fenced code block (no fence exemption)"
mcase m7 guard_design_scope=strict; readiness
d="$C/home/data/task-x1"; jq '.callers=[123]' "$d/case-plan.json" > "$d/x" && mv "$d/x" "$d/case-plan.json"; ps=$(sha "$d/case-plan.json"); printf '%s  case-plan.json\n' "$ps" > "$d/case-plan.sha256"; sed -i '' "s/^Plan-SHA256:.*/Plan-SHA256: $ps/" "$d/pre-code-check.md"; jq --arg p "$ps" '.plan_sha256=$p' "$d/readiness.json" > "$d/x" && mv "$d/x" "$d/readiness.json"; python3 -c 'import os,sys;[os.utime(p,(1600000000,1600000000)) for p in sys.argv[1:]]' "$d/case-plan.json" "$d/case-plan.sha256" "$d/pre-code-check.md"
merge "M7 Strict task, case-plan.json callers=[123] (rehashed)"
