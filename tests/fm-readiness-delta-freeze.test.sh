#!/usr/bin/env bash
# Tests for missing-head delta pre-push readiness unblocking, omitted-pr= C2(b)/D12
# ledger custody, merge snapshot custody hold, and 12 single-fault controls.
# Shared helpers: tests/fm-pr-merge-helpers.sh.
# shellcheck disable=SC2016,SC2034

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

GATE="$ROOT/bin/fm-guard-readiness.py"
AUTO_BIN="$ROOT/bin/fm-pr-auto-review.py"
AUTO_URL=https://github.com/example/repo/pull/9
AUTO_TERRA=openai-codex/gpt-6.1-terra
AUTO_SONNET='claude-sonnet-5-5[1m]'
AUTO_DEEPSEEK=deepseek/deepseek-v4-flash

r6_sha() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

r9_auto_case() {
  local name=$1 author=${2:-gpt-5.1-codex} case_dir
  case_dir=$(make_case "r9-$name")
  : > "$case_dir/explicit-review"
  fm_git_init_commit "$case_dir/project"
  git -C "$case_dir/project" branch -M main
  git -C "$case_dir/wt" checkout -q -B fm/fixture
  mkdir -p "$case_dir/wt/.github/workflows"
  printf 'name: ci\n' > "$case_dir/wt/.github/workflows/ci.yml"
  git -C "$case_dir/wt" add .github/workflows/ci.yml
  GIT_AUTHOR_DATE='1600001000 +0000' GIT_COMMITTER_DATE='1600001000 +0000' git -C "$case_dir/wt" commit -q -m 'row1 change'
  git -C "$case_dir/wt" branch -f main "$(cat "$case_dir/github-base")"
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/wt" remote add origin "$case_dir/origin.git"
  git -C "$case_dir/wt" push -q origin main fm/fixture
  add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  : > "$case_dir/gh-axi.log"
  git -C "$case_dir/wt" push -q -f origin "HEAD:refs/pull/9/head"
  git -C "$case_dir/wt" rev-parse HEAD > "$case_dir/h1"
  write_github_live_json "$case_dir" "$(cat "$case_dir/h1")"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/runner"
  local cpath="$case_dir/home/data/task-x1/contract.md" csha
  fm_test_contract "$cpath"
  python3 - "$cpath" <<'PY'
import sys
p = sys.argv[1]
lines = open(p, encoding="utf-8").read().splitlines()
open(p, "w", encoding="utf-8").write("\n".join(("- Scope: `.github/workflows/ci.yml`." if ln.startswith("- Scope:") else ln) for ln in lines) + "\n")
PY
  csha=$(r6_sha "$cpath")
  fm_write_meta "$case_dir/state/task-x1.meta" "window=fm-task-x1" "worktree=$case_dir/wt" \
    "project=$case_dir/project" "kind=ship" "model=$author" "branch=fm/fixture" "mode=no-mistakes" "yolo=on" \
    "pr=$AUTO_URL" "contract=$cpath@$csha"
  auto_write_brief "$case_dir" "contract=$cpath"
  cat > "$case_dir/home/config/crew-dispatch.json" <<JSON
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"$AUTO_TERRA"},{"harness":"claude","model":"$AUTO_SONNET"}],"fallback":[{"harness":"dsh","model":"$AUTO_DEEPSEEK"}]}]}
JSON
  cat > "$case_dir/fake-runner.sh" <<'SH'
#!/usr/bin/env bash
D=$1; _URL=$2; H=$3; _DIFF=$4; _PROJECT=$5; MODEL=${6:-default}
C=$FM_AUTO_CASE
printf 'argv: %s|%s\n' "$H" "$MODEL" >> "$C/runner.calls"
{
  printf 'VERDICT: PASS head=%s\n' "$H"
  printf -- '- Loosens a deny or allow list: no - fixture\n'
  printf -- '- Widens what a guard permits: no - fixture\n'
  printf -- '- Touches customer data, billing or spend: no - fixture\n'
  while read -r _tier _stage id; do printf 'DoD %s: Passed - fixture\n' "$id"; done < "$D/dod-items.txt"
  printf 'Protected class: no - fixture\n'
  printf 'VERDICT: PASS\n'
} > "$D/review.md"
printf '{"type":"assistant","message":{"role":"assistant","model":"%s"}}\n' "$MODEL" > "$D/session-record.jsonl"
echo "served-model: $MODEL"
echo "rc=0 report=$D/review.md"
exit 0
SH
  chmod +x "$case_dir/fake-runner.sh"
  printf '%s\n' "$case_dir/fake-runner.sh" > "$case_dir/home/config/review-runner"
  : > "$case_dir/runner.calls"
  printf '%s\n' "$case_dir"
}

r9_write_readiness() {
  local case_dir=$1 cfg=$2 base=$3 head=$4 author=$5 reviewer=$6
  local rec="$case_dir/home/data/task-x1" plan_sha design_sha cfg_sha pre_sha sess_sha sess_file
  cfg_sha=$(r6_sha "$cfg")
  printf '# Design\nHarm: irreversible.\n' > "$rec/design.md"
  printf '# Case plan\nR1 covers C1.\n' > "$rec/case-plan.md"
  cat > "$rec/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "callers": [".github/workflows/ci.yml"], "routes": ["CI"], "states": ["absent"],
  "contract_criteria": [{"id": "C1", "description": "Guard verified"}],
  "required_cases": [{"id": "R1", "source": "C1", "description": "Case 1"}],
  "decision_points": [{"id": "D1", "location": ".github/workflows/ci.yml::name", "branch": "ci"}]
}
JSON
  plan_sha=$(r6_sha "$rec/case-plan.json")
  design_sha=$(r6_sha "$rec/design.md")
  printf '%s  case-plan.json\n' "$plan_sha" > "$rec/case-plan.sha256"
  cat > "$rec/pre-code-check.md" <<MD
Model: $reviewer
Verdict: PASS
Plan-SHA256: $plan_sha
Design-SHA256: $design_sha
MD
  python3 - "$rec" <<'PY'
import os, sys
from pathlib import Path
for n in ("case-plan.json", "case-plan.sha256", "design.md", "pre-code-check.md"):
    os.utime(Path(sys.argv[1]) / n, (1600000000, 1600000000))
PY
  cat > "$rec/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1",
  "tier": "strict",
  "base_sha": "$base", "head_sha": "$head",
  "plan_sha256": "$plan_sha", "config_sha256": "$cfg_sha",
  "harm_record": "design.md:2", "author_models": ["$author"],
  "late_plan": false, "late_reason": "",
  "pre_code_probe": {"command": "true", "observed": "ok"},
  "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "t", "observed": "ok", "result": "pass"}],
  "decision_point_faults": [{"decision_id":"D1","location":".github/workflows/ci.yml::name","branch":"ci","fault_kind":"absent","test_command":"t","observed":"ok","result":"pass","control_command":"c","control_observed":"ok"}]
}
JSON
  pre_sha=$(r6_sha "$rec/pre-code-check.md")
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
  sess_sha=$(r6_sha "$sess_file")
  cat > "$case_dir/state/task-x1.pre-code-seal.json" <<JSON
{"schema":"fm-pre-code-seal.v1","task_id":"task-x1","seal_kind":"pre-code","base_sha_at_seal":"$base","head_commits_at_seal":0,"pre_code_clean_worktree":true,"sealed_epoch":1600000500,"case_plan_sha256":"$plan_sha","eval_plan_sha256":"","design_sha256":"$design_sha","pre_code_check_sha256":"$pre_sha","round":1,"pre_code_verdict":"PASS","authenticated_served_models":["$reviewer"],"session_receipt_path":"$sess_file","session_receipt_sha256":"$sess_sha"}
JSON
}

r9_step() {
  local case_dir=$1 verb=${2:-step} saved=$PR_MERGE rc=0
  PR_MERGE=$AUTO_BIN
  FM_AUTO_CASE="$case_dir" FM_PR_AUTO_REVIEW_INTERVAL=0 \
    run_pr_merge "$case_dir" "$verb" task-x1 > "$case_dir/ar.out" 2> "$case_dir/ar.err" || rc=$?
  PR_MERGE=$saved
  return "$rc"
}

r9_reads_returned() {
  local dir
  for dir in "$1"/state/.pr-auto-review/task-x1.d/*.run; do
    [ -f "$dir/request.json" ] && [ ! -f "$dir/result.json" ] && [ ! -f "$dir/killed" ] && return 1
  done
  return 0
}
r9_wait() {
  local case_dir=$1 dir
  local -a runs=()
  for dir in "$case_dir"/state/.pr-auto-review/task-x1.d/*.run; do [ ! -d "$dir" ] || runs+=(--progress-file "$dir"); done
  [ "${#runs[@]}" -gt 0 ] || return 0
  fm_test_wait_until "${runs[@]}" -- r9_reads_returned "$case_dir" || fail "$case_dir: reader never returned"
}

test_B1_delta_push_and_omitted_pr_custody() {
  [ "$(id -u)" -ne 0 ] || fail "B1 custody checks require non-root uid"
  local cfg="$TMP_ROOT/b1-cfg.md" cdir
  printf '# cfg\n' > "$cfg"
  cdir="$TMP_ROOT/b1-suite"
  rm -rf "$cdir"
  mkdir -p "$cdir"

  # 1. RC-B1-delta-push-pass + Note 5: prior H1.json after FAIL/INCOMPLETE OR committed H1 PASS -> delta H2 (in-scope + shrunk out-of-scope + request_read).
  local c_dp base h1 h2 c_shr h2_shr
  c_dp=$(r9_auto_case b1-delta gpt-5.1-codex)
  base=$(cat "$c_dp/github-base"); h1=$(cat "$c_dp/h1")
  r9_write_readiness "$c_dp" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  printf '%s\n' "fail" > "$c_dp/runner/$(printf '%s' "$AUTO_SONNET" | tr -c 'A-Za-z0-9._-' '_').mode"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_dp"; r9_wait "$c_dp"; FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_dp"
  [ -f "$c_dp/state/task-x1.readiness-verified/$h1.json" ] || fail "B1 setup: missing frozen H1.json"

  printf 'name: ci\n# delta h2\n' > "$c_dp/wt/.github/workflows/ci.yml"
  GIT_AUTHOR_DATE='1600001200 +0000' GIT_COMMITTER_DATE='1600001200 +0000' git -C "$c_dp/wt" commit -qam 'delta h2'
  h2=$(git -C "$c_dp/wt" rev-parse HEAD)
  write_github_live_json "$c_dp" "$h2"
  "$JQ_BIN" --arg b "$base" --arg h "$h2" '.base_sha = $b | .head_sha = $h' "$c_dp/home/data/task-x1/readiness.json" > "$c_dp/r.tmp"
  mv "$c_dp/r.tmp" "$c_dp/home/data/task-x1/readiness.json"

  FM_HOME="$c_dp/home" FM_STATE_OVERRIDE="$c_dp/state" FM_DATA_OVERRIDE="$c_dp/home/data" FM_CONFIG_OVERRIDE="$c_dp/home/config" \
    FM_PR_GH_BIN="$c_dp/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$c_dp/github-view.json" FM_TEST_GH_VIEW_CURRENT="$c_dp/github-view-current.json" \
    FM_TEST_GH_HEAD="$c_dp/github-head" FM_TEST_GH_LOG="$c_dp/gh.log" PATH="$c_dp/fakebin:$PATH" \
    python3 - "$ROOT" "$GATE" "$c_dp" "$base" "$h1" "$h2" "$cfg" <<'PY' || fail "B1 delta push python checks failed"
import importlib.util, json, os, pathlib, subprocess, sys

root, gate_p, cdir_s, base, h1, h2, cfg = sys.argv[1:8]
cdir = pathlib.Path(cdir_s)

# Direct check --auto (no --pre-push) passes on valid delta H2.
p_chk = subprocess.run(
    [sys.executable, gate_p, "check", "--auto", "--json", "--record-dir", str(cdir / "home/data/task-x1"),
     "--repo-dir", str(cdir / "wt"), "--base", base, "--head", h2, "--task-id", "task-x1",
     "--state-dir", str(cdir / "state"), "--meta-file", str(cdir / "state/task-x1.meta"),
     "--config-file", cfg, "--require-seal"],
    capture_output=True, text=True, check=False,
)
assert p_chk.returncode == 0 and json.loads(p_chk.stdout)["ok"] is True, (p_chk.returncode, p_chk.stdout, p_chk.stderr)

# Real bin/fm-prepush-check.sh passes on delta H2.
p_pre = subprocess.run(
    ["env", "-u", "FM_TASK_ID", "bash", os.path.join(root, "bin/fm-prepush-check.sh"), "--base", base, "--record-dir", str(cdir / "home/data/task-x1")],
    cwd=str(cdir / "wt"), capture_output=True, text=True, check=False,
)
assert p_pre.returncode == 0 and "no .pre-commit-config.yaml" in p_pre.stdout, (p_pre.returncode, p_pre.stdout, p_pre.stderr)
PY

  # Shrunk-to-out-of-scope delta H2 (Row 1 ci.yml frozen on H1, reverted on H2 + exempt-p12 -> in_scope=False) passes BOTH check --auto and request_read (Note 5!).
  c_shr=$(r9_auto_case b1-shrunk gpt-5.1-codex)
  base=$(cat "$c_shr/github-base"); h1=$(cat "$c_shr/h1")
  r9_write_readiness "$c_shr" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  printf '%s\n' "fail" > "$c_shr/runner/$(printf '%s' "$AUTO_SONNET" | tr -c 'A-Za-z0-9._-' '_').mode"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_shr"; r9_wait "$c_shr"; FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_shr"
  [ -f "$c_shr/state/task-x1.readiness-verified/$h1.json" ] || fail "B1 shrunk setup missing H1.json"
  git -C "$c_shr/wt" rm -qf .github/workflows/ci.yml
  printf 'plain change\n' > "$c_shr/wt/README.md"
  git -C "$c_shr/wt" add README.md
  GIT_AUTHOR_DATE='1600001200 +0000' GIT_COMMITTER_DATE='1600001200 +0000' git -C "$c_shr/wt" commit -qm 'shrink out of scope'
  h2_shr=$(git -C "$c_shr/wt" rev-parse HEAD)
  git -C "$c_shr/wt" push -q -f origin "HEAD:refs/pull/9/head"
  write_github_live_json "$c_shr" "$h2_shr"
  rm -f "$c_shr/home/data/task-x1/readiness.json"
  printf 'guard_design_scope=exempt-p12\n' >> "$c_shr/state/task-x1.meta"

  FM_HOME="$c_shr/home" FM_STATE_OVERRIDE="$c_shr/state" FM_DATA_OVERRIDE="$c_shr/home/data" FM_CONFIG_OVERRIDE="$c_shr/home/config" \
    FM_PR_GH_BIN="$c_shr/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$c_shr/github-view.json" FM_TEST_GH_VIEW_CURRENT="$c_shr/github-view-current.json" \
    FM_TEST_GH_BRANCH="$c_shr/github-branch.json" FM_TEST_GH_REQUIRED_RULES="$c_shr/github-required-rules.json" \
    FM_TEST_GH_HEAD="$c_shr/github-head" FM_TEST_GH_LOG="$c_shr/gh.log" PATH="$c_shr/fakebin:$PATH" \
    python3 - "$ROOT" "$GATE" "$c_shr" "$base" "$h2_shr" "$cfg" "$AUTO_URL" "$AUTO_TERRA" <<'PY' || fail "B1 shrunk request_read / Note 5 control failed"
import importlib.util, json, os, pathlib, subprocess, sys

root, gate_p, cdir_s, base, h2, cfg, url, model_id = sys.argv[1:9]
cdir = pathlib.Path(cdir_s)
p_chk = subprocess.run(
    [sys.executable, gate_p, "check", "--auto", "--json", "--record-dir", str(cdir / "home/data/task-x1"),
     "--repo-dir", str(cdir / "wt"), "--base", base, "--head", h2, "--task-id", "task-x1",
     "--state-dir", str(cdir / "state"), "--meta-file", str(cdir / "state/task-x1.meta"), "--config-file", cfg],
    capture_output=True, text=True, check=False,
)
assert p_chk.returncode == 0 and json.loads(p_chk.stdout)["in_scope"] is False, (p_chk.returncode, p_chk.stdout)

# Positive real request_read on shrunk out-of-scope delta H2 dispatches cleanly!
spec = importlib.util.spec_from_file_location("ar", os.path.join(root, "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
side = ar.Sidecar(home, "task-x1", url)
meta = ar.read_meta(home, "task-x1")
view = json.loads((cdir / "github-view.json").read_text(encoding="utf-8"))
plan = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
err_ok = ar.request_read(home, "task-x1", url, h2, base, side, meta, view, plan, model_id, ["ship"])
assert err_ok is None, f"shrunk request_read must succeed, got: {err_ok}"

# Note 5 verification: collect terra's finished attempt cleanly, then revert L1914 None-when-out-of-scope so request_read on shrunk H2 fails with missing frozen readiness snapshot!
run_d = home.root / "task-x1.d" / f"{h2[:12]}-{ar.slug(model_id)}.run"
import fcntl
with open(run_d / "lock", "a+") as lf:
    fcntl.flock(lf, fcntl.LOCK_EX); fcntl.flock(lf, fcntl.LOCK_UN)
ar.collect(home, "task-x1", url, h2, base, side, meta)
mut_src = pathlib.Path(os.path.join(root, "bin/fm-pr-auto-review.py")).read_text(encoding="utf-8").replace("BIN = Path(__file__).resolve().parent", f"BIN = Path({os.path.join(root, 'bin')!r})", 1)
old_l = "            second_families = author_families if snap_first.get(\"in_scope\") else None"
assert mut_src.count(old_l) == 1
mut_p = cdir / "ar_note5_mut.py"
mut_p.write_text(mut_src.replace(old_l, "            second_families = author_families", 1), encoding="utf-8")
sp_m = importlib.util.spec_from_file_location("ar_n5", str(mut_p))
ar_m = importlib.util.module_from_spec(sp_m); sp_m.loader.exec_module(ar_m)
ar_m.BIN = ar.BIN
err_mut = ar_m.request_read(ar_m.Home(), "task-x1", url, h2, base, ar_m.Sidecar(home, "task-x1", url), meta, view, plan, "deepseek/deepseek-v4-flash", ["ship"])
assert err_mut and "missing frozen readiness snapshot" in err_mut, f"Note 5 mutant expected missing snapshot failure, got: {err_mut!r}"
PY
  r9_wait "$c_shr"

  # 2. Functional Cases 2..6 + Note 1 + Note 2 + All 12 RC-B1-fault-* single-fault controls in focused Python matrix!
  python3 - "$ROOT" "$GATE" "$cdir" "$cfg" "$AUTO_URL" "$AUTO_SONNET" "$AUTO_TERRA" <<'PY' || fail "B1 matrix and 12 single-fault controls failed"
import hashlib, importlib.util, json, os, pathlib, pty, shutil, subprocess, sys

root = pathlib.Path(sys.argv[1])
gate_path = pathlib.Path(sys.argv[2])
cdir = pathlib.Path(sys.argv[3])
cfg = pathlib.Path(sys.argv[4])
url, sonnet, terra = sys.argv[5:8]

spec_g = importlib.util.spec_from_file_location("gr_mod", str(gate_path))
gr_mod = importlib.util.module_from_spec(spec_g); spec_g.loader.exec_module(gr_mod)
spec_rr = importlib.util.spec_from_file_location("rr_mod", str(root / "bin/fm-review-record.py"))
rr_mod = importlib.util.module_from_spec(spec_rr); spec_rr.loader.exec_module(rr_mod)

cfg_sha = hashlib.sha256(cfg.read_bytes()).hexdigest()

def base_env(hdir, gh_bin=None, extra=None):
    env = {k: v for k, v in os.environ.items() if k not in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_TASK_ID", "FM_WRITE_CONFINEMENT", "FM_SANDBOX_MODE", "FM_WAKE_ACK_AWAY_DAEMON", "FM_SUPERVISION_ACTOR")}
    env["FM_HOME"] = str(hdir)
    env["FM_STATE_OVERRIDE"] = str(hdir / "state")
    env["FM_DATA_OVERRIDE"] = str(hdir / "data")
    env["FM_CONFIG_OVERRIDE"] = str(hdir / "config")
    env["FM_GUARD_READINESS_CONFIG"] = str(cfg)
    if gh_bin:
        env["FM_PR_GH_BIN"] = str(gh_bin)
        env["PATH"] = f"{pathlib.Path(gh_bin).parent}:{env.get('PATH', '')}"
    if extra:
        env.update(extra)
    return env

def run_git(repo, *args, epoch=1600001000):
    env = gr_mod.clean_git_env()
    env.update({
        "GIT_AUTHOR_NAME": "Firstmate Tests", "GIT_AUTHOR_EMAIL": "tests@example.invalid",
        "GIT_COMMITTER_NAME": "Firstmate Tests", "GIT_COMMITTER_EMAIL": "tests@example.invalid",
        "GIT_AUTHOR_DATE": f"{epoch} +0000", "GIT_COMMITTER_DATE": f"{epoch} +0000",
    })
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=True, env=env).stdout.strip()

def build_strict_case(tag, pr_in_meta=True, scope="strict", rel=".github/workflows/ci.yml"):
    d = cdir / tag
    shutil.rmtree(d, ignore_errors=True)
    home = d / "home"; st = home / "state"; rec = home / "data" / "task-b1"; wt = d / "wt"; origin = d / "origin.git"
    (d / "fakebin").mkdir(parents=True); (home / "config").mkdir(parents=True)
    st.mkdir(parents=True); rec.mkdir(parents=True); wt.mkdir(parents=True)
    run_git(wt, "init", "-q", "-b", "main", epoch=1600000100)
    (wt / "README.md").write_text("seed\n", encoding="utf-8")
    run_git(wt, "add", "README.md", epoch=1600000100)
    run_git(wt, "commit", "-q", "-m", "seed", epoch=1600000100)
    base = run_git(wt, "rev-parse", "HEAD")
    run_git(wt, "checkout", "-q", "-B", "fm/b1")
    (wt / rel).parent.mkdir(parents=True, exist_ok=True)
    (wt / rel).write_text("name: v1\n", encoding="utf-8")
    run_git(wt, "add", rel, epoch=1600001000)
    run_git(wt, "commit", "-q", "-m", "h1", epoch=1600001000)
    h1 = run_git(wt, "rev-parse", "HEAD")
    subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
    run_git(wt, "remote", "add", "origin", str(origin))
    run_git(wt, "push", "-q", "origin", "main", "fm/b1")
    run_git(wt, "push", "-q", "-f", "origin", "HEAD:refs/pull/9/head")

    (rec / "design.md").write_text("# Design\nHarm: irreversible.\n", encoding="utf-8")
    (rec / "contract.md").write_text(f"# Contract\n- Scope: `{rel}`.\n", encoding="utf-8")
    plan = {
        "schema": "fm-case-plan.v1", "callers": [rel], "routes": ["gate"], "states": ["absent"],
        "contract_criteria": [{"id": "C1", "description": "ok"}],
        "required_cases": [{"id": "R1", "source": "C1", "description": "ok"}],
        "decision_points": [{"id": "D1", "location": f"{rel}::name", "branch": "ok"}],
    }
    (rec / "case-plan.json").write_text(json.dumps(plan), encoding="utf-8")
    psha = hashlib.sha256((rec / "case-plan.json").read_bytes()).hexdigest()
    dsha = hashlib.sha256((rec / "design.md").read_bytes()).hexdigest()
    (rec / "case-plan.sha256").write_text(f"{psha}  case-plan.json\n", encoding="utf-8")
    (rec / "pre-code-check.md").write_text(f"Model: {sonnet}\nRound: 1/2\nVerdict: PASS\nPlan-SHA256: {psha}\nDesign-SHA256: {dsha}\n", encoding="utf-8")
    for fn in ("case-plan.json", "case-plan.sha256", "design.md", "pre-code-check.md"):
        os.utime(rec / fn, (1600000000, 1600000000))
    pre_sha = hashlib.sha256((rec / "pre-code-check.md").read_bytes()).hexdigest()
    sf = st / "task-b1.pre-code-session-r1.jsonl"
    sf.write_text(
        json.dumps({"type": "user", "message": {"role": "user", "content": f"task-b1 Plan-SHA256: {psha} Design-SHA256: {dsha}"}}) + "\n"
        + json.dumps({"type": "assistant", "message": {"role": "assistant", "model": sonnet, "content": [{"type": "text", "text": "PASS"}]}}) + "\n",
        encoding="utf-8",
    )
    (st / "task-b1.pre-code-seal.json").write_text(json.dumps({
        "schema": "fm-pre-code-seal.v1", "task_id": "task-b1", "seal_kind": "pre-code", "base_sha_at_seal": base,
        "head_commits_at_seal": 0, "pre_code_clean_worktree": True, "sealed_epoch": 1600000500,
        "case_plan_sha256": psha, "eval_plan_sha256": "", "design_sha256": dsha, "pre_code_check_sha256": pre_sha,
        "round": 1, "pre_code_verdict": "PASS", "authenticated_served_models": [sonnet],
        "session_receipt_path": str(sf), "session_receipt_sha256": hashlib.sha256(sf.read_bytes()).hexdigest(),
    }), encoding="utf-8")
    (rec / "readiness.json").write_text(json.dumps({
        "schema": "fm-guard-readiness.v1", "tier": "strict", "base_sha": base, "head_sha": h1,
        "plan_sha256": psha, "config_sha256": cfg_sha, "harm_record": "design.md:2", "author_models": ["gpt-5.1-codex"],
        "late_plan": False, "late_reason": "", "pre_code_probe": {"command": "true", "observed": "ok"},
        "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "t", "observed": "ok", "result": "pass"}],
        "decision_point_faults": [{"decision_id": "D1", "location": f"{rel}::name", "branch": "ok", "fault_kind": "absent",
                                   "test_command": "t", "observed": "ok", "result": "pass", "control_command": "c", "control_observed": "fail"}],
    }), encoding="utf-8")
    meta_lines = ["kind=ship", "mode=direct-PR", "model=gpt-5.1-codex", f"worktree={wt}", f"project={wt}"]
    if scope:
        meta_lines.append(f"guard_design_scope={scope}")
    if pr_in_meta:
        meta_lines.append(f"pr={url}")
    (st / "task-b1.meta").write_text("\n".join(meta_lines) + "\n", encoding="utf-8")

    gh_head_f = d / "gh-head"; gh_head_f.write_text(h1, encoding="utf-8")
    gh_bin = d / "fakebin" / "gh"
    gh_bin.write_text(
        f"#!/usr/bin/env python3\n"
        f"import json, sys\n"
        f"h = open({str(gh_head_f)!r}).read().strip()\n"
        f"if len(sys.argv) >= 2 and sys.argv[1] == 'pr' and sys.argv[2] == 'view':\n"
        f"    print(json.dumps({{'state': 'OPEN', 'isDraft': False, 'mergeStateStatus': 'CLEAN', 'headRefOid': h, 'baseRefOid': {base!r}, 'baseRefName': 'main', 'mergeable': 'MERGEABLE', 'statusCheckRollup': []}}))\n"
        f"    sys.exit(0)\n"
        f"if len(sys.argv) >= 2 and sys.argv[1] == 'api':\n"
        f"    if 'branches/main' in ' '.join(sys.argv) and 'rules/branches/' not in ' '.join(sys.argv):\n"
        f"        print(json.dumps({{'protected': False}}))\n"
        f"    else:\n"
        f"        print('[]')\n"
        f"    sys.exit(0)\n"
        f"sys.exit(0)\n",
        encoding="utf-8",
    )
    gh_bin.chmod(0o755)
    return d, home, st, rec, wt, base, h1, gh_bin, gh_head_f

def set_readiness_head(rec, base, head):
    rd = json.loads((rec / "readiness.json").read_text(encoding="utf-8"))
    rd["base_sha"] = base; rd["head_sha"] = head
    (rec / "readiness.json").write_text(json.dumps(rd), encoding="utf-8")

def freeze_snap(home, st, rec, wt, base, head, gh_bin, nonce="n1" * 16):
    rv = st / "task-b1.readiness-verified"; rv.mkdir(parents=True, exist_ok=True)
    pack = rv / f"{head}.pack"
    if os.path.lexists(str(pack)):
        for rt, dirs, files in os.walk(str(pack), topdown=True, followlinks=False):
            for fn in files:
                try: os.chmod(os.path.join(rt, fn), 0o600)
                except OSError: pass
        shutil.rmtree(pack, ignore_errors=True)
    pack.mkdir()
    set_readiness_head(rec, base, head)
    for fn in ("case-plan.json", "case-plan.md", "case-plan.sha256", "design.md", "pre-code-check.md", "readiness.json", "brief.md", "contract.md"):
        if (rec / fn).exists():
            shutil.copy2(rec / fn, pack / fn)
            os.chmod(pack / fn, 0o444)
    snap_p = rv / f"{head}.json"
    if snap_p.exists():
        os.chmod(snap_p, 0o600); snap_p.unlink()
    p = subprocess.run(
        [sys.executable, str(gate_path), "check", "--json", "--record-dir", str(pack), "--live-data-dir", str(rec),
         "--repo-dir", str(wt), "--base", base, "--head", head, "--task-id", "task-b1",
         "--state-dir", str(st), "--meta-file", str(st / "task-b1.meta"), "--scope", "strict",
         "--config-file", str(cfg), "--require-seal", "--freeze-snapshot", str(snap_p),
         "--pr-url", url, "--base-tip", base, "--snapshot-nonce", nonce],
        capture_output=True, text=True, env=base_env(home, gh_bin), check=False,
    )
    assert p.returncode == 0, (p.stdout, p.stderr)
    return rv, snap_p, hashlib.sha256(snap_p.read_bytes()).hexdigest()

def commit_pass(st, rv, head, snap_sha, nonce="n1" * 16, home=None, wt=None):
    rep_dir = rv / head; rep_dir.mkdir(parents=True, exist_ok=True)
    rep_p = rep_dir / f"review-{nonce[:8]}.md"
    rep_bytes = (
        f"VERDICT: PASS head={head}\n"
        f"<!-- verified-snapshot: {snap_sha} nonce={nonce} -->\n"
        "- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\n"
        "Protected class: no - routine\nVERDICT: PASS\n"
    ).encode("utf-8")
    rep_p.write_bytes(rep_bytes); os.chmod(rep_p, 0o444)
    rep_sha = hashlib.sha256(rep_bytes).hexdigest()
    cmd = [sys.executable, str(root / "bin/fm-review-record.py"), "review", "--pr", url, "--head", head,
           "--verdict", "PASS", "--reader-model", sonnet, "--author-groups", json.dumps({"ship": ["gpt-5.1-codex"]}),
           "--covered-groups", json.dumps(["ship"]), "--report", str(rep_p),
           "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
           "--dod-grades-verified", "--skill-receipt-sha256", "1" * 64]
    subprocess.run(cmd, env=base_env(home), capture_output=True, text=True, check=True)
    com_p = rv / f"{head}.committed.json"
    com_p.write_text(json.dumps({"entries": [{"report_path": str(rep_p), "report_sha256": rep_sha, "snapshot_sha256": snap_sha, "nonce": nonce}]}), encoding="utf-8")
    os.chmod(com_p, 0o444)
    return rep_p

def record_external_pass(home, head, path):
    path.write_text(
        f"VERDICT: PASS head={head}\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - ext\nVERDICT: PASS\n",
        encoding="utf-8",
    )
    subprocess.run(
        [sys.executable, str(root / "bin/fm-review-record.py"), "review", "--pr", url, "--head", head,
         "--verdict", "PASS", "--reader-model", sonnet, "--author-groups", json.dumps({"ship": ["gpt-5.1-codex"]}),
         "--covered-groups", json.dumps(["ship"]), "--report", str(path),
         "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
         "--dod-grades-verified", "--skill-receipt-sha256", "2" * 64],
        env=base_env(home), capture_output=True, text=True, check=True,
    )

def run_gate(gate_py, home, st, rec, wt, base, head, gh_bin, extra=()):
    return subprocess.run(
        [sys.executable, str(gate_py), "check", "--auto", "--json", "--record-dir", str(rec),
         "--repo-dir", str(wt), "--base", base, "--head", head, "--task-id", "task-b1",
         "--state-dir", str(st), "--config-file", str(cfg), "--require-seal", *extra],
        capture_output=True, text=True, env=base_env(home, gh_bin), check=False,
    )

# Case 2: RC-B1-existing-snap-omitted-pr-ledger (C2(b))
d2, h2_h, st2, rec2, wt2, b2, head1_2, gh2, _ = build_strict_case("existing-omit-pr", pr_in_meta=False)
rv2, snap2, snap2_sha = freeze_snap(h2_h, st2, rec2, wt2, b2, head1_2, gh2)
record_external_pass(h2_h, head1_2, d2 / "ext-h1.md")
r_uncom = run_gate(gate_path, h2_h, st2, rec2, wt2, b2, head1_2, gh2)
assert r_uncom.returncode != 0 and ("outside kernel-denied" in r_uncom.stdout or "missing post-record authorization" in r_uncom.stdout), r_uncom.stdout
r_uncom_pp = run_gate(gate_path, h2_h, st2, rec2, wt2, b2, head1_2, gh2, extra=("--pre-push",))
assert r_uncom_pp.returncode != 0, r_uncom_pp.stdout
r_ver_uncom = subprocess.run([sys.executable, str(root / "bin/fm-review-record.py"), "verify", "--pr", url, "--head", head1_2, "--task", "task-b1", "--base", b2, "--json"],
                             capture_output=True, text=True, env=base_env(h2_h, gh2), check=False)
assert r_ver_uncom.returncode != 0, r_ver_uncom.stdout

# Conflicting meta.pr vs snap.pr_url refuses.
(st2 / "task-b1.meta").write_text((st2 / "task-b1.meta").read_text() + "pr=https://github.com/other/repo/pull/999\n", encoding="utf-8")
r_conf = run_gate(gate_path, h2_h, st2, rec2, wt2, b2, head1_2, gh2)
assert r_conf.returncode != 0 and "conflicts with task metadata" in r_conf.stdout, r_conf.stdout

# Positive committed control with omitted pr= passes BOTH check and verify.
(st2 / "task-b1.meta").write_text("\n".join(l for l in (st2 / "task-b1.meta").read_text().splitlines() if not l.startswith("pr=")) + "\n", encoding="utf-8")
(st2 / "review-records.jsonl").unlink()
commit_pass(st2, rv2, head1_2, snap2_sha, home=h2_h, wt=wt2)
assert run_gate(gate_path, h2_h, st2, rec2, wt2, b2, head1_2, gh2).returncode == 0
r_ver_ok = subprocess.run([sys.executable, str(root / "bin/fm-review-record.py"), "verify", "--pr", url, "--head", head1_2, "--task", "task-b1", "--base", b2, "--json"],
                          capture_output=True, text=True, env=base_env(h2_h, gh2), check=False)
assert r_ver_ok.returncode == 0, (r_ver_ok.stdout, r_ver_ok.stderr)

# Case 3: RC-B1-prior-pass-committed-vs-uncommitted (modified H2 with committed vs uncommitted H1 PASS)
d3, h3_h, st3, rec3, wt3, b3, h1_3, gh3, gh_hd3 = build_strict_case("prior-pass-split")
rv3, _, ssha3 = freeze_snap(h3_h, st3, rec3, wt3, b3, h1_3, gh3)
commit_pass(st3, rv3, h1_3, ssha3, home=h3_h, wt=wt3)
(wt3 / ".github/workflows/ci.yml").write_text("name: v2\n", encoding="utf-8")
run_git(wt3, "commit", "-qam", "h2 mod", epoch=1600001200)
h2_3 = run_git(wt3, "rev-parse", "HEAD")
run_git(wt3, "push", "-q", "-f", "origin", "HEAD:refs/pull/9/head")
gh_hd3.write_text(h2_3, encoding="utf-8")
set_readiness_head(rec3, b3, h2_3)
assert run_gate(gate_path, h3_h, st3, rec3, wt3, b3, h2_3, gh3).returncode == 0
assert run_gate(gate_path, h3_h, st3, rec3, wt3, b3, h2_3, gh3, extra=("--pre-push",)).returncode == 0
# Now switch H1 ledger to uncommitted external PASS -> BOTH check --auto and real prepush refuse!
(st3 / "review-records.jsonl").unlink(); os.chmod(rv3 / f"{h1_3}.committed.json", 0o600); (rv3 / f"{h1_3}.committed.json").unlink()
record_external_pass(h3_h, h1_3, d3 / "ext-h1-3.md")
assert run_gate(gate_path, h3_h, st3, rec3, wt3, b3, h2_3, gh3).returncode != 0
assert run_gate(gate_path, h3_h, st3, rec3, wt3, b3, h2_3, gh3, extra=("--pre-push",)).returncode != 0
p_pre3 = subprocess.run(["env", "-u", "FM_TASK_ID", "bash", str(root / "bin/fm-prepush-check.sh"), "--base", b3, "--record-dir", str(rec3)],
                        cwd=str(wt3), capture_output=True, text=True, env=base_env(h3_h, gh3), check=False)
assert p_pre3.returncode != 0, (p_pre3.stdout, p_pre3.stderr)

# Case 4: RC-B1-approval-routes-refuse-missing-snap + Note 1 audit
d4, h4_h, st4, rec4, wt4, b4, h1_4, gh4, gh_hd4 = build_strict_case("approval-routes")
rv4, _, _ = freeze_snap(h4_h, st4, rec4, wt4, b4, h1_4, gh4)
(wt4 / ".github/workflows/ci.yml").write_text("name: v2\n", encoding="utf-8")
run_git(wt4, "commit", "-qam", "h2", epoch=1600001200)
h2_4 = run_git(wt4, "rev-parse", "HEAD"); gh_hd4.write_text(h2_4, encoding="utf-8")
set_readiness_head(rec4, b4, h2_4)
p_pre4 = subprocess.run(["env", "-u", "FM_TASK_ID", "bash", str(root / "bin/fm-prepush-check.sh"), "--base", b4, "--record-dir", str(rec4)],
                        cwd=str(wt4), capture_output=True, text=True, env=base_env(h4_h, gh4), check=False)
assert p_pre4.returncode == 0, p_pre4.stderr
m_fd, s_fd = pty.openpty()
try:
    subprocess.run([sys.executable, str(root / "bin/fm-review-record.py"), "captain-word", "--pr", url, "--head", h2_4,
                    "--words", "ok", "--interactive-override", "--at", "1600001300"],
                   stdin=s_fd, env=base_env(h4_h, gh4), check=True, capture_output=True)
finally:
    os.close(s_fd); os.close(m_fd)
assert subprocess.run([sys.executable, str(root / "bin/fm-review-record.py"), "verify", "--pr", url, "--head", h2_4, "--task", "task-b1", "--base", b4, "--json"],
                      capture_output=True, text=True, env=base_env(h4_h, gh4)).returncode != 0
# Note 1: direct check_readiness_for_verify(..., set()) STILL refuses on ledger row via DP-B1-head-ledger-row-boundary!
saved_n1_env = {k: os.environ.get(k) for k in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_GUARD_READINESS_CONFIG")}
try:
    os.environ.update({"FM_HOME": str(h4_h), "FM_STATE_OVERRIDE": str(st4), "FM_DATA_OVERRIDE": str(h4_h / "data"),
                       "FM_CONFIG_OVERRIDE": str(h4_h / "config"), "FM_GUARD_READINESS_CONFIG": str(cfg)})
    try:
        rr_mod.check_readiness_for_verify(h4_h, "task-b1", b4, h2_4, set(), pr=url)
    except rr_mod.VerificationError as exc:
        assert "missing frozen readiness snapshot" in str(exc), exc
    else:
        raise AssertionError("Note 1: check_readiness_for_verify with neither flag must still refuse when ledger row exists")
finally:
    for k, v in saved_n1_env.items():
        if v is None: os.environ.pop(k, None)
        else: os.environ[k] = v
# Isolated flag checks:
assert run_gate(gate_path, h4_h, st4, rec4, wt4, b4, h2_4, gh4, extra=("--derived-author-families", "openai")).returncode != 0
assert run_gate(gate_path, h4_h, st4, rec4, wt4, b4, h2_4, gh4, extra=("--require-scope", "--meta-file", str(st4 / "task-b1.meta"))).returncode != 0
assert run_gate(gate_path, h4_h, st4, rec4, wt4, b4, h2_4, gh4).returncode != 0  # exact-head captain-word row with NO flags!
# Direct ar.merge() holds with 0 fm-pr-merge.sh calls!
spec_ar = importlib.util.spec_from_file_location("ar_b1", str(root / "bin/fm-pr-auto-review.py"))
ar_b1 = importlib.util.module_from_spec(spec_ar); spec_ar.loader.exec_module(ar_b1)
merge_calls = []
saved_ar_env = {k: os.environ.get(k) for k in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_PR_GH_BIN", "FM_GUARD_READINESS_CONFIG", "PATH")}
try:
    os.environ.update({"FM_HOME": str(h4_h), "FM_STATE_OVERRIDE": str(st4), "FM_DATA_OVERRIDE": str(h4_h / "data"),
                       "FM_CONFIG_OVERRIDE": str(h4_h / "config"), "FM_PR_GH_BIN": str(gh4), "FM_GUARD_READINESS_CONFIG": str(cfg),
                       "PATH": f"{gh4.parent}:{os.environ.get('PATH', '')}"})
    hm4 = ar_b1.Home(); side4 = ar_b1.Sidecar(hm4, "task-b1", url)
    orig_run = ar_b1.run
    def trap_merge(cmd, *a, **kw):
        if any("fm-pr-merge.sh" in str(x) for x in cmd):
            merge_calls.append(cmd)
        return orig_run(cmd, *a, **kw)
    ar_b1.run = trap_merge
    ar_b1.merge(hm4, "task-b1", url, h2_4, side4, ar_b1.read_meta(hm4, "task-b1"), h1_4)
    assert len(merge_calls) == 0 and side4.data["phase"]["state"] == "held", (merge_calls, side4.data["phase"])
finally:
    for k, v in saved_ar_env.items():
        if v is None: os.environ.pop(k, None)
        else: os.environ[k] = v

# Case 5: RC-B1-omitted-pr-carry-and-multicandidate (D12 omitted-pr= carry refused; H1 FAIL + H2 pass; multi-candidate conflict/corrupt before/after)
d5, h5_h, st5, rec5, wt5, b5, h1_5, gh5, gh_hd5 = build_strict_case("omitted-pr-carry", pr_in_meta=False)
rv5, _, ssha5 = freeze_snap(h5_h, st5, rec5, wt5, b5, h1_5, gh5)
commit_pass(st5, rv5, h1_5, ssha5, home=h5_h, wt=wt5)
# Create clean-base carry commit H2 (trunk commit merged back cleanly so tree matches merge_base + H1!)
run_git(wt5, "checkout", "-q", "main")
(wt5 / "trunk.txt").write_text("trunk\n", encoding="utf-8"); run_git(wt5, "add", "trunk.txt", epoch=1600001100); run_git(wt5, "commit", "-q", "-m", "trunk", epoch=1600001100)
b5_new = run_git(wt5, "rev-parse", "HEAD")
run_git(wt5, "checkout", "-q", "fm/b1"); run_git(wt5, "merge", "-q", "--no-edit", "main", epoch=1600001200)
h2_5 = run_git(wt5, "rev-parse", "HEAD"); gh_hd5.write_text(h2_5, encoding="utf-8")
set_readiness_head(rec5, b5_new, h2_5)
r_d12 = run_gate(gate_path, h5_h, st5, rec5, wt5, b5_new, h2_5, gh5)
assert r_d12.returncode != 0 and "missing frozen readiness snapshot" in r_d12.stdout, r_d12.stdout

# Conflicting multi-candidate & corrupt candidate ordering tests:
zero_sha, f_sha = "0" * 40, "f" * 40
valid_doc = json.loads((rv5 / f"{h1_5}.json").read_text())
shutil.rmtree(rv5); rv5.mkdir()
(st5 / "review-records.jsonl").unlink()
(wt5 / ".github/workflows/ci.yml").write_text("name: mod\n", encoding="utf-8")
run_git(wt5, "commit", "-qam", "mod h3", epoch=1600001300)
h3_5 = run_git(wt5, "rev-parse", "HEAD"); gh_hd5.write_text(h3_5, encoding="utf-8")
set_readiness_head(rec5, b5_new, h3_5)
# Order-independent corrupt before/after:
for bad_name, ok_name in ((zero_sha, f_sha), (f_sha, zero_sha)):
    for item in rv5.iterdir(): item.unlink()
    (rv5 / f"{ok_name}.json").write_text(json.dumps({**valid_doc, "head_sha": ok_name}), encoding="utf-8")
    (rv5 / f"{bad_name}.json").write_text("{corrupt", encoding="utf-8")
    assert run_gate(gate_path, h5_h, st5, rec5, wt5, b5_new, h3_5, gh5).returncode != 0
# Conflicting PR URLs across candidates:
for item in rv5.iterdir(): item.unlink()
(rv5 / f"{zero_sha}.json").write_text(json.dumps({**valid_doc, "head_sha": zero_sha}), encoding="utf-8")
(rv5 / f"{f_sha}.json").write_text(json.dumps({**valid_doc, "head_sha": f_sha, "pr_url": "https://github.com/o/r/pull/777"}), encoding="utf-8")
assert run_gate(gate_path, h5_h, st5, rec5, wt5, b5_new, h3_5, gh5).returncode != 0

# Case 6: RC-B1-empty-symlink-and-marker-custody + Note 2 + Note 3 (symlinked rv_dir, empty/bogus.json rv_dir, and H2 markers)
d6, h6_h, st6, rec6, wt6, b6, h1_6, gh6, gh_hd6 = build_strict_case("markers")
rv6, _, _ = freeze_snap(h6_h, st6, rec6, wt6, b6, h1_6, gh6)
(wt6 / ".github/workflows/ci.yml").write_text("name: m6\n", encoding="utf-8")
run_git(wt6, "commit", "-qam", "h2", epoch=1600001200)
h2_6 = run_git(wt6, "rev-parse", "HEAD"); gh_hd6.write_text(h2_6, encoding="utf-8")
set_readiness_head(rec6, b6, h2_6)
for marker in (f"{h2_6}.committed.json", f"{h2_6}.revoked.json", f"{h2_6}.pending.n1.json", f".{h2_6}.retire-backup.99.abcd.tmp"):
    mp = rv6 / marker
    if marker.startswith("."): mp.mkdir()
    else: mp.write_text("{}", encoding="utf-8")
    r_mk = run_gate(gate_path, h6_h, st6, rec6, wt6, b6, h2_6, gh6)
    assert r_mk.returncode != 0 and "missing frozen readiness snapshot" in r_mk.stdout, (marker, r_mk.stdout)
    if marker.startswith("."): mp.rmdir()
    else: mp.unlink()
shutil.move(str(rv6), str(d6 / "rv_real"))
os.symlink(str(d6 / "rv_real"), str(rv6))
r_sym = run_gate(gate_path, h6_h, st6, rec6, wt6, b6, h2_6, gh6)
assert r_sym.returncode != 0 and "readiness-verified custody error" in r_sym.stdout, r_sym.stdout
r_sym_pp = run_gate(gate_path, h6_h, st6, rec6, wt6, b6, h2_6, gh6, extra=("--pre-push",))
assert r_sym_pp.returncode != 0 and "readiness-verified custody error" in r_sym_pp.stdout, r_sym_pp.stdout
rv6.unlink(); rv6.mkdir()
assert run_gate(gate_path, h6_h, st6, rec6, wt6, b6, h2_6, gh6).returncode != 0  # empty rv_dir
(rv6 / "bogus.json").write_text("{}", encoding="utf-8")
r_bog = run_gate(gate_path, h6_h, st6, rec6, wt6, b6, h2_6, gh6)
assert r_bog.returncode != 0 and "missing frozen readiness snapshot" in r_bog.stdout, r_bog.stdout

# 12 Unmasked 1-to-1 Single-Fault Sensitivity Controls (RC-B1-fault-*)
orig_gate_src = gate_path.read_text(encoding="utf-8")
def write_gate_mutant(name, replacements):
    src = orig_gate_src.replace("BIN = Path(__file__).resolve().parent", f"BIN = Path({str(root / 'bin')!r})", 1)
    for old, new in replacements:
        assert src.count(old) == 1, f"{name}: expected count==1 for {old!r}, got {src.count(old)}"
        src = src.replace(old, new, 1)
    mp = cdir / f"gate_mut_{name}.py"
    mp.write_text(src, encoding="utf-8")
    return mp

# Helper to build fresh clean H2 delta missing H2.json with valid H1.json on disk:
def mk_delta_fixture(tag, pr_in_meta=True, out_of_scope=False):
    d, hm, st, rec, wt, b, h1, gh, ghd = build_strict_case(
        f"flt-{tag}", pr_in_meta=pr_in_meta, scope=("" if out_of_scope else "strict"),
    )
    rv, _, ssha = freeze_snap(hm, st, rec, wt, b, h1, gh)
    if out_of_scope:
        # Make branch diff strictly non-guard docs-only for H2 & H1? Set H2 out-of-scope: remove readiness/ci.yml!
        run_git(wt, "rm", "-qf", ".github/workflows/ci.yml")
    (wt / "docs-note.md" if out_of_scope else (wt / ".github/workflows/ci.yml")).write_text("name: updated\n", encoding="utf-8")
    if out_of_scope:
        run_git(wt, "add", "docs-note.md", epoch=1600001200)
        (rec / "readiness.json").unlink()
        (st / "task-b1.meta").write_text("\n".join(l for l in (st / "task-b1.meta").read_text().splitlines() if not l.startswith("guard_design_scope=")) + "\nguard_design_scope=exempt-p12\n", encoding="utf-8")
    else:
        run_git(wt, "add", ".github/workflows/ci.yml", epoch=1600001200)
    run_git(wt, "commit", "-q", "-m", "h2", epoch=1600001200)
    h2 = run_git(wt, "rev-parse", "HEAD"); ghd.write_text(h2, encoding="utf-8")
    if not out_of_scope:
        set_readiness_head(rec, b, h2)
    return d, hm, st, rec, wt, b, h1, h2, gh, rv, ssha

# 1. RC-B1-fault-rv-custody
m1 = write_gate_mutant("rv_custody", [(
    "    ok_rv, err_rv = _is_symlink_free_dir(rv_dir, root_boundary=state_dir)\n    if not ok_rv:\n        return [f\"readiness-verified custody error: {err_rv}\"]\n\n    snap_path = rv_dir / f\"{head}.json\"",
    "    snap_path = rv_dir / f\"{head}.json\"",
), (
    "    try:\n        snap_bytes, _ = read_regular_file(snap_path)",
    "    ok_rv, err_rv = _is_symlink_free_dir(rv_dir, root_boundary=state_dir)\n    if not ok_rv:\n        return [f\"readiness-verified custody error: {err_rv}\"]\n    try:\n        snap_bytes, _ = read_regular_file(snap_path)",
)])
f1, hm1, st1, rec1, wt1, b1, _, h2_1, gh1, rv1, _ = mk_delta_fixture("rv")
shutil.move(str(rv1), str(f1 / "rv_target")); os.symlink(str(f1 / "rv_target"), str(rv1))
assert run_gate(gate_path, hm1, st1, rec1, wt1, b1, h2_1, gh1).returncode != 0
rm1 = run_gate(m1, hm1, st1, rec1, wt1, b1, h2_1, gh1)
assert rm1.returncode == 0, (rm1.returncode, rm1.stdout, rm1.stderr)

# 2. RC-B1-fault-oos-args-propagation
m2 = write_gate_mutant("oos_args", [(
    "            snap_reasons = verify_readiness_snapshot(\n                ctx, repo_dir, record_dir, base, merge_base, head, active_rows, meta_vals, args=args\n            )",
    "            snap_reasons = verify_readiness_snapshot(\n                ctx, repo_dir, record_dir, base, merge_base, head, active_rows, meta_vals\n            )",
)])
_, hm2, st2, rec2, wt2, b2, _, h2_2, gh2, _, _ = mk_delta_fixture("oos", out_of_scope=True)
assert run_gate(gate_path, hm2, st2, rec2, wt2, b2, h2_2, gh2, extra=("--derived-author-families", "openai")).returncode != 0
rm2 = run_gate(m2, hm2, st2, rec2, wt2, b2, h2_2, gh2, extra=("--derived-author-families", "openai"))
assert rm2.returncode == 0, (rm2.returncode, rm2.stdout, rm2.stderr)

# 3. RC-B1-fault-derived-families-guard
m3 = write_gate_mutant("drv_fam", [(
    "        if (getattr(args, \"derived_author_families\", \"\") or \"\").strip():\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
    "        if False:\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
)])
_, hm3, st3, rec3, wt3, b3, _, h2_3, gh3, _, _ = mk_delta_fixture("drv")
assert run_gate(gate_path, hm3, st3, rec3, wt3, b3, h2_3, gh3, extra=("--derived-author-families", "openai")).returncode != 0
rm3 = run_gate(m3, hm3, st3, rec3, wt3, b3, h2_3, gh3, extra=("--derived-author-families", "openai"))
assert rm3.returncode == 0, (rm3.returncode, rm3.stdout, rm3.stderr)

# 4. RC-B1-fault-require-scope-guard
m4 = write_gate_mutant("req_scope", [(
    "        if getattr(args, \"require_scope\", False):\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
    "        if False:\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
)])
_, hm4, st4, rec4, wt4, b4, _, h2_4, gh4, _, _ = mk_delta_fixture("req", out_of_scope=True)
assert run_gate(gate_path, hm4, st4, rec4, wt4, b4, h2_4, gh4, extra=("--require-scope", "--meta-file", str(st4 / "task-b1.meta"))).returncode != 0
rm4 = run_gate(m4, hm4, st4, rec4, wt4, b4, h2_4, gh4, extra=("--require-scope", "--meta-file", str(st4 / "task-b1.meta")))
assert rm4.returncode == 0, (rm4.returncode, rm4.stdout, rm4.stderr)

# 5. RC-B1-fault-head-ledger-row-boundary
m5 = write_gate_mutant("head_row", [(
    "        if any(r.get(\"head\") == head and not r.get(\"repair_lane\") for r in eff_rows):\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
    "        if False:\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
)])
f5, hm5, st5, rec5, wt5, b5, _, h2_5, gh5, _, _ = mk_delta_fixture("hrow")
(f5 / "rep-fail.md").write_text(f"VERDICT: FAIL head={h2_5}\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - fail\nVERDICT: FAIL\n")
subprocess.run([sys.executable, str(root / "bin/fm-review-record.py"), "review", "--pr", url, "--head", h2_5, "--verdict", "FAIL",
                "--reader-model", sonnet, "--author-groups", json.dumps({"ship": ["gpt-5.1-codex"]}),
                "--covered-groups", json.dumps(["ship"]), "--report", str(f5 / "rep-fail.md"),
                "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no"],
               env=base_env(hm5), check=True, capture_output=True)
assert run_gate(gate_path, hm5, st5, rec5, wt5, b5, h2_5, gh5).returncode != 0
assert run_gate(m5, hm5, st5, rec5, wt5, b5, h2_5, gh5).returncode == 0

# 6. RC-B1-fault-merge-custody
f6, hm6, st6, rec6, wt6, b6, h1_6, h2_6, gh6, rv6, ssha6 = mk_delta_fixture("merge")
commit_pass(st6, rv6, h1_6, ssha6, home=hm6, wt=wt6)
fake_merge_bin = f6 / "bin-m"; shutil.copytree(root / "bin", fake_merge_bin, symlinks=True)
(fake_merge_bin / "fm-pr-merge.sh").unlink()
(fake_merge_bin / "fm-pr-merge.sh").write_text(f"#!/usr/bin/env bash\necho 'MERGE_CALLED' >> {str(f6 / 'merge.log')}\nexit 0\n", encoding="utf-8")
(fake_merge_bin / "fm-pr-merge.sh").chmod(0o755)
ar_mut6 = f6 / "ar_mut6.py"
ar_src_b1 = (root / "bin/fm-pr-auto-review.py").read_text(encoding="utf-8").replace("BIN = Path(__file__).resolve().parent", f"BIN = Path({str(fake_merge_bin)!r})", 1)
old_m6 = "    if os.path.lexists(str(rv_dir)):\n        head_snap = rv_dir / f\"{sha}.json\"\n        if os.path.islink(str(rv_dir)) or not head_snap.is_file() or head_snap.is_symlink():"
assert ar_src_b1.count(old_m6) == 1
ar_mut6.write_text(ar_src_b1.replace(old_m6, "    if False:\n        head_snap = rv_dir / f\"{sha}.json\"\n        if False:", 1), encoding="utf-8")
sp6 = importlib.util.spec_from_file_location("ar_m6", str(ar_mut6)); m6_mod = importlib.util.module_from_spec(sp6); sp6.loader.exec_module(m6_mod)
m6_mod.BIN = fake_merge_bin
saved6 = {k: os.environ.get(k) for k in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_PR_GH_BIN", "FM_GUARD_READINESS_CONFIG", "PATH")}
try:
    os.environ.update({"FM_HOME": str(hm6), "FM_STATE_OVERRIDE": str(st6), "FM_DATA_OVERRIDE": str(hm6 / "data"),
                       "FM_CONFIG_OVERRIDE": str(hm6 / "config"), "FM_PR_GH_BIN": str(gh6), "FM_GUARD_READINESS_CONFIG": str(cfg),
                       "PATH": f"{gh6.parent}:{os.environ.get('PATH', '')}"})
    orig_ar6_bin = ar_b1.BIN
    ar_b1.BIN = fake_merge_bin
    try:
        s6_pos = ar_b1.Sidecar(ar_b1.Home(), "task-b1", url)
        ar_b1.merge(ar_b1.Home(), "task-b1", url, h2_6, s6_pos, ar_b1.read_meta(ar_b1.Home(), "task-b1"), h1_6)
        assert not (f6 / "merge.log").exists() and s6_pos.data["phase"]["state"] == "held"
    finally:
        ar_b1.BIN = orig_ar6_bin
    m6_mod.merge(m6_mod.Home(), "task-b1", url, h2_6, m6_mod.Sidecar(m6_mod.Home(), "task-b1", url), m6_mod.read_meta(m6_mod.Home(), "task-b1"), h1_6)
    assert (f6 / "merge.log").exists() and "MERGE_CALLED" in (f6 / "merge.log").read_text(), "RC-B1-fault-merge-custody must trigger fake merge"
finally:
    for k, v in saved6.items():
        if v is None: os.environ.pop(k, None)
        else: os.environ[k] = v

# 7. RC-B1-fault-existing-snap-omitted-pr-ledger
m7 = write_gate_mutant("exist_omit_pr", [(
    "    if not pr_is_gh:\n        all_rows, read_head, pass_rows, lerr = _resolve_read_head_and_passes(\n            state_dir, repo_dir, merge_base, head, head_tree, pr_url\n        )",
    "    if False:\n        all_rows, read_head, pass_rows, lerr = _resolve_read_head_and_passes(\n            state_dir, repo_dir, merge_base, head, head_tree, pr_url\n        )",
)])
f7, hm7, st7, rec7, wt7, b7, h1_7, gh7, _ = build_strict_case("flt-exist-omit", pr_in_meta=False)
freeze_snap(hm7, st7, rec7, wt7, b7, h1_7, gh7)
record_external_pass(hm7, h1_7, f7 / "ext-7.md")
assert run_gate(gate_path, hm7, st7, rec7, wt7, b7, h1_7, gh7).returncode != 0
rm7 = run_gate(m7, hm7, st7, rec7, wt7, b7, h1_7, gh7)
assert rm7.returncode == 0, (rm7.returncode, rm7.stdout, rm7.stderr)

# 8. RC-B1-fault-no-pass-rows (D12 omitted-pr= carry)
m8 = write_gate_mutant("no_pass_rows", [(
    "        if eff_pass_rows:\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
    "        if False:\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
)])
f8, hm8, st8, rec8, wt8, b8, h1_8, gh8, gh_hd8 = build_strict_case("flt-no-pass", pr_in_meta=False)
rv8, _, ssha8 = freeze_snap(hm8, st8, rec8, wt8, b8, h1_8, gh8)
commit_pass(st8, rv8, h1_8, ssha8, home=hm8, wt=wt8)
run_git(wt8, "checkout", "-q", "main")
(wt8 / "trunk.txt").write_text("trunk8\n", encoding="utf-8"); run_git(wt8, "add", "trunk.txt", epoch=1600001100); run_git(wt8, "commit", "-q", "-m", "trunk8", epoch=1600001100)
b8_new = run_git(wt8, "rev-parse", "HEAD")
run_git(wt8, "checkout", "-q", "fm/b1"); run_git(wt8, "merge", "-q", "--no-edit", "main", epoch=1600001200)
h2_8 = run_git(wt8, "rev-parse", "HEAD"); gh_hd8.write_text(h2_8, encoding="utf-8")
set_readiness_head(rec8, b8_new, h2_8)
assert run_gate(gate_path, hm8, st8, rec8, wt8, b8_new, h2_8, gh8).returncode != 0
rm8 = run_gate(m8, hm8, st8, rec8, wt8, b8_new, h2_8, gh8)
assert rm8.returncode == 0, (rm8.returncode, rm8.stdout, rm8.stderr)

# 9. RC-B1-fault-prior-pass-custody
m9 = write_gate_mutant("prior_pass", [(
    "        if prior_pass_rows:\n            prior_err = _verify_prior_pass_rows_custody(rv_dir, task_id, prior_pass_rows)",
    "        if False and prior_pass_rows:\n            prior_err = _verify_prior_pass_rows_custody(rv_dir, task_id, prior_pass_rows)",
)])
f9, hm9, st9, rec9, wt9, b9, h1_9, h2_9, gh9, _, _ = mk_delta_fixture("prior-pass")
record_external_pass(hm9, h1_9, f9 / "ext-9.md")
assert run_gate(gate_path, hm9, st9, rec9, wt9, b9, h2_9, gh9).returncode != 0
rm9 = run_gate(m9, hm9, st9, rec9, wt9, b9, h2_9, gh9)
assert rm9.returncode == 0, (rm9.returncode, rm9.stdout, rm9.stderr)

# 10. RC-B1-fault-no-head-tx-markers
m10 = write_gate_mutant("tx_markers", [(
    "        if _has_head_tx_markers(rv_dir, head):\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
    "        if False:\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
)])
_, hm10, st10, rec10, wt10, b10, _, h2_10, gh10, rv10, _ = mk_delta_fixture("txm")
(rv10 / f"{h2_10}.revoked.json").write_text("{}", encoding="utf-8")
assert run_gate(gate_path, hm10, st10, rec10, wt10, b10, h2_10, gh10).returncode != 0
rm10 = run_gate(m10, hm10, st10, rec10, wt10, b10, h2_10, gh10)
assert rm10.returncode == 0, (rm10.returncode, rm10.stdout, rm10.stderr)

# 11. RC-B1-fault-all-candidates-valid
cust_src_b1 = (root / "bin/fm_readiness_custody.py").read_text(encoding="utf-8")
old_m11 = "        cand_prs.add(cand_pr.rstrip(\"/\"))\n    if len(cand_prs) > 1:"
assert cust_src_b1.count(old_m11) == 1
cust_m11 = cdir / "cust_mut_all_cands.py"
cust_m11.write_text(
    cust_src_b1.replace(old_m11, "        cand_prs.add(cand_pr.rstrip(\"/\"))\n        break\n    if len(cand_prs) > 1:", 1),
    encoding="utf-8",
)
m11 = write_gate_mutant("all_cands", [(
    "CUSTODY_PATH = None",
    f"CUSTODY_PATH = Path({str(cust_m11)!r})",
)])
_, hm11, st11, rec11, wt11, b11, h1_11, h2_11, gh11, rv11, _ = mk_delta_fixture("allc")
vdoc11 = json.loads((rv11 / f"{h1_11}.json").read_text())
shutil.rmtree(rv11); rv11.mkdir()
(rv11 / f"{'0'*40}.json").write_text(json.dumps({**vdoc11, "head_sha": "0" * 40}), encoding="utf-8")
(rv11 / f"{'f'*40}.json").write_text("{corrupt", encoding="utf-8")
assert run_gate(gate_path, hm11, st11, rec11, wt11, b11, h2_11, gh11).returncode != 0
rm11 = run_gate(m11, hm11, st11, rec11, wt11, b11, h2_11, gh11)
assert rm11.returncode == 0, (rm11.returncode, rm11.stdout, rm11.stderr)

# 12. RC-B1-fault-valid-prior-snapshot (Note 2: BOTH bogus.json-only and empty rv_dir unmasked!)
m12 = write_gate_mutant("valid_prior", [(
    "        if not cand_prs:\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
    "        if False:\n            return [f\"missing frozen readiness snapshot {snap_path}\"]",
)])
_, hm12, st12, rec12, wt12, b12, _, h2_12, gh12, rv12, _ = mk_delta_fixture("vprior")
shutil.rmtree(rv12); rv12.mkdir()
assert run_gate(gate_path, hm12, st12, rec12, wt12, b12, h2_12, gh12).returncode != 0
rm12a = run_gate(m12, hm12, st12, rec12, wt12, b12, h2_12, gh12)
assert rm12a.returncode == 0, (rm12a.returncode, rm12a.stdout, rm12a.stderr)  # empty rv_dir unmasked!
(rv12 / "bogus.json").write_text("{}", encoding="utf-8")
assert run_gate(gate_path, hm12, st12, rec12, wt12, b12, h2_12, gh12).returncode != 0
rm12b = run_gate(m12, hm12, st12, rec12, wt12, b12, h2_12, gh12)
assert rm12b.returncode == 0, (rm12b.returncode, rm12b.stdout, rm12b.stderr)  # bogus.json-only unmasked (Note 2)!
PY

  pass "B1 delta pre-push short-circuit, omitted-pr C2(b)/D12, merge hold, Note 1/2/4/5 checks, and 12 fault controls hold"
}

readiness_delta_freeze_cases=(test_B1_delta_push_and_omitted_pr_custody)
fm_test_run_cases "${readiness_delta_freeze_cases[@]}" -- "$@"
