#!/usr/bin/env bash
# Live drive of the real bin/fm-pr-merge.sh merge choke point with the guard readiness gate.
# Uses the repo's disposable merge sandbox (tests/fm-pr-merge-helpers.sh: temp FM_HOME/state,
# temp user HOME, forge CLI mocks for gh/gh-axi, and the helpers' fakebin/git wrapper, which
# passes to real git except it answers `cat-file -e` with 0 and fakes `log --format=%H%x00%s`).
# fm-pr-merge.sh, fm-review-record.py and fm-guard-readiness.py run for real. The repeated
# 'supervision warning only' stderr line is bin/fm-guard.sh's watcher-down notice (no watcher
# runs in the sandbox); it is unrelated to the readiness gate. Usage: bash drive_pr_merge.sh <worktree-root>
set -u
cd "$1" || exit 2
# shellcheck source=/dev/null
. tests/fm-pr-merge-helpers.sh
URL=https://github.com/example/repo/pull/9
RESULTS=()

setup() {  # <name> -> echoes case_dir with a real implementation commit at head
  local name=$1 case_dir head
  case_dir=$(make_case "drive-$name")
  mkdir -p "$case_dir/wt/bin"
  printf 'def check_a(x):\n    return bool(x)\n' > "$case_dir/wt/bin/demo.py"
  git -C "$case_dir/wt" add bin/demo.py
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' \
    git -C "$case_dir/wt" commit -q -m 'implement demo guard'
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" update-ref refs/remotes/origin/fm/fixture "$head"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' "$case_dir"
}

write_readiness() {  # <case_dir> : valid Strict readiness bound to live head + merge-base
  python3 - "$1" <<'PY'
import hashlib, json, os, subprocess, sys
c = sys.argv[1]; rec = os.path.join(c, "home/data/task-x1"); os.makedirs(rec, exist_ok=True)
wt = os.path.join(c, "wt")
g = lambda *a: subprocess.run(["git", "-C", wt, *a], capture_output=True, text=True, check=True).stdout.strip()
head = g("rev-parse", "HEAD"); base = g("merge-base", open(os.path.join(c, "github-base")).read().strip(), head)
sha = lambda b: hashlib.sha256(b).hexdigest()
cfg = os.path.join(c, "user-home/.agents/skills/guard-design/SKILL.md"); os.makedirs(os.path.dirname(cfg), exist_ok=True)
open(cfg, "w").write("# guard-design fixture skill\n")
design = b"# Design\nHarm: irreversible.\n"; open(os.path.join(rec, "design.md"), "wb").write(design)
plan = {"schema": "fm-case-plan.v1", "callers": ["bin/demo.py"], "routes": ["demo CLI"], "states": ["absent"],
        "contract_criteria": [{"id": "C1", "description": "rejects empty"}],
        "required_cases": [{"id": "R1", "source": "C1", "description": "empty vs non-empty"}],
        "decision_points": [{"id": "D1", "location": "bin/demo.py::check_a", "branch": "Rejects empty"}]}
pb = json.dumps(plan).encode(); open(os.path.join(rec, "case-plan.json"), "wb").write(pb); ps = sha(pb)
open(os.path.join(rec, "case-plan.sha256"), "w").write(f"{ps}  case-plan.json\n")
open(os.path.join(rec, "pre-code-check.md"), "w").write(
    f"Model: claude-opus-5-5\nVerdict: PASS\nPlan-SHA256: {ps}\nDesign-SHA256: {sha(design)}\n\nPre-code check passed.\n")
r = {"schema": "fm-guard-readiness.v1", "tier": "strict", "base_sha": base, "head_sha": head, "plan_sha256": ps,
     "config_sha256": sha(open(cfg, "rb").read()), "harm_record": "design.md:2", "author_models": ["gpt-5.1-codex"],
     "late_plan": False, "late_reason": "", "pre_code_probe": {"command": "python3 bin/demo.py", "observed": "ok"},
     "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "t a", "observed": "ok", "result": "pass"}],
     "decision_point_faults": [{"decision_id": "D1", "location": "bin/demo.py::check_a", "branch": "Empty refusal",
       "fault_kind": "absent", "test_command": "t f", "observed": "refused", "result": "pass",
       "control_command": "t c", "control_observed": "bypass caught"}]}
open(os.path.join(rec, "readiness.json"), "w").write(json.dumps(r))
for f, t in (("case-plan.json", 1700000500), ("case-plan.sha256", 1700000500), ("design.md", 1700000500), ("pre-code-check.md", 1700000600)):
    os.utime(os.path.join(rec, f), (t, t))
PY
}

drive() {  # <label> <case_dir> <want: merged|refused> [needle]
  local label=$1 case_dir=$2 want=$3 needle=${4:-} rc=0 got
  run_pr_merge "$case_dir" task-x1 "$URL" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if grep -q '^pr merge 9 ' "$case_dir/gh.log"; then got=merged; else got=refused; fi
  local verdict=PASS
  [ "$got" = "$want" ] || verdict=FAIL
  if [ -n "$needle" ] && ! grep -qF "$needle" "$case_dir/stderr"; then verdict=FAIL; fi
  RESULTS+=("$verdict  $label")
  printf '=== %s: %s\n$ fm-pr-merge.sh task-x1 %s\nexit=%s forge-merge-called=%s\nmeta guard_design_scope: %s\n' \
    "$verdict" "$label" "$URL" "$rc" "$([ "$got" = merged ] && echo yes || echo no)" \
    "$(grep '^guard_design_scope=' "$case_dir/state/task-x1.meta" || echo '<none>')"
  printf 'stderr (readiness lines):\n%s\n\n' "$(grep -iE 'readiness|guard|merged|refus' "$case_dir/stderr" | head -6 | cut -c1-400)"
}

c=$(setup control); drive "M1 no guard_design_scope, no readiness: ordinary task merges" "$c" merged
c=$(setup strict-missing); printf 'guard_design_scope=strict\n' >> "$c/state/task-x1.meta"
drive "M2 guard_design_scope=strict without readiness.json: merge refused before the forge merge" "$c" refused "guard readiness gate failed"
c=$(setup strict-ready); printf 'guard_design_scope=strict\n' >> "$c/state/task-x1.meta"; write_readiness "$c"
drive "M3 guard_design_scope=strict with valid readiness bound to live head: merges" "$c" merged
c=$(setup strict-stale); printf 'guard_design_scope=strict\n' >> "$c/state/task-x1.meta"; write_readiness "$c"
printf 'more\n' >> "$c/wt/bin/demo.py"; git -C "$c/wt" commit -qam 'head moves after readiness'
h=$(git -C "$c/wt" rev-parse HEAD); git -C "$c/wt" update-ref refs/remotes/origin/fm/fixture "$h"; add_gh_mocks "$c" "$h"
drive "M4 head moved after readiness was written: merge refused (stale head)" "$c" refused "does not match target head"
c=$(setup p12); printf 'guard_design_scope=exempt-p12\n' >> "$c/state/task-x1.meta"
mkdir -p "$c/home/data/task-x1"; mkfifo "$c/home/data/task-x1/readiness.json"
drive "M5 guard_design_scope=exempt-p12 (readiness.json is a FIFO trap): merges without reading readiness.json" "$c" merged
c=$(setup dup); printf 'guard_design_scope=standard\nguard_design_scope=exempt-p12\n' >> "$c/state/task-x1.meta"
drive "M6 conflicting duplicate guard_design_scope lines: merge refused" "$c" refused "guard_design_scope"

printf 'SUMMARY\n'; printf '  %s\n' "${RESULTS[@]}"
case "${RESULTS[*]}" in *FAIL*) exit 1 ;; esac
exit 0
