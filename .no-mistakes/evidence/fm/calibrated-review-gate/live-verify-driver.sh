#!/usr/bin/env bash
# Live driver: runs the real bin/fm-review-record.py verify/plan CLI against a
# disposable FM_HOME, a disposable git worktree, and a state.sqlite that the
# real installed no-mistakes binary created in a disposable NM_HOME.
# Usage: live-verify-driver.sh <repo-root> <real-nm-db-copy>
set -u
set -o pipefail
ROOT=$1
REAL_DB=$2
RECORD="$ROOT/bin/fm-review-record.py"
T=$(mktemp -d /tmp/fm-live-verify.XXXX)
trap 'rm -rf "$T"' EXIT
URL=https://github.com/example/repo/pull/9
G() { git -C "$T/wt" -c user.name=t -c user.email=t@example.invalid "$@"; }
mkdir -p "$T/wt" "$T/home/state" "$T/nm"
git -C "$T/wt" init -q -b main
echo base > "$T/wt/README.md"; G add README.md; G commit -qm base
BASE=$(G rev-parse HEAD)
G checkout -q -b fm/fixture
echo change > "$T/wt/app.txt"; G add app.txt; G commit -qm 'ship change'
HEAD1=$(G rev-parse HEAD)
TREE=$(G rev-parse "HEAD^{tree}")
WT=$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$T/wt")
printf '%s\n' "worktree=$T/wt" kind=ship model=claude-opus-4-6 branch=fm/fixture mode=no-mistakes > "$T/home/state/task-x1.meta"
cp "$REAL_DB" "$T/nm/state.sqlite"

sql() { python3 - "$T/nm/state.sqlite" "$@"; }
run_verify() {  # <label> [extra flags]
  local label=$1; shift
  echo "### $label"
  echo "\$ NM_HOME=<disposable> FM_HOME=<disposable> fm-review-record.py verify --json $*"
  NM_HOME="$T/nm" FM_HOME="$T/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json "$@"
  echo "exit=$?"
  echo
}

echo "== Real no-mistakes schema (binary $(no-mistakes --version 2>&1 | awk '{print $3}')): insert a completed run with a completed review step =="
sql "$WT" "$URL" "$HEAD1" <<'PY'
import sqlite3, sys
db_path, wt, url, head = sys.argv[1:]
db = sqlite3.connect(db_path)
db.execute("INSERT INTO repos (id, working_path, upstream_url, default_branch, created_at) VALUES ('r1', ?, 'x', 'main', 1)", (wt,))
db.execute("INSERT INTO runs (id, repo_id, branch, head_sha, base_sha, status, pr_url, review_approved_head_sha, created_at, updated_at) VALUES ('run1','r1','fm/fixture',?, 'b','completed',?,?,100,100)", (head, url, head))
db.execute("INSERT INTO agent_invocations (id, run_id, step_name, round, purpose, agent, model, model_provider, session_mode, started_at, completed_at, duration_ms, exit_status) VALUES ('a1','run1','review',1,'review','codex','gpt-5.4','openai','fresh',1,2,1,'ok')")
db.execute("INSERT INTO step_results (id, run_id, step_name, step_order, status) VALUES ('s1','run1','review',1,'completed')")
db.commit()
PY
run_verify "S-A: current real schema has no certification columns -> no credit, falls back to external review"
echo "### S-A plan"
NM_HOME="$T/nm" FM_HOME="$T/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE"; echo "exit=$?"; echo

echo "== Simulate the upgraded no-mistakes schema: add certification columns and agent_invocations.role =="
sql "$HEAD1" "$TREE" <<'PY'
import sqlite3, sys
db_path, head, tree = sys.argv[1:]
db = sqlite3.connect(db_path)
for col, typ in [("reviewed_head","TEXT"),("reviewed_tree","TEXT"),("served_model","TEXT"),("served_model_provider","TEXT"),
                 ("loosens_deny_allow_list","TEXT"),("widens_guard","TEXT"),("customer_data_billing_spend","TEXT"),
                 ("protected_class","TEXT"),("review_certified_at","INTEGER")]:
    db.execute(f"ALTER TABLE runs ADD COLUMN {col} {typ}")
db.execute("ALTER TABLE agent_invocations ADD COLUMN role TEXT")
db.execute("UPDATE agent_invocations SET role='reader'")
db.execute("""UPDATE runs SET reviewed_head=?, reviewed_tree=?, served_model='gpt-5.4', served_model_provider='openai',
              loosens_deny_allow_list='no', widens_guard='no', customer_data_billing_spend='no', protected_class='no',
              review_certified_at=1700000100 WHERE id='run1'""", (head, tree))
db.commit()
PY
run_verify "S-B: certified cross-family run (gpt reader, claude author), protected_class=no, widens_guard=no -> PASS"
echo "### S-B plan"
NM_HOME="$T/nm" FM_HOME="$T/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE"; echo "exit=$?"; echo
echo "### S-B text verify"
NM_HOME="$T/nm" FM_HOME="$T/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE"; echo "exit=$?"; echo

set_run() { sql "$1" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1]); db.execute(sys.argv[2] if len(sys.argv) > 2 else "SELECT 1"); db.commit()
PY
}
upd() { python3 -c 'import sqlite3,sys; d=sqlite3.connect(sys.argv[1]); d.executescript(sys.argv[2]); d.commit()' "$T/nm/state.sqlite" "$1"; }

upd "UPDATE runs SET protected_class='yes'"
run_verify "S-C: protected_class=yes -> not-qualified/protected_class"
upd "UPDATE runs SET protected_class='no', widens_guard='yes'"
run_verify "S-D: widens_guard=yes -> refused"
upd "UPDATE runs SET widens_guard='no', served_model='mystery-model-9', served_model_provider=NULL"
run_verify "S-E: unknown served_model -> refused"
upd "UPDATE runs SET served_model='claude-sonnet-4-5', served_model_provider='anthropic'"
run_verify "S-F: same-family reader (claude reviews claude author) -> refused"
upd "UPDATE runs SET served_model='gpt-5.4', served_model_provider='openai'; INSERT INTO agent_invocations (id, run_id, step_name, round, purpose, agent, model, model_provider, session_mode, started_at, completed_at, duration_ms, exit_status, role) VALUES ('a2','run1','document',1,'fix','codex','gpt-5.4','openai','fresh',1,2,1,'ok','writer')"
run_verify "S-G: pipeline writer in same family as reader (no-mistakes:openai writer) -> uncovered, refused"
upd "UPDATE agent_invocations SET role='observer' WHERE id='a2'"
run_verify "S-H: same invocation as role=observer is not an author -> PASS again"
upd "UPDATE step_results SET override_reason='captain override' WHERE step_name='review'"
run_verify "S-I: overridden review step -> no credit"
upd "UPDATE step_results SET override_reason=NULL"

mv "$T/nm/state.sqlite" "$T/real.sqlite"; ln -s "$T/real.sqlite" "$T/nm/state.sqlite"
run_verify "S-J: symlinked state.sqlite -> refused"
rm "$T/nm/state.sqlite"; ln "$T/real.sqlite" "$T/nm/state.sqlite"
run_verify "S-K: hard-linked (multi-link) state.sqlite -> refused"
rm "$T/real.sqlite"
run_verify "S-L: back to single link -> PASS"
chmod 000 "$T/nm/state.sqlite"
run_verify "S-M: unreadable state.sqlite -> refused"
chmod 600 "$T/nm/state.sqlite"

echo "### S-N: standing external FAIL at head blocks the in-gate credit"
printf 'VERDICT: FAIL head=%s\nIndependent reader found a bug.\n' "$HEAD1" > "$T/report.md"
FM_HOME="$T/home" "$RECORD" review --pr "$URL" --head "$HEAD1" --verdict FAIL --reader-model gpt-5.4 \
  --author-groups '{"ship":["claude-opus-4-6"]}' --loosens-deny-allow-list no --widens-guard no \
  --customer-data-billing-spend no --report "$T/report.md"; echo "exit=$?"
run_verify "S-N verify after external FAIL"
