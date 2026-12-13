#!/usr/bin/env bash
# Same-head INCOMPLETE/fail snapshot retirement, rollback, R3 & multi-reader
# preservation, L2 lock continuity, stale .run cleanup, lock-first read_status,
# and 13 single-fault sensitivity controls for bin/fm-pr-auto-review.py and
# bin/fm_readiness_custody.py.
# Shared fixtures: tests/fm-pr-merge-helpers.sh.
# shellcheck disable=SC2034

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

AUTO_URL=https://github.com/example/repo/pull/9
AUTO_TERRA=openai-codex/gpt-6.1-terra
AUTO_SONNET='claude-sonnet-5-5[1m]'
AUTO_DEEPSEEK=deepseek/deepseek-v4-flash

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
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$base","head_sha":"$head","plan_sha256":"$plan_sha","config_sha256":"$cfg_sha","harm_record":"design.md:2","author_models":["$author"],"late_plan":false,"late_reason":"","pre_code_probe":{"command":"true","observed":"READINESS_SECRET_SENTINEL"},"criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"bash t.sh","observed":"ok - passed","result":"pass"}],"decision_point_faults":[{"decision_id":"D1","location":"changed.txt::change","branch":"Fixture guard token","fault_kind":"malformed","test_command":"bash t.sh","observed":"refused malformed input","result":"pass","control_command":"bash t-ctrl.sh","control_observed":"failed on bypass"}]}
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
{"schema":"fm-pre-code-seal.v1","task_id":"task-x1","seal_kind":"pre-code","base_sha_at_seal":"$base","head_commits_at_seal":0,"pre_code_clean_worktree":true,"sealed_epoch":1600000600,"case_plan_sha256":"$plan_sha","eval_plan_sha256":"","design_sha256":"$design_sha","pre_code_check_sha256":"$pre_sha","round":1,"pre_code_verdict":"PASS","authenticated_served_models":["$reviewer"],"session_receipt_path":"$sess_file","session_receipt_sha256":"$sess_sha"}
JSON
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
import contextlib, fcntl, hashlib, importlib.util, json, os, pathlib, shutil, subprocess, sys

@contextlib.contextmanager
def hold_flock(lock_path):
    ar, aw = os.pipe(); rr, rw = os.pipe()
    p = subprocess.Popen(
        [sys.executable, '-c',
         'import fcntl, os, sys; f=open(sys.argv[1],"a+"); fcntl.flock(f,fcntl.LOCK_EX); '
         'os.write(int(sys.argv[2]), b"OK"); os.close(int(sys.argv[2])); os.read(int(sys.argv[3]), 1)',
         str(lock_path), str(aw), str(rr)], pass_fds=(aw, rr))
    os.close(aw); os.close(rr); assert os.read(ar, 2) == b'OK'; os.close(ar)
    try:
        yield p
    finally:
        os.close(rw); assert p.wait() == 0

def rec_pass(root_dir, url, head_sha, rep_path, ch):
    rep_path.write_text(f'VERDICT: PASS head={head_sha}\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - ok\nVERDICT: PASS\n', encoding='utf-8')
    subprocess.run([sys.executable, str(root_dir / 'bin/fm-review-record.py'), 'review', '--pr', url, '--head', head_sha, '--verdict', 'PASS', '--reader-model', sonnet, '--author-groups', json.dumps({'ship': ['gpt-5.1-codex']}), '--covered-groups', json.dumps(['ship']), '--report', str(rep_path), '--loosens-deny-allow-list', 'no', '--widens-guard', 'no', '--customer-data-billing-spend', 'no', '--dod-grades-verified', '--skill-receipt-sha256', ch * 64], check=True, capture_output=True)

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
        f"    if 'branches/main' in ' '.join(sys.argv) and 'rules/branches/' not in ' '.join(sys.argv):\n"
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
    with hold_flock(h2o.root / "task-b2.readiness.lock"):
        err_r3 = ar_orig.request_read(
            h2o, "task-b2", url, h1_2, b2, s2o, m2o, v2o, p2o, sonnet, ["ship"],
            prior_fail={"head": "0" * 40, "report": str(d2 / "pfail.md")},
        )
        assert err_r3 is None, f"R3 closure must bypass retirement & lock: {err_r3}"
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
    with hold_flock(h3o.root / "task-b2.readiness.lock"):
        r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h3o, "task-b2", url, h1_3, s3o, refresh_fn=None)
        assert r_err and "readiness lock busy" in r_err and sp3.exists() and pk3.exists(), r_err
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
    with hold_flock(sib_dir / "lock"):
        r_err, _ = ar_orig._retire_uncommitted_head_snapshot_before_new_read(h3o, "task-b2", url, h1_3, s3o, refresh_fn=None)
        assert r_err and "another reader holds" in r_err and sp3.exists() and pk3.exists(), r_err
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
    rec_pass(root, url, h1_4, d4 / "pass4.md", "3")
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
    with hold_flock(h_o.root / "task-b2.readiness.lock"):
        err_m2 = ar_m2.request_read(ar_m2.Home(), "task-b2", url, h1_m2, b_m2, s_o, m_o, v_o, p_o, sonnet, ["ship"], prior_fail={"head": "0" * 40, "report": str(dm2 / "pf.md")})
        assert err_m2 and "readiness lock busy" in err_m2, err_m2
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
    with hold_flock(ho.root / "task-b2.readiness.lock"):
        err_m3, _ = ar_m3._retire_uncommitted_head_snapshot_before_new_read(ar_m3.Home(), "task-b2", url, h1_m3, so, refresh_fn=None)
        assert err_m3 is None and not sp_m3.exists(), (err_m3, sp_m3.exists())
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
    with hold_flock(sib5 / "lock"):
        err_m5, _ = ar_m5._retire_uncommitted_head_snapshot_before_new_read(ar_m5.Home(), "task-b2", url, h1_m5, so, refresh_fn=None)
        assert err_m5 is None and not sp_m5.exists()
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
    rec_pass(root, url, h1_m8, dm8 / "p8.md", "4")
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
with hold_flock(run13_d / "lock"):
    att13 = {"dir": str(run13_d.parent / f"{h1_m13[:12]}-{ar_orig.slug(sonnet)}")}
    assert ar_orig.read_status(att13) == "running"
    assert ar_m13.read_status(att13) == "done"
PY
  pass "B2 same-head INCOMPLETE/fail retry, R3 & multi-reader preserve, rollback, L2 concurrency, stale cleanup, and 13 fault controls hold"
}

readiness_closure_test_cases=(test_same_head_retire_and_stale_run_custody)
fm_test_run_cases "${readiness_closure_test_cases[@]}" -- "$@"
