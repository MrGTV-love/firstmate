#!/usr/bin/env bash
# Live drive of the REAL bin/fm-pr-auto-review.py + fm-review-record.py + fm-pr-merge.sh.
# Disposable sandbox from tests/fm-pr-merge-helpers.sh: fake gh forge, fake review runner
# (logs argv to runner.calls), throwaway git repos, FM_HOME and NM_HOME state.sqlite.
WT=$1
. "$WT/tests/fm-pr-merge-helpers.sh"
FM_AUTO_EVIDENCE=1
nmdb() { # <case> <head> <tree> <status> <protected>
  mkdir -p "$1/user-home/.no-mistakes"; rm -f "$1/user-home/.no-mistakes/state.sqlite"
  python3 - "$1/user-home/.no-mistakes/state.sqlite" "$1/wt" "$AUTO_URL" "$2" "$3" "$4" "$5" "$AUTO_TERRA" <<'PY'
import sqlite3, sys
p, wt, url, head, tree, status, prot, served = sys.argv[1:]
with sqlite3.connect(p) as db:
    db.executescript('''CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT, status TEXT, created_at INTEGER,
      reviewed_head TEXT, review_approved_head_sha TEXT, reviewed_tree TEXT, served_model TEXT, served_model_provider TEXT,
      loosens_deny_allow_list TEXT, widens_guard TEXT, customer_data_billing_spend TEXT, protected_class TEXT, review_certified_at INTEGER);
    CREATE TABLE agent_invocations (run_id TEXT, step_name TEXT, agent TEXT, model TEXT, model_provider TEXT, status TEXT, role TEXT);
    CREATE TABLE step_results (run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT);''')
    db.execute("INSERT INTO repos VALUES ('repo', ?)", (wt,))
    db.execute("INSERT INTO runs VALUES ('run-cal','repo','fm/fixture',?,?,1700000100,?,?,?,?,'openai','no','no','no',?,1700000100)",
               (url, status, head, head, tree, served, prot))
    db.execute("INSERT INTO agent_invocations VALUES ('run-cal','review','codex',?,'openai','completed','reader')", (served,))
    db.execute("INSERT INTO step_results VALUES ('run-cal','review','completed',NULL)")
PY
}
report() { printf '  RESULT %s: runner_calls=%s review_rows=%s merges=%s state=[%s]\n' "$1" "$(auto_calls "$2")" "$(auto_reviews "$2")" "$(auto_merges "$2")" "$(auto_state "$2")" | sed "s#$TMP_ROOT#<tmp>#g"; }

echo "## A. Routine covered PR: cross-family in-gate cert (reader $AUTO_TERRA, author claude-sonnet-5-5), protected_class=no, green CI"
c=$(auto_case drive-routine claude-sonnet-5-5); h1=$(auto_sha "$c" h1)
nmdb "$c" "$h1" "$(git -C "$c/wt" rev-parse "$h1^{tree}")" running no
auto_step "$c"; report A "$c"

echo "## B. protected_class=yes at exact head"
c=$(auto_case drive-protected claude-sonnet-5-5); h1=$(auto_sha "$c" h1)
nmdb "$c" "$h1" "$(git -C "$c/wt" rev-parse "$h1^{tree}")" completed yes
auto_step "$c"; auto_step "$c"; report B "$c"

echo "## C. Round-4 R2: FAILED run certified protected_class=yes at R, base moves, PR merges base cleanly (H), ZERO review rows"
c=$(auto_case drive-r2 claude-sonnet-5-5); h1=$(auto_sha "$c" h1)
nmdb "$c" "$h1" "$(git -C "$c/wt" rev-parse "$h1^{tree}")" failed yes
auto_step "$c"; report "C@R" "$c"
git -C "$c/wt" checkout -q main
printf 'base moved\n' > "$c/wt/base-moved.txt"; git -C "$c/wt" add base-moved.txt
git -C "$c/wt" -c user.name=lab -c user.email=lab@example.invalid commit -q -m 'base moves'
base2=$(git -C "$c/wt" rev-parse HEAD); git -C "$c/wt" push -q origin main; printf '%s\n' "$base2" > "$c/github-base"
git -C "$c/wt" checkout -q fm/fixture
git -C "$c/wt" -c user.name=lab -c user.email=lab@example.invalid merge -q --no-edit main
auto_publish_head "$c" h2; h2=$(auto_sha "$c" h2)
echo "  R=${h1:0:12} H=${h2:0:12} tree(R)!=tree(H): $( [ "$(git -C "$c/wt" rev-parse "$h1^{tree}")" != "$(git -C "$c/wt" rev-parse "$h2^{tree}")" ] && echo yes || echo no)"
auto_step "$c"; auto_step "$c"; report "C@H" "$c"
rm -rf "$TMP_ROOT"
