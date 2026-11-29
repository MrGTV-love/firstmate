#!/usr/bin/env bash
# Live drive of bin/fm-review-record.py review + verify (the merge choke point) with a
# disposable FM_HOME / NM_HOME and a throwaway worktree.
# Usage: live-verify-drive.sh <worktree>
set -u
WT=$1
RECORD="$WT/bin/fm-review-record.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-verify.XXXXXX")
trap 'rm -rf "$T"' EXIT
URL=https://github.com/example/repo/pull/9
g() { local r=$1; shift; git -C "$r" -c user.name=Live -c user.email=live@example.invalid "$@"; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
NM="$T/nm"; mkdir -p "$NM"
python3 -c 'import sqlite3,sys;sqlite3.connect(sys.argv[1]).executescript("CREATE TABLE repos (id TEXT, working_path TEXT); CREATE TABLE runs (id TEXT, repo_id TEXT, branch TEXT, pr_url TEXT); CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);")' "$NM/state.sqlite"
CFG="$T/guard-cfg.md"; echo '# cfg' > "$CFG"

mkcase() { # name extra-meta-lines...
  C="$T/$1"; shift; mkdir -p "$C/home/state" "$C/wt/bin"
  g "$C/wt" init -q -b main; echo base > "$C/wt/README.md"; g "$C/wt" add -A; g "$C/wt" commit -qm base
  BASE=$(g "$C/wt" rev-parse HEAD)
  printf 'def gate_fn(x):\n    return bool(x)\n' > "$C/wt/bin/g.py"; g "$C/wt" add -A; g "$C/wt" commit -qm impl
  HEAD=$(g "$C/wt" rev-parse HEAD)
  printf '%s\n' "worktree=$C/wt" kind=ship model=gpt-5.1 branch=fm/x mode=direct-PR "$@" > "$C/home/state/task-x1.meta"
  printf 'VERDICT: PASS head=%s\nIndependent reader evidence.\n' "$HEAD" > "$C/report.md"
  FM_HOME="$C/home" "$RECORD" review --pr "$URL" --head "$HEAD" --verdict PASS --reader-model sonnet \
    --author-groups '{"ship":["gpt-5.1"]}' --loosens-deny-allow-list no --widens-guard no \
    --customer-data-billing-spend no --report "$C/report.md" >/dev/null || echo "!! record PASS failed"
}
readiness() { # write valid Strict readiness dir for current case
  local d="$C/home/data/task-x1" ps; mkdir -p "$d"
  cat > "$d/case-plan.json" <<'JSON'
{"schema":"fm-case-plan.v1","contract_criteria":[{"id":"C1","description":"gate"}],
 "required_cases":[{"id":"R1","source":"C1","description":"pair"}],
 "decision_points":[{"id":"D1","location":"bin/g.py::gate_fn","branch":"main check"}]}
JSON
  ps=$(sha "$d/case-plan.json"); printf '%s  case-plan.json\n' "$ps" > "$d/case-plan.sha256"
  printf 'Model: claude-sonnet-5-5\nVerdict: PASS\nPlan-SHA256: %s\n' "$ps" > "$d/pre-code-check.md"
  python3 -c 'import os,sys;[os.utime(p,(1600000000,1600000000)) for p in sys.argv[1:]]' "$d/case-plan.json" "$d/case-plan.sha256" "$d/pre-code-check.md"
  cat > "$d/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$BASE","head_sha":"$HEAD","plan_sha256":"$ps",
 "config_sha256":"$(sha "$CFG")","harm_record":"case-plan.json:1","author_models":["gpt-5.1"],"late_plan":false,"late_reason":"",
 "pre_code_probe":{"command":"true","observed":"ok"},
 "criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t","observed":"ok","result":"pass"}],
 "decision_point_faults":[{"decision_id":"D1","location":"bin/g.py::gate_fn","branch":"main check","fault_kind":"malformed",
   "test_command":"t","observed":"refused","result":"pass","control_command":"c","control_observed":"failed on bypass"}]}
JSON
}
verify() { # label
  local out rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$CFG" NM_HOME="$NM" FM_HOME="$C/home" "$RECORD" verify --pr "$URL" --head "$HEAD" \
    --task task-x1 --base "$BASE" --json 2>&1) || rc=$?
  printf '\n### %s\nmeta: %s\n$ fm-review-record.py verify --pr ... --task task-x1 --json\nexit=%s\n%s\n' "$1" \
    "$(grep guard_design_scope "$C/home/state/task-x1.meta" | tr '\n' ' ')" "$rc" \
    "$(jq -c '{ok,error:(.error.message // null),basis:(.basis // null)}' <<<"$out" 2>/dev/null || echo "$out")"
}

mkcase v1 guard_design_scope=strict; verify "V1 Strict task, independent PASS, no readiness files"
mkcase v2 guard_design_scope=strict; readiness; verify "V2 Strict task with valid readiness record"
mkcase v3 guard_design_scope=strict; readiness; sed -i '' 's/^Verdict: PASS/Verdict: BLOCKED/' "$C/home/data/task-x1/pre-code-check.md"; python3 -c 'import os,sys;os.utime(sys.argv[1],(1600000000,1600000000))' "$C/home/data/task-x1/pre-code-check.md"; verify "V3 Strict task, pre-code-check Verdict BLOCKED"
mkcase v4 guard_design_scope=exempt-p12; verify "V4 exempt-p12 task, no readiness files (P12 zero delay)"
mkcase v5 guard_design_scope=strict guard_design_scope=exempt-p12; verify "V5 task meta has strict then exempt-p12 (last-wins attempt)"
mkcase v6 guard_design_scope=exempt-p12 guard_design_scope=; verify "V6 task meta has exempt-p12 then blank scope"
mkcase v7 guard_design_scope=standard; verify "V7 standard task, no registry change"
mkcase v8; readiness; rm "$C/home/data/task-x1/case-plan.sha256"; verify "V8 no scope meta, readiness.json present, case-plan.sha256 missing"
