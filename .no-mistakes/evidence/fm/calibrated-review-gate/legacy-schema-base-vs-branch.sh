#!/usr/bin/env bash
# Live driver: a state.sqlite created by the installed no-mistakes binary (today's
# real schema: no certification columns, no agent_invocations.role), made readable
# (WAL sidecars present), holding one completed run with a review-step reader
# invocation. Compare base vs branch fm-review-record.py plan/verify, with and
# without an external cross-family PASS. Proves the legacy NULL-role fallback.
# Usage: legacy-schema-base-vs-branch.sh <repo-root> <base-commit>
set -u
ROOT=$1; BASECOMMIT=$2
T=$(mktemp -d /tmp/fm-legacy.XXXX)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/base"; git -C "$ROOT" archive "$BASECOMMIT" bin | tar -x -C "$T/base"
mkdir -p "$T/r"; git -C "$T/r" init -q
(cd "$T/r" && NM_HOME="$T/nm" no-mistakes stats >/dev/null 2>&1)
URL=https://github.com/example/repo/pull/9
G() { git -C "$T/wt" -c user.name=t -c user.email=t@example.invalid "$@"; }
mkdir -p "$T/wt" "$T/home/state"
git -C "$T/wt" init -q -b main
echo base > "$T/wt/README.md"; G add README.md; G commit -qm base
BASE=$(G rev-parse HEAD)
G checkout -q -b fm/fixture
echo change > "$T/wt/app.txt"; G add app.txt; G commit -qm 'ship change'
HEAD1=$(G rev-parse HEAD)
WT=$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$T/wt")
printf '%s\n' "worktree=$T/wt" kind=ship model=claude-opus-4-6 branch=fm/fixture mode=no-mistakes > "$T/home/state/task-x1.meta"
python3 - "$T/nm/state.sqlite" "$WT" "$URL" "$HEAD1" <<'PY'
import sqlite3, sys
db_path, wt, url, head = sys.argv[1:]
db = sqlite3.connect(db_path)
db.execute("INSERT INTO repos (id, working_path, upstream_url, default_branch, created_at) VALUES ('r1', ?, 'x', 'main', 1)", (wt,))
db.execute("INSERT INTO runs (id, repo_id, branch, head_sha, base_sha, status, pr_url, review_approved_head_sha, created_at, updated_at) VALUES ('run1','r1','fm/fixture',?, 'b','completed',?,?,100,100)", (head, url, head))
db.execute("INSERT INTO agent_invocations (id, run_id, step_name, round, purpose, agent, model, model_provider, session_mode, started_at, completed_at, duration_ms, exit_status) VALUES ('a1','run1','review',1,'review','codex','gpt-5.4','openai','fresh',1,2,1,'ok')")
db.execute("INSERT INTO step_results (id, run_id, step_name, step_order, status) VALUES ('s1','run1','review',1,'completed')")
db.commit()
PY
echo "real schema columns: role in agent_invocations? $(python3 -c 'import sqlite3,sys;print("role" in [r[1] for r in sqlite3.connect(sys.argv[1]).execute("PRAGMA table_info(agent_invocations)")])' "$T/nm/state.sqlite")"
echo "sidecars: $(ls "$T/nm" | grep state | tr '\n' ' ')"
show() {  # <label>
  for which in base branch; do
    script="$ROOT/bin/fm-review-record.py"; [ "$which" = base ] && script="$T/base/bin/fm-review-record.py"
    echo "### $1 | $which plan"
    NM_HOME="$T/nm" FM_HOME="$T/home" python3 "$script" plan --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" | cut -c1-500
    echo "exit=${PIPESTATUS[0]}"
    echo "### $1 | $which verify --json"
    NM_HOME="$T/nm" FM_HOME="$T/home" python3 "$script" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json | cut -c1-500
    echo "exit=${PIPESTATUS[0]}"
  done
}
show "no external review"
printf 'VERDICT: PASS head=%s\nProtected class: no - routine\n' "$HEAD1" > "$T/report.md"
FM_HOME="$T/home" python3 "$ROOT/bin/fm-review-record.py" review --pr "$URL" --head "$HEAD1" --verdict PASS \
  --reader-model gemini-3-pro --author-groups '{"ship":["claude-opus-4-6"],"no-mistakes:openai":["gpt-5.4"]}' \
  --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report "$T/report.md" >/dev/null
show "external gemini-3-pro PASS covering ship + no-mistakes:openai"
