#!/usr/bin/env bash
# Manual live driver for bin/fm-guard-readiness.py against a disposable git repo
# and readiness directory. Usage: drive-gate.sh <worktree>
set -u
WT=$1
GATE="$WT/bin/fm-guard-readiness.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-gate-drive.XXXXXX")
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
g() { git -C "$REPO" -c user.name=t -c user.email=t@example.invalid "$@"; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
mt() { python3 -c 'import os,sys; t=int(sys.argv[2]); os.utime(sys.argv[1],(t,t))' "$1" "$2"; }

build() {
  C="$T/$1"; REPO="$C/repo"; REC="$C/rec"; CFG="$C/skill.md"
  mkdir -p "$REPO/bin" "$REPO/docs/guards" "$REC"
  g init -q -b main
  echo '{"schema_version":1,"guards":[]}' > "$REPO/docs/guards/registry.json"
  echo base > "$REPO/README.md"; g add -A
  GIT_COMMITTER_DATE='1700000000 +0000' GIT_AUTHOR_DATE='1700000000 +0000' g commit -qm base
  BASE=$(g rev-parse HEAD)
  echo '# skill' > "$CFG"
  printf '# design\nHarm: irreversible loss\n' > "$REC/design.md"
  printf '# case plan prose\n' > "$REC/case-plan.md"
  cat > "$REC/case-plan.json" <<'J'
{"schema":"fm-case-plan.v1","callers":["bin/demo.py"],"routes":["demo CLI"],"states":["absent input"],
 "contract_criteria":[{"id":"C1","description":"check_a rejects empty"}],
 "required_cases":[{"id":"R1","source":"C1","description":"empty vs non-empty"}],
 "decision_points":[{"id":"D1","location":"bin/demo.py::check_a","branch":"rejects empty"}]}
J
  rehash
  cat > "$REPO/bin/demo.py" <<'P'
def check_a(x):
    return bool(x)
P
  g add -A; GIT_COMMITTER_DATE='1700001000 +0000' GIT_AUTHOR_DATE='1700001000 +0000' g commit -qm impl
  HEAD=$(g rev-parse HEAD)
  readiness
}
rehash() {
  PS=$(sha "$REC/case-plan.json"); DS=$(sha "$REC/design.md")
  printf '%s  case-plan.json\n' "$PS" > "$REC/case-plan.sha256"
  printf 'Model: openai-codex/gpt-6.1-terra\nVerdict: PASS\nPlan-SHA256: %s\nDesign-SHA256: %s\n\n%s\n' "$PS" "$DS" "${BODY:-Check passed.}" > "$REC/pre-code-check.md"
  for f in case-plan.json case-plan.sha256 design.md case-plan.md; do mt "$REC/$f" 1700000500; done
  mt "$REC/pre-code-check.md" 1700000600
}
readiness() {
  cat > "$REC/readiness.json" <<J
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$BASE","head_sha":"$HEAD",
 "plan_sha256":"$(sha "$REC/case-plan.json")","config_sha256":"$(sha "$CFG")","harm_record":"design.md:2",
 "author_models":["claude-opus-5-5"],"late_plan":false,"late_reason":"",
 "pre_code_probe":{"command":"python3 bin/demo.py","observed":"ok"},
 "criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t a","observed":"ok","result":"pass"}],
 "decision_point_faults":[{"decision_id":"D1","location":"bin/demo.py::check_a","branch":"empty refused","fault_kind":"absent","test_command":"t f","observed":"refused","result":"pass","control_command":"t c","control_observed":"failed"}]}
J
}
run() { # label, extra args...
  local label=$1; shift
  echo "### $label"
  echo "\$ fm-guard-readiness.py check --json $*"
  python3 "$GATE" check --json --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --config-file "$CFG" "$@"
  echo "[exit=$?]"; echo
}

build s1; run "S1 happy path: valid Strict readiness passes" --scope strict

build s2; run "S2 exempt-p12 with valid readiness files present: out of scope, no inputs digested" --scope exempt-p12 --auto
echo 'NOT JSON' > "$REC/readiness.json"; chmod 000 "$REC"
run "S2b exempt-p12 after chmod 000 on rec dir and garbage readiness.json" --scope exempt-p12 --auto
chmod 755 "$REC"

build s3; rm "$REC/readiness.json"; run "S3 Strict scope with readiness.json missing: refuses" --scope strict --auto

build s4; BODY=$'Notes:\n```\nVERDICT: FAIL\n```' rehash; readiness
run "S4 fenced standalone VERDICT: FAIL in pre-code-check body: refuses (no fence exemption)" --scope strict

build s5; BODY='We considered `Verdict: FAIL` earlier but it is resolved.' rehash; readiness
run "S5 inline prose mention of Verdict: FAIL does not start a line: passes" --scope strict

build s6; python3 - "$REC/case-plan.json" <<'P'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["callers"]=["   "]; json.dump(d,open(p,"w"))
P
rehash; readiness; run "S6 whitespace-only callers entry in case-plan.json: refuses" --scope strict

build s7; printf '{"schema":"fm-case-plan.v1","callers":[NaN]}' > "$REC/case-plan.json"; rehash; readiness
run "S7 non-RFC-8259 case-plan.json (NaN): refuses" --scope strict

build s8; printf '0%.0s' {1..64} > /dev/null; echo "$(printf 'a%.0s' {1..64})  case-plan.json" > "$REC/case-plan.sha256"
mt "$REC/case-plan.sha256" 1700000500
run "S8 case-plan.sha256 mismatch: refuses" --scope strict

build s9; mv "$REC/readiness.json" "$C/real.json"; ln -s "$C/real.json" "$REC/readiness.json"
run "S9 symlinked readiness.json: refuses" --scope strict

build s10; sed -i '' 's#^Model: .*#Model: claude-sonnet-5-5#' "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600
run "S10 pre-code reviewer from same family as author: refuses" --scope strict

build s11; mt "$REC/pre-code-check.md" 1700002000
run "S11 pre-code-check.md written after implementation commit, no late disclosure: refuses" --scope strict

# Registry triggers: no metadata scope, no readiness.json.
build s12; rm "$REC/readiness.json"
echo '{"schema_version":1,"guards":[{"id":"g-x","tier":"B","harm":"irreversible"}]}' > "$REPO/docs/guards/registry.json"
g add -A; GIT_COMMITTER_DATE='1700002000 +0000' GIT_AUTHOR_DATE='1700002000 +0000' g commit -qm 'add strict guard'; HEAD=$(g rev-parse HEAD)
run "S12 unmarked Strict-tier registry diff with no metadata and no readiness.json: auto-triggers and refuses" --auto
BASE=$HEAD; g rm -q docs/guards/registry.json
GIT_COMMITTER_DATE='1700003000 +0000' GIT_AUTHOR_DATE='1700003000 +0000' g commit -qm 'delete registry'; HEAD=$(g rev-parse HEAD)
run "S12b whole-file registry deletion with Strict guard at base: auto-triggers and refuses" --auto

build s13; rm "$REC/readiness.json"
echo '{"schema_version":1,"guards":[{"id":"g-y","tier":"C","harm":"reversible"}]}' > "$REPO/docs/guards/registry.json"
g add -A; GIT_COMMITTER_DATE='1700002000 +0000' GIT_AUTHOR_DATE='1700002000 +0000' g commit -qm 'add tier C'; HEAD=$(g rev-parse HEAD)
run "S13 control: reversible tier-C registry diff stays out of scope" --auto

build s14; rm "$REC/readiness.json"; run "S14 control: standard scope, no readiness.json: out of scope" --scope standard --auto

build s15; rm "$REC/readiness.json"
echo '{"schema_version":1,"guards":[{"id":"g-z","tier":"B"}]}' > "$REPO/docs/guards/registry.json"
g add -A; GIT_COMMITTER_DATE='1700002000 +0000' GIT_AUTHOR_DATE='1700002000 +0000' g commit -qm 'malformed entry'; HEAD=$(g rev-parse HEAD)
run "S15 adversarial: registry entry with no harm field fails closed (in scope, refused)" --auto

build s16; python3 - "$REC/case-plan.json" <<'Q'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d.update(late_plan=True,late_reason="emergency rewrite after spike",late_plan_disclosed=True); json.dump(d,open(p,"w"))
Q
rehash; mt "$REC/case-plan.sha256" 1700002000; mt "$REC/pre-code-check.md" 1700002100; readiness
python3 - "$REC/readiness.json" <<'Q'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d.update(late_plan=True,late_reason="emergency rewrite after spike"); json.dump(d,open(p,"w"))
Q
run "S16 fully disclosed late plan (late_plan + late_reason + late_plan_disclosed) with late mtimes: passes" --scope strict

build s17; run "S17 control: readiness bound to current head passes" --scope strict
echo more >> "$REPO/README.md"; g add -A; GIT_COMMITTER_DATE='1700003000 +0000' GIT_AUTHOR_DATE='1700003000 +0000' g commit -qm more; HEAD=$(g rev-parse HEAD)
run "S17b same readiness.json after head moved to a new commit: refuses (stale head_sha)" --scope strict

build s18; run "S18 presence trigger: no --scope, valid readiness.json present: in scope and passes" --auto
echo '{"schema":"fm-guard-readiness.v1"}' > "$REC/readiness.json"
run "S18b presence trigger: no --scope, broken readiness.json present: in scope and refuses" --auto

build s19; run "S19 explicit --scope standard while readiness.json is present: record behavior" --scope standard --auto

build s20; rm "$REC/readiness.json"
echo '{"schema_version":1,"guards":[{"id":"g-d","tier":"B","harm":"irreversible"}]}' > "$REPO/docs/guards/registry.json"
g add -A; GIT_COMMITTER_DATE='1700001500 +0000' GIT_AUTHOR_DATE='1700001500 +0000' g commit -qm 'strict at base'; BASE=$(g rev-parse HEAD)
echo '{"schema_version":1,"guards":[{"id":"g-d","tier":"B","harm":"reversible"}]}' > "$REPO/docs/guards/registry.json"
g add -A; GIT_COMMITTER_DATE='1700002000 +0000' GIT_AUTHOR_DATE='1700002000 +0000' g commit -qm 'downgrade'; HEAD=$(g rev-parse HEAD)
run "S20 registry downgrade irreversible -> reversible, no metadata: auto-triggers and refuses" --auto

build s21; rm "$REC/readiness.json"
echo 'this is { not json' > "$REPO/docs/guards/registry.json"
g add -A; GIT_COMMITTER_DATE='1700001500 +0000' GIT_AUTHOR_DATE='1700001500 +0000' g commit -qm 'garbage base'; BASE=$(g rev-parse HEAD)
echo '{"schema_version":1,"guards":[]}' > "$REPO/docs/guards/registry.json"
g add -A; GIT_COMMITTER_DATE='1700002000 +0000' GIT_AUTHOR_DATE='1700002000 +0000' g commit -qm 'fix registry'; HEAD=$(g rev-parse HEAD)
run "S21 unparseable base registry.json, valid head, no metadata: fails closed" --auto
