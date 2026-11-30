#!/usr/bin/env bash
# Live driver: runs the real bin/fm-review-record.py and bin/fm-dod-lib.sh from the
# worktree against a disposable FM_HOME, NM_HOME (state.sqlite) and git repo.
# Usage: drive-calibrated-gate.sh <worktree-root>
set -u
ROOT=$1
REC="$ROOT/bin/fm-review-record.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-cal-drive.XXXXXX")
trap 'rm -rf "$T"' EXIT
URL=https://github.com/example/repo/pull/42
g() { git -C "$T/wt" -c user.name=t -c user.email=t@example.invalid "$@"; }

git init -q -b main "$T/wt"
echo base > "$T/wt/README"; g add README; g commit -qm base
BASE=$(g rev-parse HEAD)
g checkout -q -b fm/drive
echo change > "$T/wt/app.txt"; g add app.txt; g commit -qm 'ship change'
H=$(g rev-parse HEAD); HTREE=$(g rev-parse "$H^{tree}")
mkdir -p "$T/home/state"
printf 'worktree=%s\nkind=ship\nmodel=claude-opus-4-6\nbranch=fm/drive\nmode=no-mistakes\npr=%s\n' "$T/wt" "$URL" > "$T/home/state/task-d.meta"

# db <path> <run-spec...>: each spec is id|status|head|tree|served|provider|widens|protected|step_status|override
db() {
  local p=$1; shift; rm -f "$p"; mkdir -p "$(dirname "$p")"
  python3 - "$p" "$T/wt" "$URL" "$@" <<'PY'
import sqlite3, sys
p, wt, url, *specs = sys.argv[1:]
db = sqlite3.connect(p)
db.executescript('''
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT, status TEXT, created_at INTEGER,
 reviewed_head TEXT, review_approved_head_sha TEXT, reviewed_tree TEXT, served_model TEXT, served_model_provider TEXT,
 loosens_deny_allow_list TEXT, widens_guard TEXT, customer_data_billing_spend TEXT, protected_class TEXT, review_certified_at INTEGER);
CREATE TABLE agent_invocations (run_id TEXT, step_name TEXT, agent TEXT, model TEXT, model_provider TEXT, status TEXT, role TEXT);
CREATE TABLE step_results (run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT);
''')
db.execute("INSERT INTO repos VALUES ('r', ?)", (wt,))
for n, s in enumerate(specs):
    f = s.split('|'); rid, status, head, tree, served, prov, widens, prot, step, override = f[:10]; wmodel, wprov = (f[10], f[11]) if len(f) > 11 else ('claude-opus-4-6', 'anthropic')
    db.execute("INSERT INTO runs VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        (rid, 'r', 'fm/drive', url, status, 100 + n, head, head, tree, served, prov or None,
         'no', widens, 'no', prot, 100 + n))
    db.execute("INSERT INTO agent_invocations VALUES (?,?,?,?,?,?,?)", (rid, 'fix', 'agent', wmodel, wprov, 'completed', 'writer'))
    db.execute("INSERT INTO agent_invocations VALUES (?,?,?,?,?,?,?)", (rid, 'review', 'codex', served, prov or None, 'completed', 'reader'))
    db.execute("INSERT INTO step_results VALUES (?,?,?,?)", (rid, 'review', step, override or None))
db.commit()
PY
}
verify() {  # <nm_home> <head> <base>
  NM_HOME=$1 FM_HOME="$T/home" python3 "$REC" verify --pr "$URL" --head "$2" --task task-d --base "$3" --json
}
show() {  # <label> <json>
  printf '\n### %s\n' "$1"
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); keep={k:d.get(k) for k in ("ok","source","report","protected_class","carried_from","reader_model","error") if k in d}; e=keep.get("error"); e and e.update(message=e.get("message","")[:220]); print(json.dumps(keep, indent=1))' "$2" 2>/dev/null || printf '%s\n' "$2"
}
run_case() {  # <label> <nm_home> [head] [base]
  local out; out=$(verify "$2" "${3:-$H}" "${4:-$BASE}" 2>&1); show "$1" "$out"
}

echo "# Calibrated no-mistakes gate live drive  (H=${H:0:12})"
db "$T/nm1/state.sqlite" "run-a|completed|$H|$HTREE|gpt-5.4|openai|no|no|completed|"
run_case "S1 cross-family certified run at exact head (served gpt-5.4, authors anthropic)" "$T/nm1"
printf '\n### S1b plan from the same certification\n'
NM_HOME="$T/nm1" FM_HOME="$T/home" python3 "$REC" plan --pr "$URL" --head "$H" --task task-d --base "$BASE" 2>&1 | head -c 1500; echo

db "$T/nm2/state.sqlite" "run-a|completed|$H|$HTREE|gpt-5.4|openai|no|yes|completed|"
run_case "S2 protected_class=yes holds (expect not-qualified / protected_class)" "$T/nm2"
db "$T/nm3/state.sqlite" "run-a|completed|$H|$HTREE|gpt-5.4|openai|yes|no|completed|"
run_case "S3 widens_guard=yes earns no credit" "$T/nm3"
db "$T/nm4/state.sqlite" "run-a|completed|$H|$HTREE|internal-oai|openai|no|no|completed|"
run_case "S4 unknown served_model (internal-oai + provider openai) earns no credit" "$T/nm4"
db "$T/nm5/state.sqlite" "run-a|completed|$H|$HTREE|claude-sonnet-4-5|anthropic|no|no|completed|"
run_case "S5 same-family reader (claude) leaves anthropic writer uncovered" "$T/nm5"
db "$T/nm6/state.sqlite" "run-a|completed|$H|$HTREE|gpt-5.4|openai|no|no|completed|operator skipped"
run_case "S6 overridden review step earns no credit" "$T/nm6"
mkdir -p "$T/nm7" "$T/nm-src"; cp "$T/nm1/state.sqlite" "$T/nm-src/state.sqlite"; ln -s "$T/nm-src/state.sqlite" "$T/nm7/state.sqlite"
run_case "S7 symlinked state.sqlite earns no credit" "$T/nm7"
mkdir -p "$T/nm8" "$T/nm-src2"; cp "$T/nm1/state.sqlite" "$T/nm-src2/state.sqlite"; ln "$T/nm-src2/state.sqlite" "$T/nm8/state.sqlite"
run_case "S8 multi-link (hard-linked) state.sqlite earns no credit" "$T/nm8"
mkdir -p "$T/nm9"
run_case "S9 absent state.sqlite (mode=no-mistakes) does not pass" "$T/nm9"

mkdir -p "$T/nm9b"; head -c 4096 /dev/urandom > "$T/nm9b/state.sqlite"
run_case "S9b unreadable (garbage bytes) state.sqlite does not pass" "$T/nm9b"
db "$T/nm9c/state.sqlite" "run-a|completed|$H|$HTREE|gpt-5.4|openai|no|no|completed||gpt-5.2-codex|openai"
run_case "S9c pipeline writer gpt-5.2-codex (openai) is not covered by served gpt-5.4 (openai)" "$T/nm9c"

# S10 standing external FAIL at H blocks the certified run.
cp -R "$T/home" "$T/home-fail"
printf 'VERDICT: FAIL head=%s\n' "$H" > "$T/fail.md"
FM_HOME="$T/home-fail" python3 "$REC" review --pr "$URL" --head "$H" --verdict FAIL --reader-model gemini-2.5-pro \
  --author-groups '{"ship":["claude-opus-4-6"]}' --loosens-deny-allow-list no --widens-guard no \
  --customer-data-billing-spend no --report "$T/fail.md" >/dev/null
out=$(NM_HOME="$T/nm1" FM_HOME="$T/home-fail" python3 "$REC" verify --pr "$URL" --head "$H" --task task-d --base "$BASE" --json 2>&1)
show "S10 standing external FAIL at H blocks the certified run" "$out"

# S11 clean base merge: certified at R=H, base advances, branch merges base cleanly -> H2.
g checkout -q main; echo other > "$T/wt/other.txt"; g add other.txt; g commit -qm 'base moves'
TRUNK=$(g rev-parse HEAD); g checkout -q fm/drive; g merge -q --no-edit main; H2=$(g rev-parse HEAD)
run_case "S11 certified R carried across clean base merge to H2=${H2:0:12}" "$T/nm1" "$H2" "$TRUNK"

# S12 sticky protected across carry: failed run at R said protected_class=yes; external PASS at R says no.
db "$T/nm12/state.sqlite" "run-old|failed|$H|$HTREE|gpt-5.4|openai|no|yes|completed|"
cp -R "$T/home" "$T/home-prot"
printf 'VERDICT: PASS head=%s\nProtected class: no - routine\n' "$H" > "$T/pass.md"
FM_HOME="$T/home-prot" python3 "$REC" review --pr "$URL" --head "$H" --verdict PASS --reader-model gpt-5.4 \
  --author-groups '{"all":["claude-opus-4-6"]}' --loosens-deny-allow-list no --widens-guard no \
  --customer-data-billing-spend no --report "$T/pass.md" >/dev/null 2>"$T/rec.err" || cat "$T/rec.err"
out=$(NM_HOME="$T/nm12" FM_HOME="$T/home-prot" python3 "$REC" verify --pr "$URL" --head "$H2" --task task-d --base "$TRUNK" --json 2>&1)
show "S12 earlier no-mistakes protected_class=yes at R is sticky over a carried external 'no' PASS" "$out"

db "$T/nm12c/state.sqlite" "run-old|failed|$H|$HTREE|gpt-5.4|openai|no|no|completed|"
out=$(NM_HOME="$T/nm12c" FM_HOME="$T/home-prot" python3 "$REC" verify --pr "$URL" --head "$H2" --task task-d --base "$TRUNK" --json 2>&1)
show "S12-control same history, but the failed run said protected_class=no: the external PASS carries" "$out"

# S13 verification plan emission.
mkdir -p "$T/home/data/task-d"
cat > "$T/home/data/task-d/brief.md" <<'EOF'
# Task
## Captain's intent
Keep the badge green without weakening guards.
## Firstmate spec
### Out of scope
- Do not redesign billing.
### Implementation
Update badge check.
# Definition of done
## Definition Of Done (task)
### Mandatory items
- M1 Source: captain intent. Expected: Badge check passes. Verify: run the badge check. Edge/negative: a failing badge is reported. Evidence place: CI log. Authority: agent.
## How You're Graded
Mandatory items pass or fail.
EOF
printf '\n### S13 bin/fm-dod-lib.sh --verification-plan <brief>  (section headings + rubric field lines)\n'
bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$T/home/data/task-d/brief.md" > "$T/plan.md" 2>&1; echo "rc=$?"
sed -n 1,400p "$T/plan.md" | grep -nE '^#|loosens_deny_allow_list|widens_guard|customer_data_billing_spend|protected_class|Out of scope|Badge check' "$T/plan.md" | head -60
printf -- "--- first 40 lines of emitted plan ---\n"; head -40 "$T/plan.md"
