#!/usr/bin/env bash
# Live drive of bin/fm-guard-readiness.py against a disposable git repo + record dir.
# Usage: live-gate-drive.sh <worktree>
set -u
WT=$1
GATE="$WT/bin/fm-guard-readiness.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-gate.XXXXXX")
trap 'rm -rf "$T"' EXIT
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
 "contract_criteria":[{"id":"C1","description":"check_a rejects empty"}],
 "required_cases":[{"id":"R1","source":"C1","description":"empty vs non-empty"}],
 "decision_points":[{"id":"D1","location":"bin/demo.py::check_a","branch":"Rejects empty input"}]}
JSON
  PS=$(sha "$REC/case-plan.json"); printf '%s  case-plan.json\n' "$PS" > "$REC/case-plan.sha256"
  printf 'Model: openai-codex/gpt-6.1-terra\nVerdict: PASS\nPlan-SHA256: %s\n\nPre-code check passed.\n' "$PS" > "$REC/pre-code-check.md"
  mt "$REC/case-plan.json" 1700000500; mt "$REC/case-plan.sha256" 1700000500; mt "$REC/pre-code-check.md" 1700000600
  printf 'def check_a(x):\n    return bool(x)\n' > "$REPO/bin/demo.py"
  g "$REPO" add -A; GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' g "$REPO" commit -q -m impl
  HEAD=$(g "$REPO" rev-parse HEAD)
  cat > "$REC/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$BASE","head_sha":"$HEAD",
 "plan_sha256":"$PS","config_sha256":"$(sha "$CFG")","harm_record":"case-plan.json:1",
 "author_models":["claude-opus-5-5"],"late_plan":false,"late_reason":"",
 "pre_code_probe":{"command":"python3 bin/demo.py","observed":"ok"},
 "criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t a","observed":"ok","result":"pass"}],
 "decision_point_faults":[{"decision_id":"D1","location":"bin/demo.py::check_a","branch":"Empty refusal",
   "fault_kind":"absent","test_command":"t f","observed":"refused","result":"pass",
   "control_command":"t c","control_observed":"bypass failed"}]}
JSON
}
regcase() { # name base_reg head_reg('' = delete)
  fixture "$1"; rm -f "$REC/readiness.json"
  echo "$2" > "$REPO/docs/guards/registry.json"; g "$REPO" add -A
  GIT_AUTHOR_DATE='1700001050 +0000' GIT_COMMITTER_DATE='1700001050 +0000' g "$REPO" commit -q --allow-empty -m seed; BASE=$(g "$REPO" rev-parse HEAD)
  if [ -n "$3" ]; then echo "$3" > "$REPO/docs/guards/registry.json"; g "$REPO" add -A; else g "$REPO" rm -q docs/guards/registry.json; fi
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' g "$REPO" commit -q -m change; HEAD=$(g "$REPO" rev-parse HEAD)
}
run() { # label scope
  local label=$1 scope=$2 out rc=0
  local a=(python3 "$GATE" check --auto --json --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --config-file "$CFG")
  [ -n "$scope" ] && a+=(--scope "$scope")
  out=$("${a[@]}" 2>&1) || rc=$?
  printf '\n### %s (scope=%s)\n$ fm-guard-readiness.py check --auto --json ...\nexit=%s\n%s\n' "$label" "${scope:-<none>}" "$rc" \
    "$(jq -c '{ok,in_scope,reason:(.reason // .reasons // .errors // null),input_digests:(.input_digests|keys? // null)}' <<<"$out" 2>/dev/null || echo "$out")"
}

fixture s1; run "S1 valid Strict record is ready" strict
fixture s2; rm -rf "$REC"; run "S2 exempt-p12 with NO record dir short-circuits" exempt-p12
fixture s3; run "S3a baseline: on-time pre-code-check (before first commit), late_plan=false" strict
mt "$REC/pre-code-check.md" 1700002000; run "S3b pre-code-check.md mtime after first commit, no waiver" strict
late() { # jq-expr-for-case-plan readiness-late-reason
  jq "$1" "$REC/case-plan.json" > "$REC/x" && mv "$REC/x" "$REC/case-plan.json"
  PS=$(sha "$REC/case-plan.json"); printf '%s  case-plan.json\n' "$PS" > "$REC/case-plan.sha256"
  sed -i '' "s/^Plan-SHA256:.*/Plan-SHA256: $PS/" "$REC/pre-code-check.md"
  jq --arg p "$PS" --arg r "$2" '.plan_sha256=$p|.late_plan=true|.late_reason=$r' "$REC/readiness.json" > "$REC/x" && mv "$REC/x" "$REC/readiness.json"
  mt "$REC/case-plan.sha256" 1700002000; mt "$REC/pre-code-check.md" 1700002000
}
fixture s3x; late '.late_plan=true|.late_reason="spike"' "spike"
run "S3x attack: late_plan=true + reason but NO late_plan_disclosed, late pre-code-check" strict
fixture s3y; late '.late_plan=true|.late_plan_disclosed=true|.late_reason=""' ""
run "S3y attack: late_plan disclosed but EMPTY late_reason, late pre-code-check" strict
fixture s3c
jq '.late_plan=true|.late_plan_disclosed=true|.late_reason="plan written after spike"' "$REC/case-plan.json" > "$REC/x" && mv "$REC/x" "$REC/case-plan.json"
PS=$(sha "$REC/case-plan.json"); printf '%s  case-plan.json\n' "$PS" > "$REC/case-plan.sha256"
sed -i '' "s/^Plan-SHA256:.*/Plan-SHA256: $PS/" "$REC/pre-code-check.md"
jq --arg p "$PS" '.plan_sha256=$p|.late_plan=true|.late_reason="plan written after spike"' "$REC/readiness.json" > "$REC/x" && mv "$REC/x" "$REC/readiness.json"
mt "$REC/case-plan.sha256" 1700002000; mt "$REC/pre-code-check.md" 1700002000
run "S3c disclosed late plan + late pre-code-check (waiver)" strict
sed -i '' 's/^Verdict: PASS/Verdict: FAIL/' "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700002000
run "S3d disclosed late plan but Verdict FAIL" strict
fixture s4; printf '\nVerdict: FAIL\n' >> "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600; run "S4a conflicting standalone Verdict: FAIL line" strict
fixture s4b; sed -i '' 's#^Model:.*#Model: claude-sonnet-5-5#' "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600; run "S4b pre-code check by same family as author" strict
fixture s5; echo '{"schema":"fm-case-plan.v1"}' > "$REC/case-plan.json"; mt "$REC/case-plan.json" 1700000500; run "S5a case-plan.json edited after hashing" strict
fixture s5b; mv "$REC/case-plan.json" "$REC/real.json"; ln -s real.json "$REC/case-plan.json"; run "S5b case-plan.json is a symlink" strict
fixture s5c; rm "$REC/readiness.json"; run "S5c strict scope, readiness.json missing" strict
R='{"schema_version":1,"guards":[{"id":"g","tier":"B","harm":"irreversible","decision":"deny","enforcement":"block","exemptions":[],"sites":["a"]}]}'
regcase r1 "$R" "$(jq -c '.guards[0].sites+=["b"]|.guards[0].count=2' <<<"$R")"; run "S6a registry: sites/count-only edit to irreversible guard, no scope" ""
regcase r2 "$R" "$(jq -c '.guards[0].tier="C"|.guards[0].harm="reversible"' <<<"$R")"; run "S6b registry: downgrade irreversible guard, no scope" ""
regcase r3 "$R" "$(jq -c '.guards[0].enforcement="log"' <<<"$R")"; run "S6c registry: change enforcement on irreversible guard" ""
regcase r4 '{"schema_version":1,"guards":[]}' '{"schema_version":1,"guards":[{"id":"n","tier":"A","harm":"reversible"}]}'; run "S6d registry: add tier-A guard" ""
regcase r5 "$R" ''; run "S6e registry: whole-file deletion with Strict base" ""
regcase r6 '{"schema_version":1,"guards":[{"id":"x","tier":"A","harm":"irreversible","n":"a","n":"b"}]}' '{"schema_version":1,"guards":[]}'; run "S6f registry: unparseable base (duplicate keys)" ""
regcase r7 "$R" "$(jq -c '.guards[0].tier="C"|.guards[0].harm="reversible"' <<<"$R")"; run "S6g registry downgrade while exempt-p12" exempt-p12
regcase r8 "$R" "$(jq -c '.guards[0].tier="C"|.guards[0].harm="reversible"' <<<"$R")"; run "S6h registry downgrade while scope=standard" standard
