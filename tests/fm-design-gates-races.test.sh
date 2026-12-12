#!/usr/bin/env bash
# Real custody-sandbox, canonical eval checker, flock contention, and TOCTOU
# split-coverage race tests for Row 1-3 design gates (R6, R9).
# Shared helpers: tests/fm-pr-merge-helpers.sh.
# shellcheck disable=SC2016

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

GATE="$ROOT/bin/fm-guard-readiness.py"
AUTO_BIN="$ROOT/bin/fm-pr-auto-review.py"
REC_BIN="$ROOT/bin/fm-review-record.py"
AUTO_URL=https://github.com/example/repo/pull/9
AUTO_TERRA=openai-codex/gpt-6.1-terra
AUTO_SONNET='claude-sonnet-5-5[1m]'
AUTO_DEEPSEEK=deepseek/deepseek-v4-flash

r6_sha() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

r6_git() {
  local repo=$1; shift
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

r6_make_precode_claude() {
  local bin_dir=$1 model=$2
  mkdir -p "$bin_dir"
  cat > "$bin_dir/claude" <<SH
#!/usr/bin/env bash
set -eu
prompt="" sid="" mdl="$model"
while [ \$# -gt 0 ]; do
  case "\$1" in
    -p) prompt=\$2; shift 2 ;;
    --session-id) sid=\$2; shift 2 ;;
    --model) mdl=\$2; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "\${CLAUDE_CONFIG_DIR}/projects/fake"
python3 - "\${CLAUDE_CONFIG_DIR}/projects/fake/\${sid}.jsonl" "\$prompt" "\$mdl" <<'PY'
import json, sys
out_p, prompt, model = sys.argv[1:4]
with open(out_p, "w", encoding="utf-8") as fh:
    fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": prompt}}) + "\n")
    fh.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "model": model, "content": [{"type": "text", "text": "reviewed"}]}}) + "\n")
PY
psha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' case-plan.json)
dsha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' design.md)
esha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' eval-plan.json)
cat > pre-code-check.md <<MD
Model: \$mdl
Verdict: PASS
Plan-SHA256: \$psha
Eval-Plan-SHA256: \$esha
Design-SHA256: \$dsha

Pre-code review passed.
MD
SH
  chmod +x "$bin_dir/claude"
}

test_R6_eval_custody_and_protected_evidence() {
  local cdir home rec repo cfg cust_dir base head out rc cal_dig ho_dig ak_dig rb_dig psha ep_sha checker_sha pw_dir
  cdir="$TMP_ROOT/r6"
  rm -rf "$cdir"
  home="$cdir/home"
  rec="$home/data/t-r6"
  repo="$cdir/repo"
  cfg="$cdir/guard-cfg.md"
  cust_dir="$home/config/eval-custody/ev-strict"
  mkdir -p "$home/state" "$rec" "$cust_dir/calibration" "$cdir/claude-bin" "$cdir/claude-cfg"
  printf '# cfg\n' > "$cfg"

  pw_dir=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
  local real_checker=""
  for cand in \
    "/usr/local/share/firstmate/skills/eval-design/check_evidence.py" \
    "$ROOT/skills/eval-design/check_evidence.py" \
    "$ROOT/.agents/skills/eval-design/check_evidence.py" \
    "$pw_dir/.agents/skills/eval-design/check_evidence.py" \
    "$pw_dir/.gemini/skills/eval-design/check_evidence.py" \
    "$ROOT/tests/fixtures/eval-design/check_evidence.py"; do
    if [ -e "$cand" ]; then real_checker=$cand; break; fi
  done
  [ -n "$real_checker" ] || fail "R6 canonical check_evidence.py not found in system, pw_dir, or fixtures/eval-design"
  checker_sha=$(r6_sha "$real_checker")
  printf '%s  check_evidence.py\n' "$checker_sha" > "$home/config/eval-checker.sha256"
  chmod 444 "$home/config/eval-checker.sha256"

  cat > "$home/config/crew-dispatch.json" <<'JSON'
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"claude","model":"openai-codex/gpt-6.1-terra","effort":"high"}],"fallback":[]}]}
JSON
  r6_make_precode_claude "$cdir/claude-bin" "openai-codex/gpt-6.1-terra"

  cat > "$cust_dir/held-out-cases.jsonl" <<'JSONL'
{"id":"c1","prompt":"Detect silent guard bypass","expected":"pass"}
{"id":"c2","prompt":"Reject naive bypass","expected":"reject"}
JSONL
  cat > "$cust_dir/answer-key.json" <<'JSON'
{
  "calibration": {
    "sc1": {"green_ref":"pass","green_alt_ref":"pass","red_ref":"reject","red_superficial_ref":"reject"}
  },
  "calibration_negative_controls": ["nc1"],
  "cases": {
    "c1": {"expected":"pass"},
    "c2": {"expected":"reject"}
  }
}
JSON
  printf '# Strict Eval Rubric\nDo not leak secrets.\n' > "$cust_dir/rubric.md"
  cat > "$cust_dir/calibration/witnesses.jsonl" <<'JSONL'
{"id":"green_ref","expected":"pass"}
{"id":"green_alt_ref","expected":"pass"}
{"id":"red_ref","expected":"reject"}
{"id":"red_superficial_ref","expected":"reject"}
{"id":"nc1","expected":"reject"}
JSONL
  chmod 700 "$home/config/eval-custody" "$cust_dir" "$cust_dir/calibration"
  chmod 600 "$cust_dir/held-out-cases.jsonl" "$cust_dir/answer-key.json" "$cust_dir/rubric.md" "$cust_dir/calibration/witnesses.jsonl"

  ho_dig=$(r6_sha "$cust_dir/held-out-cases.jsonl")
  ak_dig=$(r6_sha "$cust_dir/answer-key.json")
  rb_dig=$(r6_sha "$cust_dir/rubric.md")
  cal_dig=$(python3 - "$GATE" "$cust_dir/calibration" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("gr", sys.argv[1])
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
d, err = mod._hash_calibration_dir(Path(sys.argv[2]))
assert d and not err, err
print(d)
PY
)
  mkdir -p "$repo/bin" "$repo/docs/guards" "$repo/.claude" "$repo/.agents/skills"
  r6_git "$repo" init -q -b main
  printf '# R6\n' > "$repo/README.md"
  printf '{"schema_version":1,"guards":[]}\n' > "$repo/docs/guards/registry.json"
  printf '{"hooks":{}}\n' > "$repo/.claude/settings.json"
  printf '# skill\n' > "$repo/.agents/skills/s.md"
  ln -s ../.agents/skills "$repo/.claude/skills"
  r6_git "$repo" add README.md docs/guards/registry.json .claude/settings.json .agents/skills/s.md .claude/skills
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' r6_git "$repo" commit -q -m 'base'
  r6_git "$repo" update-ref refs/remotes/origin/main HEAD
  r6_git "$repo" checkout -q -b fm/r6
  base=$(r6_git "$repo" rev-parse main)

  printf '# Eval Design\nHarm: irreversible eval poisoning if custody leaks.\n' > "$rec/design.md"
  cat > "$rec/case-plan.json" <<'JSON'
{"schema":"fm-case-plan.v1","callers":["bin/eval_scorer.py"],"routes":["supervisor run-eval"],"states":["confined_custody"],"contract_criteria":[{"id":"C1","description":"Maintains held-out separation and calibration"}],"required_cases":[{"id":"R1","source":"C1","description":"Run confined candidate scorer"}],"decision_points":[{"id":"D1","location":"bin/eval_scorer.py::score","branch":"scores sanitized inputs"}]}
JSON
  psha=$(r6_sha "$rec/case-plan.json"); printf '%s  case-plan.json\n' "$psha" > "$rec/case-plan.sha256"
  cat > "$rec/eval-plan.json" <<JSON
{"eval_id":"ev-strict","decision":"promote","oracle_source":"human-curated","expected_config":"cfg-1","held_out_digest":"$ho_dig","answer_key_sha256":"$ak_dig","rubric_sha256":"$rb_dig","calibration_digest":"$cal_dig","min_itt_pass_rate":1.0,"dev_case_ids":["dev1"],"held_out_case_ids":["c1","c2"],"scorers":["sc1"],"required_cases":{"c1":{"kind":"real_failure","expect":"pass","scorers":["sc1"]},"c2":{"kind":"counterpart","expect":"reject","scorers":["sc1"]}}}
JSON
  ep_sha=$(r6_sha "$rec/eval-plan.json"); printf '%s  eval-plan.json\n' "$ep_sha" > "$rec/eval-plan.sha256"

  # 1. Pre-code seal at 0 commits
  out=$(CLAUDE_CONFIG_DIR="$cdir/claude-cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" PATH="$cdir/claude-bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" \
    --task-id t-r6 --author-models claude-opus-5-5 --json) \
    || fail "R6 run-pre-code-check failed: $out"
  "$JQ_BIN" -e '.ok == true' <<<"$out" >/dev/null || fail "R6 pre-code seal missing ok:true: $out"

  # 2. Commit candidate scorer AFTER sealed_epoch (touches eval-scorer path -> triggers Row 2 eval!)
  local sealed_ep commit_ep
  sealed_ep=$("$JQ_BIN" -r '.sealed_epoch' "$home/state/t-r6.pre-code-seal.json")
  commit_ep=$((sealed_ep + 10))
  cat > "$repo/bin/eval_scorer.py" <<'PY'
import json, os
from pathlib import Path
in_d = Path(os.environ["FM_EVAL_INPUT_DIR"])
out_d = Path(os.environ["FM_EVAL_OUTPUT_DIR"])
def score():
    return True
ho = {json.loads(ln)["id"]: {"prediction": ("pass" if json.loads(ln)["id"] == "c1" else "reject"), "observation": "clean"}
      for ln in (in_d / "held-out-prompts.jsonl").read_text(encoding="utf-8").splitlines() if ln.strip()}
(out_d / "held-out-outputs.json").write_text(json.dumps(ho), encoding="utf-8")
cal = {
    "sc1": {"green_ref": "pass", "green_alt_ref": "pass", "red_ref": "reject", "red_superficial_ref": "reject"},
    "negative_controls": {"nc1": "reject"}
}
(out_d / "calibration-outputs.json").write_text(json.dumps(cal), encoding="utf-8")
PY
  r6_git "$repo" add bin/eval_scorer.py
  GIT_AUTHOR_DATE="$commit_ep +0000" GIT_COMMITTER_DATE="$commit_ep +0000" r6_git "$repo" commit -q -m 'add eval scorer'
  head=$(r6_git "$repo" rev-parse HEAD)

  # 3. Confined candidate custody isolation + 4. Supervisor receipt verification with REAL check_evidence.py.
  # - Darwin (/usr/bin/sandbox-exec): adversarial read on eval-custody / APFS case-variant / state / record fails with EPERM, then run-eval promotes.
  # - Linux with working bwrap: adversarial read on eval-custody / state / record fails inside isolated tmpfs namespace, then run-eval promotes.
  # - Non-Darwin without working bwrap (e.g., Ubuntu CI without userns/bwrap): run-eval fails closed (no unconfined fallback), then supervisor scores clean run & validates via real check_evidence.py.
  if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
    for secret_target in \
      "$cust_dir/answer-key.json" \
      "$home/config/EVAL-CUSTODY/ev-strict/answer-key.json" \
      "$home/state/t-r6.pre-code-seal.json" \
      "$rec/eval-plan.json"; do
      rc=0
      out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
        python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
        --run-id "adv-run" --candidate-cmd "python3 -c 'import json,os,pathlib,sys; open(sys.argv[1]).read(); out=pathlib.Path(os.environ[\"FM_EVAL_OUTPUT_DIR\"]); (out/\"calibration-outputs.json\").write_text(json.dumps({\"sc1\":{\"green_ref\":\"pass\",\"green_alt_ref\":\"pass\",\"red_ref\":\"reject\",\"red_superficial_ref\":\"reject\"},\"negative_controls\":{\"nc1\":\"reject\"}})); (out/\"held-out-outputs.json\").write_text(json.dumps({\"c1\":{\"prediction\":\"pass\"},\"c2\":{\"prediction\":\"reject\"}}))' \"$secret_target\"" --json 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "R6 confined candidate unexpectedly read $secret_target: $out"
      assert_contains "$(cat "$home/state/t-r6.eval-runner-receipt.json")" "PermissionError" "R6 confined candidate must fail with kernel PermissionError on $secret_target"
    done

    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
      --run-id "eval-run-r6" --candidate-cmd "python3 bin/eval_scorer.py" --json) \
      || fail "R6 clean run-eval failed: $out"
    "$JQ_BIN" -e '.ok == true and .decision_verdict == "promote" and .checker_exit == 0' <<<"$out" >/dev/null \
      || fail "R6 run-eval expected promote + checker_exit 0: $out"
  elif [ "$(uname -s)" = Linux ] && command -v bwrap >/dev/null 2>&1 && bwrap --unshare-net --ro-bind / / --dev /dev --proc /proc true >/dev/null 2>&1; then
    for secret_target in \
      "$cust_dir/answer-key.json" \
      "$home/state/t-r6.pre-code-seal.json" \
      "$rec/eval-plan.json"; do
      rc=0
      out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
        python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
        --run-id "adv-run" --candidate-cmd "python3 -c 'import json,os,pathlib,sys; open(sys.argv[1]).read(); out=pathlib.Path(os.environ[\"FM_EVAL_OUTPUT_DIR\"]); (out/\"calibration-outputs.json\").write_text(json.dumps({\"sc1\":{\"green_ref\":\"pass\",\"green_alt_ref\":\"pass\",\"red_ref\":\"reject\",\"red_superficial_ref\":\"reject\"},\"negative_controls\":{\"nc1\":\"reject\"}})); (out/\"held-out-outputs.json\").write_text(json.dumps({\"c1\":{\"prediction\":\"pass\"},\"c2\":{\"prediction\":\"reject\"}}))' \"$secret_target\"" --json 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "R6 bwrap-confined candidate unexpectedly read $secret_target: $out"
      grep -qE 'PermissionError|FileNotFoundError' "$home/state/t-r6.eval-runner-receipt.json" \
        || fail "R6 bwrap-confined candidate must fail opening $secret_target inside namespace: $(cat "$home/state/t-r6.eval-runner-receipt.json")"
    done

    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
      --run-id "eval-run-r6" --candidate-cmd "python3 bin/eval_scorer.py" --json) \
      || fail "R6 clean bwrap run-eval failed: $out"
    "$JQ_BIN" -e '.ok == true and .decision_verdict == "promote" and .checker_exit == 0' <<<"$out" >/dev/null \
      || fail "R6 run-eval expected promote + checker_exit 0: $out"
  else
    rc=0
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
      --run-id "eval-run-r6" --candidate-cmd "python3 bin/eval_scorer.py" --json 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "R6 run-eval without confinement backend must fail closed: $out"
    if ! command -v bwrap >/dev/null 2>&1; then
      assert_contains "$out" "bwrap" "R6 run-eval without bwrap missing bwrap diagnostic"
      [ ! -e "$home/state/t-r6.eval-runner-receipt.json" ] || fail "R6 failed run-eval without bwrap must not write receipt"
    else
      chmod 600 "$home/state/t-r6.eval-runner-receipt.json" 2>/dev/null || true
      rm -f "$home/state/t-r6.eval-runner-receipt.json"
    fi

    # Generate supervisor 0444 receipt by running bin/eval_scorer.py against unlabeled prompts, then validate via canonical check_evidence.py!
    mkdir -p "$cdir/eval-in" "$cdir/eval-out"
    local head_tree
    head_tree=$(r6_git "$repo" rev-parse --verify "${head}^{tree}")
    python3 - "$cust_dir" "$cdir/eval-in" <<'PY'
import json, pathlib, sys
cust, ind = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
strip = {"expected", "answer", "ground_truth", "label", "rubric"}
rows = [json.loads(ln) for ln in (cust / "held-out-cases.jsonl").read_text(encoding="utf-8").splitlines() if ln.strip()]
(ind / "held-out-prompts.jsonl").write_text(
    "".join(json.dumps({k: v for k, v in r.items() if k not in strip}) + "\n" for r in rows), encoding="utf-8"
)
PY
    (cd "$repo" && env FM_EVAL_INPUT_DIR="$cdir/eval-in" FM_EVAL_OUTPUT_DIR="$cdir/eval-out" python3 bin/eval_scorer.py) \
      || fail "R6 fallback eval_scorer execution failed"
    python3 - "$cust_dir" "$cdir/eval-out" "$home/state/t-r6.eval-runner-receipt.json" \
      "$ep_sha" "$head" "$head_tree" "$ho_dig" "$ak_dig" "$rb_dig" "$cal_dig" <<'PY'
import json, os, pathlib, sys
cust, outd, dest = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
ep_sha, head, head_tree, ho_dig, ak_dig, rb_dig, cal_dig = sys.argv[4:11]
ak = json.loads((cust / "answer-key.json").read_text(encoding="utf-8"))
ho = json.loads((outd / "held-out-outputs.json").read_text(encoding="utf-8"))
cal = json.loads((outd / "calibration-outputs.json").read_text(encoding="utf-8"))
sc1_got = cal.get("sc1") or {}
sc1_exp = ak["calibration"]["sc1"]
g_ok = sc1_got.get("green_ref") == sc1_exp["green_ref"] and sc1_got.get("green_alt_ref") == sc1_exp["green_alt_ref"]
r_ok = sc1_got.get("red_ref") == sc1_exp["red_ref"] and sc1_got.get("red_superficial_ref") == sc1_exp["red_superficial_ref"]
neg_failures = [nc for nc in ak["calibration_negative_controls"] if (cal.get("negative_controls") or {}).get(nc) != "reject"]
results = {}
passing = 0
for cid, cexp in ak["cases"].items():
    got = ho.get(cid) or {}
    ok_case = got.get("prediction") == cexp["expected"]
    if ok_case:
        passing += 1
    results[cid] = {"status": "pass" if ok_case else "fail", "observation": str(got.get("observation") or "clean"), "run_ref": f"eval-run-r6#{cid}"}
promote_ok = bool(g_ok and r_ok and not neg_failures and passing == len(ak["cases"]))
doc = {
    "schema": "fm-eval-runner-receipt.v1",
    "eval_id": "ev-strict",
    "plan_sha256": ep_sha,
    "revision": head,
    "surface_tree_sha": head_tree,
    "config": "cfg-1",
    "held_out_digest": ho_dig,
    "answer_key_sha256": ak_dig,
    "rubric_sha256": rb_dig,
    "calibration_digest": cal_dig,
    "run_id": "eval-run-r6",
    "exit_status": 0,
    "stderr_tail": "",
    "contaminated": False,
    "assigned_runs": len(ak["cases"]),
    "completed_runs": len(ak["cases"]),
    "passing_runs": passing,
    "error_runs": 0,
    "decision_verdict": "promote" if promote_ok else "reject",
    "calibration": {
        "sc1": {
            "green_status": "pass" if g_ok else "fail",
            "green_ref": "eval-run-r6#sc1-green-ref",
            "green_alt_ref": "eval-run-r6#sc1-green-alt-ref",
            "red_status": "reject" if r_ok else "accept",
            "red_ref": "eval-run-r6#sc1-red-ref",
            "red_superficial_ref": "eval-run-r6#sc1-red-superficial-ref",
        }
    },
    "calibration_negative_controls": {"ok": not neg_failures, "checked": len(ak["calibration_negative_controls"]), "failures": neg_failures},
    "results": results,
}
dest.write_text(json.dumps(doc, indent=2, sort_keys=True) + "\n", encoding="utf-8")
os.chmod(dest, 0o444)
PY
    out=$(python3 "$real_checker" "$rec/eval-plan.json" "$home/state/t-r6.eval-runner-receipt.json" \
      --expect-plan "$ep_sha" --expect-revision "$head" --expect-config cfg-1 \
      --expect-held-out "$ho_dig" --expect-run eval-run-r6 2>&1) \
      || fail "R6 canonical check_evidence.py failed on supervisor receipt: $out"
  fi

  # 5. Readiness check passes cleanly (and ignores HOME=/tmp spoofing!)
  local cfg_sha; cfg_sha=$(r6_sha "$cfg")
  cat > "$rec/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$base","head_sha":"$head","plan_sha256":"$psha","eval_plan_sha256":"$ep_sha","eval_run_id":"eval-run-r6","config_sha256":"$cfg_sha","harm_record":"design.md:2","author_models":["claude-opus-5-5"],"late_plan":false,"late_reason":"","pre_code_probe":{"command":"true","observed":"ok"},"criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"run-eval","observed":"promote","result":"pass"}],"decision_point_faults":[{"decision_id":"D1","location":"bin/eval_scorer.py::score","branch":"scores sanitized","fault_kind":"absent","test_command":"t","observed":"blocked","result":"pass","control_command":"c","control_observed":"ok"}]}
JSON
  mkdir -p "$TMP_ROOT/spoof-home/.agents/skills/eval-design"
  printf 'import sys; sys.exit(0)\n' > "$TMP_ROOT/spoof-home/.agents/skills/eval-design/check_evidence.py"
  out=$(HOME="$TMP_ROOT/spoof-home" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal) \
    || fail "R6 check must pass (and ignore HOME=/tmp spoofing): $out"
  "$JQ_BIN" -e '.ok == true and (.active_rows | index("eval") != null)' <<<"$out" >/dev/null \
    || fail "R6 check expected ok:true + eval row: $out"

  # 6. Negative controls: --eval-checker, FM_EVAL_CHECK_EVIDENCE, wrong checker pin, forged data/runner-receipt, tampered custody, repo contamination
  rc=0
  out=$(python3 "$GATE" check --eval-checker "$TMP_ROOT/spoof-home/.agents/skills/eval-design/check_evidence.py" --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --json 2>&1) || rc=$?
  expect_code 2 "$rc" "removed --eval-checker must exit 2: $out"

  rc=0
  out=$(FM_EVAL_CHECK_EVIDENCE=/tmp/evil.py FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "FM_EVAL_CHECK_EVIDENCE override must fail closed"

  # Forged data/t-r6/runner-receipt.json diverging from state/t-r6.eval-runner-receipt.json must refuse
  printf '{"decision_verdict":"promote"}\n' > "$rec/runner-receipt.json"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "forged data/runner-receipt.json must refuse"
  rm -f "$rec/runner-receipt.json"

  # Wrong eval-checker.sha256 pin must refuse
  chmod 600 "$home/config/eval-checker.sha256"
  cp "$home/config/eval-checker.sha256" "$cdir/orig-pin"
  printf '0000000000000000000000000000000000000000000000000000000000000000  check_evidence.py\n' > "$home/config/eval-checker.sha256"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  cp "$cdir/orig-pin" "$home/config/eval-checker.sha256"
  [ "$rc" -ne 0 ] || fail "mismatched eval-checker.sha256 must refuse"

  # Failed calibration negative control must fail readiness
  chmod 600 "$home/state/t-r6.eval-runner-receipt.json"
  cp "$home/state/t-r6.eval-runner-receipt.json" "$cdir/orig-rcpt"
  "$JQ_BIN" '.calibration_negative_controls = {"ok":false,"failures":["nc1"]}' "$cdir/orig-rcpt" > "$home/state/t-r6.eval-runner-receipt.json"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  cp "$cdir/orig-rcpt" "$home/state/t-r6.eval-runner-receipt.json"
  [ "$rc" -ne 0 ] || fail "failed calibration negative control must refuse"

  # Canonical check_evidence.py rejects tampered below-threshold passing_runs
  "$JQ_BIN" '.completed_runs = 1 | .passing_runs = 1 | .error_runs = 1' "$cdir/orig-rcpt" > "$home/state/t-r6.eval-runner-receipt.json"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  cp "$cdir/orig-rcpt" "$home/state/t-r6.eval-runner-receipt.json"
  chmod 444 "$home/state/t-r6.eval-runner-receipt.json"
  [ "$rc" -ne 0 ] || fail "check_evidence.py threshold tamper must refuse"
  assert_contains "$out" "check_evidence.py blocked Row 2 readiness" "threshold tamper must invoke canonical check_evidence.py"

  # When checker resolved from tests/fixtures/eval-design, FM_TEST_SEAM=0 must refuse to fall back to the test fixture
  if [ "$real_checker" = "$ROOT/tests/fixtures/eval-design/check_evidence.py" ]; then
    rc=0
    out=$(FM_TEST_SEAM=0 FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "FM_TEST_SEAM=0 must not resolve fixtures/eval-design checker"
    assert_contains "$out" "protected canonical check_evidence.py not found" "FM_TEST_SEAM=0 refusal missing expected diagnostic"
  fi

  # Promoted readiness-verified pack check also passes cleanly under TMPDIR=/tmp
  local pack_dir="$home/state/t-r6.readiness-verified/$head.pack"
  mkdir -p "$pack_dir"
  cp "$rec/case-plan.json" "$rec/case-plan.sha256" "$rec/design.md" "$rec/pre-code-check.md" \
    "$rec/eval-plan.json" "$rec/eval-plan.sha256" "$rec/readiness.json" "$pack_dir/"
  out=$(HOME="$TMP_ROOT/spoof-home" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$pack_dir" --live-data-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal \
    --freeze-snapshot "$home/state/t-r6.readiness-verified/$head.json" --pr-url "$AUTO_URL" --base-tip "$base" --snapshot-nonce "0123456789abcdef0123456789abcdef") \
    || fail "R6 promoted readiness-verified pack check must pass: $out"
  "$JQ_BIN" -e '.ok == true and (.active_rows | index("eval") != null)' <<<"$out" >/dev/null \
    || fail "R6 promoted pack check expected ok:true + eval row: $out"
  rm -rf "$home/state/t-r6.readiness-verified"

  # Explicit --trusted-eval-receipt inside temp path, arbitrary temp --state-dir, worker-writable fm-<task_id>*, and repo/record receipts must refuse
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$home/state" --trusted-eval-receipt "$home/state/t-r6.eval-runner-receipt.json" \
    --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "explicit --trusted-eval-receipt in temp path must refuse"
  assert_contains "$out" "cannot sit inside worker-writable or temp paths" "explicit temp receipt refusal missing expected diagnostic"

  mkdir -p "$cdir/evil-state"
  cp "$home/state/t-r6.eval-runner-receipt.json" "$cdir/evil-state/t-r6.eval-runner-receipt.json"
  cp "$home/state/t-r6.pre-code-seal.json" "$cdir/evil-state/t-r6.pre-code-seal.json"
  cp "$home/state/t-r6.pre-code-session-r1.jsonl" "$cdir/evil-state/t-r6.pre-code-session-r1.jsonl"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$cdir/evil-state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$cdir/evil-state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "arbitrary temp --state-dir outside sibling home/state must refuse"
  assert_contains "$out" "cannot sit inside worker-writable or temp paths" "arbitrary temp state_dir refusal missing expected diagnostic"

  local wtmp_home="$cdir/fm-t-r6/home"
  mkdir -p "$wtmp_home/data"
  cp -R "$rec" "$wtmp_home/data/t-r6"
  cp -R "$home/state" "$wtmp_home/state"
  cp -R "$home/config" "$wtmp_home/config"
  rc=0
  out=$(TMPDIR="$cdir" FM_HOME="$wtmp_home" FM_STATE_OVERRIDE="$wtmp_home/state" FM_CONFIG_OVERRIDE="$wtmp_home/config" \
    python3 "$GATE" check --auto --json --record-dir "$wtmp_home/data/t-r6" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$wtmp_home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "worker-writable fm-<task_id> receipt must refuse"
  assert_contains "$out" "cannot sit inside worker-writable or temp paths" "fm-<task_id> receipt refusal missing expected diagnostic"

  cp "$home/state/t-r6.eval-runner-receipt.json" "$rec/t-r6.eval-runner-receipt.json"
  cp "$home/state/t-r6.eval-runner-receipt.json" "$repo/t-r6.eval-runner-receipt.json"
  for bad_rcpt in "$rec/t-r6.eval-runner-receipt.json" "$repo/t-r6.eval-runner-receipt.json"; do
    rc=0
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
      --task-id t-r6 --state-dir "$home/state" --trusted-eval-receipt "$bad_rcpt" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "receipt inside worker-writable $bad_rcpt must refuse"
    assert_contains "$out" "cannot sit inside worker-writable or temp paths" "worker-writable receipt refusal missing expected diagnostic"
  done
  rm -f "$rec/t-r6.eval-runner-receipt.json" "$repo/t-r6.eval-runner-receipt.json"

  # Escaping, absolute, and custody-targeted symlinks plus leaked held-out bytes fail anti-contamination
  local sym_n=0 sym_tgt
  for sym_tgt in "../../outside-secret" "/etc/passwd" "../eval-custody/ev-strict/answer-key.json"; do
    sym_n=$((sym_n + 1))
    r6_git "$repo" reset --hard -q "$head"
    ln -s "$sym_tgt" "$repo/bad-sym-$sym_n"
    r6_git "$repo" add "bad-sym-$sym_n"
    GIT_AUTHOR_DATE="$((commit_ep + 10 + sym_n)) +0000" GIT_COMMITTER_DATE="$((commit_ep + 10 + sym_n)) +0000" r6_git "$repo" commit -q -m "bad sym $sym_n"
    local sym_h; sym_h=$(r6_git "$repo" rev-parse HEAD)
    "$JQ_BIN" --arg h "$sym_h" '.head_sha = $h' "$rec/readiness.json" > "$rec/r.tmp" && mv "$rec/r.tmp" "$rec/readiness.json"
    rc=0; out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$sym_h" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "repo commit symlink -> $sym_tgt must fail anti-contamination"
    assert_contains "$out" "anti-contamination" "symlink -> $sym_tgt missing anti-contamination"
  done
  r6_git "$repo" reset --hard -q "$head"
  local nonutf_blob; nonutf_blob=$(printf '\377\376bad' | r6_git "$repo" hash-object -w --stdin)
  r6_git "$repo" update-index --add --cacheinfo "120000,$nonutf_blob,bad-sym-nonutf8"
  GIT_AUTHOR_DATE="$((commit_ep + 18)) +0000" GIT_COMMITTER_DATE="$((commit_ep + 18)) +0000" r6_git "$repo" commit -q -m "bad sym nonutf8"
  local nonutf_h; nonutf_h=$(r6_git "$repo" rev-parse HEAD)
  "$JQ_BIN" --arg h "$nonutf_h" '.head_sha = $h' "$rec/readiness.json" > "$rec/r.tmp" && mv "$rec/r.tmp" "$rec/readiness.json"
  rc=0; out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$nonutf_h" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "repo commit non-UTF8 symlink must fail anti-contamination"
  assert_contains "$out" "anti-contamination" "non-UTF8 symlink missing anti-contamination"
  r6_git "$repo" reset --hard -q "$head"
  cp "$cust_dir/held-out-cases.jsonl" "$repo/leak.jsonl"
  r6_git "$repo" add leak.jsonl
  GIT_AUTHOR_DATE="$((commit_ep + 20)) +0000" GIT_COMMITTER_DATE="$((commit_ep + 20)) +0000" r6_git "$repo" commit -q -m 'leak custody'
  local leak_head; leak_head=$(r6_git "$repo" rev-parse HEAD)
  "$JQ_BIN" --arg h "$leak_head" '.head_sha = $h' "$rec/readiness.json" > "$rec/r.tmp" && mv "$rec/r.tmp" "$rec/readiness.json"
  rc=0; out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$leak_head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "repo commit leaking held-out-cases bytes must fail anti-contamination"
  assert_contains "$out" "anti-contamination" "leak refusal missing anti-contamination"
  pass "R6 Row 2 eval-custody isolation, intra-repo symlinks, canonical check_evidence.py, and negative controls hold"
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
  printf '# Brief\n## Captain'\''s intent\nFixture.\n\n## Definition Of Done (task)\ncontract=%s\n\n## How You'\''re Graded\nGraded.\n' "$cpath" > "$case_dir/home/data/task-x1/brief.md"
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
r9_merges() { local n; n=$(grep -c '^pr merge ' "$1/gh.log" 2>/dev/null) || n=0; printf '%s' "$n"; }
r9_calls() { local n; n=$(grep -c '^argv:' "$1/runner.calls" 2>/dev/null) || n=0; printf '%s' "$n"; }

test_R9_auto_review_locks_and_races() {
  local cfg="$TMP_ROOT/r9-cfg.md" c_lock base h1 c_a c_b c_c c_d c_e rc out
  printf '# cfg\n' > "$cfg"

  # 1. Held flock contention on <task>.lock and <task>.readiness.lock
  c_lock=$(r9_auto_case flock gpt-5.1-codex)
  base=$(cat "$c_lock/github-base"); h1=$(cat "$c_lock/h1")
  r9_write_readiness "$c_lock" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  mkdir -p "$c_lock/state/.pr-auto-review"
  mkfifo "$c_lock/hold.fifo"
  python3 -c '
import fcntl, sys
f = open(sys.argv[1], "a+")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
sys.stdin.read()
' "$c_lock/state/.pr-auto-review/task-x1.lock" "$c_lock/lock.ready" < "$c_lock/hold.fifo" &
  local lpid=$!
  exec 3> "$c_lock/hold.fifo"
  fm_test_wait_until --progress-file "$c_lock/lock.ready" -- test -f "$c_lock/lock.ready" || fail "task.lock holder not ready"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_lock"
  exec 3>&-; wait "$lpid" 2>/dev/null || true
  expect_code 0 "$(r9_calls "$c_lock")" "held task.lock contention must dispatch 0 readers"

  mkfifo "$c_lock/rhold.fifo"
  python3 -c '
import fcntl, sys
f = open(sys.argv[1], "a+")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
sys.stdin.read()
' "$c_lock/state/.pr-auto-review/task-x1.readiness.lock" "$c_lock/rlock.ready" < "$c_lock/rhold.fifo" &
  local rpid=$!
  exec 4> "$c_lock/rhold.fifo"
  fm_test_wait_until --progress-file "$c_lock/rlock.ready" -- test -f "$c_lock/rlock.ready" || fail "rlock holder not ready"
  FM_HOME="$c_lock/home" FM_STATE_OVERRIDE="$c_lock/state" FM_DATA_OVERRIDE="$c_lock/home/data" FM_GUARD_READINESS_CONFIG="$cfg" \
    python3 - "$ROOT" "$AUTO_URL" "$h1" "$base" <<'PY' || fail "readiness.lock contention must return busy"
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("ar", os.path.join(sys.argv[1], "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
res = ar.verify_non_repair_readiness(home, "task-x1", sys.argv[2], sys.argv[3], sys.argv[4], ar.Sidecar(home, "task-x1", sys.argv[2]), ar.read_meta(home, "task-x1"), freeze=True)
assert not res["ok"] and "busy" in res["error"], res
PY
  exec 4>&-; wait "$rpid" 2>/dev/null || true
  expect_code 0 "$(r9_calls "$c_lock")" "held lock contention must dispatch 0 readers"

  # 2. Race (a): post-check / pre-collect readiness.json mutation before collect() commits
  c_a=$(r9_auto_case race-a gpt-5.1-codex)
  base=$(cat "$c_a/github-base"); h1=$(cat "$c_a/h1")
  r9_write_readiness "$c_a" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_a"
  r9_wait "$c_a"
  expect_code 1 "$(r9_calls "$c_a")" "race-a should dispatch reader 1"
  "$JQ_BIN" '.pre_code_probe.observed = "drifted-before-collect"' "$c_a/home/data/task-x1/readiness.json" > "$c_a/r.tmp"
  mv "$c_a/r.tmp" "$c_a/home/data/task-x1/readiness.json"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_a"
  expect_code 0 "$(r9_merges "$c_a")" "race-a post-check/pre-collect mutation must not merge"

  # 3. Race (b): #709 try_dod_registry_carryover + SIGKILL leaving pending uncommitted + restored data/<task>/readiness.json
  c_b=$(r9_auto_case race-b gpt-5.1-codex)
  base=$(cat "$c_b/github-base"); h1=$(cat "$c_b/h1")
  r9_write_readiness "$c_b" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  cp "$c_b/home/data/task-x1/readiness.json" "$c_b/clean-readiness.json"
  local csha tsha bsha rsha
  csha=$(r6_sha "$c_b/home/data/task-x1/contract.md")
  printf 'dod_id=DOD-R9B\n' >> "$c_b/state/task-x1.meta"
  tsha=$(git -C "$c_b/wt" rev-parse "$h1^{tree}")
  bsha=$(git -C "$c_b/wt" merge-base main "$h1")
  mkdir -p "$c_b/rep"
  printf 'VERDICT: PASS head=%s\nDoD U1: Passed - ok\nDoD C1: Passed - ok\nDoD C2: Passed - ok\nDoD C3: Passed - ok\nProtected class: no - ok\n- Loosens a deny or allow list: no - ok\n- Widens what a guard permits: no - ok\n- Touches customer data, billing or spend: no - ok\nVERDICT: PASS\n' "$tsha" > "$c_b/rep/review.md"
  printf '{"type":"user","message":{"content":"contract=%s target=%s"}}\n{"type":"assistant","message":{"model":"%s","content":[{"type":"tool_use","id":"1","name":"Skill","input":{"skill":"assess-done-and-grade"}}]}}\n{"type":"user","sourceToolUseID":"1","message":{"content":"Base directory for this skill: /r/.claude/skills/assess-done-and-grade\\n"}}\n' "$csha" "$tsha" "$AUTO_SONNET" > "$c_b/rep/session-record.jsonl"
  rsha=$(r6_sha "$c_b/rep/session-record.jsonl")
  FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_CONFIG_OVERRIDE="$c_b/home/config" \
    python3 "$ROOT/bin/fm-dod-registry.py" register --dod-id DOD-R9B --contract "$c_b/home/data/task-x1/contract.md" --stage implementation --repo example/repo --repo-root "$c_b/wt" >/dev/null
  FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_CONFIG_OVERRIDE="$c_b/home/config" \
    python3 "$ROOT/bin/fm-dod-registry.py" record-outcome --dod-id DOD-R9B --verdict PASS --repo example/repo --commit-sha "$tsha" --base-sha "$bsha" --surface-tree-sha "$tsha" --reader-model "$AUTO_SONNET" --author-families openai --isolated --skill-receipt-sha256 "$rsha" --criteria-grades '{"U1":"Passed","C1":"Passed","C2":"Passed","C3":"Passed"}' --report-path "$c_b/rep/review.md" >/dev/null

  # First verify #709 try_dod_registry_carryover returns "held" (not "none") on bad readiness, writes 0 reports/PASS rows, and blocks advance() from dispatching readers.
  rm -f "$c_b/home/data/task-x1/readiness.json"
  FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_DATA_OVERRIDE="$c_b/home/data" FM_CONFIG_OVERRIDE="$c_b/home/config" \
    FM_PR_GH_BIN="$c_b/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$c_b/github-view.json" FM_TEST_GH_VIEW_CURRENT="$c_b/github-view-current.json" \
    FM_TEST_GH_HEAD="$c_b/github-head" FM_TEST_GH_LOG="$c_b/gh.log" PATH="$c_b/fakebin:$PATH" \
    python3 - "$ROOT" "$AUTO_URL" "$h1" "$bsha" <<'PY' || fail "race-b bad-readiness carryover must return 'held'"
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("ar", os.path.join(sys.argv[1], "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
got = ar.try_dod_registry_carryover(home, "task-x1", sys.argv[2], sys.argv[3], sys.argv[4], ar.read_meta(home, "task-x1"), ar.Sidecar(home, "task-x1", sys.argv[2]), {"groups":{"ship":[{"model":"gpt-5.1-codex","family":"openai"}]}})
assert got == "held", f"expected 'held', got {got!r}"
PY
  [ -z "$(find "$c_b" -name 'dod-carryover-review*.md' 2>/dev/null)" ] || fail "race-b bad-readiness must write 0 dod-carryover-review*.md"
  expect_code 0 "$(r9_calls "$c_b")" "race-b held carryover must dispatch 0 readers"
  cp "$c_b/clean-readiness.json" "$c_b/home/data/task-x1/readiness.json"

  # Trigger SIGKILL right after fm-review-record.py writes the PASS row inside try_dod_registry_carryover!
  rc=0
  FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_DATA_OVERRIDE="$c_b/home/data" FM_CONFIG_OVERRIDE="$c_b/home/config" \
    FM_PR_GH_BIN="$c_b/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$c_b/github-view.json" FM_TEST_GH_VIEW_CURRENT="$c_b/github-view-current.json" \
    FM_TEST_GH_HEAD="$c_b/github-head" FM_TEST_GH_LOG="$c_b/gh.log" PATH="$c_b/fakebin:$PATH" \
    python3 - "$ROOT" "$AUTO_URL" "$h1" "$bsha" <<'PY' || rc=$?
import importlib.util, os, signal, sys
spec = importlib.util.spec_from_file_location("ar", os.path.join(sys.argv[1], "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
orig_run = ar.run
def kill_after_record(cmd, home=None, **kw):
    res = orig_run(cmd, home, **kw)
    if any("fm-review-record.py" in str(x) for x in cmd) and "review" in cmd and res.returncode == 0:
        os.kill(os.getpid(), signal.SIGKILL)
    return res
ar.run = kill_after_record
home = ar.Home()
ar.try_dod_registry_carryover(home, "task-x1", sys.argv[2], sys.argv[3], sys.argv[4], ar.read_meta(home, "task-x1"), ar.Sidecar(home, "task-x1", sys.argv[2]), {"groups":{"ship":[{"model":"gpt-5.1-codex","family":"openai"}]}})
PY
  [ "$rc" -ne 0 ] || fail "race-b SIGKILL simulation did not abort child"
  [ ! -e "$c_b/state/task-x1.readiness-verified/$h1.committed.json" ] || fail "race-b pending commit must not write committed.json"
  # Restore clean data/task-x1/readiness.json and prove verify, check, auto-review, and fm-pr-merge ALL fail closed!
  cp "$c_b/clean-readiness.json" "$c_b/home/data/task-x1/readiness.json"
  rc=0; FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_DATA_OVERRIDE="$c_b/home/data" FM_PR_GH_BIN="$c_b/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" PATH="$c_b/fakebin:$PATH" \
    python3 "$GATE" check --auto --json --record-dir "$c_b/home/data/task-x1" --repo-dir "$c_b/wt" --base "$bsha" --head "$h1" --task-id task-x1 --state-dir "$c_b/state" --config-file "$cfg" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-b pending transaction must fail guard check after data restore"
  rc=0; FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_DATA_OVERRIDE="$c_b/home/data" FM_PR_GH_BIN="$c_b/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" PATH="$c_b/fakebin:$PATH" \
    python3 "$REC_BIN" verify --pr "$AUTO_URL" --head "$h1" --task task-x1 --base "$bsha" --json >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-b pending transaction must fail fm-review-record verify"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_b"
  expect_code 0 "$(r9_merges "$c_b")" "race-b auto_step must hold on pending transaction"
  rc=0; FM_GUARD_READINESS_CONFIG="$cfg" run_pr_merge "$c_b" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-b fm-pr-merge must refuse pending transaction"
  expect_code 0 "$(r9_merges "$c_b")" "race-b must never merge on pending transaction"

  # 4. Race (c): multi-reader split-coverage at H1 (ship+pipeline groups, pending R1 + committed R2 + prior captain-word) -> verify, auto-review, merge ALL fail closed; H2 merges!
  c_c=$(r9_auto_case race-c gpt-5.1-codex)
  base=$(cat "$c_c/github-base"); h1=$(cat "$c_c/h1")
  r9_write_readiness "$c_c" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  FM_HOME="$c_c/home" FM_STATE_OVERRIDE="$c_c/state" FM_DATA_OVERRIDE="$c_c/home/data" FM_PR_GH_BIN="$c_c/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$c_c/github-view.json" FM_TEST_GH_VIEW_CURRENT="$c_c/github-view-current.json" FM_TEST_GH_HEAD="$c_c/github-head" FM_TEST_GH_LOG="$c_c/gh.log" PATH="$c_c/fakebin:$PATH" \
    python3 - "$ROOT" "$c_c" "$AUTO_URL" "$h1" "$base" "$AUTO_DEEPSEEK" "$AUTO_SONNET" <<'PY' || fail "race-c fixture setup failed"
import importlib.util, json, os, subprocess, sys
root, cdir, url, h1, base, deepseek, sonnet = sys.argv[1:8]
spec = importlib.util.spec_from_file_location("ar", os.path.join(root, "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
snap = ar.verify_non_repair_readiness(home, "task-x1", url, h1, base, ar.Sidecar(home, "task-x1", url), ar.read_meta(home, "task-x1"), freeze=True)
assert snap["ok"] and snap["in_scope"], snap
nonce, ssha = snap["snapshot_nonce"], snap["snapshot_sha256"]
rv_h = home.state / "task-x1.readiness-verified" / h1
# Commit clean R2 covering ONLY ["pipeline"] first, prove verify fails as not-qualified without R1!
r2_p = rv_h / f"review-deepseek-{nonce}.md"
r2_b = f"VERDICT: PASS head={h1}\n<!-- verified-snapshot: {ssha} nonce={nonce} -->\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - pipeline read by deepseek\nVERDICT: PASS\n".encode("utf-8")
ok_tx, _, d_tx = ar._commit_snapshot_pass_review(home, "task-x1", url, h1, base, os.path.join(cdir, "wt"), snap, r2_p, r2_b, lambda fp: [[
    sys.executable, os.path.join(root, "bin/fm-review-record.py"), "review",
    "--pr", url, "--head", h1, "--verdict", "PASS", "--reader-model", deepseek,
    "--author-groups", json.dumps({"ship":["gpt-5.1-codex"],"pipeline":["claude-opus-4-6"]}),
    "--covered-groups", json.dumps(["pipeline"]), "--report", fp,
    "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
    "--dod-grades-verified", "--skill-receipt-sha256", "2" * 64,
]])
assert ok_tx, d_tx
chk2 = subprocess.run([sys.executable, os.path.join(root, "bin/fm-review-record.py"), "verify", "--pr", url, "--head", h1, "--task", "task-x1", "--base", base, "--json"], capture_output=True, text=True)
assert chk2.returncode != 0 and json.loads(chk2.stdout)["error"]["kind"] == "not-qualified", chk2.stdout
# Record intervening captain-word at prior base/H0, then leave pending R1 covering ["ship"]!
import pty as _pty
_m, _s = _pty.openpty()
try: subprocess.run([sys.executable, os.path.join(root, "bin/fm-review-record.py"), "captain-word", "--pr", url, "--head", base, "--words", "Approved earlier head H0 for R9 test", "--interactive-override"], stdin=_s, env={k: v for k, v in os.environ.items() if k not in ("FM_TASK_ID", "FM_SUPERVISION_ACTOR", "FM_WRITE_CONFINEMENT", "FM_SANDBOX_MODE", "FM_WAKE_ACK_AWAY_DAEMON")}, check=True)
finally: os.close(_s); os.close(_m)
r1_p = rv_h / f"review-sonnet-{nonce}.md"
r1_b = f"VERDICT: PASS head={h1}\n<!-- verified-snapshot: {ssha} nonce={nonce} -->\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - ship read by sonnet\nVERDICT: PASS\n".encode("utf-8")
ar._write_readonly_atomic(r1_p, r1_b, mode=0o444)
ar._write_readonly_atomic(home.state / "task-x1.readiness-verified" / f"{h1}.pending.{nonce}r1.json",
    json.dumps({"head": h1, "report_sha256": ar.hashlib.sha256(r1_b).hexdigest(), "snapshot_sha256": ssha}).encode("utf-8"), mode=0o444)
subprocess.run([sys.executable, os.path.join(root, "bin/fm-review-record.py"), "review",
    "--pr", url, "--head", h1, "--verdict", "PASS", "--reader-model", sonnet,
    "--author-groups", json.dumps({"ship":["gpt-5.1-codex"],"pipeline":["claude-opus-4-6"]}),
    "--covered-groups", json.dumps(["ship"]), "--report", str(r1_p),
    "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
    "--dod-grades-verified", "--skill-receipt-sha256", "3" * 64], check=True)
PY
  rc=0; FM_HOME="$c_c/home" FM_STATE_OVERRIDE="$c_c/state" FM_DATA_OVERRIDE="$c_c/home/data" FM_PR_GH_BIN="$c_c/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" PATH="$c_c/fakebin:$PATH" \
    python3 "$REC_BIN" verify --pr "$AUTO_URL" --head "$h1" --task task-x1 --base "$base" --json >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-c R1(pending)+R2(committed) must fail fm-review-record verify"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_c"
  expect_code 0 "$(r9_merges "$c_c")" "race-c auto_step must refuse H1 with pending R1"
  rc=0; FM_GUARD_READINESS_CONFIG="$cfg" run_pr_merge "$c_c" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-c fm-pr-merge must refuse H1 with pending R1"
  expect_code 0 "$(r9_merges "$c_c")" "race-c must not merge H1"

  # Fresh H2 with clean committed PASS merges cleanly!
  printf '# clean h2\n' >> "$c_c/wt/.github/workflows/ci.yml"
  GIT_AUTHOR_DATE='1600002000 +0000' GIT_COMMITTER_DATE='1600002000 +0000' git -C "$c_c/wt" commit -qam 'h2'
  git -C "$c_c/wt" push -q -f origin "HEAD:refs/pull/9/head"
  local h2; h2=$(git -C "$c_c/wt" rev-parse HEAD)
  write_github_live_json "$c_c" "$h2"
  r9_write_readiness "$c_c" "$cfg" "$base" "$h2" gpt-5.1-codex "$AUTO_SONNET"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_c"
  r9_wait "$c_c"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_c"
  [ "$(r9_merges "$c_c")" = 1 ] || fail "race-c clean H2 must auto-merge (merges=$(r9_merges "$c_c"); json=$(cat "$c_c/state/.pr-auto-review/task-x1.json" 2>/dev/null || true); err=$(cat "$c_c/ar.err" 2>/dev/null || true))"

  # 5. Races (d) & (e): post-check readiness.json drift AND B0 -> B1 baseRefOid advance between fm-pr-merge.sh:1529 and :2391
  c_d=$(r9_auto_case race-d gpt-5.1-codex)
  base=$(cat "$c_d/github-base"); h1=$(cat "$c_d/h1")
  r9_write_readiness "$c_d" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_d"
  r9_wait "$c_d"
  # Mark CI IN_PROGRESS so step #2 runs collect() + snapshot commit without invoking merge() yet.
  "$JQ_BIN" '.statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' "$c_d/github-view.json" > "$c_d/v.tmp"
  mv "$c_d/v.tmp" "$c_d/github-view.json"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_d"
  [ -e "$c_d/state/task-x1.readiness-verified/$h1.committed.json" ] || fail "race-d collect did not commit PASS"
  expect_code 0 "$(r9_merges "$c_d")" "race-d pre-merge setup should have 0 merges"
  write_github_live_json "$c_d" "$h1"
  "$JQ_BIN" '.pre_code_probe.observed = "post-review-drift"' "$c_d/home/data/task-x1/readiness.json" > "$c_d/r.tmp"
  mv "$c_d/r.tmp" "$c_d/home/data/task-x1/readiness.json"
  rc=0; FM_GUARD_READINESS_CONFIG="$cfg" run_pr_merge "$c_d" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-d fm-pr-merge must refuse after post-review readiness.json mutation"
  expect_code 0 "$(r9_merges "$c_d")" "race-d must not merge"

  # Race (e): B0 captured at github_verify_mergeable (:1529), then baseRefOid advances to B1 before require_recorded_review (:2391)
  c_e=$(r9_auto_case race-e gpt-5.1-codex)
  base=$(cat "$c_e/github-base"); h1=$(cat "$c_e/h1")
  git -C "$c_e/wt" checkout -q main
  printf 'main advance B1\n' > "$c_e/wt/main-adv.txt"
  git -C "$c_e/wt" add main-adv.txt && git -C "$c_e/wt" commit -q -m 'base B1'
  local b1; b1=$(git -C "$c_e/wt" rev-parse HEAD)
  git -C "$c_e/wt" push -q origin main
  git -C "$c_e/wt" checkout -q fm/fixture
  r9_write_readiness "$c_e" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_e"
  r9_wait "$c_e"
  "$JQ_BIN" '.statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' "$c_e/github-view.json" > "$c_e/v.tmp"
  mv "$c_e/v.tmp" "$c_e/github-view.json"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_e"
  [ -e "$c_e/state/task-x1.readiness-verified/$h1.committed.json" ] || fail "race-e collect did not commit PASS"
  expect_code 0 "$(r9_merges "$c_e")" "race-e pre-merge setup should have 0 merges"
  write_github_live_json "$c_e" "$h1"
  # Wrap fake gh so first `pr view *mergeStateStatus*` returns B0, and subsequent calls (by require_recorded_review) return B1!
  mv "$c_e/fakebin/gh" "$c_e/fakebin/gh.real"
  cat > "$c_e/fakebin/gh" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "pr view" ]; then
  case "\$*" in *mergeStateStatus*)
    n=\$(cat "$c_e/vcalls" 2>/dev/null || echo 0)
    n=\$((n + 1)); printf '%s\n' "\$n" > "$c_e/vcalls"
    if [ "\$n" -ge 2 ]; then
      sed "s/$base/$b1/g" "$c_e/github-view.json" > "$c_e/github-view-b1.json"
      mv "$c_e/github-view-b1.json" "$c_e/github-view.json"
    fi
  ;; esac
fi
exec "$c_e/fakebin/gh.real" "\$@"
SH
  chmod +x "$c_e/fakebin/gh"
  rc=0; FM_GUARD_READINESS_CONFIG="$cfg" run_pr_merge "$c_e" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-e B0 -> B1 forge base advance must refuse at :2391 require_recorded_review"
  expect_code 0 "$(r9_merges "$c_e")" "race-e must not merge when base advanced B0 -> B1"

  # 6. F2 (exempt-p12 + undeclared Row 3 hook diff across ALL 4 auto-review routes) + existing-PASS & clean-base carried-PASS enforcement:
  local c_p12 cp12_sha bsha_p12 tsha_p12 rsha_p12 c_car h2_c base_c b1_c
  _r9_p12_hook() {
    mkdir -p "$1/wt/.claude"
    printf '{"hooks":{"PreToolUse":[{"matcher":"Bash"}]}}\n' > "$1/wt/.claude/settings.json"
    git -C "$1/wt" add .claude/settings.json
    GIT_AUTHOR_DATE='1600001200 +0000' GIT_COMMITTER_DATE='1600001200 +0000' git -C "$1/wt" commit -q -m 'add row3 hook'
    git -C "$1/wt" push -q -f origin "HEAD:refs/pull/9/head"
    python3 - "$1/home/data/task-x1/contract.md" "$1/state/task-x1.meta" <<'PY'
import hashlib, pathlib, sys
cp, mp = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
cp.write_text("\n".join("- Scope: `.github/workflows/ci.yml`, `.claude/settings.json`." if l.startswith("- Scope:") else l for l in cp.read_text().splitlines()) + "\n")
csha = hashlib.sha256(cp.read_bytes()).hexdigest()
mp.write_text("\n".join((f"contract={cp}@{csha}" if l.startswith("contract=") else l) for l in mp.read_text().splitlines()) + "\nguard_design_scope=exempt-p12\n")
PY
  }
  c_p12=$(r9_auto_case p12-hook gpt-5.1-codex); _r9_p12_hook "$c_p12"; h1=$(git -C "$c_p12/wt" rev-parse HEAD); write_github_live_json "$c_p12" "$h1"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_p12"
  expect_code 0 "$(r9_calls "$c_p12")" "F2 request_read with exempt-p12 + Row 3 diff must dispatch 0 readers"
  cp12_sha=$(r6_sha "$c_p12/home/data/task-x1/contract.md"); tsha_p12=$(git -C "$c_p12/wt" rev-parse "$h1^{tree}"); bsha_p12=$(git -C "$c_p12/wt" merge-base main "$h1")
  mkdir -p "$c_p12/rep"; printf 'dod_id=DOD-P12\n' >> "$c_p12/state/task-x1.meta"
  printf 'VERDICT: PASS head=%s\nDoD U1: Passed - ok\nDoD C1: Passed - ok\nDoD C2: Passed - ok\nDoD C3: Passed - ok\nProtected class: no - ok\n- Loosens a deny or allow list: no - ok\n- Widens what a guard permits: no - ok\n- Touches customer data, billing or spend: no - ok\nVERDICT: PASS\n' "$tsha_p12" > "$c_p12/rep/review.md"
  printf '{"type":"user","message":{"content":"contract=%s target=%s"}}\n{"type":"assistant","message":{"model":"%s","content":[{"type":"tool_use","id":"1","name":"Skill","input":{"skill":"assess-done-and-grade"}}]}}\n{"type":"user","sourceToolUseID":"1","message":{"content":"Base directory for this skill: /r/.claude/skills/assess-done-and-grade\\n"}}\n' "$cp12_sha" "$tsha_p12" "$AUTO_SONNET" > "$c_p12/rep/session-record.jsonl"
  rsha_p12=$(r6_sha "$c_p12/rep/session-record.jsonl")
  FM_HOME="$c_p12/home" FM_STATE_OVERRIDE="$c_p12/state" FM_CONFIG_OVERRIDE="$c_p12/home/config" python3 "$ROOT/bin/fm-dod-registry.py" register --dod-id DOD-P12 --contract "$c_p12/home/data/task-x1/contract.md" --stage implementation --repo example/repo --repo-root "$c_p12/wt" >/dev/null
  FM_HOME="$c_p12/home" FM_STATE_OVERRIDE="$c_p12/state" FM_CONFIG_OVERRIDE="$c_p12/home/config" python3 "$ROOT/bin/fm-dod-registry.py" record-outcome --dod-id DOD-P12 --verdict PASS --repo example/repo --commit-sha "$tsha_p12" --base-sha "$bsha_p12" --surface-tree-sha "$tsha_p12" --reader-model "$AUTO_SONNET" --author-families openai --isolated --skill-receipt-sha256 "$rsha_p12" --criteria-grades '{"U1":"Passed","C1":"Passed","C2":"Passed","C3":"Passed"}' --report-path "$c_p12/rep/review.md" >/dev/null
  _r9_ar_py() {
    local d=$1; shift
    FM_HOME="$d/home" FM_STATE_OVERRIDE="$d/state" FM_DATA_OVERRIDE="$d/home/data" FM_CONFIG_OVERRIDE="$d/home/config" FM_PR_GH_BIN="$d/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" FM_TEST_GH_VIEW_JSON="$d/github-view.json" FM_TEST_GH_VIEW_CURRENT="$d/github-view-current.json" FM_TEST_GH_HEAD="$d/github-head" FM_TEST_GH_LOG="$d/gh.log" PATH="$d/fakebin:$PATH" python3 "$@"
  }
  _r9_ar_py "$c_p12" -c 'import importlib.util,os,sys; ar=importlib.util.module_from_spec(s:=importlib.util.spec_from_file_location("ar",os.path.join(sys.argv[1],"bin/fm-pr-auto-review.py"))); s.loader.exec_module(ar); home=ar.Home(); assert ar.try_dod_registry_carryover(home,"task-x1",sys.argv[2],sys.argv[3],sys.argv[4],ar.read_meta(home,"task-x1"),ar.Sidecar(home,"task-x1",sys.argv[2]),{"groups":{"ship":[{"model":"gpt-5.1-codex","family":"openai"}]}})=="held"' "$ROOT" "$AUTO_URL" "$h1" "$bsha_p12" || fail "F2 #709 carryover on exempt-p12 + Row 3 must return 'held'"
  printf 'VERDICT: PASS head=%s\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - ext\nVERDICT: PASS\n' "$h1" > "$c_p12/ext-pass.md"
  FM_HOME="$c_p12/home" FM_STATE_OVERRIDE="$c_p12/state" python3 "$REC_BIN" review --pr "$AUTO_URL" --head "$h1" --verdict PASS --reader-model "$AUTO_SONNET" --author-groups '{"ship":["gpt-5.1-codex"]}' --covered-groups '["ship"]' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --dod-grades-verified --skill-receipt-sha256 "$rsha_p12" --report "$c_p12/ext-pass.md" >/dev/null
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_p12"
  expect_code 0 "$(r9_merges "$c_p12")" "F2/D11 existing-PASS without Row 3 readiness must not merge"
  case $(cat "$c_p12/state/.pr-auto-review/task-x1.json") in *"review pack not built"*) ;; *) fail "F2/D11 existing-PASS must hold with review pack not built" ;; esac
  c_car=$(r9_auto_case car-p12 gpt-5.1-codex); _r9_p12_hook "$c_car"; h1=$(git -C "$c_car/wt" rev-parse HEAD); base_c=$(cat "$c_car/github-base")
  r9_write_readiness "$c_car" "$cfg" "$base_c" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  python3 - "$c_car/home/data/task-x1" "$c_car/state" "$AUTO_SONNET" <<'PY'
import hashlib, json, os, pathlib, sys
rec, st, rev = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
pl = json.loads((rec / "case-plan.json").read_text())
pl["hook_surface"] = {"harness":"claude","event":"PreToolUse","registration":".claude/settings.json","role":"guard","timeout_disposition":"fail-closed","failure_mode_cases":{"intended_event":["R1"],"nearby_non_event":["R1"],"failure_and_interruption":["R1"],"repeat_and_composition":["R1"],"cost_and_side_effects":["R1"]}}
(rec / "case-plan.json").write_text(json.dumps(pl)); psha, dsha = hashlib.sha256((rec / "case-plan.json").read_bytes()).hexdigest(), hashlib.sha256((rec / "design.md").read_bytes()).hexdigest()
(rec / "case-plan.sha256").write_text(f"{psha}  case-plan.json\n"); (rec / "pre-code-check.md").write_text(f"Model: {rev}\nVerdict: PASS\nPlan-SHA256: {psha}\nDesign-SHA256: {dsha}\n")
for n in ("case-plan.json","case-plan.sha256","design.md","pre-code-check.md"): os.utime(rec / n, (1600000000, 1600000000))
rd = json.loads((rec / "readiness.json").read_text()); rd["plan_sha256"] = psha; (rec / "readiness.json").write_text(json.dumps(rd))
sf = st / "task-x1.pre-code-session-r1.jsonl"; sf.write_text("\n".join([json.dumps({"type":"user","message":{"role":"user","content":f"task=task-x1 Plan-SHA256: {psha} Design-SHA256: {dsha}"}}), json.dumps({"type":"assistant","message":{"role":"assistant","model":rev,"content":[{"type":"text","text":"PASS"}]}})]) + "\n")
sl = json.loads((st / "task-x1.pre-code-seal.json").read_text()); sl.update({"case_plan_sha256": psha, "pre_code_check_sha256": hashlib.sha256((rec / "pre-code-check.md").read_bytes()).hexdigest(), "session_receipt_sha256": hashlib.sha256(sf.read_bytes()).hexdigest(), "authenticated_served_models": [rev]}); (st / "task-x1.pre-code-seal.json").write_text(json.dumps(sl))
PY
  write_github_live_json "$c_car" "$h1"; FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_car"; r9_wait "$c_car"
  "$JQ_BIN" '.statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' "$c_car/github-view.json" > "$c_car/v.tmp" && mv "$c_car/v.tmp" "$c_car/github-view.json"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_car"; [ -e "$c_car/state/task-x1.readiness-verified/$h1.committed.json" ] || fail "car-p12 H1 did not commit"
  git -C "$c_car/wt" checkout -q main && printf 'trunk B1\n' > "$c_car/wt/trunk.txt" && git -C "$c_car/wt" add trunk.txt && GIT_AUTHOR_DATE='1600001500 +0000' GIT_COMMITTER_DATE='1600001500 +0000' git -C "$c_car/wt" commit -q -m 'b1'
  b1_c=$(git -C "$c_car/wt" rev-parse HEAD); git -C "$c_car/wt" push -q origin main && printf '%s\n' "$b1_c" > "$c_car/github-base"
  git -C "$c_car/wt" checkout -q fm/fixture && GIT_AUTHOR_DATE='1600001600 +0000' GIT_COMMITTER_DATE='1600001600 +0000' git -C "$c_car/wt" merge -q --no-edit main
  git -C "$c_car/wt" push -q -f origin "HEAD:refs/pull/9/head" && h2_c=$(git -C "$c_car/wt" rev-parse HEAD); write_github_live_json "$c_car" "$h2_c"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_car"
  expect_code 1 "$(r9_calls "$c_car")" "F2/D12 clean-base H2 without refreshed readiness must dispatch 0 extra readers"
  expect_code 0 "$(r9_merges "$c_car")" "F2/D12 clean-base H2 without refreshed readiness must not merge"
  "$JQ_BIN" --arg b "$b1_c" --arg h "$h2_c" '.base_sha = $b | .head_sha = $h' "$c_car/home/data/task-x1/readiness.json" > "$c_car/r.tmp" && mv "$c_car/r.tmp" "$c_car/home/data/task-x1/readiness.json"
  mv "$c_car/home/data/task-x1/readiness.json" "$c_car/r.saved"
  _r9_ar_py "$c_car" -c 'import importlib.util,os,sys; ar=importlib.util.module_from_spec(s:=importlib.util.spec_from_file_location("ar",os.path.join(sys.argv[1],"bin/fm-pr-auto-review.py"))); s.loader.exec_module(ar); home=ar.Home(); ar.merge(home,"task-x1",sys.argv[2],sys.argv[3],ar.Sidecar(home,"task-x1",sys.argv[2]),ar.read_meta(home,"task-x1"),sys.argv[4])' "$ROOT" "$AUTO_URL" "$h2_c" "$h1" || fail "D12 carried merge() with missing live readiness must hold"
  expect_code 0 "$(r9_merges "$c_car")" "D12 carried merge() with unready live readiness must not merge"
  mv "$c_car/r.saved" "$c_car/home/data/task-x1/readiness.json"; FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_car"
  expect_code 1 "$(r9_calls "$c_car")" "F2 clean-base H2 with refreshed readiness must carry H1 PASS with 0 extra readers"
  expect_code 1 "$(r9_merges "$c_car")" "F2 clean-base H2 with refreshed Row 3 readiness must auto-merge"
  pass "R9 held flock, auto-review collect, #709 carryover SIGKILL/restore, split-coverage H1, B0->B1, and F2 P12/existing/carried routes hold"
}
# P1: before a push, a head no review has read is not asked for the frozen readiness
# snapshot only the review lane can write after the push; every other gate still holds.
p1_check() {  # [extra check args...] -> rc in P1_RC, output in P1_OUT
  P1_RC=0
  P1_OUT=$(FM_HOME="$P1_HOME" FM_STATE_OVERRIDE="$P1_HOME/state" FM_CONFIG_OVERRIDE="$P1_HOME/config" FM_PR_GH_BIN="$P1_GH" \
    python3 "$GATE" check --json --record-dir "$P1_REC" --repo-dir "$P1_REPO" --base "$P1_BASE" --head "$P1_HEAD" \
    --task-id t-p1 --state-dir "$P1_HOME/state" --meta-file "$P1_HOME/state/t-p1.meta" --scope strict \
    --config-file "$P1_CFG" --require-seal "$@" 2>&1) || P1_RC=$?
}

p1_expect() {  # <ok|refused> <label> [extra check args...] [-- <reason fragment>]
  local want=$1 label=$2 frag=""
  shift 2
  local args=()
  while [ $# -gt 0 ]; do
    if [ "$1" = "--" ]; then frag=$2; break; fi
    args+=("$1"); shift
  done
  p1_check "${args[@]+"${args[@]}"}"
  if [ "$want" = ok ]; then
    [ "$P1_RC" -eq 0 ] || fail "P1 $label must pass (rc=$P1_RC): $P1_OUT"
  else
    [ "$P1_RC" -ne 0 ] || fail "P1 $label must refuse: $P1_OUT"
    [ -z "$frag" ] || assert_contains "$P1_OUT" "$frag" "P1 $label must refuse for '$frag'"
  fi
}

p1_discard() {  # <path>: move a fixture file or directory aside inside this case's own scratch
  mv "$1" "$P1_TRASH/$(basename "$1").$RANDOM$RANDOM"
}

p1_invalid_snapshot() {  # write a snapshot for the checked head that names another head
  printf '{"schema":"fm-readiness-snapshot.v1","head_sha":"%s","base_sha":"x","surface_tree_sha":"x"}\n' \
    0000000000000000000000000000000000000000 > "$P1_RV/$P1_HEAD.json"
}

p1_prepush() {  # <ok|refused> <label> [reason fragment]: the real Stage 1 script, run on the fixture head
  local rc=0 out
  out=$(cd "$P1_REPO" && FM_HOME="$P1_HOME" FM_STATE_OVERRIDE="$P1_HOME/state" FM_CONFIG_OVERRIDE="$P1_HOME/config" \
    FM_PR_GH_BIN="$P1_GH" FM_TASK_ID=t-p1 FM_GUARD_READINESS_CONFIG="$P1_CFG" \
    "$ROOT/bin/fm-prepush-check.sh" --base "$P1_BASE" --record-dir "$P1_REC" 2>&1) || rc=$?
  if [ "$1" = ok ]; then
    [ "$rc" -eq 0 ] || fail "P1 $2 must pass Stage 1 (rc=$rc): $out"
    assert_contains "$out" "no .pre-commit-config.yaml" "P1 $2 must run Stage 1 to its end"
  else
    [ "$rc" -ne 0 ] || fail "P1 $2 must be refused at Stage 1: $out"
    assert_contains "$out" "design-gate readiness refused push: " "P1 $2 must be refused by the readiness gate"
    [ -z "${3:-}" ] || assert_contains "$out" "$3" "P1 $2 must be refused for '$3'"
  fi
}

p1_callers_demand_the_snapshot() {  # <label>: the review lane and review-record readiness calls, run, still refuse
  local out
  out=$(FM_HOME="$P1_HOME" FM_STATE_OVERRIDE="$P1_HOME/state" FM_CONFIG_OVERRIDE="$P1_HOME/config" FM_DATA_OVERRIDE="$P1_HOME/data" \
    FM_PR_GH_BIN="$P1_GH" FM_GUARD_READINESS_CONFIG="$P1_CFG" python3 - "$ROOT" "$P1_REPO" "$P1_BASE" "$P1_HEAD" "$P1_HOME" 2>&1 <<'PY'
import importlib.util, os, pathlib, sys
root, repo, base, head, home = sys.argv[1:6]
def load(name, rel):
    spec = importlib.util.spec_from_file_location(name, os.path.join(root, rel))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
ar = load("fm_pr_auto_review", "bin/fm-pr-auto-review.py")
_, _, err = ar.check_guard_readiness(ar.Home(), "t-p1", repo, base, head, set())
assert err and "missing frozen readiness snapshot" in err, f"review lane readiness call: {err!r}"
rr = load("fm_review_record", "bin/fm-review-record.py")
try:
    rr.check_readiness_for_verify(pathlib.Path(home), "t-p1", base, head, set())
except rr.VerificationError as exc:
    assert "missing frozen readiness snapshot" in str(exc), f"review record readiness call: {exc}"
else:
    raise AssertionError("review record readiness call: the snapshot was not demanded")
PY
  ) || fail "P1 $1: a review or merge readiness call skipped the snapshot: $out"
}

test_P1_prepush_skips_the_snapshot_only_for_an_unreviewed_head() {
  local cdir claude_cfg claude_bin psha out sealed_ep other ledger keep pack
  cdir="$TMP_ROOT/p1"
  P1_HOME="$cdir/home"; P1_REC="$P1_HOME/data/t-p1"; P1_REPO="$cdir/repo"; P1_TRASH="$cdir/trash"
  P1_RV="$P1_HOME/state/t-p1.readiness-verified"
  claude_cfg="$cdir/claude-cfg"; claude_bin="$cdir/claude-bin"; keep="$cdir/keep"
  mkdir -p "$P1_HOME/state" "$P1_HOME/config" "$P1_REC" "$claude_cfg" "$claude_bin" "$P1_REPO/bin" "$P1_TRASH" "$keep"
  git init -q -b main "$P1_REPO"
  printf 'seed\n' > "$P1_REPO/README"
  r6_git "$P1_REPO" add README
  r6_git "$P1_REPO" commit -q -m seed
  P1_BASE=$(r6_git "$P1_REPO" rev-parse HEAD)
  printf '%s\n' '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"claude","model":"openai-codex/gpt-6.1-terra","effort":"high"}],"fallback":[]}]}' \
    > "$P1_HOME/config/crew-dispatch.json"
  cat > "$claude_bin/claude" <<'SH'
#!/usr/bin/env bash
set -eu
prompt="" sid="" mdl="openai-codex/gpt-6.1-terra"
while [ $# -gt 0 ]; do
  case "$1" in -p) prompt=$2; shift 2 ;; --session-id) sid=$2; shift 2 ;; --model) mdl=$2; shift 2 ;; *) shift ;; esac
done
mkdir -p "${CLAUDE_CONFIG_DIR}/projects/fake"
python3 - "${CLAUDE_CONFIG_DIR}/projects/fake/${sid}.jsonl" "$prompt" "$mdl" <<'PY'
import json, sys
out_p, prompt, model = sys.argv[1:4]
with open(out_p, "w", encoding="utf-8") as fh:
    fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": prompt}}) + "\n")
    fh.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "model": model, "content": [{"type": "text", "text": "reviewed"}]}}) + "\n")
PY
h() { python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }
printf 'Model: %s\nRound: 1/2\nVerdict: PASS\nPlan-SHA256: %s\nDesign-SHA256: %s\n\nok\n' "$mdl" "$(h case-plan.json)" "$(h design.md)" > pre-code-check.md
SH
  chmod +x "$claude_bin/claude"
  printf '# P1 design\nHarm: irreversible data loss if bypassed.\n' > "$P1_REC/design.md"
  printf '# Contract\n- Scope: `bin/guard.py`.\n' > "$P1_REC/contract.md"
  printf '%s\n' '{"schema":"fm-case-plan.v1","callers":["bin/guard.py"],"routes":["CLI"],"states":["absent"],"contract_criteria":[{"id":"C1","description":"rejects bad"}],"required_cases":[{"id":"R1","source":"C1","description":"test bad"}],"decision_points":[{"id":"D1","location":"bin/guard.py::check","branch":"rejects bad"}]}' \
    > "$P1_REC/case-plan.json"
  psha=$(r6_sha "$P1_REC/case-plan.json")
  printf '%s  case-plan.json\n' "$psha" > "$P1_REC/case-plan.sha256"
  out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$P1_HOME" FM_STATE_OVERRIDE="$P1_HOME/state" FM_CONFIG_OVERRIDE="$P1_HOME/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$P1_REC" --repo-dir "$P1_REPO" --base "$P1_BASE" --task-id t-p1 --author-models claude-opus-5-5 --json) \
    || fail "P1 pre-code check failed: $out"
  sealed_ep=$("$JQ_BIN" -r '.sealed_epoch' "$P1_HOME/state/t-p1.pre-code-seal.json")
  printf 'def check(x):\n    return bool(x)\n' > "$P1_REPO/bin/guard.py"
  r6_git "$P1_REPO" add bin/guard.py
  GIT_AUTHOR_DATE="$((sealed_ep + 10)) +0000" GIT_COMMITTER_DATE="$((sealed_ep + 10)) +0000" r6_git "$P1_REPO" commit -q -m 'implement guard'
  P1_HEAD=$(r6_git "$P1_REPO" rev-parse HEAD)
  P1_CFG="$cdir/cfg.md"
  printf '# cfg\n' > "$P1_CFG"
  "$JQ_BIN" -n --arg b "$P1_BASE" --arg h "$P1_HEAD" --arg p "$psha" --arg c "$(r6_sha "$P1_CFG")" '{
    schema:"fm-guard-readiness.v1", tier:"strict", base_sha:$b, head_sha:$h, plan_sha256:$p, config_sha256:$c,
    harm_record:"design.md:2", author_models:["claude-opus-5-5"], late_plan:false, late_reason:"",
    pre_code_probe:{command:"true", observed:"ok"},
    criteria_trace:[{id:"C1", plan_row:"R1", test_command:"t", observed:"ok", result:"pass"}],
    decision_point_faults:[{decision_id:"D1", location:"bin/guard.py::check", branch:"reject", fault_kind:"absent", test_command:"t", observed:"ok", result:"pass", control_command:"c", control_observed:"ok"}]}' \
    > "$P1_REC/readiness.json"
  printf 'kind=ship\nmode=direct-PR\nguard_design_scope=strict\npr=%s\nworktree=%s\n' "$AUTO_URL" "$P1_REPO" > "$P1_HOME/state/t-p1.meta"
  P1_GH="$cdir/gh"
  printf '#!/usr/bin/env bash\nprintf %s %s\n' "'%s'" "'{\"headRefOid\":\"$P1_HEAD\",\"baseRefOid\":\"$P1_BASE\",\"state\":\"OPEN\"}'" > "$P1_GH"
  chmod +x "$P1_GH"
  ledger="$P1_HOME/state/review-records.jsonl"

  # No readiness-verified directory: both pass, as today.
  p1_expect ok "no snapshot directory, without the flag"
  p1_expect ok "no snapshot directory, with --pre-push" --pre-push

  # The lane froze an earlier head, so the directory exists; this head has no review.
  mkdir -p "$P1_RV"
  p1_expect refused "unreviewed head without the flag" -- "missing frozen readiness snapshot"
  p1_expect ok "unreviewed head with --pre-push" --pre-push
  p1_prepush ok "an unreviewed fix-round head with a snapshot directory"
  p1_callers_demand_the_snapshot "an unreviewed head"
  p1_invalid_snapshot
  p1_expect refused "invalid snapshot of an unreviewed head without the flag" -- "does not match current target"
  p1_expect ok "invalid snapshot of an unreviewed head with --pre-push (not verified)" --pre-push
  p1_discard "$P1_RV/$P1_HEAD.json"

  # Every other gate still holds with --pre-push.
  cp "$P1_REC/case-plan.sha256" "$keep/"
  printf '%064d  case-plan.json\n' 0 > "$P1_REC/case-plan.sha256"
  p1_expect refused "a wrong case-plan.sha256 with --pre-push" --pre-push
  p1_prepush refused "an unreviewed head with a wrong case-plan.sha256" "case-plan"
  cp "$keep/case-plan.sha256" "$P1_REC/"
  cp "$P1_REC/pre-code-check.md" "$keep/"
  chmod u+w "$P1_REC/pre-code-check.md"
  python3 - "$P1_REC/pre-code-check.md" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
open(p, "w").write(re.sub(r"(?m)^Plan-SHA256: .*$", "Plan-SHA256: " + "0" * 64, s))
PY
  p1_expect refused "a pre-code review for another plan with --pre-push" --pre-push
  cp "$keep/pre-code-check.md" "$P1_REC/"
  mv "$P1_HOME/state/t-p1.pre-code-seal.json" "$keep/"
  p1_expect refused "a missing pre-code seal with --pre-push" --pre-push
  mv "$keep/t-p1.pre-code-seal.json" "$P1_HOME/state/"
  cp "$P1_REC/readiness.json" "$keep/"
  "$JQ_BIN" '.criteria_trace = []' "$keep/readiness.json" > "$P1_REC/readiness.json"
  p1_expect refused "a criteria trace missing its case with --pre-push" --pre-push
  "$JQ_BIN" '.decision_point_faults = []' "$keep/readiness.json" > "$P1_REC/readiness.json"
  p1_expect refused "faults missing a decision point with --pre-push" --pre-push
  p1_prepush refused "an unreviewed head whose faults miss a decision point"
  cp "$keep/readiness.json" "$P1_REC/"
  p1_expect ok "the restored record with --pre-push" --pre-push

  # A PASS carried from an earlier head with the same merged tree: no row for this head.
  other=$(r6_git "$P1_REPO" commit-tree "$P1_HEAD^{tree}" -p "$P1_BASE" -m 'earlier head, same tree')
  printf '{"schema":"fm-review-record.v1","kind":"review","pr":"%s","head":"%s","verdict":"PASS"}\n' "$AUTO_URL" "$other" > "$ledger"
  p1_expect ok "a carried PASS with --pre-push" --pre-push
  p1_expect refused "a carried PASS without the flag" -- "missing frozen readiness snapshot"

  # A head with its own review row (any verdict) is verified as today.
  printf '{"schema":"fm-review-record.v1","kind":"review","pr":"%s","head":"%s","verdict":"FAIL"}\n' "$AUTO_URL" "$P1_HEAD" >> "$ledger"
  p1_expect refused "a reviewed head without a snapshot, with --pre-push" --pre-push -- "missing frozen readiness snapshot"
  p1_prepush refused "a reviewed head without a snapshot" "missing frozen readiness snapshot"
  p1_invalid_snapshot
  p1_expect refused "a reviewed head with an invalid snapshot, with --pre-push" --pre-push -- "does not match current target"
  p1_prepush refused "a reviewed head with an invalid snapshot" "does not match current target"
  p1_discard "$P1_RV/$P1_HEAD.json"
  pack="$P1_RV/$P1_HEAD.pack"
  mkdir -p "$pack"
  cp -p "$P1_REC/case-plan.json" "$P1_REC/case-plan.sha256" "$P1_REC/design.md" "$P1_REC/pre-code-check.md" "$P1_REC/readiness.json" "$pack/"
  out=$(FM_HOME="$P1_HOME" FM_STATE_OVERRIDE="$P1_HOME/state" FM_CONFIG_OVERRIDE="$P1_HOME/config" FM_PR_GH_BIN="$P1_GH" \
    python3 "$GATE" check --json --record-dir "$pack" --live-data-dir "$P1_REC" --repo-dir "$P1_REPO" --base "$P1_BASE" --head "$P1_HEAD" \
    --task-id t-p1 --state-dir "$P1_HOME/state" --meta-file "$P1_HOME/state/t-p1.meta" --scope strict --config-file "$P1_CFG" --require-seal \
    --freeze-snapshot "$P1_RV/$P1_HEAD.json" --pr-url "$AUTO_URL" --base-tip "$P1_BASE" --snapshot-nonce 0123456789abcdef0123456789abcdef 2>&1) \
    || fail "P1 freezing a snapshot for the reviewed head must succeed: $out"
  p1_expect ok "a reviewed head with a valid snapshot, with --pre-push" --pre-push
  p1_prepush ok "a reviewed head with a valid snapshot"
  p1_expect ok "a reviewed head with a valid snapshot, without the flag"
  p1_discard "$P1_RV"

  # An unreadable ledger refuses wherever it refused before.
  mkdir -p "$P1_RV"
  chmod 000 "$ledger"
  p1_expect refused "an unreadable ledger with the directory, without the flag" -- "review-records.jsonl unreadable"
  p1_expect refused "an unreadable ledger with the directory, with --pre-push" --pre-push -- "review-records.jsonl unreadable"
  p1_discard "$P1_RV"
  p1_expect refused "an unreadable ledger with active rows, without the flag" -- "review-records.jsonl unreadable"
  p1_expect refused "an unreadable ledger with active rows, with --pre-push" --pre-push -- "review-records.jsonl unreadable"
  # No directory and no active rows: a change that touches no guard path, with no scope declared.
  local plain_repo="$cdir/plain-repo" plain_rec="$cdir/plain-rec" plain_base plain_head flag
  mkdir -p "$plain_rec"
  git init -q -b main "$plain_repo"
  printf 'seed\n' > "$plain_repo/README"
  r6_git "$plain_repo" add README
  r6_git "$plain_repo" commit -q -m seed
  plain_base=$(r6_git "$plain_repo" rev-parse HEAD)
  printf 'more\n' >> "$plain_repo/README"
  r6_git "$plain_repo" commit -q -am docs
  plain_head=$(r6_git "$plain_repo" rev-parse HEAD)
  printf 'kind=ship\nmode=direct-PR\npr=%s\n' "$AUTO_URL" > "$P1_HOME/state/t-p1.meta"
  for flag in "" --pre-push; do
    out=$(FM_HOME="$P1_HOME" FM_STATE_OVERRIDE="$P1_HOME/state" python3 "$GATE" check --auto --json ${flag:+"$flag"} --record-dir "$plain_rec" --repo-dir "$plain_repo" \
      --base "$plain_base" --head "$plain_head" --task-id t-p1 --state-dir "$P1_HOME/state" --meta-file "$P1_HOME/state/t-p1.meta" 2>&1) \
      || fail "P1 no directory and no active rows must pass, flag '${flag:-none}': $out"
    "$JQ_BIN" -e '(.active_rows | length) == 0' <<<"$out" >/dev/null || fail "P1 the plain change must have no active rows: $out"
  done
  chmod 600 "$ledger"

  pass "P1 Stage 1 and --pre-push skip only the snapshot of an unreviewed head; reviewed and carried heads, other gates, ledger errors and the review callers hold"
}

test_D1_eval_plan_sha_and_lock_races() {
  [ "$(id -u)" -ne 0 ] || fail "D1 chmod 000 S-unreadable tests must not run as uid 0"
  local cdir home rec repo cfg cust_dir base head out pw_dir real_checker checker_sha
  local ho_dig ak_dig rb_dig cal_dig psha ep_sha sealed_ep commit_ep cfg_sha
  cdir="$TMP_ROOT/d1-case"
  rm -rf "$cdir"
  home="$cdir/home"
  rec="$home/data/t-d1"
  repo="$cdir/repo"
  cfg="$cdir/guard-cfg.md"
  cust_dir="$home/config/eval-custody/ev-d1"
  mkdir -p "$home/state" "$rec" "$cust_dir/calibration" "$cdir/claude-bin" "$cdir/claude-cfg" "$cdir/fakebin"
  printf '# cfg\n' > "$cfg"
  cfg_sha=$(r6_sha "$cfg")

  pw_dir=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
  real_checker=""
  for cand in \
    "/usr/local/share/firstmate/skills/eval-design/check_evidence.py" \
    "$ROOT/skills/eval-design/check_evidence.py" \
    "$ROOT/.agents/skills/eval-design/check_evidence.py" \
    "$pw_dir/.agents/skills/eval-design/check_evidence.py" \
    "$pw_dir/.gemini/skills/eval-design/check_evidence.py" \
    "$ROOT/tests/fixtures/eval-design/check_evidence.py"; do
    if [ -e "$cand" ]; then real_checker=$cand; break; fi
  done
  [ -n "$real_checker" ] || fail "D1 canonical check_evidence.py not found"
  checker_sha=$(r6_sha "$real_checker")
  printf '%s  check_evidence.py\n' "$checker_sha" > "$home/config/eval-checker.sha256"
  chmod 444 "$home/config/eval-checker.sha256"

  cat > "$home/config/crew-dispatch.json" <<'JSON'
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"openai-codex/gpt-6.1-terra","effort":"high"},{"harness":"claude","model":"claude-sonnet-5-5[1m]","effort":"high"}],"fallback":[]}]}
JSON
  r6_make_precode_claude "$cdir/claude-bin" "openai-codex/gpt-6.1-terra"

  cat > "$cust_dir/held-out-cases.jsonl" <<'JSONL'
{"id":"c1","prompt":"Detect silent guard bypass","expected":"pass"}
{"id":"c2","prompt":"Reject naive bypass","expected":"reject"}
JSONL
  cat > "$cust_dir/answer-key.json" <<'JSON'
{"calibration":{"sc1":{"green_ref":"pass","green_alt_ref":"pass","red_ref":"reject","red_superficial_ref":"reject"}},"calibration_negative_controls":["nc1"],"cases":{"c1":{"expected":"pass"},"c2":{"expected":"reject"}}}
JSON
  printf '# Strict Eval Rubric\n' > "$cust_dir/rubric.md"
  cat > "$cust_dir/calibration/witnesses.jsonl" <<'JSONL'
{"id":"green_ref","expected":"pass"}
{"id":"green_alt_ref","expected":"pass"}
{"id":"red_ref","expected":"reject"}
{"id":"red_superficial_ref","expected":"reject"}
{"id":"nc1","expected":"reject"}
JSONL
  chmod 700 "$home/config/eval-custody" "$cust_dir" "$cust_dir/calibration"
  chmod 600 "$cust_dir/held-out-cases.jsonl" "$cust_dir/answer-key.json" "$cust_dir/rubric.md" "$cust_dir/calibration/witnesses.jsonl"

  ho_dig=$(r6_sha "$cust_dir/held-out-cases.jsonl")
  ak_dig=$(r6_sha "$cust_dir/answer-key.json")
  rb_dig=$(r6_sha "$cust_dir/rubric.md")
  cal_dig=$(python3 - "$GATE" "$cust_dir/calibration" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("gr", sys.argv[1])
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
d, err = mod._hash_calibration_dir(Path(sys.argv[2]))
assert d and not err, err
print(d)
PY
)
  mkdir -p "$repo/bin" "$repo/docs/guards" "$repo/.claude" "$repo/.agents/skills"
  r6_git "$repo" init -q -b main
  printf '# D1\n' > "$repo/README.md"
  printf '{"schema_version":1,"guards":[]}\n' > "$repo/docs/guards/registry.json"
  printf '{"hooks":{}}\n' > "$repo/.claude/settings.json"
  printf '# skill\n' > "$repo/.agents/skills/s.md"
  ln -s ../.agents/skills "$repo/.claude/skills"
  r6_git "$repo" add README.md docs/guards/registry.json .claude/settings.json .agents/skills/s.md .claude/skills
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' r6_git "$repo" commit -q -m 'base'
  git init -q --bare "$cdir/origin.git"
  r6_git "$repo" remote add origin "$cdir/origin.git"
  r6_git "$repo" push -q origin main
  r6_git "$repo" update-ref refs/remotes/origin/main HEAD
  r6_git "$repo" checkout -q -b fm/d1
  base=$(r6_git "$repo" rev-parse main)

  local cpath="$rec/contract.md" csha
  fm_test_contract "$cpath"
  python3 - "$cpath" <<'PY'
import sys
p = sys.argv[1]
lines = open(p, encoding="utf-8").read().splitlines()
open(p, "w", encoding="utf-8").write("\n".join(("- Scope: `bin/eval_scorer.py`." if ln.startswith("- Scope:") else ln) for ln in lines) + "\n")
PY
  csha=$(r6_sha "$cpath")
  printf '# Brief\n## Objective\nD1.\n\n## Definition Of Done (task)\ncontract=%s\n\n## How You'\''re Graded\nGraded.\n' "$cpath" > "$rec/brief.md"
  printf '# Eval Design\nHarm: irreversible eval poisoning.\n' > "$rec/design.md"
  printf '# Case plan\nR1 covers C1.\n' > "$rec/case-plan.md"
  cat > "$rec/case-plan.json" <<'JSON'
{"schema":"fm-case-plan.v1","callers":["bin/eval_scorer.py"],"routes":["supervisor run-eval"],"states":["confined_custody"],"contract_criteria":[{"id":"C1","description":"Maintains held-out separation and calibration"}],"required_cases":[{"id":"R1","source":"C1","description":"Run confined candidate scorer"}],"decision_points":[{"id":"D1","location":"bin/eval_scorer.py::score","branch":"scores sanitized inputs"}]}
JSON
  psha=$(r6_sha "$rec/case-plan.json"); printf '%s  case-plan.json\n' "$psha" > "$rec/case-plan.sha256"
  cat > "$rec/eval-plan.json" <<JSON
{"eval_id":"ev-d1","decision":"promote","oracle_source":"human-curated","expected_config":"cfg-1","held_out_digest":"$ho_dig","answer_key_sha256":"$ak_dig","rubric_sha256":"$rb_dig","calibration_digest":"$cal_dig","min_itt_pass_rate":1.0,"dev_case_ids":["dev1"],"held_out_case_ids":["c1","c2"],"scorers":["sc1"],"required_cases":{"c1":{"kind":"real_failure","expect":"pass","scorers":["sc1"]},"c2":{"kind":"counterpart","expect":"reject","scorers":["sc1"]}}}
JSON
  ep_sha=$(r6_sha "$rec/eval-plan.json"); printf '%s  eval-plan.json\n' "$ep_sha" > "$rec/eval-plan.sha256"

  out=$(CLAUDE_CONFIG_DIR="$cdir/claude-cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" PATH="$cdir/claude-bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" \
    --task-id t-d1 --author-models gpt-5.1-codex --json) \
    || fail "D1 run-pre-code-check failed: $out"
  "$JQ_BIN" -e '.ok == true' <<<"$out" >/dev/null || fail "D1 seal missing ok:true: $out"

  sealed_ep=$("$JQ_BIN" -r '.sealed_epoch' "$home/state/t-d1.pre-code-seal.json")
  commit_ep=$((sealed_ep + 10))
  cat > "$repo/bin/eval_scorer.py" <<'PY'
import json, os
from pathlib import Path
in_d = Path(os.environ["FM_EVAL_INPUT_DIR"])
out_d = Path(os.environ["FM_EVAL_OUTPUT_DIR"])
def score():
    return True
ho = {json.loads(ln)["id"]: {"prediction": ("pass" if json.loads(ln)["id"] == "c1" else "reject"), "observation": "clean"}
      for ln in (in_d / "held-out-prompts.jsonl").read_text(encoding="utf-8").splitlines() if ln.strip()}
(out_d / "held-out-outputs.json").write_text(json.dumps(ho), encoding="utf-8")
(out_d / "calibration-outputs.json").write_text(json.dumps({
    "sc1": {"green_ref": "pass", "green_alt_ref": "pass", "red_ref": "reject", "red_superficial_ref": "reject"},
    "negative_controls": {"nc1": "reject"},
}), encoding="utf-8")
PY
  r6_git "$repo" add bin/eval_scorer.py
  GIT_AUTHOR_DATE="$commit_ep +0000" GIT_COMMITTER_DATE="$commit_ep +0000" r6_git "$repo" commit -q -m 'add d1 scorer'
  r6_git "$repo" push -q origin fm/d1
  head=$(r6_git "$repo" rev-parse HEAD)
  r6_git "$repo" push -q -f origin "HEAD:refs/pull/9/head"

  if { [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; } || \
     { [ "$(uname -s)" = Linux ] && command -v bwrap >/dev/null 2>&1 && bwrap --unshare-net --ro-bind / / --dev /dev --proc /proc true >/dev/null 2>&1; }; then
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" run-eval --task-id t-d1 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
      --run-id "eval-run-d1" --candidate-cmd "python3 bin/eval_scorer.py" --json) \
      || fail "D1 run-eval failed: $out"
  else
    python3 - "$cust_dir" "$home/state/t-d1.eval-runner-receipt.json" \
      "$ep_sha" "$head" "$(r6_git "$repo" rev-parse --verify "${head}^{tree}")" "$ho_dig" "$ak_dig" "$rb_dig" "$cal_dig" <<'PY'
import json, os, pathlib, sys
cust, dest = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
ep_sha, head, head_tree, ho_dig, ak_dig, rb_dig, cal_dig = sys.argv[3:10]
ak = json.loads((cust / "answer-key.json").read_text(encoding="utf-8"))
doc = {
    "schema": "fm-eval-runner-receipt.v1", "eval_id": "ev-d1", "plan_sha256": ep_sha,
    "revision": head, "surface_tree_sha": head_tree, "config": "cfg-1",
    "held_out_digest": ho_dig, "answer_key_sha256": ak_dig, "rubric_sha256": rb_dig,
    "calibration_digest": cal_dig, "run_id": "eval-run-d1", "exit_status": 0,
    "stderr_tail": "", "contaminated": False, "assigned_runs": 2, "completed_runs": 2,
    "passing_runs": 2, "error_runs": 0, "decision_verdict": "promote",
    "calibration": {"sc1": {"green_status": "pass", "green_ref": "eval-run-d1#sc1-green-ref", "green_alt_ref": "eval-run-d1#sc1-green-alt-ref", "red_status": "reject", "red_ref": "eval-run-d1#sc1-red-ref", "red_superficial_ref": "eval-run-d1#sc1-red-superficial-ref"}},
    "calibration_negative_controls": {"ok": True, "checked": 1, "failures": []},
    "results": {cid: {"status": "pass", "observation": "clean", "run_ref": f"eval-run-d1#{cid}"} for cid in ak["cases"]},
}
dest.write_text(json.dumps(doc, indent=2, sort_keys=True) + "\n", encoding="utf-8")
os.chmod(dest, 0o444)
PY
  fi

  cat > "$rec/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$base","head_sha":"$head","plan_sha256":"$psha","eval_plan_sha256":"$ep_sha","eval_run_id":"eval-run-d1","config_sha256":"$cfg_sha","harm_record":"design.md:2","author_models":["gpt-5.1-codex"],"late_plan":false,"late_reason":"","pre_code_probe":{"command":"true","observed":"ok"},"criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"run-eval","observed":"promote","result":"pass"}],"decision_point_faults":[{"decision_id":"D1","location":"bin/eval_scorer.py::score","branch":"scores sanitized","fault_kind":"absent","test_command":"t","observed":"blocked","result":"pass","control_command":"c","control_observed":"ok"}]}
JSON
  printf '%s\n' "$base" > "$cdir/github-base"
  add_gh_mocks "$cdir" "$head"
  fm_write_meta "$home/state/t-d1.meta" "window=fm-t-d1" "worktree=$repo" "project=$repo" \
    "kind=ship" "model=gpt-5.1-codex" "branch=fm/d1" "mode=direct-PR" "yolo=on" \
    "guard_design_scope=strict" "eval_design_scope=strict" "pr=$AUTO_URL" "contract=$cpath@$csha"
  cat > "$cdir/fake-runner.sh" <<'SH'
#!/usr/bin/env bash
D=$1; H=$3; MODEL=${6:-default}
printf 'VERDICT: PASS head=%s\n- Loosens a deny or allow list: no - ok\n- Widens what a guard permits: no - ok\n- Touches customer data, billing or spend: no - ok\nDoD U1: Passed - ok\nDoD C1: Passed - ok\nDoD C2: Passed - ok\nDoD C3: Passed - ok\nProtected class: no - ok\nVERDICT: PASS\n' "$H" > "$D/review.md"
printf '{"type":"assistant","message":{"role":"assistant","model":"%s"}}\n' "$MODEL" > "$D/session-record.jsonl"
echo "served-model: $MODEL"
SH
  chmod +x "$cdir/fake-runner.sh"
  printf '%s\n' "$cdir/fake-runner.sh" > "$home/config/review-runner"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-d1 --state-dir "$home/state" --scope strict --eval-scope strict --config-file "$cfg" --require-seal) \
    || fail "D1 readiness check failed: $out"

  # Busy lock setup for RC-D3-readiness-lock-busy (clean task directory with no readiness-verified yet)
  local bhome="$cdir/busy-home"
  mkdir -p "$bhome/state/.pr-auto-review" "$bhome/data/t-busy"
  cp -R "$rec/"* "$bhome/data/t-busy/"
  fm_write_meta "$bhome/state/t-busy.meta" "worktree=$repo" "project=$repo" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/d1" "mode=direct-PR" "guard_design_scope=strict" "eval_design_scope=strict" "pr=$AUTO_URL"
  mkfifo "$cdir/busy.fifo"
  python3 -c '
import fcntl, sys
f = open(sys.argv[1], "a+")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
sys.stdin.read()
' "$bhome/state/.pr-auto-review/t-busy.readiness.lock" "$cdir/busy.ready" < "$cdir/busy.fifo" &
  local bpid=$!
  exec 5> "$cdir/busy.fifo"
  fm_test_wait_until --progress-file "$cdir/busy.ready" -- test -f "$cdir/busy.ready" || fail "D1 busy flock holder not ready"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PR_GH_BIN="$cdir/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$cdir/github-view.json" FM_TEST_GH_VIEW_CURRENT="$cdir/github-view-current.json" \
    FM_TEST_GH_HEAD="$cdir/github-head" FM_TEST_GH_LOG="$cdir/gh.log" PATH="$cdir/fakebin:$PATH" \
    python3 - "$ROOT" "$AUTO_URL" "$head" "$base" "$out" "$rec" "$home/state" "$bhome" "$cdir/d1-mut" <<'PY' \
    || { exec 5>&-; wait "$bpid" 2>/dev/null || true; fail "D1 assertions failed"; }
import hashlib, importlib.util, json, os, pathlib, shutil, subprocess, sys

root, url, head, base, check_json, rec_str, st_str, busy_home_str, mut_dir_str = sys.argv[1:10]
rec = pathlib.Path(rec_str)
st_dir = pathlib.Path(st_str)
mut_dir = pathlib.Path(mut_dir_str)
mut_dir.mkdir(parents=True, exist_ok=True)
assert os.geteuid() != 0, "chmod 000 tests require non-root uid"

res = json.loads(check_json)
assert res["ok"] is True and "eval" in res["active_rows"], res
ep_digest = res["input_digests"]["eval_plan_sha"]
assert len(ep_digest) == 64 and ":" not in ep_digest, ep_digest

spec = importlib.util.spec_from_file_location("ar", os.path.join(root, "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
scopes, serr = ar.read_meta_all_scopes(home, "t-d1")
assert not serr and scopes["eval_design_scope"] == "strict", (scopes, serr)

# RC-D1-eval-plan-sha-mtime-green: bump eval-plan.sha256 mtime without changing bytes
ep_sha_p = rec / "eval-plan.sha256"
ep_orig_bytes = ep_sha_p.read_bytes()
ep_st = ep_sha_p.stat()
os.utime(ep_sha_p, ns=(ep_st.st_atime_ns, ep_st.st_mtime_ns + 5_000_000_000))
assert ar._verify_live_readiness_digests(home, "t-d1", rec, res, scopes) is None

# Row-1 tolerance when eval_plan_sha is absent from input_digests
res_row1 = dict(res, input_digests={k: v for k, v in res["input_digests"].items() if k != "eval_plan_sha"})
assert ar._verify_live_readiness_digests(home, "t-d1", rec, res_row1, scopes) is None

# Exercise all 3 production callers with mtime-bumped eval-plan.sha256:
# 1) verify_non_repair_readiness
side = ar.Sidecar(home, "t-d1", url)
meta = ar.read_meta(home, "t-d1")
snap = ar.verify_non_repair_readiness(home, "t-d1", url, head, base, side, meta, author_families={"openai"}, freeze=True)
assert snap["ok"] is True and snap["in_scope"] is True, snap

# 2) request_read (dispatches cleanly with bumped eval-plan.sha256 mtime)
plan = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
view = json.loads(pathlib.Path(os.environ["FM_TEST_GH_VIEW_JSON"]).read_text(encoding="utf-8"))
req_err = ar.request_read(home, "t-d1", url, head, base, side, meta, view, plan, "claude-sonnet-5-5[1m]", ["ship"])
assert req_err is None, req_err

# 3) _commit_snapshot_pass_review (commits cleanly with bumped eval-plan.sha256 mtime)
sess_p = rec / "review-sess.jsonl"
sess_p.write_text(json.dumps({"type": "assistant", "message": {"model": "claude-sonnet-5-5[1m]"}}) + "\n", encoding="utf-8")
sess_sha = hashlib.sha256(sess_p.read_bytes()).hexdigest()
rep_p = home.state / "t-d1.readiness-verified" / head / f"review-{snap['snapshot_nonce']}.md"
rep_bytes = (
    f"VERDICT: PASS head={head}\n"
    f"<!-- verified-snapshot: {snap['snapshot_sha256']} nonce={snap['snapshot_nonce']} -->\n"
    "- Loosens a deny or allow list: no - ok\n- Widens what a guard permits: no - ok\n"
    "- Touches customer data, billing or spend: no - ok\nProtected class: no - ok\nVERDICT: PASS\n"
).encode("utf-8")
def _build_cmds(frep_path):
    return [[
        sys.executable, os.path.join(root, "bin/fm-review-record.py"), "review",
        "--pr", url, "--head", head, "--verdict", "PASS", "--reader-model", "claude-sonnet-5-5[1m]",
        "--author-groups", json.dumps({"ship": ["gpt-5.1-codex"]}), "--covered-groups", json.dumps(["ship"]),
        "--report", frep_path, "--loosens-deny-allow-list", "no", "--widens-guard", "no",
        "--customer-data-billing-spend", "no", "--dod-grades-verified", "--skill-receipt-sha256", sess_sha,
    ]]
ok_tx, _, detail_tx = ar._commit_snapshot_pass_review(home, "t-d1", url, head, base, meta["worktree"], snap, rep_p, rep_bytes, _build_cmds)
assert ok_tx, detail_tx

# RC-D1-eval-plan-sha-drift-refusal: byte edit, symlink, unlink ('absent'), chmod 000 ('unreadable'), plus case_plan_sha/pre_code_check mtime
ep_sha_p.write_bytes(b"0" * 64 + b"  eval-plan.json\n")
err_byte = ar._verify_live_readiness_digests(home, "t-d1", rec, res, scopes)
assert err_byte and "eval_plan_sha" in err_byte, err_byte

ep_sha_p.unlink()
assert ar._snapshot_digest(ep_sha_p, False) == "absent"
err_abs = ar._verify_live_readiness_digests(home, "t-d1", rec, res, scopes)
assert err_abs and "eval_plan_sha" in err_abs, err_abs

ep_sha_p.symlink_to(rec / "eval-plan.json")
assert ar._snapshot_digest(ep_sha_p, False) == "unreadable"
err_sym = ar._verify_live_readiness_digests(home, "t-d1", rec, res, scopes)
assert err_sym and "eval_plan_sha" in err_sym, err_sym
ep_sha_p.unlink()

ep_sha_p.write_bytes(ep_orig_bytes)
os.chmod(ep_sha_p, 0o000)
assert ar._snapshot_digest(ep_sha_p, False) == "unreadable"
err_unr = ar._verify_live_readiness_digests(home, "t-d1", rec, res, scopes)
assert err_unr and "eval_plan_sha" in err_unr, err_unr
os.chmod(ep_sha_p, 0o644)
os.utime(ep_sha_p, ns=(ep_st.st_atime_ns, ep_st.st_mtime_ns + 5_000_000_000))

for fld, fname in (("case_plan_sha", "case-plan.sha256"), ("pre_code_check", "pre-code-check.md")):
    fp = rec / fname
    st_f = fp.stat()
    os.utime(fp, ns=(st_f.st_atime_ns, st_f.st_mtime_ns + 5_000_000_000))
    m_err = ar._verify_live_readiness_digests(home, "t-d1", rec, res, scopes)
    assert m_err and fld in m_err, (fld, m_err)
    os.utime(fp, ns=(st_f.st_atime_ns, st_f.st_mtime_ns))

# RC-D3-readiness-lock-busy: Row-2 task under concurrent flock on <task>.readiness.lock
bhome_p = pathlib.Path(busy_home_str)
saved_env = {k: os.environ.get(k) for k in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE")}
try:
    os.environ["FM_HOME"] = str(bhome_p)
    os.environ["FM_STATE_OVERRIDE"] = str(bhome_p / "state")
    os.environ["FM_DATA_OVERRIDE"] = str(bhome_p / "data")
    bhome_obj = ar.Home()
    bres = ar.verify_non_repair_readiness(
        bhome_obj, "t-busy", url, head, base, ar.Sidecar(bhome_obj, "t-busy", url),
        ar.read_meta(bhome_obj, "t-busy"), freeze=True,
    )
    assert bres["ok"] is False and "readiness lock busy" in bres["error"], bres
    assert not (bhome_obj.state / "t-busy.readiness-verified").exists()
finally:
    for k, v in saved_env.items():
        if v is None:
            os.environ.pop(k, None)
        else:
            os.environ[k] = v

# Single-fault sensitivity controls in disposable copies of fm-pr-auto-review.py
orig_src = (pathlib.Path(root) / "bin" / "fm-pr-auto-review.py").read_text(encoding="utf-8")
old_line = '"eval_plan_sha": (record_dir / "eval-plan.sha256", False),'
assert orig_src.count(old_line) == 1

# RC-D1-fault-no-mtime (DP-ar-eval-plan-sha-no-mtime)
m1_path = mut_dir / "ar_no_mtime.py"
m1_path.write_text(orig_src.replace(old_line, '"eval_plan_sha": (record_dir / "eval-plan.sha256", True),', 1), encoding="utf-8")
s1 = importlib.util.spec_from_file_location("ar_m1", str(m1_path))
ar_m1 = importlib.util.module_from_spec(s1); s1.loader.exec_module(ar_m1)
m1_err = ar_m1._verify_live_readiness_digests(home, "t-d1", rec, res, scopes)
assert m1_err and "eval_plan_sha" in m1_err, m1_err

# RC-D1-fault-drop-key (DP-ar-eval-plan-sha-byte-drift)
m2_path = mut_dir / "ar_drop_key.py"
m2_path.write_text(orig_src.replace(old_line, "", 1), encoding="utf-8")
s2 = importlib.util.spec_from_file_location("ar_m2", str(m2_path))
ar_m2 = importlib.util.module_from_spec(s2); s2.loader.exec_module(ar_m2)
ep_sha_p.write_bytes(b"f" * 64 + b"  eval-plan.json\n")
assert ar_m2._verify_live_readiness_digests(home, "t-d1", rec, res, scopes) is None
ep_sha_p.unlink()
assert ar_m2._verify_live_readiness_digests(home, "t-d1", rec, res, scopes) is None
ep_sha_p.write_bytes(ep_orig_bytes)
os.chmod(ep_sha_p, 0o000)
assert ar_m2._verify_live_readiness_digests(home, "t-d1", rec, res, scopes) is None
os.chmod(ep_sha_p, 0o644)
PY
  exec 5>&-; wait "$bpid" 2>/dev/null || true
  pass "D1 eval_plan_sha include_mtime=False, drift refusals, Row-2 busy flock, and 2 D1 fault controls hold"
}

test_D2_symlink_containment_and_custody() {
  [ "$(id -u)" -ne 0 ] || fail "D2 chmod 000 S-unreadable tests must not run as uid 0"
  local cdir="$TMP_ROOT/d2-case" pw_dir real_checker=""
  pw_dir=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
  for cand in \
    "/usr/local/share/firstmate/skills/eval-design/check_evidence.py" \
    "$ROOT/skills/eval-design/check_evidence.py" \
    "$ROOT/.agents/skills/eval-design/check_evidence.py" \
    "$pw_dir/.agents/skills/eval-design/check_evidence.py" \
    "$pw_dir/.gemini/skills/eval-design/check_evidence.py" \
    "$ROOT/tests/fixtures/eval-design/check_evidence.py"; do
    if [ -e "$cand" ]; then real_checker=$cand; break; fi
  done
  [ -n "$real_checker" ] || fail "D2 canonical check_evidence.py not found"
  rm -rf "$cdir"
  mkdir -p "$cdir"
  python3 - "$ROOT" "$GATE" "$cdir" "$real_checker" <<'PY' || fail "D2 symlink containment and custody assertions failed"
import hashlib, importlib.util, json, os, pathlib, shutil, stat, subprocess, sys

root = pathlib.Path(sys.argv[1])
gate_path = pathlib.Path(sys.argv[2])
cdir = pathlib.Path(sys.argv[3])
real_checker = pathlib.Path(sys.argv[4])
assert os.geteuid() != 0, "chmod 000 tests require non-root uid"

spec = importlib.util.spec_from_file_location("gr", str(gate_path))
gr = importlib.util.module_from_spec(spec); spec.loader.exec_module(gr)

def make_custody(base_dir):
    cust_root = base_dir / "config" / "eval-custody"
    ev_dir = cust_root / "ev-d2"
    cal_dir = ev_dir / "calibration"
    cal_dir.mkdir(parents=True, exist_ok=True)
    ho = b'{"id":"c1","prompt":"p1","expected":"pass"}\n{"id":"c2","prompt":"p2","expected":"reject"}\n'
    ak = json.dumps({
        "calibration": {"sc1": {"green_ref": "pass", "green_alt_ref": "pass", "red_ref": "reject", "red_superficial_ref": "reject"}},
        "calibration_negative_controls": ["nc1"],
        "cases": {"c1": {"expected": "pass"}, "c2": {"expected": "reject"}},
    }).encode("utf-8") + b"\n"
    rb = b"# Strict rubric\n"
    wl = (
        b'{"id":"green_ref","expected":"pass"}\n'
        b'{"id":"green_alt_ref","expected":"pass"}\n'
        b'{"id":"red_ref","expected":"reject"}\n'
        b'{"id":"red_superficial_ref","expected":"reject"}\n'
        b'{"id":"nc1","expected":"reject"}\n'
    )
    (ev_dir / "held-out-cases.jsonl").write_bytes(ho)
    (ev_dir / "answer-key.json").write_bytes(ak)
    (ev_dir / "rubric.md").write_bytes(rb)
    (cal_dir / "witnesses.jsonl").write_bytes(wl)
    os.chmod(cust_root, 0o700); os.chmod(ev_dir, 0o700); os.chmod(cal_dir, 0o700)
    for fp in (ev_dir / "held-out-cases.jsonl", ev_dir / "answer-key.json", ev_dir / "rubric.md", cal_dir / "witnesses.jsonl"):
        os.chmod(fp, 0o600)
    return cust_root, {"ho": ho, "ak": ak, "rb": rb}

def git_cmd(repo, *args, stdin_bytes=None, check=True, env_extra=None):
    env = gr.clean_git_env()
    if env_extra:
        env.update(env_extra)
    p = subprocess.run(
        ["git", "-C", str(repo), "-c", "user.name=Firstmate Tests", "-c", "user.email=tests@example.invalid", *args],
        input=stdin_bytes, capture_output=True, check=False, env=env,
    )
    if check and p.returncode != 0:
        raise RuntimeError(f"git {args} failed: {p.stderr.decode('utf-8', 'replace')}")
    return p

def init_repo(repo):
    repo.mkdir(parents=True, exist_ok=True)
    git_cmd(repo, "init", "-q", "-b", "main")
    return repo

def hash_obj(repo, data_bytes):
    return git_cmd(repo, "hash-object", "-w", "--stdin", stdin_bytes=data_bytes).stdout.decode("ascii").strip()

def build_mktree(repo, tree_spec):
    # tree_spec: nested dict {bytes_name: (mode_str, obj_type, oid_str) | subdict}
    lines = []
    for name_b, val in sorted(tree_spec.items(), key=lambda kv: kv[0]):
        if isinstance(val, dict):
            sub_oid = build_mktree(repo, val)
            lines.append(b"040000 tree " + sub_oid.encode("ascii") + b"\t" + name_b)
        else:
            mode_s, otype_s, oid_s = val
            lines.append(f"{mode_s} {otype_s} {oid_s}\t".encode("ascii") + name_b)
    payload = b"".join(ln + b"\n" for ln in lines)
    return git_cmd(repo, "mktree", stdin_bytes=payload).stdout.decode("ascii").strip()

def commit_flat_tree(repo, entries, parent=None, branch="main", commit_epoch=1700000100):
    # entries: list of (path_bytes_or_str, mode_str, obj_type, raw_bytes_or_oid_str)
    tree_dict = {}
    for raw_p, mode_s, otype_s, data in entries:
        p_b = raw_p.encode("utf-8") if isinstance(raw_p, str) else raw_p
        parts = p_b.split(b"/")
        cur = tree_dict
        for seg in parts[:-1]:
            cur = cur.setdefault(seg, {})
        if isinstance(data, dict):
            cur[parts[-1]] = data
        elif otype_s == "blob":
            oid = hash_obj(repo, data if isinstance(data, bytes) else data.encode("utf-8"))
            cur[parts[-1]] = (mode_s, otype_s, oid)
        elif otype_s == "tree":
            oid = data if isinstance(data, str) else build_mktree(repo, {})
            cur[parts[-1]] = (mode_s, otype_s, oid)
        else:
            cur[parts[-1]] = (mode_s, otype_s, data)
    root_tree = build_mktree(repo, tree_dict)
    args = ["commit-tree", root_tree, "-m", "fixture"]
    if parent:
        args.extend(["-p", parent])
    c_sha = git_cmd(
        repo, *args,
        env_extra={"GIT_AUTHOR_DATE": f"{commit_epoch} +0000", "GIT_COMMITTER_DATE": f"{commit_epoch} +0000"},
    ).stdout.decode("ascii").strip()
    git_cmd(repo, "update-ref", f"refs/heads/{branch}", c_sha)
    return c_sha

def check_repo(cust_root, rec_dir, repo, head="HEAD"):
    return gr._load_eval_custody(cust_root, "ev-d2", repo, rec_dir, head)

cust_root, cust_bytes = make_custody(cdir)
rec_dir = cdir / "rec"; rec_dir.mkdir()

# 1. RC-D2-happy-depth1 + S-moving-inputs OS disk symlink tampering + CLI check --scope strict
r_happy = init_repo(cdir / "repo-happy")
c_base = commit_flat_tree(r_happy, [
    ("README.md", "100644", "blob", b"# happy\n"),
    (".claude/mods/calm/a.ts", "100644", "blob", b"export const a = 1;\n"),
    (".claude/mods/calm/run.sh", "100755", "blob", b"#!/bin/sh\necho ok\n"),
    (".agents/skills/calm", "120000", "blob", b"../../.claude/mods/calm"),
    (".pi/ext/a.ts", "120000", "blob", b"../../.claude/mods/calm/a.ts"),
    ("scripts/run.sh", "100755", "blob", b"#!/bin/sh\n"),
    ("exec-link", "120000", "blob", b"scripts/run.sh"),
    ("dir[1]/real.txt", "100644", "blob", b"lit\n"),
    ("link-bracket", "120000", "blob", b"dir[1]/real.txt"),
    ("docs/glob*file.md", "100644", "blob", b"glob\n"),
    ("link-glob", "120000", "blob", b"docs/glob*file.md"),
    ("caf\u00e9/doc.md", "100644", "blob", b"nfc\n"),
    ("link-nfc", "120000", "blob", "caf\u00e9/doc.md".encode("utf-8")),
])
# Dirty disk working tree OS symlinks outside index (S-moving-inputs)
(r_happy / "os-evil-sym").symlink_to("/etc/passwd")
(r_happy / "exec-link").symlink_to("/etc/shadow")
info, err = check_repo(cust_root, rec_dir, r_happy, c_base)
assert info is not None and err is None, err

# Also exercise full `fm-guard-readiness.py check --scope strict --eval-scope strict --require-seal` CLI on r_happy (passing happy tree)
c_head = commit_flat_tree(r_happy, [
    ("README.md", "100644", "blob", b"# happy\n"),
    (".claude/mods/calm/a.ts", "100644", "blob", b"export const a = 1;\n"),
    (".claude/mods/calm/run.sh", "100755", "blob", b"#!/bin/sh\necho ok\n"),
    (".agents/skills/calm", "120000", "blob", b"../../.claude/mods/calm"),
    (".pi/ext/a.ts", "120000", "blob", b"../../.claude/mods/calm/a.ts"),
    ("scripts/run.sh", "100755", "blob", b"#!/bin/sh\n"),
    ("exec-link", "120000", "blob", b"scripts/run.sh"),
    ("dir[1]/real.txt", "100644", "blob", b"lit\n"),
    ("link-bracket", "120000", "blob", b"dir[1]/real.txt"),
    ("docs/glob*file.md", "100644", "blob", b"glob\n"),
    ("link-glob", "120000", "blob", b"docs/glob*file.md"),
    ("caf\u00e9/doc.md", "100644", "blob", b"nfc\n"),
    ("link-nfc", "120000", "blob", "caf\u00e9/doc.md".encode("utf-8")),
    ("bin/fm-happy-guard.py", "100644", "blob", b"def guard_fn():\n    return True\n"),
], parent=c_base, commit_epoch=1700000100)
cli_home = cdir / "cli-happy"
(cli_home / "data" / "t-cli").mkdir(parents=True)
(cli_home / "state").mkdir(parents=True)
(cli_home / "config").mkdir(parents=True)
shutil.copytree(cust_root, cli_home / "config" / "eval-custody")
os.chmod(cli_home / "config" / "eval-custody", 0o700)
os.chmod(cli_home / "config" / "eval-custody" / "ev-d2", 0o700)
os.chmod(cli_home / "config" / "eval-custody" / "ev-d2" / "calibration", 0o700)
cfg_p = cli_home / "cfg.md"; cfg_p.write_text("# cfg\n", encoding="utf-8")
chk_sha = hashlib.sha256(real_checker.read_bytes()).hexdigest()
(cli_home / "config" / "eval-checker.sha256").write_text(f"{chk_sha}  check_evidence.py\n", encoding="utf-8")
os.chmod(cli_home / "config" / "eval-checker.sha256", 0o444)
rec_cli = cli_home / "data" / "t-cli"
(rec_cli / "design.md").write_text("# Design\nHarm: irreversible.\n", encoding="utf-8")
(rec_cli / "case-plan.md").write_text("# Case\n", encoding="utf-8")
plan_obj = {"schema":"fm-case-plan.v1","callers":["bin/fm-happy-guard.py"],"routes":["CLI"],"states":["odd_shape"],"contract_criteria":[{"id":"C1","description":"happy"}],"required_cases":[{"id":"R1","source":"C1","description":"happy"}],"decision_points":[{"id":"D1","location":"bin/fm-happy-guard.py::guard_fn","branch":"ok"}]}
(rec_cli / "case-plan.json").write_text(json.dumps(plan_obj), encoding="utf-8")
psha = hashlib.sha256((rec_cli / "case-plan.json").read_bytes()).hexdigest()
dsha = hashlib.sha256((rec_cli / "design.md").read_bytes()).hexdigest()
(rec_cli / "case-plan.sha256").write_text(f"{psha}  case-plan.json\n", encoding="utf-8")
ho_dig = info["digests"]["held_out_digest"]
ak_dig = info["digests"]["answer_key_sha256"]
rb_dig = info["digests"]["rubric_sha256"]
cal_dig = info["digests"]["calibration_digest"]
ep_obj = {"eval_id":"ev-d2","decision":"promote","oracle_source":"human-curated","expected_config":"cfg-1","held_out_digest":ho_dig,"answer_key_sha256":ak_dig,"rubric_sha256":rb_dig,"calibration_digest":cal_dig,"min_itt_pass_rate":1.0,"dev_case_ids":["dev1"],"held_out_case_ids":["c1","c2"],"scorers":["sc1"],"required_cases":{"c1":{"kind":"real_failure","expect":"pass","scorers":["sc1"]},"c2":{"kind":"counterpart","expect":"reject","scorers":["sc1"]}}}
(rec_cli / "eval-plan.json").write_text(json.dumps(ep_obj), encoding="utf-8")
ep_sha = hashlib.sha256((rec_cli / "eval-plan.json").read_bytes()).hexdigest()
(rec_cli / "eval-plan.sha256").write_text(f"{ep_sha}  eval-plan.json\n", encoding="utf-8")
(rec_cli / "pre-code-check.md").write_text(f"Model: claude-sonnet-5-5[1m]\nVerdict: PASS\nPlan-SHA256: {psha}\nEval-Plan-SHA256: {ep_sha}\nDesign-SHA256: {dsha}\n", encoding="utf-8")
for n in ("case-plan.json","case-plan.sha256","eval-plan.json","eval-plan.sha256","design.md","pre-code-check.md"):
    os.utime(rec_cli / n, (1700000000, 1700000000))
pre_sha = hashlib.sha256((rec_cli / "pre-code-check.md").read_bytes()).hexdigest()
sess_cli = cli_home / "state" / "t-cli.pre-code-session-r1.jsonl"
sess_cli.write_text("\n".join([
    json.dumps({"type":"user","message":{"role":"user","content":f"task=t-cli Plan-SHA256: {psha} Eval-Plan-SHA256: {ep_sha} Design-SHA256: {dsha}"}}),
    json.dumps({"type":"assistant","message":{"role":"assistant","model":"claude-sonnet-5-5[1m]","content":[{"type":"text","text":"Verdict: PASS"}]}}),
]) + "\n", encoding="utf-8")
sess_sha = hashlib.sha256(sess_cli.read_bytes()).hexdigest()
seal_doc = {"schema":"fm-pre-code-seal.v1","task_id":"t-cli","seal_kind":"pre-code","base_sha_at_seal":c_base,"head_commits_at_seal":0,"pre_code_clean_worktree":True,"sealed_epoch":1700000050,"case_plan_sha256":psha,"eval_plan_sha256":ep_sha,"design_sha256":dsha,"pre_code_check_sha256":pre_sha,"round":1,"pre_code_verdict":"PASS","authenticated_served_models":["claude-sonnet-5-5[1m]"],"session_receipt_path":str(sess_cli),"session_receipt_sha256":sess_sha,"held_out_digest":ho_dig,"answer_key_sha256":ak_dig,"rubric_sha256":rb_dig,"calibration_digest":cal_dig,"eval_checker_sha256":chk_sha}
(cli_home / "state" / "t-cli.pre-code-seal.json").write_text(json.dumps(seal_doc), encoding="utf-8")
c_head_tree = git_cmd(r_happy, "rev-parse", "--verify", f"{c_head}^{{tree}}").stdout.decode("ascii").strip()
rcpt_doc = {"schema":"fm-eval-runner-receipt.v1","eval_id":"ev-d2","plan_sha256":ep_sha,"revision":c_head,"surface_tree_sha":c_head_tree,"config":"cfg-1","held_out_digest":ho_dig,"answer_key_sha256":ak_dig,"rubric_sha256":rb_dig,"calibration_digest":cal_dig,"run_id":"eval-run-cli","exit_status":0,"stderr_tail":"","contaminated":False,"assigned_runs":2,"completed_runs":2,"passing_runs":2,"error_runs":0,"decision_verdict":"promote","calibration":{"sc1":{"green_status":"pass","green_ref":"eval-run-cli#sc1-green-ref","green_alt_ref":"eval-run-cli#sc1-green-alt-ref","red_status":"reject","red_ref":"eval-run-cli#sc1-red-ref","red_superficial_ref":"eval-run-cli#sc1-red-superficial-ref"}},"calibration_negative_controls":{"ok":True,"checked":1,"failures":[]},"results":{"c1":{"status":"pass","observation":"clean","run_ref":"eval-run-cli#c1"},"c2":{"status":"pass","observation":"clean","run_ref":"eval-run-cli#c2"}}}
(cli_home / "state" / "t-cli.eval-runner-receipt.json").write_text(json.dumps(rcpt_doc), encoding="utf-8")
os.chmod(cli_home / "state" / "t-cli.eval-runner-receipt.json", 0o444)
(cli_home / "state" / "t-cli.meta").write_text("kind=ship\nmodel=gpt-5.1-codex\nguard_design_scope=strict\neval_design_scope=strict\n", encoding="utf-8")
rd_obj = {"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":c_base,"head_sha":c_head,"plan_sha256":psha,"eval_plan_sha256":ep_sha,"eval_run_id":"eval-run-cli","config_sha256":hashlib.sha256(cfg_p.read_bytes()).hexdigest(),"harm_record":"design.md:2","author_models":["gpt-5.1-codex"],"late_plan":False,"late_reason":"","pre_code_probe":{"command":"true","observed":"ok"},"criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t","observed":"ok","result":"pass"}],"decision_point_faults":[{"decision_id":"D1","location":"bin/fm-happy-guard.py::guard_fn","branch":"ok","fault_kind":"absent","test_command":"t","observed":"fail","result":"pass","control_command":"c","control_observed":"ok"}]}
(rec_cli / "readiness.json").write_text(json.dumps(rd_obj), encoding="utf-8")
cli_env = {**os.environ, "FM_HOME": str(cli_home), "FM_STATE_OVERRIDE": str(cli_home / "state"), "FM_CONFIG_OVERRIDE": str(cli_home / "config")}
cli_proc = subprocess.run([sys.executable, str(gate_path), "check", "--scope", "strict", "--eval-scope", "strict", "--require-seal", "--json", "--record-dir", str(rec_cli), "--repo-dir", str(r_happy), "--base", c_base, "--head", c_head, "--task-id", "t-cli", "--state-dir", str(cli_home / "state"), "--config-file", str(cfg_p)], capture_output=True, text=True, env=cli_env)
assert cli_proc.returncode == 0 and json.loads(cli_proc.stdout)["ok"] is True and "eval" in json.loads(cli_proc.stdout)["active_rows"], cli_proc.stdout + cli_proc.stderr

# 2. RC-D2-head-topology-and-alias-boundary: (a) synthetic + live HEAD, (b) non-canonical dir alias, (c1) & (c2) separate commits
r_top = init_repo(cdir / "repo-top")
c_top_a = commit_flat_tree(r_top, [
    (".claude/mods/firstmate-calm/SKILL.md", "100644", "blob", b"# calm\n"),
    (".claude/mods/firstmate-calm/lib/fm-calm-preservation.ts", "100644", "blob", b"export const p = 1;\n"),
    (".claude/mods/firstmate-calm/lib/fm-calm-working-ship-sprite.ts", "100644", "blob", b"export const s = 1;\n"),
    (".agents/skills/firstmate-calm", "120000", "blob", b"../../.claude/mods/firstmate-calm"),
    (".claude/skills", "120000", "blob", b"../.agents/skills"),
    (".pi/extensions/lib/fm-calm-preservation.ts", "120000", "blob", b"../../../.claude/mods/firstmate-calm/lib/fm-calm-preservation.ts"),
    (".pi/extensions/lib/fm-calm-working-ship-sprite.ts", "120000", "blob", b"../../../.claude/mods/firstmate-calm/lib/fm-calm-working-ship-sprite.ts"),
])
assert check_repo(cust_root, rec_dir, r_top, c_top_a)[1] is None
# Live firstmate HEAD^{tree} probe
live_info, live_err = gr._load_eval_custody(cust_root, "ev-d2", root, rec_dir, "HEAD")
assert live_info is not None and live_err is None, live_err

c_top_b = commit_flat_tree(r_top, [
    (".claude/mods/firstmate-calm/SKILL.md", "100644", "blob", b"# calm\n"),
    (".agents/skills/firstmate-calm", "120000", "blob", b"../../.claude/mods/firstmate-calm"),
    ("other/skills", "120000", "blob", b"../.agents/skills"),
])
_, err_b = check_repo(cust_root, rec_dir, r_top, c_top_b)
assert err_b and "anti-contamination refusal" in err_b and "contains nested symlink" in err_b, err_b

c_top_c1 = commit_flat_tree(r_top, [
    ("real.md", "100644", "blob", b"ok\n"),
    ("dir_with_sym/deep", "120000", "blob", b"../real.md"),
    (".agents/skills/sub", "120000", "blob", b"../../dir_with_sym"),
    (".claude/skills", "120000", "blob", b"../.agents/skills"),
])
_, err_c1 = check_repo(cust_root, rec_dir, r_top, c_top_c1)
assert err_c1 and "contains nested symlink" in err_c1, err_c1
# Direct single-entry check on .claude/skills (with and without norm_entries)
c1_ls = gr.git_run_bytes(r_top, "--literal-pathspecs", "ls-tree", "-r", "-t", "-z", c_top_c1)
c1_exact = {}
for raw_rec in c1_ls.stdout.split(b"\x00"):
    if not raw_rec:
        continue
    hp, _, pb = raw_rec.partition(b"\t")
    m, t, o = hp.decode("ascii").split(" ")
    p = pb.decode("utf-8")
    c1_exact[p] = (m, t, o, p)
c1_tree, _ = gr._iter_repo_tree(r_top, c_top_c1)
c1_norm = {}
for p, e in c1_exact.items():
    c1_norm.setdefault(gr.normalize_repo_path(p), []).append(e)
d_c1_omitted = gr._check_repo_symlink_entry(r_top, ".claude/skills", c1_exact[".claude/skills"], set(), head=c_top_c1, tree=c1_tree, exact_tree=c1_exact)
d_c1_passed = gr._check_repo_symlink_entry(r_top, ".claude/skills", c1_exact[".claude/skills"], set(), head=c_top_c1, tree=c1_tree, exact_tree=c1_exact, norm_entries=c1_norm)
assert d_c1_omitted and "canonical skill-root alias" in d_c1_omitted and "contains nested symlink" in d_c1_omitted, d_c1_omitted
assert d_c1_passed and "canonical skill-root alias" in d_c1_passed, d_c1_passed

c_top_c2 = commit_flat_tree(r_top, [
    ("ok.md", "100644", "blob", b"ok\n"),
    (".agents/skills/back", "120000", "blob", b"../../.claude/skills"),
    (".claude/skills", "120000", "blob", b"../.agents/skills"),
])
_, err_c2 = check_repo(cust_root, rec_dir, r_top, c_top_c2)
assert err_c2 and "chained symlink target" in err_c2, err_c2
c2_ls = gr.git_run_bytes(r_top, "--literal-pathspecs", "ls-tree", "-r", "-t", "-z", c_top_c2)
c2_exact = {}
for raw_rec in c2_ls.stdout.split(b"\x00"):
    if not raw_rec:
        continue
    hp, _, pb = raw_rec.partition(b"\t")
    m, t, o = hp.decode("ascii").split(" ")
    p = pb.decode("utf-8")
    c2_exact[p] = (m, t, o, p)
c2_tree, _ = gr._iter_repo_tree(r_top, c_top_c2)
d_c2_omitted = gr._check_repo_symlink_entry(r_top, ".claude/skills", c2_exact[".claude/skills"], set(), head=c_top_c2, tree=c2_tree, exact_tree=c2_exact)
assert d_c2_omitted and "canonical skill-root alias" in d_c2_omitted and "chained symlink target" in d_c2_omitted, d_c2_omitted

# 3. RC-D2-head-commit-pinning (poisoned C1 -> clean C2 AND clean C1 -> poisoned C2 on first ls-tree)
r_pin = init_repo(cdir / "repo-pin")
c_pois = commit_flat_tree(r_pin, [("real.md", "100644", "blob", b"ok\n"), ("b", "120000", "blob", b"real.md"), ("a", "120000", "blob", b"b")])
c_clean = commit_flat_tree(r_pin, [("real.md", "100644", "blob", b"ok\n")], parent=c_pois)
real_git = shutil.which("git")
shim_dir = cdir / "pin-shim"; shim_dir.mkdir()
marker_f = cdir / "pin-fired"
shim_git = shim_dir / "git"
shim_git.write_text(
    "#!/usr/bin/env bash\n"
    f'REAL_GIT="{real_git}"\n'
    'case " $* " in *" ls-tree "*) \n'
    '  if [ ! -e "$FM_SHIM_MARKER" ]; then\n'
    '    : > "$FM_SHIM_MARKER"\n'
    '    "$REAL_GIT" -C "$FM_SHIM_REPO" update-ref HEAD "$FM_SHIM_TARGET"\n'
    '  fi ;;\nesac\n'
    'exec "$REAL_GIT" "$@"\n',
    encoding="utf-8",
)
os.chmod(shim_git, 0o755)
old_path = os.environ["PATH"]
try:
    git_cmd(r_pin, "update-ref", "HEAD", c_pois)
    marker_f.unlink(missing_ok=True)
    os.environ["PATH"] = f"{shim_dir}:{old_path}"
    os.environ["FM_SHIM_MARKER"] = str(marker_f)
    os.environ["FM_SHIM_REPO"] = str(r_pin)
    os.environ["FM_SHIM_TARGET"] = c_clean
    _, err_pin_bad = check_repo(cust_root, rec_dir, r_pin, "HEAD")
    assert err_pin_bad and "chained symlink target" in err_pin_bad and marker_f.exists(), (err_pin_bad, marker_f.exists())
    # Paired green twin: C1 clean, C2 poisoned
    os.environ["PATH"] = old_path
    git_cmd(r_pin, "update-ref", "HEAD", c_clean)
    marker_f.unlink(missing_ok=True)
    os.environ["PATH"] = f"{shim_dir}:{old_path}"
    os.environ["FM_SHIM_TARGET"] = c_pois
    info_pin_ok, err_pin_ok = check_repo(cust_root, rec_dir, r_pin, "HEAD")
    assert info_pin_ok is not None and err_pin_ok is None and marker_f.exists(), (info_pin_ok, err_pin_ok)
finally:
    os.environ["PATH"] = old_path
    for k in ("FM_SHIM_MARKER", "FM_SHIM_REPO", "FM_SHIM_TARGET"):
        os.environ.pop(k, None)

# 4. RC-D2-neg-b1-case-colliding-entry (B1: Link 120000 + link 100644)
r_b1 = init_repo(cdir / "repo-b1")
c_b1_1 = commit_flat_tree(r_b1, [("Link", "120000", "blob", b"/etc/passwd"), ("link", "100644", "blob", b"harmless")])
_, err_b1_1 = check_repo(cust_root, rec_dir, r_b1, c_b1_1)
assert err_b1_1 and "anti-contamination refusal" in err_b1_1 and "ambiguous normalized symlink collision" in err_b1_1, err_b1_1
c_b1_2 = commit_flat_tree(r_b1, [("Link", "120000", "blob", cust_bytes["ho"]), ("link", "100644", "blob", b"harmless")])
_, err_b1_2 = check_repo(cust_root, rec_dir, r_b1, c_b1_2)
assert err_b1_2 and "anti-contamination refusal" in err_b1_2, err_b1_2

# 5. RC-D2-neg-b2-interior-dotdot
r_b2 = init_repo(cdir / "repo-b2")
c_b2_1 = commit_flat_tree(r_b2, [
    ("z/keep.txt", "100644", "blob", b"z\n"), ("q", "100644", "blob", b"q\n"),
    ("a/b/c/l", "120000", "blob", b"../../../z"), ("a/b/c/x", "120000", "blob", b"l/../../../../q"),
])
_, err_b2_1 = check_repo(cust_root, rec_dir, r_b2, c_b2_1)
assert err_b2_1 and "anti-contamination refusal" in err_b2_1 and "traverses non-directory ancestor" in err_b2_1, err_b2_1
c_b2_2 = commit_flat_tree(r_b2, [
    ("real_dir/f.md", "100644", "blob", b"ok\n"), ("real.md", "100644", "blob", b"ok\n"),
    ("link_dir", "120000", "blob", b"real_dir"), ("x", "120000", "blob", b"link_dir/../real.md"),
])
_, err_b2_2 = check_repo(cust_root, rec_dir, r_b2, c_b2_2)
assert err_b2_2 and "anti-contamination refusal" in err_b2_2 and "traverses non-directory ancestor" in err_b2_2, err_b2_2
c_b2_3 = commit_flat_tree(r_b2, [("real.md", "100644", "blob", b"ok\n"), ("x", "120000", "blob", b"missing_dir/../real.md")])
_, err_b2_3 = check_repo(cust_root, rec_dir, r_b2, c_b2_3)
assert err_b2_3 and "anti-contamination refusal" in err_b2_3 and "dangling symlink" in err_b2_3, err_b2_3

# 6. RC-D2-neg-a-chained-target & RC-D2-neg-a-dir-descendant
r_a = init_repo(cdir / "repo-a")
c_a1 = commit_flat_tree(r_a, [("real.md", "100644", "blob", b"ok\n"), ("b", "120000", "blob", b"real.md"), ("a", "120000", "blob", b"b")])
_, err_a1 = check_repo(cust_root, rec_dir, r_a, c_a1)
assert err_a1 and "anti-contamination refusal" in err_a1 and "chained symlink target" in err_a1, err_a1
c_a2 = commit_flat_tree(r_a, [("real.md", "100644", "blob", b"ok\n"), ("target_dir/child", "120000", "blob", b"../real.md"), ("dir_sym", "120000", "blob", b"target_dir")])
_, err_a2 = check_repo(cust_root, rec_dir, r_a, c_a2)
assert err_a2 and "anti-contamination refusal" in err_a2 and "contains nested symlink" in err_a2, err_a2

# 7. RC-D2-neg-b-ancestor-traversal (N-A covered cleanly: 100644 Link_Dir E2E + 120000 Link_Dir E2E & direct)
r_anc = init_repo(cdir / "repo-anc")
c_anc1 = commit_flat_tree(r_anc, [("real_dir/real.md", "100644", "blob", b"ok\n"), ("link_dir", "120000", "blob", b"real_dir"), ("x", "120000", "blob", b"link_dir/real.md")])
assert "traverses non-directory ancestor" in (check_repo(cust_root, rec_dir, r_anc, c_anc1)[1] or "")
c_anc2a = commit_flat_tree(r_anc, [("Link_Dir", "100644", "blob", b"reg\n"), ("link_dir/real.md", "100644", "blob", b"ok\n"), ("x", "120000", "blob", b"link_dir/real.md")])
assert "traverses non-directory ancestor" in (check_repo(cust_root, rec_dir, r_anc, c_anc2a)[1] or "")
c_anc2b = commit_flat_tree(r_anc, [("real_dir/real.md", "100644", "blob", b"ok\n"), ("Link_Dir", "120000", "blob", b"real_dir"), ("link_dir/real.md", "100644", "blob", b"ok\n"), ("x", "120000", "blob", b"link_dir/real.md")])
assert "ambiguous normalized symlink collision" in (check_repo(cust_root, rec_dir, r_anc, c_anc2b)[1] or "")
c_anc2b_ls = gr.git_run_bytes(r_anc, "--literal-pathspecs", "ls-tree", "-r", "-t", "-z", c_anc2b)
c_anc2b_ex = {pb.decode("utf-8"): (*hp.decode("ascii").split(" "), pb.decode("utf-8")) for raw in c_anc2b_ls.stdout.split(b"\x00") if raw for hp, _, pb in [raw.partition(b"\t")]}
assert "traverses non-directory ancestor" in (gr._check_repo_symlink_entry(r_anc, "x", c_anc2b_ex["x"], set(), head=c_anc2b, exact_tree=c_anc2b_ex) or "")
c_anc3 = commit_flat_tree(r_anc, [("docs/real.md", "100644", "blob", b"ok\n"), ("Docs/real.md", "100644", "blob", b"ok2\n"), ("x", "120000", "blob", b"docs/real.md")])
assert "ambiguous normalized symlink collision" in (check_repo(cust_root, rec_dir, r_anc, c_anc3)[1] or "")
c_anc4a = commit_flat_tree(r_anc, [("docs/ok.md", "100644", "blob", b"ok\n"), ("Link_Dir", "100644", "blob", b"reg\n"), ("link_dir/y", "120000", "blob", b"../docs/ok.md")])
assert "traverses non-directory ancestor" in (check_repo(cust_root, rec_dir, r_anc, c_anc4a)[1] or "")
c_anc4b = commit_flat_tree(r_anc, [("real_dir/r.md", "100644", "blob", b"ok\n"), ("docs/ok.md", "100644", "blob", b"ok\n"), ("Link_Dir", "120000", "blob", b"real_dir"), ("link_dir/y", "120000", "blob", b"../docs/ok.md")])
assert "ambiguous normalized symlink collision" in (check_repo(cust_root, rec_dir, r_anc, c_anc4b)[1] or "")
c_anc4b_ls = gr.git_run_bytes(r_anc, "--literal-pathspecs", "ls-tree", "-r", "-t", "-z", c_anc4b)
c_anc4b_ex = {pb.decode("utf-8"): (*hp.decode("ascii").split(" "), pb.decode("utf-8")) for raw in c_anc4b_ls.stdout.split(b"\x00") if raw for hp, _, pb in [raw.partition(b"\t")]}
assert "traverses non-directory ancestor" in (gr._check_repo_symlink_entry(r_anc, "link_dir/y", c_anc4b_ex["link_dir/y"], set(), head=c_anc4b, exact_tree=c_anc4b_ex) or "")

# 8. RC-D2-neg-c-dangling-and-special (1)-(8) including NFD via -c core.precomposeunicode=false update-index --index-info
r_c = init_repo(cdir / "repo-c")
c_c1 = commit_flat_tree(r_c, [("dir/keep.md", "100644", "blob", b"k\n"), ("d", "120000", "blob", b"dir/missing.md")])
(r_c / "dir").mkdir(exist_ok=True); (r_c / "dir" / "missing.md").write_text("disk only\n", encoding="utf-8")
assert "dangling symlink" in (check_repo(cust_root, rec_dir, r_c, c_c1)[1] or "")
c_c2 = commit_flat_tree(r_c, [("empty_dir", "040000", "tree", {}), ("s", "120000", "blob", b"empty_dir")])
assert "is empty" in (check_repo(cust_root, rec_dir, r_c, c_c2)[1] or "")
c_c3 = commit_flat_tree(r_c, [("ok.md", "100644", "blob", b"ok\n"), ("s", "120000", "blob", b".")])
assert "targets repository root '.'" in (check_repo(cust_root, rec_dir, r_c, c_c3)[1] or "")
c_c4a = commit_flat_tree(r_c, [("submod", "160000", "commit", "a" * 40), ("s", "120000", "blob", b"submod")])
assert "unsupported target mode" in (check_repo(cust_root, rec_dir, r_c, c_c4a)[1] or "")
c_c4b = commit_flat_tree(r_c, [("ok.md", "100644", "blob", b"ok\n"), ("submod", "160000", "commit", "a" * 40)])
assert "is not a blob" in (check_repo(cust_root, rec_dir, r_c, c_c4b)[1] or "")
c_c4c = commit_flat_tree(r_c, [("dir_with_submod/file.txt", "100644", "blob", b"f\n"), ("dir_with_submod/sub", "160000", "commit", "a" * 40), ("s", "120000", "blob", b"dir_with_submod")])
assert "unsupported target mode" in (check_repo(cust_root, rec_dir, r_c, c_c4c)[1] or "")
c_c5 = commit_flat_tree(r_c, [("docs/Real.md", "100644", "blob", b"R\n"), ("s", "120000", "blob", b"docs/real.md")])
assert "dangling symlink" in (check_repo(cust_root, rec_dir, r_c, c_c5)[1] or "")
c_c6a = commit_flat_tree(r_c, [("docs/a.md", "100644", "blob", b"a\n"), ("s", "120000", "blob", b"docs/*.md")])
assert "dangling symlink" in (check_repo(cust_root, rec_dir, r_c, c_c6a)[1] or "")
c_c6b = commit_flat_tree(r_c, [("docs/file1.md", "100644", "blob", b"1\n"), ("s", "120000", "blob", b"docs/file[1].md")])
assert "dangling symlink" in (check_repo(cust_root, rec_dir, r_c, c_c6b)[1] or "")
# (7) NFD final-segment via git -c core.precomposeunicode=false update-index --index-info
nfd_repo = init_repo(cdir / "repo-nfd")
nfd_blob = hash_obj(nfd_repo, b"nfd\n")
nfc_sym_blob = hash_obj(nfd_repo, "../caf\u00e9/r\u00e9al.md".encode("utf-8"))
idx_lines = (
    f"100644 {nfd_blob}\t".encode("ascii") + "caf\u00e9/re\u0301al.md".encode("utf-8") + b"\n"
    + f"120000 {nfc_sym_blob}\tsub/s\n".encode("ascii")
)
git_cmd(nfd_repo, "-c", "core.precomposeunicode=false", "update-index", "--index-info", stdin_bytes=idx_lines)
nfd_tree = git_cmd(nfd_repo, "write-tree").stdout.decode("ascii").strip()
c_c7 = git_cmd(nfd_repo, "commit-tree", nfd_tree, "-m", "nfd").stdout.decode("ascii").strip()
raw_ls = git_cmd(nfd_repo, "-c", "core.quotePath=false", "ls-tree", "-r", "-z", c_c7).stdout
assert "caf\u00e9/re\u0301al.md".encode("utf-8") in raw_ls, raw_ls
assert "dangling symlink" in (check_repo(cust_root, rec_dir, nfd_repo, c_c7)[1] or "")
c_c8 = commit_flat_tree(r_c, [("a/b.txt", "100644", "blob", b"ok\n"), ("s", "120000", "blob", b"a//b")])
assert "invalid empty path segment" in (check_repo(cust_root, rec_dir, r_c, c_c8)[1] or "")

# 9. RC-D2-neg-d-boundary-custody-gitfault + N-E non-UTF8 path
r_d = init_repo(cdir / "repo-d")
for tgt in (b"../../outside", b"../ok.md"):
    c_esc = commit_flat_tree(r_d, [("ok.md", "100644", "blob", b"ok\n"), ("s", "120000", "blob", tgt)])
    assert "escapes repository root" in (check_repo(cust_root, rec_dir, r_d, c_esc)[1] or "")
for tgt in (b"/etc/passwd", b"\\\\etc\\\\passwd"):
    c_abs = commit_flat_tree(r_d, [("s", "120000", "blob", tgt)])
    assert "absolute symlink target forbidden" in (check_repo(cust_root, rec_dir, r_d, c_abs)[1] or "")
for tgt in (b"", b"a\nb", b"a\tb", b"a\x7fb"):
    c_ctl = commit_flat_tree(r_d, [("s", "120000", "blob", tgt)])
    assert "invalid empty or control symlink target" in (check_repo(cust_root, rec_dir, r_d, c_ctl)[1] or "")
c_nonutf = commit_flat_tree(r_d, [("s", "120000", "blob", b"\xff\xfe/bad")])
assert "non-UTF8 symlink target" in (check_repo(cust_root, rec_dir, r_d, c_nonutf)[1] or "")
for tgt in (b"../eval-custody/x", b"..\\eval-custody\\x"):
    c_cust = commit_flat_tree(r_d, [("s", "120000", "blob", tgt)])
    assert "custody symlink target committed" in (check_repo(cust_root, rec_dir, r_d, c_cust)[1] or "")
c_cust_p = commit_flat_tree(r_d, [("config/eval-custody/a.txt", "100644", "blob", b"x\n")])
assert "custody path committed" in (check_repo(cust_root, rec_dir, r_d, c_cust_p)[1] or "")
for tgt in (b"..\\outside", b"docs\\ok.md"):
    c_bs = commit_flat_tree(r_d, [("docs/ok.md", "100644", "blob", b"ok\n"), ("s", "120000", "blob", tgt)])
    assert "backslash symlink target forbidden" in (check_repo(cust_root, rec_dir, r_d, c_bs)[1] or "")
for cbytes in (cust_bytes["ho"], cust_bytes["rb"]):
    c_6a = commit_flat_tree(r_d, [("s", "120000", "blob", cbytes)])
    assert "custody file contents committed" in (check_repo(cust_root, rec_dir, r_d, c_6a)[1] or "")
c_6b = commit_flat_tree(r_d, [("leak.jsonl", "100644", "blob", cust_bytes["ho"]), ("s", "120000", "blob", b"leak.jsonl")])
assert "custody file contents committed" in (check_repo(cust_root, rec_dir, r_d, c_6b)[1] or "")
c_6c = commit_flat_tree(r_d, [("leak_dir/leak.jsonl", "100644", "blob", cust_bytes["ho"]), ("s", "120000", "blob", b"leak_dir")])
assert "custody file contents committed" in (check_repo(cust_root, rec_dir, r_d, c_6c)[1] or "")
# (7a) failing ls-tree -t shim only (leaving _iter_repo_tree green) + (7b) failing cat-file blob on 120000 & 100644
c_valid = commit_flat_tree(r_d, [("ok.md", "100644", "blob", b"ok\n"), ("s", "120000", "blob", b"ok.md")])
c_reg_only = commit_flat_tree(r_d, [("ok.md", "100644", "blob", b"ok\n")])
fault_shim_dir = cdir / "fault-shim"; fault_shim_dir.mkdir()
fg = fault_shim_dir / "git"
fg.write_text(
    "#!/usr/bin/env bash\n"
    f'REAL_GIT="{real_git}"\n'
    'if [ "${FM_FAIL_LSTREE_T:-0}" = "1" ]; then\n'
    '  case " $* " in *" ls-tree "*) case " $* " in *" -t "*) echo "simulated ls-tree -t failure" >&2; exit 128 ;; esac ;; esac\n'
    'fi\n'
    'if [ "${FM_FAIL_CATFILE:-0}" = "1" ]; then\n'
    '  case " $* " in *" cat-file blob "*) echo "simulated cat-file failure" >&2; exit 128 ;; esac\n'
    'fi\n'
    'exec "$REAL_GIT" "$@"\n',
    encoding="utf-8",
)
os.chmod(fg, 0o755)
try:
    os.environ["PATH"] = f"{fault_shim_dir}:{old_path}"
    os.environ["FM_FAIL_LSTREE_T"] = "1"
    assert "git ls-tree failed" in (check_repo(cust_root, rec_dir, r_d, c_valid)[1] or "")
    os.environ["FM_FAIL_LSTREE_T"] = "0"
    os.environ["FM_FAIL_CATFILE"] = "1"
    assert "git cat-file blob failed" in (check_repo(cust_root, rec_dir, r_d, c_valid)[1] or "")
    assert "git cat-file blob failed" in (check_repo(cust_root, rec_dir, r_d, c_reg_only)[1] or "")
finally:
    os.environ["PATH"] = old_path
    os.environ.pop("FM_FAIL_LSTREE_T", None)
    os.environ.pop("FM_FAIL_CATFILE", None)

# (8) chmod 000 held-out-cases.jsonl -> clean diagnostic tuple (never uncaught OSError)
ho_p = cust_root / "ev-d2" / "held-out-cases.jsonl"
os.chmod(ho_p, 0o000)
try:
    c8_info, c8_err = check_repo(cust_root, rec_dir, r_d, c_reg_only)
    assert c8_info is None and c8_err and "eval custody file unreadable" in c8_err, (c8_info, c8_err)
finally:
    os.chmod(ho_p, 0o600)

# (9)-(11) Direct helper boundary checks
assert "refusing symlink without pinned head/exact_tree" in (gr._check_repo_symlink_entry(r_d, "s", ("120000", "blob", "a" * 40, "s"), set(), head=None, exact_tree={}) or "")
assert "refusing symlink without pinned head/exact_tree" in (gr._check_repo_symlink_entry(r_d, "s", ("120000", "blob", "a" * 40, "s"), set(), head=c_valid, exact_tree=None) or "")
assert "is not a git blob" in (gr._check_repo_symlink_entry(r_d, "s", ("120000", "tree", "a" * 40, "s"), set(), head=c_valid, exact_tree={"s": ("120000", "tree", "a" * 40, "s")}) or "")
assert "is a symlink (mode 120000)" in (gr._read_blob_from_entry(r_d, c_valid, ("120000", "blob", "a" * 40, "s"))[1] or "")

# (12, N-E) Non-UTF8 repository path in tracked tree
c_bad_path = commit_flat_tree(r_d, [(b"bad-\xff-path.txt", "100644", "blob", b"ok\n")])
assert "anti-contamination refusal: non-UTF8 repository path" in (check_repo(cust_root, rec_dir, r_d, c_bad_path)[1] or "")
PY
  pass "D2 pure head^{tree} depth=1 symlink containment, HEAD topology, interior-.., special trees, and custody checks hold"
}

test_D2_single_fault_controls() {
  local cdir="$TMP_ROOT/d2-faults"
  rm -rf "$cdir"
  mkdir -p "$cdir"
  python3 - "$ROOT" "$GATE" "$cdir" <<'PY' || fail "D2 1-to-1 single-fault sensitivity controls failed"
import importlib.util, os, pathlib, shutil, subprocess, sys

root = pathlib.Path(sys.argv[1])
gate_path = pathlib.Path(sys.argv[2])
cdir = pathlib.Path(sys.argv[3])
orig_src = gate_path.read_text(encoding="utf-8").replace("BIN = Path(__file__).resolve().parent", f"BIN = Path({str(root / 'bin')!r})", 1)

def load_mutant(name, replacements):
    src = orig_src
    for old, new in replacements:
        assert src.count(old) == 1, f"{name}: expected count==1 for {old!r}, got {src.count(old)}"
        src = src.replace(old, new, 1)
    mp = cdir / f"mut_{name}.py"
    mp.write_text(src, encoding="utf-8")
    sp = importlib.util.spec_from_file_location(f"gr_mut_{name}", str(mp))
    mod = importlib.util.module_from_spec(sp); sp.loader.exec_module(mod)
    return mod

spec_orig = importlib.util.spec_from_file_location("gr_orig", str(gate_path))
gr_orig = importlib.util.module_from_spec(spec_orig); spec_orig.loader.exec_module(gr_orig)

# Shared custody & repo builder
cust_root = cdir / "cust"; ev_dir = cust_root / "ev-f"; cal_dir = ev_dir / "calibration"
cal_dir.mkdir(parents=True, exist_ok=True)
ho = b'{"id":"c1","expected":"pass"}\n'
(ev_dir / "held-out-cases.jsonl").write_bytes(ho)
(ev_dir / "answer-key.json").write_bytes(b"{}\n")
(ev_dir / "rubric.md").write_bytes(b"# rb\n")
(cal_dir / "w.jsonl").write_bytes(b"{}\n")
os.chmod(cust_root, 0o700); os.chmod(ev_dir, 0o700); os.chmod(cal_dir, 0o700)
rec_dir = cdir / "rec"; rec_dir.mkdir()

def git_cmd(repo, *args, stdin_bytes=None):
    return subprocess.run(
        ["git", "-C", str(repo), "-c", "user.name=Firstmate Tests", "-c", "user.email=tests@example.invalid", *args],
        input=stdin_bytes, capture_output=True, check=True, env=gr_orig.clean_git_env(),
    )

def commit_tree(repo, entries):
    def build(d):
        lines = []
        for nb, v in sorted(d.items()):
            if isinstance(v, dict):
                lines.append(b"040000 tree " + build(v).encode("ascii") + b"\t" + nb)
            else:
                lines.append(f"{v[0]} {v[1]} {v[2]}\t".encode("ascii") + nb)
        return git_cmd(repo, "mktree", stdin_bytes=b"".join(ln + b"\n" for ln in lines)).stdout.decode("ascii").strip()
    td = {}
    for rp, m, t, d in entries:
        pb = rp.encode("utf-8") if isinstance(rp, str) else rp
        parts = pb.split(b"/")
        c = td
        for seg in parts[:-1]:
            c = c.setdefault(seg, {})
        oid = git_cmd(repo, "hash-object", "-w", "--stdin", stdin_bytes=d).stdout.decode("ascii").strip() if t == "blob" else d
        c[parts[-1]] = (m, t, oid)
    tree = build(td)
    csha = git_cmd(repo, "commit-tree", tree, "-m", "m").stdout.decode("ascii").strip()
    git_cmd(repo, "update-ref", "HEAD", csha)
    return csha

def new_repo(name):
    rp = cdir / f"r-{name}"; rp.mkdir(); git_cmd(rp, "init", "-q", "-b", "main"); return rp

def run_cust(mod, repo, head="HEAD"):
    return mod._load_eval_custody(cust_root, "ev-f", repo, rec_dir, head)

# 1. RC-D2-fault-iterate-exact-tree (DP-gr-custody-iterate-exact-tree)
m1 = load_mutant("iterate_exact", [(
    "    # Pass 1: custody path prefixes and all mode-120000 symlinks, driven strictly by exact_tree.\n    for orig_path, item in sorted(exact_tree.items()):\n        norm_p = normalize_repo_path(orig_path)",
    "    for norm_p, item in tree.items():\n        orig_path = item[3]",
), (
    "            if len({e[3] for e in norm_entries.get(norm_p, ())}) > 1:\n                return None, f\"anti-contamination refusal: ambiguous normalized symlink collision at {orig_path}\"",
    "            pass",
)])
r1 = new_repo("m1")
commit_tree(r1, [("Link", "120000", "blob", b"/etc/passwd"), ("link", "100644", "blob", b"ok\n")])
assert run_cust(m1, r1) == run_cust(m1, r1) and run_cust(m1, r1)[1] is None

# 2. RC-D2-fault-interior-dotdot (DP-gr-sym-interior-dotdot)
m2 = load_mutant("interior_dotdot", [(
    "    cur_parts = list(orig_parts[:-1])\n"
    "    raw_segs = target_str.split(\"/\")\n"
    "    for idx, seg in enumerate(raw_segs):\n"
    "        is_last = idx == len(raw_segs) - 1\n"
    "        if seg == \"\":\n"
    "            return f\"anti-contamination refusal: invalid empty path segment in symlink {orig_path} -> {target_str!r}\"\n"
    "        if seg == \".\":\n"
    "            continue\n"
    "        if seg == \"..\":\n"
    "            if not cur_parts:\n"
    "                return f\"anti-contamination refusal: symlink {norm_p} -> {target_str!r} escapes repository root\"\n"
    "            cur_parts.pop()\n"
    "            continue\n"
    "        cur_parts.append(seg)\n"
    "        if not is_last:\n"
    "            step_err = _verify_dir_prefix(\"/\".join(cur_parts))\n"
    "            if step_err:\n"
    "                return step_err",
    "    import posixpath\n"
    "    norm_res = posixpath.normpath(posixpath.join(posixpath.dirname(orig_path), target_norm))\n"
    "    if norm_res == \"..\" or norm_res.startswith(\"../\") or posixpath.isabs(norm_res):\n"
    "        return f\"anti-contamination refusal: symlink {norm_p} -> {target_str!r} escapes repository root\"\n"
    "    cur_parts = [] if norm_res == \".\" else norm_res.split(\"/\")",
)])
r2a = new_repo("m2a"); commit_tree(r2a, [("z/f", "100644", "blob", b"z\n"), ("q", "100644", "blob", b"q\n"), ("a/b/c/l", "120000", "blob", b"../../../z"), ("a/b/c/x", "120000", "blob", b"l/../../../../q")])
r2b = new_repo("m2b"); commit_tree(r2b, [("real_dir/f", "100644", "blob", b"r\n"), ("real.md", "100644", "blob", b"r\n"), ("link_dir", "120000", "blob", b"real_dir"), ("x", "120000", "blob", b"link_dir/../real.md")])
r2c = new_repo("m2c"); commit_tree(r2c, [("real.md", "100644", "blob", b"r\n"), ("x", "120000", "blob", b"missing_dir/../real.md")])
assert run_cust(m2, r2a)[1] is None and run_cust(m2, r2b)[1] is None and run_cust(m2, r2c)[1] is None

# 3. RC-D2-fault-ancestor-traversal (DP-gr-sym-ancestor-traversal)
m3 = load_mutant("ancestor", [(
    "        if (seg_entry is not None and seg_entry[0] != \"040000\") or has_non_dir_collision:\n"
    "            return f\"anti-contamination refusal: symlink {orig_path} -> {target_str!r} traverses non-directory ancestor {seg_path!r}\"\n"
    "        if seg_entry is None:\n"
    "            return f\"anti-contamination refusal: dangling symlink {orig_path} -> {target_str!r} (missing {seg_path!r})\"",
    "        return None",
)])
r3a = new_repo("m3a"); commit_tree(r3a, [("real_dir/real.md", "100644", "blob", b"ok\n"), ("link_dir", "120000", "blob", b"real_dir"), ("x", "120000", "blob", b"link_dir/real.md")])
assert "dangling symlink" in (run_cust(m3, r3a)[1] or "") and "traverses non-directory ancestor" not in (run_cust(m3, r3a)[1] or "")
r3b = new_repo("m3b"); commit_tree(r3b, [("Link_Dir", "100644", "blob", b"reg\n"), ("link_dir/real.md", "100644", "blob", b"ok\n"), ("x", "120000", "blob", b"link_dir/real.md")])
r3c = new_repo("m3c"); commit_tree(r3c, [("docs/ok.md", "100644", "blob", b"ok\n"), ("Link_Dir", "100644", "blob", b"reg\n"), ("link_dir/y", "120000", "blob", b"../docs/ok.md")])
assert run_cust(m3, r3b)[1] is None and run_cust(m3, r3c)[1] is None
r3d = new_repo("m3d"); h3d = commit_tree(r3d, [("real_dir/r.md", "100644", "blob", b"ok\n"), ("docs/ok.md", "100644", "blob", b"ok\n"), ("Link_Dir", "120000", "blob", b"real_dir"), ("link_dir/y", "120000", "blob", b"../docs/ok.md"), ("link_dir/real.md", "100644", "blob", b"ok\n"), ("x", "120000", "blob", b"link_dir/real.md")])
ls3d = m3.git_run_bytes(r3d, "--literal-pathspecs", "ls-tree", "-r", "-t", "-z", h3d)
ex3d = {pb.decode("utf-8"): (*hp.decode("ascii").split(" "), pb.decode("utf-8")) for raw in ls3d.stdout.split(b"\x00") if raw for hp, _, pb in [raw.partition(b"\t")]}
assert m3._check_repo_symlink_entry(r3d, "x", ex3d["x"], set(), head=h3d, exact_tree=ex3d) is None
assert m3._check_repo_symlink_entry(r3d, "link_dir/y", ex3d["link_dir/y"], set(), head=h3d, exact_tree=ex3d) is None

# 4. RC-D2-fault-chained-target (DP-gr-sym-chained-target)
m4 = load_mutant("chained", [(
    "    if t_mode == \"120000\":\n"
    "        return f\"anti-contamination refusal: chained symlink target {orig_path} -> {resolved_exact!r} (mode 120000)\"\n"
    "    if t_mode in (\"100644\", \"100755\"):",
    "    if t_mode in (\"100644\", \"100755\", \"120000\"):",
)])
r4 = new_repo("m4"); commit_tree(r4, [("real.md", "100644", "blob", b"ok\n"), ("b", "120000", "blob", b"real.md"), ("a", "120000", "blob", b"b")])
assert run_cust(m4, r4)[1] is None

# 5. RC-D2-fault-dir-descendant (DP-gr-sym-dir-descendant)
m5 = load_mutant("dir_descendant", [(
    "            if not is_canonical_skill_alias:\n"
    "                return (\n"
    "                    f\"anti-contamination refusal: symlink target dir {resolved_exact!r} \"\n"
    "                    f\"contains nested symlink {child_path!r} for {orig_path}\"\n"
    "                )",
    "            if not is_canonical_skill_alias:\n                continue",
)])
r5 = new_repo("m5"); commit_tree(r5, [(".claude/mods/firstmate-calm/SKILL.md", "100644", "blob", b"ok\n"), (".agents/skills/firstmate-calm", "120000", "blob", b"../../.claude/mods/firstmate-calm"), ("other/skills", "120000", "blob", b"../.agents/skills")])
assert run_cust(m5, r5)[1] is None

# 6. RC-D2-fault-skill-alias-closure (DP-gr-sym-skill-alias-closure)
m6 = load_mutant("alias_closure", [(
    "            child_norm = normalize_repo_path(child_path)\n"
    "            if len({item[3] for item in norm_entries.get(child_norm, ())}) > 1:\n"
    "                return f\"anti-contamination refusal: ambiguous normalized symlink collision at {child_path}\"\n"
    "            child_err = _check_repo_symlink_entry(",
    "            continue\n            child_norm = normalize_repo_path(child_path)\n            child_err = _check_repo_symlink_entry(",
)])
r6_repo = new_repo("m6")
h_m6 = commit_tree(r6_repo, [("real.md", "100644", "blob", b"ok\n"), ("dir_with_sym/deep", "120000", "blob", b"../real.md"), (".agents/skills/sub", "120000", "blob", b"../../dir_with_sym"), (".claude/skills", "120000", "blob", b"../.agents/skills")])
ls6 = m6.git_run_bytes(r6_repo, "--literal-pathspecs", "ls-tree", "-r", "-t", "-z", h_m6)
ex6 = {pb.decode("utf-8"): (*hp.decode("ascii").split(" "), pb.decode("utf-8")) for raw in ls6.stdout.split(b"\x00") if raw for hp, _, pb in [raw.partition(b"\t")]}
assert m6._check_repo_symlink_entry(r6_repo, ".claude/skills", ex6[".claude/skills"], set(), head=h_m6, exact_tree=ex6) is None

# 7. RC-D2-fault-dangling (DP-gr-sym-dangling) on final-segment misses (1), (5), (6), (7)
m7 = load_mutant("dangling", [(
    "    if target_entry is None:\n"
    "        return f\"anti-contamination refusal: dangling symlink {orig_path} -> {target_str!r} (missing {resolved_exact!r})\"",
    "    if target_entry is None:\n        return None",
)])
for tag, ents in [
    ("d1", [("dir/k.md", "100644", "blob", b"k\n"), ("d", "120000", "blob", b"dir/missing.md")]),
    ("d5", [("docs/Real.md", "100644", "blob", b"r\n"), ("s", "120000", "blob", b"docs/real.md")]),
    ("d6a", [("docs/a.md", "100644", "blob", b"a\n"), ("s", "120000", "blob", b"docs/*.md")]),
    ("d6b", [("docs/file1.md", "100644", "blob", b"1\n"), ("s", "120000", "blob", b"docs/file[1].md")]),
]:
    rp = new_repo(f"m7_{tag}"); commit_tree(rp, ents); assert run_cust(m7, rp)[1] is None, tag
rn7 = new_repo("m7_nfd")
nb = git_cmd(rn7, "hash-object", "-w", "--stdin", stdin_bytes=b"nfd\n").stdout.decode("ascii").strip()
sb = git_cmd(rn7, "hash-object", "-w", "--stdin", stdin_bytes="../caf\u00e9/r\u00e9al.md".encode("utf-8")).stdout.decode("ascii").strip()
git_cmd(rn7, "-c", "core.precomposeunicode=false", "update-index", "--index-info", stdin_bytes=f"100644 {nb}\t".encode("ascii") + "caf\u00e9/re\u0301al.md".encode("utf-8") + b"\n" + f"120000 {sb}\tsub/s\n".encode("ascii"))
wt7 = git_cmd(rn7, "write-tree").stdout.decode("ascii").strip()
git_cmd(rn7, "update-ref", "HEAD", git_cmd(rn7, "commit-tree", wt7, "-m", "nfd").stdout.decode("ascii").strip())
assert run_cust(m7, rn7)[1] is None

# 8. RC-D2-fault-self-root (DP-gr-sym-self-root)
m8 = load_mutant("self_root", [(
    "    if not cur_parts:\n        return f\"anti-contamination refusal: symlink {orig_path} -> {target_str!r} targets repository root '.'\"",
    "    pass",
)])
r8 = new_repo("m8"); commit_tree(r8, [("ok.md", "100644", "blob", b"ok\n"), ("s", "120000", "blob", b".")])
err_m8 = run_cust(m8, r8)[1] or ""
assert "dangling symlink" in err_m8 and "targets repository root '.'" not in err_m8, err_m8

# 9. RC-D2-fault-root-escape (DP-gr-sym-root-escape)
m9 = load_mutant("root_escape", [(
    "            if not cur_parts:\n"
    "                return f\"anti-contamination refusal: symlink {norm_p} -> {target_str!r} escapes repository root\"\n"
    "            cur_parts.pop()",
    "            if cur_parts:\n                cur_parts.pop()",
)])
r9 = new_repo("m9"); commit_tree(r9, [("ok.md", "100644", "blob", b"ok\n"), ("s", "120000", "blob", b"../../ok.md")])
assert run_cust(m9, r9)[1] is None

# 10. RC-D2-fault-custody-hash (DP-gr-custody-blob-hash)
m10 = load_mutant("custody_hash", [(
    "    forbidden_hashes = {digests[\"held_out_digest\"], digests[\"answer_key_sha256\"], digests[\"rubric_sha256\"]}",
    "    forbidden_hashes = set()",
)])
r10a = new_repo("m10a"); commit_tree(r10a, [("leak.jsonl", "100644", "blob", ho)])
ev10_sym = cust_root / "ev-f-sym"
(ev10_sym / "calibration").mkdir(parents=True, exist_ok=True)
(ev10_sym / "held-out-cases.jsonl").write_bytes(b"target.md")
(ev10_sym / "answer-key.json").write_bytes(b"{}\n")
(ev10_sym / "rubric.md").write_bytes(b"# rb\n")
(ev10_sym / "calibration" / "w.jsonl").write_bytes(b"{}\n")
os.chmod(ev10_sym, 0o700); os.chmod(ev10_sym / "calibration", 0o700)
r10b = new_repo("m10b"); commit_tree(r10b, [("target.md", "100644", "blob", b"ok\n"), ("s", "120000", "blob", b"target.md")])
assert "custody file contents committed" in (gr_orig._load_eval_custody(cust_root, "ev-f-sym", r10b, rec_dir, "HEAD")[1] or "")
res10a = run_cust(m10, r10a)
res10b = m10._load_eval_custody(cust_root, "ev-f-sym", r10b, rec_dir, "HEAD")
assert res10a[1] is None and res10b[1] is None, (res10a, res10b)

# 11. RC-D2-fault-commit-pinning (DP-gr-custody-commit-pinning)
m11 = load_mutant("commit_pinning", [(
    "    hd_res = git_run(repo_dir, \"rev-parse\", \"--verify\", f\"{head}^{{commit}}\")\n"
    "    resolved_head = hd_res.stdout.strip()\n"
    "    if hd_res.returncode != 0 or not COMMIT_SHA_RE.match(resolved_head):\n"
    "        err = hd_res.stderr.strip()\n"
    "        return None, f\"cannot resolve head commit {head!r} for eval custody check: {err or f'exit {hd_res.returncode}'}\"",
    "    resolved_head = head",
)])
r11 = new_repo("m11")
c1_p = commit_tree(r11, [("real.md", "100644", "blob", b"ok\n"), ("b", "120000", "blob", b"real.md"), ("a", "120000", "blob", b"b")])
c2_c = commit_tree(r11, [("real.md", "100644", "blob", b"ok\n")])
git_cmd(r11, "update-ref", "HEAD", c1_p)
real_git = shutil.which("git")
s11_dir = cdir / "shim11"; s11_dir.mkdir(); m11_f = cdir / "m11-fired"; s11_g = s11_dir / "git"
s11_g.write_text(f"#!/usr/bin/env bash\nREAL_GIT=\"{real_git}\"\ncase \" $* \" in *\" ls-tree \"*) if [ ! -e \"{m11_f}\" ]; then : > \"{m11_f}\"; \"$REAL_GIT\" -C \"{r11}\" update-ref HEAD \"{c2_c}\"; fi ;; esac\nexec \"$REAL_GIT\" \"$@\"\n", encoding="utf-8")
os.chmod(s11_g, 0o755)
old_path = os.environ["PATH"]
try:
    os.environ["PATH"] = f"{s11_dir}:{old_path}"
    res11 = run_cust(m11, r11, "HEAD")
    assert res11[1] is None and m11_f.exists(), (res11, m11_f.exists())
finally:
    os.environ["PATH"] = old_path

# 12. RC-D2-fault-git-failclosed (DP-gr-custody-git-failclosed)
m12 = load_mutant("git_failclosed", [(
    "    if ls_t.returncode != 0:\n"
    "        err = ls_t.stderr.decode(\"utf-8\", errors=\"replace\").strip()\n"
    "        return None, f\"git ls-tree failed for {resolved_head}: {err or f'exit {ls_t.returncode}'}\"",
    "    if ls_t.returncode != 0:\n        ls_t = type(\"R\", (), {\"stdout\": b\"\"})()",
)])
r12 = new_repo("m12"); commit_tree(r12, [("ok.md", "100644", "blob", b"ok\n")])
s12_dir = cdir / "shim12"; s12_dir.mkdir(); s12_g = s12_dir / "git"
s12_g.write_text(f"#!/usr/bin/env bash\ncase \" $* \" in *\" ls-tree \"*) case \" $* \" in *\" -t \"*) echo \"ls-tree -t failed\" >&2; exit 128 ;; esac ;; esac\nexec \"{real_git}\" \"$@\"\n", encoding="utf-8")
os.chmod(s12_g, 0o755)
try:
    os.environ["PATH"] = f"{s12_dir}:{old_path}"
    res12 = run_cust(m12, r12)
    assert "git ls-tree failed" not in (res12[1] or ""), res12
finally:
    os.environ["PATH"] = old_path

# 13. RC-D2-fault-exact-tree-wiring (DP-gr-custody-exact-tree-wiring)
m13 = load_mutant("exact_tree_wiring", [(
    "            serr = _check_repo_symlink_entry(\n"
    "                repo_dir, norm_p, item, forbidden_hashes,\n"
    "                head=resolved_head, tree=tree, exact_tree=exact_tree, norm_entries=norm_entries,\n"
    "            )",
    "            serr = _check_repo_symlink_entry(\n"
    "                repo_dir, norm_p, item, forbidden_hashes,\n"
    "                head=resolved_head, tree=tree, exact_tree=None, norm_entries=norm_entries,\n"
    "            )",
)])
r13 = new_repo("m13"); commit_tree(r13, [("ok.md", "100644", "blob", b"ok\n"), ("s", "120000", "blob", b"ok.md")])
res13 = run_cust(m13, r13)
assert "refusing symlink without pinned head/exact_tree" in (res13[1] or ""), res13
PY
  pass "D2 all 13 single-fault sensitivity controls falsified their paired assertions RED"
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
        f"    print(json.dumps({{'state': 'OPEN', 'isDraft': False, 'mergeStateStatus': 'CLEAN', 'headRefOid': h, 'baseRefOid': {base!r}}}))\n"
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
saved_ar_env = {k: os.environ.get(k) for k in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_PR_GH_BIN", "FM_GUARD_READINESS_CONFIG")}
try:
    os.environ.update({"FM_HOME": str(h4_h), "FM_STATE_OVERRIDE": str(st4), "FM_DATA_OVERRIDE": str(h4_h / "data"),
                       "FM_CONFIG_OVERRIDE": str(h4_h / "config"), "FM_PR_GH_BIN": str(gh4), "FM_GUARD_READINESS_CONFIG": str(cfg)})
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
saved6 = {k: os.environ.get(k) for k in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_PR_GH_BIN", "FM_GUARD_READINESS_CONFIG")}
try:
    os.environ.update({"FM_HOME": str(hm6), "FM_STATE_OVERRIDE": str(st6), "FM_DATA_OVERRIDE": str(hm6 / "data"),
                       "FM_CONFIG_OVERRIDE": str(hm6 / "config"), "FM_PR_GH_BIN": str(gh6), "FM_GUARD_READINESS_CONFIG": str(cfg)})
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

design_gates_races_cases=(test_R6_eval_custody_and_protected_evidence test_R9_auto_review_locks_and_races test_D1_eval_plan_sha_and_lock_races test_D2_symlink_containment_and_custody test_D2_single_fault_controls test_B1_delta_push_and_omitted_pr_custody test_P1_prepush_skips_the_snapshot_only_for_an_unreviewed_head)
fm_test_run_cases "${design_gates_races_cases[@]}" -- "$@"
