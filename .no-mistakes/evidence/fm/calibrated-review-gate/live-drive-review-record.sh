#!/usr/bin/env bash
# Live drive of bin/fm-review-record.py verify/plan against a disposable
# FM_HOME + NM_HOME/state.sqlite. Usage: live-drive-review-record.sh <repo-root>
set -u
ROOT=$1
REC="$ROOT/bin/fm-review-record.py"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-rr.XXXXXX")
trap 'rm -rf "$LAB"' EXIT
URL=https://github.com/example/repo/pull/77
WT="$LAB/wt"; mkdir -p "$WT" "$LAB/home/state"
g() { git -C "$WT" -c user.name=Lab -c user.email=lab@example.invalid "$@"; }
g init -q -b main; echo base > "$WT/a.txt"; g add a.txt; g commit -qm base
BASE=$(g rev-parse HEAD); echo change >> "$WT/a.txt"; g commit -qam 'ship change'
HEAD=$(g rev-parse HEAD); TREE=$(g rev-parse "HEAD^{tree}")
WTR=$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$WT")
printf 'worktree=%s\nkind=ship\nmodel=claude-opus-4-6\nbranch=fm/lab\nmode=no-mistakes\n' "$WT" > "$LAB/home/state/task-lab.meta"

mkdb() { # <db> <served> <provider> <widens> <protected> <override> <tree> <step_status>
python3 - "$@" "$WTR" "$URL" "$HEAD" <<'PY'
import sqlite3, sys, os
db, served, prov, widens, prot, ovr, tree, step, wt, url, head = sys.argv[1:]
os.makedirs(os.path.dirname(db), exist_ok=True)
if os.path.lexists(db): os.unlink(db)
c = sqlite3.connect(db)
c.executescript('''CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT, status TEXT, created_at INTEGER,
 reviewed_head TEXT, review_approved_head_sha TEXT, reviewed_tree TEXT, served_model TEXT, served_model_provider TEXT,
 loosens_deny_allow_list TEXT, widens_guard TEXT, customer_data_billing_spend TEXT, protected_class TEXT, review_certified_at INTEGER);
CREATE TABLE agent_invocations (run_id TEXT, step_name TEXT, agent TEXT, model TEXT, model_provider TEXT, status TEXT, role TEXT);
CREATE TABLE step_results (run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT);''')
c.execute('INSERT INTO repos VALUES (?,?)', ('r1', wt))
c.execute('INSERT INTO runs VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)', ('run-lab','r1','fm/lab',url,'completed',100,
 head, head, tree, served, prov, 'no', widens, 'no', prot, 1700000500))
c.execute('INSERT INTO agent_invocations VALUES (?,?,?,?,?,?,?)', ('run-lab','review','codex',served,prov,'completed','reader'))
c.execute('INSERT INTO step_results VALUES (?,?,?,?)', ('run-lab','review',step, None if ovr=='-' else ovr))
c.commit(); c.close()
PY
}
run() { # <label> <nm_home> <cmd...>
  local label=$1 nm=$2; shift 2
  echo "### $label"
  out=$(NM_HOME="$nm" FM_HOME="$LAB/home" "$REC" "$@" --pr "$URL" --head "$HEAD" --task task-lab --base "$BASE" 2>&1); rc=$?
  echo "exit=$rc"; echo "$out" | head -c 1500; echo; echo
}
NM="$LAB/nm"
mkdb "$NM/state.sqlite" gpt-5.4 openai no no - "$TREE" completed
run "S1 cross-family exact-tree cert, protected=no widens=no -> verify text" "$NM" verify
run "S1 same -> verify --json" "$NM" verify --json
run "S1 same -> plan" "$NM" plan
mkdb "$NM/state.sqlite" gpt-5.4 openai no yes - "$TREE" completed
run "A1 protected_class=yes -> expect not-qualified/protected_class" "$NM" verify --json
mkdb "$NM/state.sqlite" gpt-5.4 openai yes no - "$TREE" completed
run "A2 widens_guard=yes -> expect refuse" "$NM" verify --json
mkdb "$NM/state.sqlite" mystery-model-9 '' no no - "$TREE" completed
run "A3 unknown served_model -> expect refuse" "$NM" verify --json
mkdb "$NM/state.sqlite" claude-opus-4-6 anthropic no no - "$TREE" completed
run "A4 same-family served_model (anthropic reads anthropic) -> expect refuse" "$NM" verify --json
mkdb "$NM/state.sqlite" gpt-5.4 openai no no 'captain skipped' "$TREE" completed
run "A5 review step overridden (override_reason set) -> expect refuse" "$NM" verify --json
mkdb "$NM/state.sqlite" gpt-5.4 openai no no - "$(g rev-parse "$BASE^{tree}")" completed
run "A6 reviewed_tree does not match live head -> expect refuse" "$NM" verify --json
# integrity: symlinked DB
mkdb "$LAB/real/state.sqlite" gpt-5.4 openai no no - "$TREE" completed
mkdir -p "$LAB/nm-sym"; ln -s "$LAB/real/state.sqlite" "$LAB/nm-sym/state.sqlite"
run "A7 symlinked state.sqlite -> expect refuse" "$LAB/nm-sym" verify --json
mkdir -p "$LAB/nm-hard"; ln "$LAB/real/state.sqlite" "$LAB/nm-hard/state.sqlite"
run "A8 multi-link (hardlinked) state.sqlite -> expect refuse" "$LAB/nm-hard" verify --json
run "A9 absent state.sqlite -> expect refuse" "$LAB/nm-empty" verify --json
mkdir -p "$LAB/nm-garbage"; echo 'not a database' > "$LAB/nm-garbage/state.sqlite"
run "A10 unreadable/corrupt state.sqlite -> expect refuse" "$LAB/nm-garbage" verify --json
# Strict-tier readiness: same passing cert, but task meta declares strict scope with no readiness.json
mkdb "$NM/state.sqlite" gpt-5.4 openai no no - "$TREE" completed
printf 'guard_design_scope=strict\n' >> "$LAB/home/state/task-lab.meta"
run "A11 strict guard scope without readiness.json -> expect refuse" "$NM" verify --json
