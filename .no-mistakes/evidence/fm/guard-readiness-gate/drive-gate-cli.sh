#!/usr/bin/env bash
# Live driver: runs the real bin/fm-guard-readiness.py CLI against disposable
# git repos and record dirs built under a throwaway temp root.
# Usage: drive-gate-cli.sh <worktree-root>
set -u
ROOT=$1
GATE="$ROOT/bin/fm-guard-readiness.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-gate-live.XXXXXX")
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT

rgit() { local r=$1; shift; git -C "$r" -c user.name=Lab -c user.email=lab@example.invalid "$@"; }
sha() { python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }
mt() { python3 -c 'import os,sys;t=int(sys.argv[2]);os.utime(sys.argv[1],(t,t))' "$1" "$2"; }

build() { # build <name>
  C="$T/$1"; REPO="$C/repo"; REC="$C/record"; CFG="$C/cfg.md"
  mkdir -p "$REPO/bin" "$REPO/docs/guards" "$REC"
  rgit "$REPO" init -q -b main
  printf '# base\n' > "$REPO/README.md"
  printf '{"schema_version":1,"guards":[]}\n' > "$REPO/docs/guards/registry.json"
  rgit "$REPO" add . ; GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' rgit "$REPO" commit -qm base
  BASE=$(rgit "$REPO" rev-parse HEAD)
  printf '# guard-design cfg\n' > "$CFG"; CFG_SHA=$(sha "$CFG")
  printf '# Design\nHarm: irreversible data loss.\n' > "$REC/design.md"
  printf '# Case plan (human notes)\n' > "$REC/case-plan.md"
  cat > "$REC/case-plan.json" <<'JSON'
{"schema":"fm-case-plan.v1","callers":["bin/demo.py"],"routes":["demo CLI"],"states":["absent input"],
 "contract_criteria":[{"id":"C1","description":"check_a rejects empty"}],
 "required_cases":[{"id":"R1","source":"C1","description":"empty vs non-empty"}],
 "decision_points":[{"id":"D1","location":"bin/demo.py::check_a","branch":"Rejects empty input"}]}
JSON
  PLAN_SHA=$(sha "$REC/case-plan.json"); DESIGN_SHA=$(sha "$REC/design.md")
  printf '%s  case-plan.json\n' "$PLAN_SHA" > "$REC/case-plan.sha256"
  cat > "$REC/pre-code-check.md" <<MD
Model: openai-codex/gpt-6.1-terra
Verdict: PASS
Plan-SHA256: $PLAN_SHA
Design-SHA256: $DESIGN_SHA

Independent pre-code check passed.
MD
  for f in case-plan.json case-plan.sha256 design.md case-plan.md; do mt "$REC/$f" 1700000500; done
  mt "$REC/pre-code-check.md" 1700000600
  printf 'def check_a(x):\n    return bool(x)\n' > "$REPO/bin/demo.py"
  rgit "$REPO" add bin/demo.py; GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' rgit "$REPO" commit -qm impl
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  cat > "$REC/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$BASE","head_sha":"$HEAD",
 "plan_sha256":"$PLAN_SHA","config_sha256":"$CFG_SHA","harm_record":"design.md:2",
 "author_models":["claude-opus-5-5"],"late_plan":false,"late_reason":"",
 "pre_code_probe":{"command":"python3 bin/demo.py","observed":"probe ok"},
 "criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t a","observed":"ok","result":"pass"}],
 "decision_point_faults":[{"decision_id":"D1","location":"bin/demo.py::check_a","branch":"Empty input refusal",
   "fault_kind":"absent","test_command":"t f","observed":"refused","result":"pass",
   "control_command":"t c","control_observed":"bypassed assertion failed"}]}
JSON
}
rehash() { PLAN_SHA=$(sha "$REC/case-plan.json"); printf '%s  case-plan.json\n' "$PLAN_SHA" > "$REC/case-plan.sha256"
  sed -i.bak "s/^Plan-SHA256:.*/Plan-SHA256: $PLAN_SHA/" "$REC/pre-code-check.md"; rm -f "$REC/pre-code-check.md.bak"
  python3 - "$REC/readiness.json" "$PLAN_SHA" <<'PY'
import json,sys;p=sys.argv[1];d=json.load(open(p));d["plan_sha256"]=sys.argv[2];json.dump(d,open(p,"w"))
PY
  mt "$REC/case-plan.json" 1700000500; mt "$REC/case-plan.sha256" 1700000500; mt "$REC/pre-code-check.md" 1700000600; }
jset() { python3 - "$REC/readiness.json" "$1" <<'PY'
import json,sys;p=sys.argv[1];d=json.load(open(p));exec(sys.argv[2]);json.dump(d,open(p,"w"))
PY
}
run() { # run <label> <expect-exit> [extra args...]
  local label=$1 want=$2; shift 2
  local out rc=0
  out=$(python3 "$GATE" check --auto --json --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --config-file "$CFG" "$@" 2>&1) || rc=$?
  local verdict=PASS; [ "$rc" = "$want" ] || verdict=FAIL
  printf '\n=== %s  [expect exit %s, got %s] => %s\n' "$label" "$want" "$rc" "$verdict"
  printf '%s\n' "$out" | python3 -c 'import json,sys
raw=sys.stdin.read()
try:
  d=json.loads(raw); print("ok=%s in_scope=%s scope=%s" % (d.get("ok"), d.get("in_scope"), d.get("scope")))
  for r in d.get("reasons") or []: print("  reason:", str(r)[:300])
except Exception: print(raw[:600])'
  [ "$verdict" = PASS ] || FAILS=$((FAILS+1))
}
FAILS=0

build happy;            run "S1 valid Strict record -> ready" 0 --scope strict
build p12; chmod 000 "$REC"
                        run "S2 exempt-p12 with record dir chmod 000 (zero reads) -> out of scope, ok" 0 --scope exempt-p12
chmod 700 "$REC"
build p12b; rm -rf "$REC"
                        run "S2b exempt-p12 with record dir absent -> ok" 0 --scope exempt-p12
build std; rm -f "$REC/readiness.json"
                        run "S3 standard scope, no readiness, no registry diff -> out of scope, ok" 0 --scope standard
build noready; rm -f "$REC/readiness.json"
                        run "S4 strict scope, readiness.json missing -> refused" 1 --scope strict
build reg; rm -f "$REC/readiness.json"
printf '{"schema_version":1,"guards":[{"id":"g1","tier":"B","harm":"irreversible"}]}\n' > "$REPO/docs/guards/registry.json"
rgit "$REPO" add -A; GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' rgit "$REPO" commit -qm 'add irreversible guard'; HEAD=$(rgit "$REPO" rev-parse HEAD)
                        run "S5 no scope metadata, registry diff adds irreversible guard -> in scope, refused" 1
build regdel; rm -f "$REC/readiness.json"
printf '{"schema_version":1,"guards":[{"id":"g1","tier":"A","harm":"irreversible"}]}\n' > "$REPO/docs/guards/registry.json"
rgit "$REPO" add -A; GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' rgit "$REPO" commit -qm 'strict base'; BASE=$(rgit "$REPO" rev-parse HEAD)
rgit "$REPO" rm -q docs/guards/registry.json; GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' rgit "$REPO" commit -qm 'delete registry'; HEAD=$(rgit "$REPO" rev-parse HEAD)
                        run "S6 registry whole-file deletion of Strict guards -> in scope, refused" 1
build regbad; rm -f "$REC/readiness.json"
printf '{not json\n' > "$REPO/docs/guards/registry.json"
rgit "$REPO" add -A; GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' rgit "$REPO" commit -qm 'bad base'; BASE=$(rgit "$REPO" rev-parse HEAD)
printf '{"schema_version":1,"guards":[]}\n' > "$REPO/docs/guards/registry.json"
rgit "$REPO" add -A; GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' rgit "$REPO" commit -qm 'fix'; HEAD=$(rgit "$REPO" rev-parse HEAD)
                        run "S7 unparseable base registry.json in diff -> fail closed" 1
build regdown; rm -f "$REC/readiness.json"
printf '{"schema_version":1,"guards":[{"id":"g1","tier":"A","harm":"irreversible"}]}\n' > "$REPO/docs/guards/registry.json"
rgit "$REPO" add -A; GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' rgit "$REPO" commit -qm 'strict base'; BASE=$(rgit "$REPO" rev-parse HEAD)
printf '{"schema_version":1,"guards":[{"id":"g1","tier":"C","harm":"reversible"}]}\n' > "$REPO/docs/guards/registry.json"
rgit "$REPO" add -A; GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' rgit "$REPO" commit -qm 'downgrade'; HEAD=$(rgit "$REPO" rev-parse HEAD)
                        run "S7b registry downgrade of Strict guard to tier C -> in scope, refused" 1
build sym; mv "$REC/readiness.json" "$C/real-readiness.json"; ln -s "$C/real-readiness.json" "$REC/readiness.json"
                        run "S8 readiness.json is a symlink -> refused" 1 --scope strict
build fence; printf '\n```\nVerdict: FAIL\n```\n' >> "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
                        run "S9 Verdict: FAIL on a body line inside a code fence -> refused (no fence exemption)" 1 --scope strict
build inline; printf '\nThe earlier draft said `Verdict: FAIL` but that is fixed.\n' >> "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
                        run "S10 inline prose mention of \`Verdict: FAIL\` -> still ready" 0 --scope strict
build nan; sed -i.bak 's/"callers":\["bin\/demo.py"\]/"callers":["bin\/demo.py"],"x":NaN/' "$REC/case-plan.json"; rm -f "$REC/case-plan.json.bak"; rehash
                        run "S11 case-plan.json with NaN (not RFC 8259) -> refused" 1 --scope strict
build blank; sed -i.bak 's/"states":\["absent input"\]/"states":["   "]/' "$REC/case-plan.json"; rm -f "$REC/case-plan.json.bak"; rehash
                        run "S12 case-plan.json states entry is whitespace -> refused" 1 --scope strict
build nocallers; sed -i.bak 's/"callers":\["bin\/demo.py"\]/"callers":[]/' "$REC/case-plan.json"; rm -f "$REC/case-plan.json.bak"; rehash
                        run "S13 case-plan.json empty callers -> refused" 1 --scope strict
build dpfail; jset 'd["decision_point_faults"][0]["result"]="fail"'
                        run "S14 decision-point fault row result=fail -> refused" 1 --scope strict
build dpbranch; jset 'd["decision_point_faults"][0]["branch"]="  "'
                        run "S15 decision-point fault row blank branch -> refused" 1 --scope strict
build tamper; printf ' ' >> "$REC/case-plan.json"; mt "$REC/case-plan.json" 1700000500
                        run "S16 case-plan.json edited after hashing -> refused" 1 --scope strict
build headmm; printf '# more\n' >> "$REPO/README.md"; rgit "$REPO" add -A; GIT_AUTHOR_DATE='1700001200 +0000' GIT_COMMITTER_DATE='1700001200 +0000' rgit "$REPO" commit -qm more; HEAD=$(rgit "$REPO" rev-parse HEAD)
                        run "S17 head moved after readiness.json was written -> refused" 1 --scope strict
build family; sed -i.bak 's/^Model:.*/Model: claude-sonnet-5-5/' "$REC/pre-code-check.md"; rm -f "$REC/pre-code-check.md.bak"; mt "$REC/pre-code-check.md" 1700000600
                        run "S18 pre-code check by same family as author -> refused" 1 --scope strict
build late; mt "$REC/pre-code-check.md" 1700002000
                        run "S19 pre-code-check.md after first impl commit, no disclosure -> refused" 1 --scope strict
build latedisc; mt "$REC/pre-code-check.md" 1700002000
python3 - "$REC/case-plan.json" <<'PY'
import json,sys;p=sys.argv[1];d=json.load(open(p));d["late_plan_disclosed"]=True;json.dump(d,open(p,"w"))
PY
rehash; mt "$REC/pre-code-check.md" 1700002000; jset 'd["late_plan"]=True; d["late_reason"]="plan written after hotfix commit"'
                        run "S20 late pre-code-check fully disclosed (late_plan+late_reason+late_plan_disclosed) -> ready" 0 --scope strict
build dupscope;          run "S21 invalid scope token -> refused" 1 --scope bogus

printf '\nSUMMARY: %s scenario(s) did not match expectation\n' "$FAILS"
exit "$FAILS"
