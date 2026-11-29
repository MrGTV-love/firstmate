#!/usr/bin/env bash
# Round-4 live drive of bin/fm-guard-readiness.py check against disposable git repos and
# record dirs (target commit 518e1ca75). Usage: r3-live-gate-drive.sh <worktree>
set -u
WT=$1
GATE="$WT/bin/fm-guard-readiness.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-r4-gate.XXXXXX")
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
g() { local r=$1; shift; git -C "$r" -c user.name=Live -c user.email=live@example.invalid "$@"; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
mt() { python3 -c 'import os,sys;t=int(sys.argv[2]);os.utime(sys.argv[1],(t,t))' "$1" "$2"; }

fixture() { # name
  C="$T/$1"; REPO="$C/repo"; REC="$C/rec"; CFG="$C/skill.md"
  mkdir -p "$REPO/bin" "$REPO/docs/guards" "$REC"
  g "$REPO" init -q -b main
  echo '# b' > "$REPO/README.md"; echo '{"schema_version":1,"guards":[]}' > "$REPO/docs/guards/registry.json"
  g "$REPO" add -A; GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' g "$REPO" commit -q -m base
  BASE=$(g "$REPO" rev-parse HEAD)
  echo '# skill' > "$CFG"
  cat > "$REC/case-plan.json" <<'JSON'
{"schema":"fm-case-plan.v1",
 "callers":["bin/fm-pr-merge.sh"],"routes":["demo CLI"],"states":["absent input"],
 "contract_criteria":[{"id":"C1","description":"check_a rejects empty"}],
 "required_cases":[{"id":"R1","source":"C1","description":"empty vs non-empty"}],
 "decision_points":[{"id":"D1","location":"bin/demo.py::check_a","branch":"Rejects empty input"}]}
JSON
  printf 'def check_a(x):\n    return bool(x)\n' > "$REPO/bin/demo.py"
  g "$REPO" add -A; GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' g "$REPO" commit -q -m impl
  HEAD=$(g "$REPO" rev-parse HEAD)
  printf 'Model: openai-codex/gpt-6.1-terra\nVerdict: PASS\nPlan-SHA256: X\n\nPre-code check passed.\n' > "$REC/pre-code-check.md"
  cat > "$REC/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$BASE","head_sha":"$HEAD",
 "plan_sha256":"X","config_sha256":"$(sha "$CFG")","harm_record":"case-plan.json:1",
 "author_models":["claude-opus-5-5"],"late_plan":false,"late_reason":"",
 "pre_code_probe":{"command":"python3 bin/demo.py","observed":"ok"},
 "criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t a","observed":"ok","result":"pass"}],
 "decision_point_faults":[{"decision_id":"D1","location":"bin/demo.py::check_a","branch":"Empty refusal",
   "fault_kind":"absent","test_command":"t f","observed":"refused","result":"pass",
   "control_command":"t c","control_observed":"bypass failed"}]}
JSON
  rehash
}
rehash() { # recompute plan hash after editing case-plan.json; keep on-time mtimes
  local ps; ps=$(sha "$REC/case-plan.json"); printf '%s  case-plan.json\n' "$ps" > "$REC/case-plan.sha256"
  sed -i '' "s/^Plan-SHA256:.*/Plan-SHA256: $ps/" "$REC/pre-code-check.md"
  jq --arg p "$ps" '.plan_sha256=$p' "$REC/readiness.json" > "$REC/x" && mv "$REC/x" "$REC/readiness.json"
  mt "$REC/case-plan.json" 1700000500; mt "$REC/case-plan.sha256" 1700000500; mt "$REC/pre-code-check.md" 1700000600
}
plan() { jq "$1" "$REC/case-plan.json" > "$REC/x" && mv "$REC/x" "$REC/case-plan.json"; rehash; }
rdy() { jq "$1" "$REC/readiness.json" > "$REC/x" && mv "$REC/x" "$REC/readiness.json"; }
body() { printf '%b' "$1" >> "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600; }
regcase() { # name base_reg head_reg('' = delete)
  fixture "$1"; rm -f "$REC/readiness.json"
  echo "$2" > "$REPO/docs/guards/registry.json"; g "$REPO" add -A
  GIT_AUTHOR_DATE='1700001050 +0000' GIT_COMMITTER_DATE='1700001050 +0000' g "$REPO" commit -q --allow-empty -m seed; BASE=$(g "$REPO" rev-parse HEAD)
  if [ -n "$3" ]; then echo "$3" > "$REPO/docs/guards/registry.json"; g "$REPO" add -A; else g "$REPO" rm -q docs/guards/registry.json; fi
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' g "$REPO" commit -q -m change; HEAD=$(g "$REPO" rev-parse HEAD)
}
run() { # label scope [repo-override]
  local label=$1 scope=$2 out rc=0
  local a=(python3 "$GATE" check --auto --json --record-dir "$REC" --repo-dir "${3:-$REPO}" --base "$BASE" --head "$HEAD" --config-file "$CFG")
  [ -n "$scope" ] && a+=(--scope "$scope")
  out=$("${a[@]}" 2>&1) || rc=$?
  printf '\n### %s (scope=%s)\n$ fm-guard-readiness.py check --auto --json ...\nexit=%s\n%s\n' "$label" "${scope:-<none>}" "$rc" \
    "$(jq -c '{ok,in_scope,reasons}' <<<"$out" 2>/dev/null || echo "$out")"
}

echo "== A. Happy path and scope =="
fixture a1; run "A1 valid Strict record (callers/routes/states + decision_points) is ready" strict
fixture a2; rm "$REC/readiness.json"; run "A2 scope=strict but readiness.json missing" strict
fixture a3; rm "$REC/readiness.json"; run "A3 no scope, no readiness.json, no registry change -> out of scope" ""
fixture a4; run "A4 no scope metadata, readiness.json present -> in scope and validated" ""
fixture a5; run "A5 unknown scope token" "strictish"

echo; echo "== B. exempt-p12 zero-read short-circuit =="
fixture b1; printf 'not json' > "$REC/readiness.json"; chmod 000 "$REC"
run "B1 exempt-p12, record dir chmod 000, garbage readiness.json, repo dir does not exist" exempt-p12 "$T/no-such-repo"
chmod 700 "$REC"
printf '\n### B2 exempt-p12 under a Python audit hook: every open() of a record-dir path is logged\n'
python3 - "$GATE" "$REC" "$BASE" "$HEAD" "$CFG" <<'PY'
import sys, runpy, io, contextlib
gate, rec, base, head, cfg = sys.argv[1:]
opened = []
def hook(ev, a):
    if ev == "open" and a and isinstance(a[0], (str, bytes)) and str(a[0]).startswith(rec):
        opened.append(str(a[0]))
    if ev == "subprocess.Popen": opened.append("POPEN " + str(a[0]))
sys.addaudithook(hook)
sys.argv = [gate, "check", "--auto", "--json", "--scope", "exempt-p12", "--record-dir", rec,
            "--repo-dir", rec, "--base", base, "--head", head, "--config-file", cfg]
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    try: runpy.run_path(gate, run_name="__main__")
    except SystemExit as e: code = e.code
print("exit=%s\n%s" % (code, buf.getvalue().strip()))
print("record-dir opens / subprocesses during exempt-p12 run:", opened or "NONE")
PY
regcase b3 '{"schema_version":1,"guards":[{"id":"g","tier":"A","harm":"irreversible","sites":[]}]}' ''
run "B3 exempt-p12 while the diff deletes the whole registry with a Strict guard" exempt-p12

echo; echo "== C. case-plan.json strict JSON and inventories =="
for k in callers routes states decision_points; do
  fixture "c-empty-$k"; plan ".${k}=[]"; run "C1-$k: case-plan.json $k is an empty list" strict
  fixture "c-miss-$k"; plan "del(.${k})"; run "C2-$k: case-plan.json $k key missing" strict
done
fixture c3; plan '.callers=[""]'; run "C3 callers contains an empty string entry" strict
for k in callers routes states; do
  fixture "c3ws-$k"; plan ".${k}=[\"   \"]"; run "C3a-$k: $k = [\"   \"] whitespace-only entry" strict
  fixture "c3t-$k"; plan ".${k}=[true]"; run "C3b-$k: $k = [true] boolean entry" strict
  fixture "c3n-$k"; plan ".${k}=[123]"; run "C3c-$k: $k = [123] number entry" strict
  fixture "c3d-$k"; plan ".${k}=[{}]"; run "C3d-$k: $k = [{}] empty object entry" strict
  fixture "c3dw-$k"; plan ".${k}=[{\"name\":\" \",\"n\":5}]"; run "C3e-$k: $k = [{name:\" \",n:5}] object with no non-blank string" strict
  fixture "c3mix-$k"; plan ".${k}=[\"ok\",false]"; run "C3f-$k: $k = [\"ok\",false] one good, one bad entry" strict
  fixture "c3ok-$k"; plan ".${k}=[{\"path\":\"bin/fm-pr-merge.sh\",\"n\":1}]"; run "C3g-$k: $k = [{path:\"bin/fm-pr-merge.sh\"}] valid object entry -> ready" strict
done
fixture c4; printf '{"schema":"fm-case-plan.v1","callers":["a"],"callers":["b"]}' > "$REC/case-plan.json"; rehash; run "C4 duplicate JSON key in case-plan.json" strict
fixture c5; sed -i '' 's/"absent input"/NaN/' "$REC/case-plan.json"; rehash; run "C5 NaN constant (not RFC 8259) in case-plan.json" strict
fixture c6; printf '{"schema":"fm-case-plan.v1",}' > "$REC/case-plan.json"; rehash; run "C6 trailing comma in case-plan.json" strict
fixture c7; plan '.schema="fm-case-plan.v0"'; run "C7 wrong case-plan schema" strict
fixture c8; echo '{"schema":"fm-case-plan.v1"}' > "$REC/case-plan.json"; mt "$REC/case-plan.json" 1700000500; run "C8 case-plan.json edited after hashing (sha256 mismatch)" strict
fixture c9; mv "$REC/case-plan.json" "$REC/real.json"; ln -s real.json "$REC/case-plan.json"; run "C9 case-plan.json is a symlink" strict

echo; echo "== D. decision_point_faults =="
fixture d1; rdy '.decision_point_faults[0].result="fail"'; run "D1 decision fault result is fail" strict
fixture d2; rdy '.decision_point_faults[0].branch=""'; run "D2 decision fault branch is empty" strict
fixture d3; rdy '.decision_point_faults=[]'; run "D3 decision D1 has no fault row" strict
fixture d4; plan '.decision_points[0].location="bin/demo.py::no_such_fn"'; rdy '.decision_point_faults[0].location="bin/demo.py::no_such_fn"'; run "D4 plan and fault both name bin/demo.py::no_such_fn, a symbol absent at head" strict
fixture d4b; plan '.decision_points[0].location="README.md::check_a"'; rdy '.decision_point_faults[0].location="README.md::check_a"'; run "D4b decision location in a file not modified in merge_base..head" strict
fixture d5; rdy '.criteria_trace[0].result="skip"'; run "D5 criteria_trace result is not pass" strict

echo; echo "== E. pre-code-check.md standalone verdict scan =="
fixture e1; body '\nExample of a failing report:\n\n```\nVerdict: FAIL\n```\n'; run "E1 Verdict: FAIL only inside a backtick fence -> REFUSE (no fence exemption)" strict
fixture e2; body '\n~~~~\nVERDICT: BLOCKED\n~~~~\n'; run "E2 VERDICT: BLOCKED only inside a tilde fence -> REFUSE" strict
fixture e2b; body '\n- Example:\n  ```text\n  Verdict: FAIL\n  ```\n'; run "E2b list-marker fence then indented Verdict: FAIL -> REFUSE" strict
fixture e3; body '\nVerdict: FAIL\n'; run "E3 unfenced standalone Verdict: FAIL in body" strict
fixture e4; body '\n- VERDICT: BLOCKED\n'; run "E4 (observed edge) bullet-prefixed \"- VERDICT: BLOCKED\" line is not a standalone verdict line" strict
fixture e5; body '\n```\nVerdict: PASS\n'; run "E5 unclosed fence holding a matching Verdict: PASS -> ready (fences ignored, no conflict)" strict
fixture e5b; body '\n```\nsome code\n'; run "E5b unclosed fence with no verdict -> ready (no fence parser any more)" strict
fixture e6; body '\n```\ncode\n```\nVerdict: FAIL\n'; run "E6 Verdict: FAIL right after a closed fence" strict
fixture e7; sed -i '' 's/^Verdict: PASS/Verdict: FAIL/' "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600; run "E7 header Verdict: FAIL" strict
fixture e8; sed -i '' 's/^Verdict: PASS/VERDICT: BLOCKED/' "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600; run "E8 header VERDICT: BLOCKED" strict
fixture e9; body '\nThe old report said `Verdict: FAIL` inline.\n'; run "E9 inline-code mention of Verdict: FAIL in prose -> ready" strict
fixture e10; sed -i '' 's#^Model:.*#Model: claude-sonnet-5-5#' "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600; run "E10 pre-code reviewer is same family as author" strict
fixture e11; mt "$REC/pre-code-check.md" 1700002000; run "E11 pre-code-check.md written after first commit, no late_plan" strict

echo; echo "== F. bindings =="
fixture f1; rdy '.head_sha="'"$(printf '%040d' 0)"'"'; run "F1 readiness head_sha does not match head" strict
fixture f2; mv "$REC/readiness.json" "$REC/r.json"; ln -s r.json "$REC/readiness.json"; run "F2 readiness.json is a symlink" strict

echo; echo "== G. registry.json trigger =="
R='{"schema_version":1,"guards":[{"id":"g","tier":"B","harm":"irreversible","remedy":"x","trigger":"t","source":"s","exemptions":[],"sites":["a"],"test":"t1","layer_note":"n"}]}'
regcase g1 "$R" "$(jq -c '.guards[0].sites+=["b"]|.guards[0].test="t2"|.guards[0].layer_note="n2"' <<<"$R")"; run "G1 routine sites/test/layer_note edit on irreversible guard -> out of scope" ""
regcase g2 "$R" "$(jq -c '.guards[0].remedy="y"' <<<"$R")"; run "G2 remedy wording edit on irreversible guard -> Strict" ""
regcase g3 "$R" "$(jq -c '.guards[0].tier="C"|.guards[0].harm="reversible"' <<<"$R")"; run "G3 downgrade irreversible guard -> Strict" ""
regcase g4 '{"schema_version":1,"guards":[]}' '{"schema_version":1,"guards":[{"id":"n","tier":"A","harm":"reversible"}]}'; run "G4 add tier-A guard -> Strict" ""
regcase g5 "$R" ''; run "G5 whole-file registry deletion with Strict base -> Strict" ""
regcase g6 '{"schema_version":1,"guards":[{"id":"x","tier":"A","harm":"irreversible","n":"a","n":"b"}]}' '{"schema_version":1,"guards":[]}'; run "G6 unparseable base registry -> fail closed" ""
regcase g7 "$R" "$(jq -c '.guards[0].tier="C"|.guards[0].harm="reversible"' <<<"$R")"; run "G7 downgrade while scope=standard -> conflict" standard
RB='{"schema_version":1,"guards":[{"id":"g","tier":"B","harm":"irreversible","budget":1,"sites":["a"]}]}'
regcase g8 "$RB" "$(jq -c '.guards[0].budget=true|.guards[0].sites+=["b"]' <<<"$RB")"; run "G8 budget 1 -> true alongside a sites edit -> Strict" ""
regcase g9 '{"schema_version":1,"guards":[{"id":"r","tier":"C","harm":"reversible"}]}' '{"schema_version":1,"guards":[{"id":"r","tier":"C","harm":"reversible","remedy":"z"}]}'; run "G9 edit to a reversible tier-C guard -> out of scope" ""
