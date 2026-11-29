#!/usr/bin/env bash
# Drives bin/fm-guard-readiness.py check end-to-end in disposable git repos.
# Usage: drive-gate-cli.sh <worktree>
set -u
WT=$1; GATE="$WT/bin/fm-guard-readiness.py"
T=$(mktemp -d); trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
g() { local r=$1; shift; git -C "$r" -c user.name=t -c user.email=t@example.invalid "$@"; }
sha() { python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }
mt() { python3 -c 'import os,sys;t=int(sys.argv[2]);os.utime(sys.argv[1],(t,t))' "$1" "$2"; }
run() { # label, then gate args after the fixed ones
  local label=$1; shift
  local out rc
  out=$(python3 - "$GATE" "$@" <<'PY'
import subprocess,sys,time
t=time.time()
try:
    p=subprocess.run(["python3",sys.argv[1],"check","--json",*sys.argv[2:]],capture_output=True,text=True,timeout=20)
    print(f"rc={p.returncode} secs={time.time()-t:.2f}"); print(p.stdout.strip() or p.stderr.strip())
except subprocess.TimeoutExpired:
    print("rc=TIMEOUT (gate hung > 20s)")
PY
)
  printf '\n### %s\n%s\n' "$label" "$out"
}
fixture() { # name -> sets R REPO REC CFG BASE HEAD
  R="$T/$1"; REPO="$R/repo"; REC="$R/rec"; CFG="$R/cfg.md"
  mkdir -p "$REPO/bin" "$REPO/docs/guards" "$REC"
  g "$REPO" init -q -b main; echo '{"schema_version":1,"guards":[]}' > "$REPO/docs/guards/registry.json"; echo x > "$REPO/README.md"
  g "$REPO" add -A; GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' g "$REPO" commit -q -m base; BASE=$(g "$REPO" rev-parse HEAD)
  echo '# cfg' > "$CFG"
  cat > "$REC/case-plan.json" <<'J'
{"schema":"fm-case-plan.v1","contract_criteria":[{"id":"C1","description":"check_a rejects empty"}],
 "required_cases":[{"id":"R1","source":"C1","description":"empty vs non-empty"}],
 "decision_points":[{"id":"D1","location":"bin/demo.py::check_a","branch":"Rejects empty input"}]}
J
  PS=$(sha "$REC/case-plan.json"); printf '%s  case-plan.json\n' "$PS" > "$REC/case-plan.sha256"
  printf 'Model: openai-codex/gpt-6.1-terra\nVerdict: PASS\nPlan-SHA256: %s\n\nIndependent pre-code check passed.\n' "$PS" > "$REC/pre-code-check.md"
  mt "$REC/case-plan.json" 1700000500; mt "$REC/case-plan.sha256" 1700000500; mt "$REC/pre-code-check.md" 1700000600
  printf 'def check_a(x):\n    return bool(x)\n' > "$REPO/bin/demo.py"; g "$REPO" add -A
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' g "$REPO" commit -q -m impl; HEAD=$(g "$REPO" rev-parse HEAD)
  cat > "$REC/readiness.json" <<J
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$BASE","head_sha":"$HEAD","plan_sha256":"$PS",
 "config_sha256":"$(sha "$CFG")","harm_record":"case-plan.json:1","author_models":["claude-opus-5-5"],"late_plan":false,"late_reason":"",
 "pre_code_probe":{"command":"python3 bin/demo.py","observed":"ok"},
 "criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"bash t.sh a","observed":"ok","result":"pass"}],
 "decision_point_faults":[{"decision_id":"D1","location":"bin/demo.py::check_a","branch":"Empty input refusal","fault_kind":"absent",
   "test_command":"bash t.sh f","observed":"refused","result":"pass","control_command":"bash t.sh c","control_observed":"bypass failed"}]}
J
}
A() { echo --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --config-file "$CFG"; }

fixture happy;   run "S1 strict scope, complete valid artifacts -> ready" $(A) --scope strict --auto
fixture norjs;   rm "$REC/readiness.json"; run "S2 strict scope, readiness.json missing -> refused" $(A) --scope strict --auto
fixture p12;     mkfifo "$REC/pipe"; rm "$REC/readiness.json"; mkfifo "$REC/readiness.json"; chmod 000 "$REC"
                 run "S3 exempt-p12 with record dir chmod 000 and readiness.json as a FIFO -> ok, out of scope, no reads" $(A) --scope exempt-p12 --auto
                 chmod 755 "$REC"
fixture fifo;    rm "$REC/readiness.json"; mkfifo "$REC/readiness.json"; run "S4 strict scope, readiness.json is a FIFO -> refused fast, no hang" $(A) --scope strict --auto
fixture link;    mv "$REC/readiness.json" "$R/real.json"; ln -s "$R/real.json" "$REC/readiness.json"; run "S5 strict scope, readiness.json is a symlink -> refused" $(A) --scope strict --auto
fixture nan;     python3 - "$REC/case-plan.json" <<'PY'
import sys;p=sys.argv[1];s=open(p).read().replace('"schema":"fm-case-plan.v1"','"schema":"fm-case-plan.v1","x":NaN',1);open(p,"w").write(s)
PY
                 PS=$(sha "$REC/case-plan.json"); printf '%s  case-plan.json\n' "$PS" > "$REC/case-plan.sha256"; mt "$REC/case-plan.sha256" 1700000500
                 run "S6 case-plan.json holds a NaN token (not RFC 8259) -> refused" $(A) --scope strict --auto
fixture dupk;    python3 - "$REC/case-plan.json" <<'PY'
import sys;p=sys.argv[1];s=open(p).read().replace('"schema":"fm-case-plan.v1"','"schema":"fm-case-plan.v1","schema":"fm-case-plan.v1"',1);open(p,"w").write(s)
PY
                 run "S7 case-plan.json has a duplicate key -> refused" $(A) --scope strict --auto
fixture emptyb;  python3 - "$REC/case-plan.json" <<'PY'
import json,sys;p=sys.argv[1];d=json.load(open(p));d["decision_points"]=[];open(p,"w").write(json.dumps(d))
PY
                 run "S8 case-plan.json decision_points empty -> refused" $(A) --scope strict --auto
fixture vfail;   printf '\nVerdict: FAIL\n' >> "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
                 run "S9 pre-code-check.md body has a standalone 'Verdict: FAIL' line -> refused" $(A) --scope strict --auto
fixture vinl;    printf '\nAn earlier draft said `Verdict: FAIL` inline; it is resolved.\n' >> "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
                 run "S10 control: inline (non-standalone) 'Verdict: FAIL' mention in prose -> still ready" $(A) --scope strict --auto
fixture fam;     sed -i '' 's#^Model: .*#Model: claude-sonnet-5-5#' "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
                 run "S11 pre-code reviewer is same family as author (claude/claude) -> refused" $(A) --scope strict --auto
fixture late;    mt "$REC/pre-code-check.md" 1700002000; mt "$REC/case-plan.sha256" 1700002000
                 run "S12 plan and pre-code check written after first commit, no late disclosure -> refused" $(A) --scope strict --auto
                 python3 - "$REC" <<'PY'
import json,sys,hashlib,os
r=sys.argv[1]; d=json.load(open(r+"/case-plan.json")); d["late_plan_disclosed"]=True; open(r+"/case-plan.json","w").write(json.dumps(d))
ps=hashlib.sha256(open(r+"/case-plan.json","rb").read()).hexdigest(); open(r+"/case-plan.sha256","w").write(ps+"  case-plan.json\n")
t=open(r+"/pre-code-check.md").read().splitlines(); t=[("Plan-SHA256: "+ps if l.startswith("Plan-SHA256:") else l) for l in t]; open(r+"/pre-code-check.md","w").write("\n".join(t)+"\n")
j=json.load(open(r+"/readiness.json")); j.update(plan_sha256=ps,late_plan=True,late_reason="emergency follow-up; plan written after first commit"); open(r+"/readiness.json","w").write(json.dumps(j))
for f in ("case-plan.sha256","pre-code-check.md"): os.utime(r+"/"+f,(1700002000,1700002000))
PY
                 run "S13 same late timing, but late_plan=true + late_reason + late_plan_disclosed=true -> ready" $(A) --scope strict --auto
fixture headb;   python3 - "$REC/readiness.json" <<'PY'
import json,sys;p=sys.argv[1];d=json.load(open(p));d["head_sha"]="0"*40;open(p,"w").write(json.dumps(d))
PY
                 run "S14 readiness.json head_sha is not the reviewed head -> refused" $(A) --scope strict --auto
fixture badtok;  run "S15 unknown guard_design_scope token 'strictish' -> refused" $(A) --scope strictish --auto
fixture std;     run "S16 standard scope but readiness.json present -> readiness presence puts it in scope; valid artifacts -> ready" $(A) --scope standard --auto

# Registry trigger cases: unmarked task (no --scope), empty record dir
reg() { # name base_json head_json|DELETE
  R="$T/$1"; REPO="$R/repo"; REC="$R/rec"; CFG="$R/cfg.md"; mkdir -p "$REPO/docs/guards" "$REC"; echo '# cfg' > "$CFG"
  g "$REPO" init -q -b main; printf '%s\n' "$2" > "$REPO/docs/guards/registry.json"; g "$REPO" add -A; g "$REPO" commit -q -m base; BASE=$(g "$REPO" rev-parse HEAD)
  if [ "$3" = DELETE ]; then g "$REPO" rm -q docs/guards/registry.json; else printf '%s\n' "$3" > "$REPO/docs/guards/registry.json"; g "$REPO" add -A; fi
  g "$REPO" commit -q -m change; HEAD=$(g "$REPO" rev-parse HEAD)
}
B='{"schema_version":1,"guards":[{"id":"g","version":"1","tier":"B","harm":"irreversible","remedy":"r","trigger":"t","source":"s","exemptions":[],"budget":1,"test":"tests/a.test.sh","layer_note":"x","telemetry_note":"y","emitters":["e"],"sites":["a"]}]}'
m() { jq -c "$1" <<<"$B"; }
reg routine "$B" "$(m '.guards[0].sites+=["b"]|.guards[0].test="tests/b.test.sh"|.guards[0].layer_note="z"|.guards[0].telemetry_note="w"|.guards[0].emitters+=["f"]|.guards[0].version="2"')"
  run "R1 unmarked task: routine bookkeeping edit (sites,test,layer_note,telemetry_note,emitters,version) on irreversible guard -> out of scope" $(A) --auto
for f in tier:'"A"' harm:'"reversible"' remedy:'"r2"' trigger:'"t2"' source:'"s2"' exemptions:'["p12"]'; do k=${f%%:*}; v=${f#*:}
  reg "c-$k" "$B" "$(m ".guards[0].$k=$v")"; run "R2 unmarked task: contract edit .$k=$v on irreversible guard -> Strict, refused for missing readiness" $(A) --auto; done
reg budget "$B" "$(m '.guards[0].budget=true|.guards[0].sites+=["b"]')"
  run "R3 unmarked task: budget 1 -> true hidden beside a sites edit -> Strict" $(A) --auto
reg delete "$B" DELETE; run "R4 unmarked task: whole registry.json deleted while base held an irreversible guard -> Strict" $(A) --auto
reg badbase '{"schema_version":1,"guards":[{"id":"g","tier":"A","harm":"irreversible","n":1,"n":2}]}' '{"schema_version":1,"guards":[]}'
  run "R5 unmarked task: base registry unparseable (duplicate key) -> fail closed" $(A) --auto
reg stdconf "$B" "$(m '.guards[0].remedy="r2"')"; run "R6 standard scope declared while diff edits a Strict guard contract -> conflict refused" $(A) --scope standard --auto
reg p12reg "$B" "$(m '.guards[0].remedy="r2"')"; run "R7 exempt-p12 scope while diff edits a Strict guard contract -> exempt, zero delay" $(A) --scope exempt-p12 --auto
reg softc '{"schema_version":1,"guards":[]}' '{"schema_version":1,"guards":[{"id":"soft","tier":"C","harm":"reversible"}]}'
  run "R8 unmarked task: adds reversible tier-C guard -> out of scope" $(A) --auto
fixture std2;    rm "$REC/readiness.json"; run "S16b standard scope, no readiness.json, no registry change -> out of scope, ready" $(A) --scope standard --auto
fixture fence;   printf '\nExample of a failing record:\n\n```\nVerdict: FAIL\n```\n' >> "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
                 run "S17 pre-code-check.md quotes 'Verdict: FAIL' as a standalone line inside a fenced code block" $(A) --scope strict --auto
fixture inv;     run "S18 case-plan.json has no callers, routes, or states inventory (intent lists them as required non-empty) -> observed result" $(A) --scope strict --auto
fixture inv2;    python3 - "$REC/case-plan.json" <<'PY'
import json,sys;p=sys.argv[1];d=json.load(open(p));d.update(callers=[],routes=[],states=[]);open(p,"w").write(json.dumps(d))
PY
                 python3 - "$REC" <<'PY'
import json,sys,hashlib,os
r=sys.argv[1]; ps=hashlib.sha256(open(r+"/case-plan.json","rb").read()).hexdigest(); open(r+"/case-plan.sha256","w").write(ps+"  case-plan.json\n")
t=[("Plan-SHA256: "+ps if l.startswith("Plan-SHA256:") else l) for l in open(r+"/pre-code-check.md").read().splitlines()]; open(r+"/pre-code-check.md","w").write("\n".join(t)+"\n")
j=json.load(open(r+"/readiness.json")); j["plan_sha256"]=ps; open(r+"/readiness.json","w").write(json.dumps(j))
os.utime(r+"/case-plan.sha256",(1700000500,1700000500)); os.utime(r+"/pre-code-check.md",(1700000600,1700000600))
PY
                 run "S19 case-plan.json has callers=[], routes=[], states=[] (all empty) -> observed result" $(A) --scope strict --auto
fixture upper;   sed -i '' 's/^Verdict: PASS/VERDICT: PASS/' "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
                 run "S20 uppercase 'VERDICT: PASS' header (intent spelling) -> ready" $(A) --scope strict --auto
fixture blk;     printf '\nVERDICT: BLOCKED\n' >> "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
                 run "S21 body has a standalone 'VERDICT: BLOCKED' line -> refused" $(A) --scope strict --auto
fixture hblk;    sed -i '' 's/^Verdict: PASS/Verdict: BLOCKED/' "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
                 run "S22 header verdict is 'BLOCKED' -> refused" $(A) --scope strict --auto
