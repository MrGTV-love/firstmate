#!/usr/bin/env bash
# Tests for in-gate calibrated no-mistakes certification, reader/writer role
# separation, clean base-merge / same-tree carry-over, and fail-closed checks
# in bin/fm-review-record.py (Cases C7, C8, C9).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RECORD="$ROOT/bin/fm-review-record.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-review-record-calibrated)
URL=https://github.com/example/repo/pull/9
NM_FIXTURE="$TMP_ROOT/nm-home"
fm_test_empty_pipeline_db "$NM_FIXTURE"

TEMPLATE_WT="$TMP_ROOT/template-wt"
fm_git_init_commit "$TEMPLATE_WT"
BASE=$(git -C "$TEMPLATE_WT" rev-parse HEAD)
git -C "$TEMPLATE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
  commit -q --allow-empty -m 'ship implementation'
HEAD1=$(git -C "$TEMPLATE_WT" rev-parse HEAD)

make_case() {  # <name> [ship author model]
  local name=$1 author=${2:-gpt-5.1} case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/home/state"
  cp -R "$TEMPLATE_WT" "$case_dir/wt"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=$author" "branch=fm/fixture" "mode=direct-PR"
  printf '%s\n' "$case_dir"
}

cgit() {  # <case_dir> <git args...>
  local case_dir=$1
  shift
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

make_carry_case() {  # <name> [ship author model]; prints the case dir
  local case_dir
  case_dir=$(make_case "$@")
  cgit "$case_dir" checkout -q -b pr "$BASE"
  printf 'one\ntwo\nthree\n' > "$case_dir/wt/app.txt"
  cgit "$case_dir" add app.txt
  cgit "$case_dir" commit -qm 'ship change'
  cgit "$case_dir" checkout -q -b trunk "$BASE"
  printf 'other\n' > "$case_dir/wt/other.txt"
  cgit "$case_dir" add other.txt
  cgit "$case_dir" commit -qm 'base moves'
  printf '%s\n' "$case_dir"
}

carry_refs() {  # <case_dir>: sets REVIEWED and TRUNK
  REVIEWED=$(cgit "$1" rev-parse pr)
  TRUNK=$(cgit "$1" rev-parse trunk)
}

merge_trunk_into_pr() {  # <case_dir>; prints the merge head
  cgit "$1" checkout -q pr
  cgit "$1" merge -q --no-edit trunk
  cgit "$1" rev-parse HEAD
}

record_review() {  # <case_dir> <head> <verdict> <reader> <authors-json> [extra flags...]
  local case_dir=$1 head=$2 verdict=$3 reader=$4 authors=$5
  shift 5
  printf 'VERDICT: %s head=%s\nIndependent reader evidence.\n' "$verdict" "$head" > "$case_dir/report.md"
  FM_HOME="$case_dir/home" "$RECORD" review --pr "$URL" --head "$head" --verdict "$verdict" \
    --reader-model "$reader" --author-groups "$authors" \
    --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
    --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 --report "$case_dir/report.md" "$@"
}

record_word() {  # <case_dir> <head> <words>
  local case_dir=$1 head=$2 words=$3
  FM_HOME="$case_dir/home" "$RECORD" captain-word --pr "$URL" --head "$head" --words "$words"
}

expect_not_qualified() {  # <json> <message needle> <label>
  local out=$1 needle=$2 label=$3
  # shellcheck disable=SC2016  # jq program; single quotes are intended.
  "$JQ_BIN" -e --arg needle "$needle" '
    .schema == "fm-review-verification.v1" and .ok == false
    and .error.kind == "not-qualified"
    and (.error.message | contains($needle))
    and (has("basis") | not) and (has("reader_model") | not)' <<<"$out" >/dev/null \
    || fail "$label: expected a typed not-qualified envelope mentioning '$needle': $out"
}

write_calibrated_nm_db() {  # <db-path> <wt> <branch> <pr-url> <script> [extra args...]
  local db_path=$1 wt=$2 branch=$3 pr_url=$4 script=$5
  shift 5
  rm -f "$db_path"
  mkdir -p "$(dirname "$db_path")"
  python3 - "$db_path" "$wt" "$branch" "$pr_url" "$script" "$@" <<'PY'
import sqlite3, sys
db_path, wt, branch, pr_url, sql_script, *params = sys.argv[1:]
with sqlite3.connect(db_path) as db:
    db.executescript('''
        CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
        CREATE TABLE runs (
            id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT,
            status TEXT, created_at INTEGER,
            reviewed_head TEXT, review_approved_head_sha TEXT, reviewed_tree TEXT,
            served_model TEXT, served_model_provider TEXT,
            loosens_deny_allow_list TEXT, widens_guard TEXT,
            customer_data_billing_spend TEXT, protected_class TEXT,
            review_certified_at INTEGER
        );
        CREATE TABLE agent_invocations (
            run_id TEXT, step_name TEXT, agent TEXT, model TEXT, model_provider TEXT, status TEXT, role TEXT
        );
        CREATE TABLE step_results (
            run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT
        );
    ''')
    exec(sql_script, {"db": db, "wt": wt, "branch": branch, "pr_url": pr_url, "params": params})
PY
}

test_nm_reader_writer_role_separation() {
  local case_dir nm out
  # 1. role='reader' and role='observer' are excluded from author groups while role='writer' forms no-mistakes:<family>.
  case_dir=$(make_case c7-roles claude-opus-4-6)
  nm="$case_dir/nm"
  ln -s "$case_dir/wt" "$case_dir/wt-link"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt-link" "kind=ship" "model=claude-opus-4-6" "branch=fm/fixture" "mode=no-mistakes"
  write_calibrated_nm_db "$nm/state.sqlite" "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$case_dir/wt")" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("INSERT INTO runs (id, repo_id, branch, pr_url, status, created_at) VALUES (?, ?, ?, ?, ?, ?)", ("run-1", "r1", branch, pr_url, "running", 100))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)", ("run-1", "review", "codex", "gpt-5.4", "openai", "completed", "reader"))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)", ("run-1", "intent", "gemini", "gemini-2.5-pro", "google", "completed", "observer"))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)", ("run-1", "test", "claude", "claude-opus-4-6", "anthropic", "completed", "writer"))
'
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE") \
    || fail "C7 plan failed: $out"
  "$JQ_BIN" -e '(.groups | keys | sort) == ["no-mistakes:anthropic", "ship"]
    and (.groups | has("no-mistakes:openai") | not)
    and (.groups | has("no-mistakes:google") | not)' <<<"$out" >/dev/null \
    || fail "C7: reader/observer invocations leaked into author groups: $out"

  # 2. Only reader/observer invocations with unprefixed commits produce NO no-mistakes:* group.
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("INSERT INTO runs (id, repo_id, branch, pr_url, status, created_at) VALUES (?, ?, ?, ?, ?, ?)", ("run-1", "r1", branch, pr_url, "running", 100))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)", ("run-1", "review", "codex", "gpt-5.4", "openai", "completed", "reader"))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)", ("run-1", "pr", "gemini", "gemini-2.5-pro", "google", "completed", "observer"))
'
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE") \
    || fail "C7 reader-only plan failed: $out"
  "$JQ_BIN" -e '(.groups | keys) == ["ship"]' <<<"$out" >/dev/null \
    || fail "C7: reader-only DB with unprefixed commits must create no no-mistakes:* group: $out"

  # 3. With a no-mistakes( prefixed commit and only reader rows, fail closed with no-mistakes:unknown.
  cgit "$case_dir" commit -q --amend --allow-empty -m 'no-mistakes(lint): formatting pass'
  local prefixed_head
  prefixed_head=$(cgit "$case_dir" rev-parse HEAD)
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$prefixed_head" --task task-x1 --base "$BASE") \
    || fail "C7 prefixed reader-only plan failed: $out"
  "$JQ_BIN" -e '(.groups | has("no-mistakes:unknown")) and any(.uncovered[]; .group == "no-mistakes:unknown")' <<<"$out" >/dev/null \
    || fail "C7: prefixed commit with no writer row must keep fail-closed no-mistakes:unknown: $out"

  # 4. Legacy role IS NULL rows and minimal-schema DBs still attribute normally.
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("INSERT INTO runs (id, repo_id, branch, pr_url, status, created_at) VALUES (?, ?, ?, ?, ?, ?)", ("run-1", "r1", branch, pr_url, "completed", 100))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)", ("run-1", "test", "gemini", "gemini-2.5-pro", "google", "completed", None))
'
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$prefixed_head" --task task-x1 --base "$BASE") \
    || fail "C7 legacy NULL role plan failed: $out"
  "$JQ_BIN" -e '(.groups | has("no-mistakes:google"))' <<<"$out" >/dev/null \
    || fail "C7: legacy NULL role row was ignored: $out"
  rm -f "$nm/state.sqlite"
  python3 - "$nm/state.sqlite" "$case_dir/wt" "$URL" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.executescript('''
        CREATE TABLE repos (id TEXT, working_path TEXT);
        CREATE TABLE runs (id TEXT, repo_id TEXT, branch TEXT, pr_url TEXT);
        CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);
    ''')
    db.execute('INSERT INTO repos VALUES (?, ?)', ('r1', sys.argv[2]))
    db.execute('INSERT INTO runs VALUES (?, ?, ?, ?)', ('run-min', 'r1', 'fm/fixture', sys.argv[3]))
    db.execute('INSERT INTO agent_invocations VALUES (?, ?, ?, ?)', ('run-min', 'codex', 'gpt-5.4', 'openai'))
PY
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$prefixed_head" --task task-x1 --base "$BASE") \
    || fail "C7 minimal schema plan failed: $out"
  "$JQ_BIN" -e '(.groups | has("no-mistakes:openai"))' <<<"$out" >/dev/null \
    || fail "C7: minimal schema DB without role column failed: $out"
  pass "C7: agent_invocations.role excludes reader/observer while preserving writer, legacy NULL, minimal schema, and canonical worktree lookup"
}

test_nm_calibrated_review_certification_and_carryover() {
  local case_dir nm tree out rc=0 live
  # 1. Exact reviewed_tree certification on live runs.status='running' with 0 rows in review-records.jsonl.
  case_dir=$(make_case c8-exact claude-opus-4-6)
  nm="$case_dir/nm"
  ln -s "$case_dir/wt" "$case_dir/wt-link"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt-link" "kind=ship" "model=claude-opus-4-6" "branch=fm/fixture" "mode=no-mistakes"
  tree=$(cgit "$case_dir" rev-parse "${HEAD1}^{tree}")
  write_calibrated_nm_db "$nm/state.sqlite" "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$case_dir/wt")" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-c8", "r1", branch, pr_url, "running", 100,
            params[0], params[0], params[1], "gpt-5.4", "openai",
            "yes", "no", "no", "no", 1700000100))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)",
           ("run-c8", "review", "codex", "gpt-5.4", "openai", "completed", "reader"))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)",
           ("run-c8", "review", "completed", None))
' "$HEAD1" "$tree"

  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE") \
    || fail "C8 plan failed: $out"
  "$JQ_BIN" -e '.ok == true and .uncovered == []' <<<"$out" >/dev/null \
    || fail "C8: plan must report 0 uncovered families for certified no-mistakes run: $out"

  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE") \
    || fail "C8 verify text failed: $out"
  assert_equals "review: PASS" "$out" "C8 verify text must emit review: PASS"

  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) \
    || fail "C8 verify --json failed: $out"
  # shellcheck disable=SC2016
  "$JQ_BIN" -e --arg pr "$URL" --arg head "$HEAD1" '
    .schema == "fm-review-verification.v1" and .ok == true and .basis == "independent-review"
    and .source == "no-mistakes" and .pr == $pr and .head == $head and .at == 1700000100
    and .reader_model == "gpt-5.4" and .reader_family == "openai"
    and .author_groups == {"ship":[{"model":"claude-opus-4-6","family":"anthropic"}]}
    and .report == "no-mistakes:run-c8" and .protected_class == "no"
    and (has("carried_from") | not)' <<<"$out" >/dev/null \
    || fail "C8 verify --json envelope mismatch: $out"

  # --review-only still refuses yes triggers, and passes once triggers are all no.
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 1 "$rc" "C8 --review-only must refuse loosens_deny_allow_list=yes"
  expect_not_qualified "$out" "loosens_deny_allow_list" "C8 --review-only trigger refusal"
  python3 - "$nm/state.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("UPDATE runs SET loosens_deny_allow_list = 'no' WHERE id = 'run-c8'")
    db.commit()
PY
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --review-only --json) \
    || fail "C8 --review-only with all no triggers must pass: $out"
  "$JQ_BIN" -e '.ok == true and .source == "no-mistakes"' <<<"$out" >/dev/null \
    || fail "C8 --review-only failed to emit source=no-mistakes: $out"
  record_review "$case_dir" "$HEAD1" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' --widens-guard yes >/dev/null \
    || fail "C8 older yes-trigger PASS record failed"
  record_review "$case_dir" "$HEAD1" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null \
    || fail "C8 newer no-trigger PASS record failed"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --review-only --json) \
    || fail "C8 --review-only must judge only the newest external review's triggers: $out"

  # 2. Clean base-merge carry-over from certified no-mistakes run.
  case_dir=$(make_carry_case c8-carry)
  carry_refs "$case_dir"
  nm="$case_dir/nm"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=claude-opus-4-6" "branch=fm/fixture" "mode=direct-PR"
  tree=$(cgit "$case_dir" rev-parse "${REVIEWED}^{tree}")
  live=$(merge_trunk_into_pr "$case_dir")
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-carry", "r1", branch, pr_url, "running", 100,
            params[0], params[0], params[1], "gpt-5.4", "openai",
            "no", "no", "no", "no", 1700000200))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)",
           ("run-carry", "review", "codex", "gpt-5.4", "openai", "completed", "reader"))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)",
           ("run-carry", "review", "completed", None))
' "$REVIEWED" "$tree"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$live" --task task-x1 --base "$TRUNK" --json) \
    || fail "C8 carry-over verify --json failed: $out"
  # shellcheck disable=SC2016
  "$JQ_BIN" -e --arg live "$live" --arg reviewed "$REVIEWED" '
    .ok == true and .basis == "independent-review" and .source == "no-mistakes"
    and .head == $live and .carried_from == $reviewed and .protected_class == "no"
    and (.facts | any(startswith("review carried from " + $reviewed)))' <<<"$out" >/dev/null \
    || fail "C8 carry-over JSON mismatch: $out"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$live" --task task-x1 --base "$TRUNK") \
    || fail "C8 carry-over text failed: $out"
  assert_contains "$out" "review: review carried from $REVIEWED" "C8 carry-over text missing carry fact"
  pass "C8: in-gate no-mistakes certification passes verify, plan, and clean base-merge carry-over"
}

test_nm_calibrated_review_fails_closed() {
  local case_dir nm tree out rc=0 live
  make_nm_case() {
    local label=$1 served=$2 provider=$3 loosens=$4 widens=$5 data=$6 prot=$7
    case_dir=$(make_case "c9-$label" claude-opus-4-6)
    nm="$case_dir/nm"
    tree=$(cgit "$case_dir" rev-parse "${HEAD1}^{tree}")
    write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-c9", "r1", branch, pr_url, "running", 100,
            params[0], params[0], params[1], params[2], params[3],
            params[4], params[5], params[6], params[7], 1700000300))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)",
           ("run-c9", "review", "agent", params[2], params[3], "completed", "reader"))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)",
           ("run-c9", "review", "completed", None))
' "$HEAD1" "$tree" "$served" "$provider" "$loosens" "$widens" "$data" "$prot"
  }

  # (i) Same-family reader leaves author family uncovered and fails closed.
  make_nm_case same-family claude-sonnet-4-5 anthropic no no no no
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(i) same-family must fail"
  expect_not_qualified "$out" "uncovered commit group ship, family anthropic" "C9(i) same-family"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE") \
    || fail "C9(i) plan failed: $out"
  "$JQ_BIN" -e '[.uncovered[] | del(.prefer_outside, .known_reader_outside)] == [{"group":"ship","families":["anthropic"]}]' <<<"$out" >/dev/null \
    || fail "C9(i) plan must report anthropic uncovered: $out"

  # (ii) protected_class=yes emits kind=not-qualified + code=protected_class, overrides older no, cleared by captain-word.
  make_nm_case protected gpt-5.4 openai no no no yes
  python3 - "$nm/state.sqlite" "$HEAD1" "$tree" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute(
        "INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        ("run-older-no", "r1", "fm/fixture", "https://github.com/example/repo/pull/9",
         "completed", 50, sys.argv[2], sys.argv[2], sys.argv[3], "gpt-5.4", "openai",
         "no", "no", "no", "no", 1700000100),
    )
    db.execute("INSERT INTO step_results VALUES ('run-older-no', 'review', 'completed', NULL)")
    db.commit()
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(ii) protected_class=yes must fail"
  "$JQ_BIN" -e '.ok == false and .error.kind == "not-qualified" and .error.code == "protected_class"' <<<"$out" >/dev/null \
    || fail "C9(ii) protected_class must emit code=protected_class and not fall back to older no run: $out"
  record_word "$case_dir" "$HEAD1" 'Merge this protected PR.' >/dev/null || fail "C9(ii) captain-word record failed"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) \
    || fail "C9(ii) captain-word must satisfy protected_class=yes: $out"
  "$JQ_BIN" -e '.ok == true and .basis == "captain-word"' <<<"$out" >/dev/null \
    || fail "C9(ii) expected captain-word basis: $out"

  make_nm_case protected-older gpt-5.4 openai no no no no
  python3 - "$nm/state.sqlite" "$HEAD1" "$tree" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute(
        "INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        ("run-older-yes", "r1", "fm/fixture", "https://github.com/example/repo/pull/9",
         "failed", 50, sys.argv[2], sys.argv[2], sys.argv[3], "gpt-5.4", "openai",
         "no", "no", "no", "yes", 1700000100),
    )
    db.commit()
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(ii) older certified protected_class=yes must still hold"
  "$JQ_BIN" -e '.ok == false and .error.code == "protected_class" and (.error.message | contains("run-older-yes"))' <<<"$out" >/dev/null \
    || fail "C9(ii) a later no must never clear an earlier yes for the same tree: $out"

  # (iii) widens_guard=yes and invalid rubric value refuse routine pass; external PASS covers it.
  make_nm_case widens gpt-5.4 openai no yes no no
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(iii) widens_guard=yes must fail"
  expect_not_qualified "$out" "widens_guard is yes" "C9(iii) widens_guard"
  record_review "$case_dir" "$HEAD1" PASS gpt-5.4 '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9(iii) external PASS record failed"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) \
    || fail "C9(iii) external PASS must verify over widens_guard=yes: $out"

  make_nm_case bad-rubric gpt-5.4 openai no no no maybe
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(iii) invalid rubric value must fail"
  expect_not_qualified "$out" "invalid rubric" "C9(iii) invalid rubric"

  # (iv) empty served_model, unknown served_model (even with a matching provider), and conflicting provider fail closed.
  make_nm_case empty-served '' openai no no no no
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(iv) empty served_model must fail"
  expect_not_qualified "$out" "unknown reader family" "C9(iv) empty served_model"

  make_nm_case unknown-served mystery-9 '' no no no no
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(iv) unknown served_model must fail"
  expect_not_qualified "$out" "unknown reader family" "C9(iv) unknown served_model"

  make_nm_case conflict-provider gpt-5.4 anthropic no no no no
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(iv) conflicting served_model_provider must fail"
  expect_not_qualified "$out" "unknown reader family" "C9(iv) conflicting provider"

  make_nm_case alias-provider internal-oai openai no no no no
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(iv) unknown served_model with matching provider must fail"
  expect_not_qualified "$out" "unknown reader family" "C9(iv) unknown served_model with provider"

  # (v) missing, symlinked, and multi-hardlink state.sqlite earn no credit (not-qualified); corrupt -> unavailable.
  make_nm_case db-faults gpt-5.4 openai no no no no
  mv "$nm/state.sqlite" "$nm/real.sqlite"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(v) missing DB must fail"
  expect_not_qualified "$out" "review record is missing" "C9(v) missing DB"

  ln -s "$nm/real.sqlite" "$nm/state.sqlite"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(v) symlinked state.sqlite must fail"
  expect_not_qualified "$out" "review record is missing" "C9(v) symlinked state.sqlite earns no credit"
  rm "$nm/state.sqlite"

  ln "$nm/real.sqlite" "$nm/state.sqlite"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(v) multi-hardlink state.sqlite must fail"
  expect_not_qualified "$out" "review record is missing" "C9(v) multi-hardlink state.sqlite earns no credit"
  rm "$nm/real.sqlite"

  printf 'not a sqlite db\n' > "$nm/state.sqlite"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(v) corrupt state.sqlite must fail"
  "$JQ_BIN" -e '.ok == false and .error.kind == "unavailable"' <<<"$out" >/dev/null \
    || fail "C9(v) corrupt state.sqlite must report unavailable: $out"

  # (vi) mismatched reviewed_tree, operator-overridden review, skipped review, cancelled run, NULL certified_at, zero review rows.
  make_nm_case lifecycle-guards gpt-5.4 openai no no no no
  python3 - "$nm/state.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("UPDATE step_results SET override_reason = 'operator approved parked review gate' WHERE run_id = 'run-c9'")
    db.commit()
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vi) operator-overridden review must fail"
  expect_not_qualified "$out" "review record is missing" "C9(vi) overridden review"

  python3 - "$nm/state.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("UPDATE step_results SET override_reason = NULL, status = 'skipped' WHERE run_id = 'run-c9'")
    db.commit()
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vi) skipped review step must fail"
  expect_not_qualified "$out" "review record is missing" "C9(vi) skipped review"

  python3 - "$nm/state.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("UPDATE step_results SET status = 'completed' WHERE run_id = 'run-c9'")
    db.execute("UPDATE runs SET status = 'cancelled' WHERE id = 'run-c9'")
    db.commit()
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vi) cancelled run must fail"
  expect_not_qualified "$out" "review record is missing" "C9(vi) cancelled run"

  python3 - "$nm/state.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("UPDATE runs SET status = 'completed', review_certified_at = NULL WHERE id = 'run-c9'")
    db.commit()
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vi) NULL review_certified_at must fail"

  python3 - "$nm/state.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("UPDATE runs SET review_certified_at = 1700000300, reviewed_tree = ? WHERE id = 'run-c9'", ("a" * 40,))
    db.commit()
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vi) mismatched reviewed_tree must fail"

  python3 - "$nm/state.sqlite" "$tree" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("UPDATE runs SET reviewed_tree = ? WHERE id = 'run-c9'", (sys.argv[2],))
    db.execute("DELETE FROM step_results WHERE run_id = 'run-c9' AND step_name = 'review'")
    db.commit()
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vi) zero step_results review rows must fail"
  expect_not_qualified "$out" "review record is missing" "C9(vi) zero step_results review rows"

  make_nm_case newer-override gpt-5.4 openai no no no no
  python3 - "$nm/state.sqlite" "$HEAD1" "$tree" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute(
        "INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        ("run-newer-ovr", "r1", "fm/fixture", "https://github.com/example/repo/pull/9",
         "completed", 200, sys.argv[2], sys.argv[2], sys.argv[3], "gpt-5.4", "openai",
         "no", "no", "no", "no", 1700000900),
    )
    db.execute("INSERT INTO step_results VALUES ('run-newer-ovr', 'review', 'completed', 'operator override')")
    db.commit()
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vi) newer overridden run at head must block older certified run"
  expect_not_qualified "$out" "review record is missing" "C9(vi) newer overridden run"

  make_nm_case no-override-column gpt-5.4 openai no no no no
  python3 - "$nm/state.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.executescript("""
        DROP TABLE step_results;
        CREATE TABLE step_results (run_id TEXT, step_name TEXT, status TEXT);
        INSERT INTO step_results VALUES ('run-c9', 'review', 'completed');
    """)
PY
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vi) schema without override_reason must earn no credit"
  expect_not_qualified "$out" "review record is missing" "C9(vi) missing override_reason column"

  # (vii) Standing external FAIL blocks no-mistakes PASS until cleared by a later external PASS or captain-word.
  make_nm_case ext-fail gpt-5.4 openai no no no no
  record_review "$case_dir" "$HEAD1" FAIL gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9(vii) record FAIL failed"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vii) standing external FAIL must block no-mistakes PASS"
  expect_not_qualified "$out" "verdict is FAIL at live head $HEAD1" "C9(vii) standing external FAIL"
  record_review "$case_dir" "$HEAD1" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9(vii) record clearing PASS failed"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) \
    || fail "C9(vii) later external PASS must clear FAIL: $out"

  # Also check standing external FAIL at carried-from head blocks carried no-mistakes PASS.
  case_dir=$(make_carry_case c9-carry-fail)
  carry_refs "$case_dir"
  nm="$case_dir/nm"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=claude-opus-4-6" "branch=fm/fixture" "mode=direct-PR"
  tree=$(cgit "$case_dir" rev-parse "${REVIEWED}^{tree}")
  live=$(merge_trunk_into_pr "$case_dir")
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-cfail", "r1", branch, pr_url, "running", 100,
            params[0], params[0], params[1], "gpt-5.4", "openai",
            "no", "no", "no", "no", 1700000400))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)",
           ("run-cfail", "review", "completed", None))
' "$REVIEWED" "$tree"
  record_review "$case_dir" "$REVIEWED" FAIL gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9(vii) record FAIL at carried head failed"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$live" --task task-x1 --base "$TRUNK" --json) || rc=$?
  expect_code 1 "$rc" "C9(vii) FAIL at carried head must block carried no-mistakes PASS"
  expect_not_qualified "$out" "verdict is FAIL at $REVIEWED" "C9(vii) carried FAIL"

  # Same-tree rewrite (reviewed_head != head, reviewed_tree == live_tree) must carry from reviewed_head and block on FAIL at R.
  local rewrite sibling
  make_nm_case same-tree-fail gpt-5.4 openai no no no no
  record_review "$case_dir" "$HEAD1" FAIL gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9(vii) record FAIL at R failed"
  cgit "$case_dir" commit -q --allow-empty -m 'same-tree rewrite'
  rewrite=$(cgit "$case_dir" rev-parse HEAD)
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$rewrite" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vii) same-tree rewrite after FAIL at R must fail closed"
  expect_not_qualified "$out" "verdict is FAIL at $HEAD1" "C9(vii) same-tree rewrite FAIL"
  record_review "$case_dir" "$HEAD1" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9(vii) clearing PASS at R failed"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$rewrite" --task task-x1 --base "$BASE" --json) \
    || fail "C9(vii) same-tree rewrite must succeed once FAIL at R is cleared: $out"
  # shellcheck disable=SC2016
  "$JQ_BIN" -e --arg rhead "$HEAD1" '.ok == true and .reader_model == "gemini-3-pro" and .carried_from == $rhead' <<<"$out" >/dev/null \
    || fail "C9(vii) same-tree rewrite must credit the clearing PASS at R with carried_from=R: $out"

  # Non-ancestor FAIL in others when r_head == head blocks state.sqlite PASS until cleared by external PASS at head.
  make_nm_case non-ancestor-fail gpt-5.4 openai no no no no
  cgit "$case_dir" checkout -q -b side "$BASE"
  cgit "$case_dir" commit -q --allow-empty -m 'sibling head'
  sibling=$(cgit "$case_dir" rev-parse HEAD)
  cgit "$case_dir" checkout -q "$HEAD1"
  record_review "$case_dir" "$sibling" FAIL gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9(vii) sibling FAIL failed"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9(vii) non-ancestor FAIL in others must block state.sqlite PASS"
  expect_not_qualified "$out" "FAIL" "C9(vii) non-ancestor FAIL in others"
  record_review "$case_dir" "$HEAD1" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9(vii) external PASS at head failed"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) \
    || fail "C9(vii) external PASS at live head must clear non-ancestor FAIL block: $out"

  # Mixed coverage under --review-only must enforce triggers and unknown reader on contributing external PASS.
  case_dir=$(make_case c9-mixed-review-only claude-opus-4-6)
  nm="$case_dir/nm"
  cgit "$case_dir" commit -q --allow-empty -m 'no-mistakes(step): writer fix'
  local mixed_head
  mixed_head=$(cgit "$case_dir" rev-parse HEAD)
  tree=$(cgit "$case_dir" rev-parse "${mixed_head}^{tree}")
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-mixed", "r1", branch, pr_url, "running", 100,
            params[0], params[0], params[1], "gpt-5.4", "openai",
            "no", "no", "no", "no", 1700000500))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)",
           ("run-mixed", "test", "codex", "gpt-5.4", "openai", "completed", "writer"))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)",
           ("run-mixed", "review", "completed", None))
' "$mixed_head" "$tree"
  # Before any external read, the in-gate OpenAI reader alone covers this mixed PR and discloses that it read its own family.
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$mixed_head" --task task-x1 --base "$BASE" --json) \
    || fail "C9 the in-gate reader must cover a mixed PR alone: $out"
  "$JQ_BIN" -e '.source == "no-mistakes" and .facts == ["reviewed by an authoring family (openai)"]' <<<"$out" >/dev/null \
    || fail "C9 the in-gate cover of its own pipeline family must disclose the authoring-family fact: $out"
  record_review "$case_dir" "$mixed_head" PASS claude-opus-4-6 '{"no-mistakes:openai":["gpt-5.4"]}' --widens-guard yes >/dev/null \
    || fail "C9 mixed external PASS record failed"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$mixed_head" --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 1 "$rc" "C9 --review-only must refuse widens_guard=yes on contributing external PASS"
  expect_not_qualified "$out" "widens_guard is yes" "C9 mixed --review-only trigger"
  record_review "$case_dir" "$mixed_head" PASS mystery-9 '{"no-mistakes:openai":["gpt-5.4"]}' >/dev/null \
    || fail "C9 mixed unknown reader PASS record failed"
  # Anthropic built the ship group and OpenAI wrote pipeline fixes, so the in-gate OpenAI reader covers the
  # whole mixed PR alone (the mixed-family rule) and an unknown newest external reader no longer decides it.
  # The external Claude PASS gave the OpenAI pipeline group an outside read, so no authoring-family fact.
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$mixed_head" --task task-x1 --base "$BASE" --json) \
    || fail "C9 the in-gate reader must cover a mixed PR alone: $out"
  "$JQ_BIN" -e '.source == "no-mistakes" and ((.facts // []) | index("reviewed by an authoring family (openai)") | not)' <<<"$out" >/dev/null \
    || fail "C9 an outside read of the OpenAI pipeline group leaves no authoring-family fact: $out"

  # An unknown pipeline writer keeps the two-reader rule, so the in-gate reader alone still does not cover it.
  case_dir=$(make_case c9-unknown-writer-review-only claude-opus-4-6)
  nm="$case_dir/nm"
  cgit "$case_dir" commit -q --allow-empty -m 'no-mistakes(step): writer fix'
  mixed_head=$(cgit "$case_dir" rev-parse HEAD)
  tree=$(cgit "$case_dir" rev-parse "${mixed_head}^{tree}")
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-mixed", "r1", branch, pr_url, "running", 100,
            params[0], params[0], params[1], "gpt-5.4", "openai",
            "no", "no", "no", "no", 1700000500))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)",
           ("run-mixed", "test", "codex", "mystery-9", "", "completed", "writer"))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)",
           ("run-mixed", "review", "completed", None))
' "$mixed_head" "$tree"
  record_review "$case_dir" "$mixed_head" PASS claude-opus-4-6 '{"no-mistakes:unknown":["mystery-9"]}' --widens-guard yes >/dev/null \
    || fail "C9 unknown-writer external PASS record failed"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$mixed_head" --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 1 "$rc" "C9 --review-only must refuse widens_guard=yes on the contributing external PASS"
  expect_not_qualified "$out" "widens_guard is yes" "C9 unknown-writer --review-only trigger"
  record_review "$case_dir" "$mixed_head" PASS mystery-9 '{"no-mistakes:unknown":["mystery-9"]}' >/dev/null \
    || fail "C9 unknown-writer unknown reader PASS record failed"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$mixed_head" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9 mixed coverage must refuse unknown newest external reader when nm_pass alone does not cover all groups"
  expect_not_qualified "$out" "model family unknown" "C9 mixed unknown reader"

  # A same-family certification at R does not stop an external PASS at R from carrying across a clean base merge.
  case_dir=$(make_carry_case c9-carry-same-family)
  carry_refs "$case_dir"
  nm="$case_dir/nm"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=claude-opus-4-6" "branch=fm/fixture" "mode=direct-PR"
  tree=$(cgit "$case_dir" rev-parse "${REVIEWED}^{tree}")
  live=$(merge_trunk_into_pr "$case_dir")
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-same", "r1", branch, pr_url, "completed", 100,
            params[0], params[0], params[1], "claude-sonnet-4-5", "anthropic",
            "no", "no", "no", "no", 1700000600))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)",
           ("run-same", "review", "claude", "claude-sonnet-4-5", "anthropic", "completed", "reader"))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)", ("run-same", "review", "completed", None))
' "$REVIEWED" "$tree"
  record_review "$case_dir" "$REVIEWED" PASS gpt-5.4 '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9 carry external PASS record failed"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$live" --task task-x1 --base "$TRUNK" --json) \
    || fail "C9 external PASS must still carry over a same-family certification: $out"
  # shellcheck disable=SC2016
  "$JQ_BIN" -e --arg reviewed "$REVIEWED" '.ok == true and (has("source") | not) and .carried_from == $reviewed and .reader_model == "gpt-5.4"' <<<"$out" >/dev/null \
    || fail "C9 same-family carry must credit the external PASS: $out"

  # A protected_class=yes certification at R still holds after an external PASS at R carries across a clean base merge.
  case_dir=$(make_carry_case c9-carry-protected)
  carry_refs "$case_dir"
  nm="$case_dir/nm"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=claude-opus-4-6" "branch=fm/fixture" "mode=direct-PR"
  tree=$(cgit "$case_dir" rev-parse "${REVIEWED}^{tree}")
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-prot-r", "r1", branch, pr_url, "failed", 100,
            params[0], params[0], params[1], "gpt-5.4", "openai",
            "no", "no", "no", "yes", 1700000700))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)", ("run-prot-r", "review", "completed", None))
' "$REVIEWED" "$tree"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$REVIEWED" --task task-x1 --base "$TRUNK" --json) || rc=$?
  expect_code 1 "$rc" "C9 protected run at R must hold at R"
  "$JQ_BIN" -e '.ok == false and .error.code == "protected_class"' <<<"$out" >/dev/null \
    || fail "C9 protected run at R must hold at R with code=protected_class: $out"
  record_review "$case_dir" "$REVIEWED" PASS gpt-5.4 '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9 protected carry external PASS record failed"
  live=$(merge_trunk_into_pr "$case_dir")
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$live" --task task-x1 --base "$TRUNK" --json) || rc=$?
  expect_code 1 "$rc" "C9 carried external PASS must not clear a protected yes at R"
  "$JQ_BIN" -e '.ok == false and .error.kind == "not-qualified" and .error.code == "protected_class" and (.error.message | contains("run-prot-r"))' <<<"$out" >/dev/null \
    || fail "C9 carried external PASS must hold with code=protected_class naming the protected run: $out"

  # A failed protected_class=yes run at R still holds after a clean base merge with no review rows at all.
  case_dir=$(make_carry_case c9-merge-protected-no-rows)
  carry_refs "$case_dir"
  nm="$case_dir/nm"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=claude-opus-4-6" "branch=fm/fixture" "mode=direct-PR"
  tree=$(cgit "$case_dir" rev-parse "${REVIEWED}^{tree}")
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-prot-merge", "r1", branch, pr_url, "failed", 100,
            params[0], params[0], params[1], "gpt-5.4", "openai",
            "no", "no", "no", "yes", 1700000800))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)", ("run-prot-merge", "review", "completed", None))
' "$REVIEWED" "$tree"
  live=$(merge_trunk_into_pr "$case_dir")
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$live" --task task-x1 --base "$TRUNK" --json) || rc=$?
  expect_code 1 "$rc" "C9 clean base merge of a protected run at R must hold with no review rows"
  "$JQ_BIN" -e '.ok == false and .error.kind == "not-qualified" and .error.code == "protected_class" and (.error.message | contains("run-prot-merge"))' <<<"$out" >/dev/null \
    || fail "C9 clean base merge of a protected run must hold with code=protected_class: $out"

  # A symlinked state.sqlite blocks no direct-PR external review that never needs pipeline credit.
  case_dir=$(make_case c9-symlink-direct claude-opus-4-6)
  nm="$case_dir/nm"
  mkdir -p "$nm"
  printf 'not a sqlite db\n' > "$nm/real.sqlite"
  ln -s "$nm/real.sqlite" "$nm/state.sqlite"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE") \
    || fail "C9 symlinked state.sqlite must not block a direct-PR plan: $out"
  "$JQ_BIN" -e '(.groups | keys) == ["ship"]' <<<"$out" >/dev/null \
    || fail "C9 symlinked state.sqlite must add no pipeline group to a direct-PR plan: $out"
  record_review "$case_dir" "$HEAD1" PASS gpt-5.4 '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C9 symlink external PASS record failed"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json) \
    || fail "C9 symlinked state.sqlite must not block a direct-PR external PASS: $out"
  "$JQ_BIN" -e '.ok == true and .reader_model == "gpt-5.4" and (.author_groups | keys) == ["ship"]' <<<"$out" >/dev/null \
    || fail "C9 symlinked state.sqlite direct-PR envelope mismatch: $out"

  # Strict-tier guard readiness gate cannot be bypassed by a certified cross-family no-mistakes run.
  case_dir=$(make_case c9-strict-readiness claude-opus-4-6)
  mkdir -p "$case_dir/wt/bin"
  printf 'guard_token\n' > "$case_dir/wt/guard_check.txt"
  cgit "$case_dir" add guard_check.txt
  cgit "$case_dir" commit -qm 'strict guard change'
  local strict_head strict_tree strict_cfg strict_rec plan_sha design_sha cfg_sha
  strict_head=$(cgit "$case_dir" rev-parse HEAD)
  strict_tree=$(cgit "$case_dir" rev-parse 'HEAD^{tree}')
  strict_cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$strict_cfg"
  printf 'guard_design_scope=strict\n' >> "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/home/data/task-x1"
  nm="$case_dir/nm"
  write_calibrated_nm_db "$nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" "
db.execute('INSERT INTO repos VALUES (?, ?)', ('repo', wt))
db.execute(
    'INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    ('run-strict-nm', 'repo', branch, pr_url, 'running', 1700000100,
     params[0], params[0], params[1], 'gpt-5.4', 'openai', 'no', 'no', 'no', 'no', 1700000100),
)
db.execute('INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)',
           ('run-strict-nm', 'review', 'codex', 'gpt-5.4', 'openai', 'completed', 'reader'))
db.execute('INSERT INTO step_results VALUES (?, ?, ?, ?)', ('run-strict-nm', 'review', 'completed', None))
db.commit()
" "$strict_head" "$strict_tree"
  rc=0
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" FM_GUARD_READINESS_CONFIG="$strict_cfg" "$RECORD" verify \
    --pr "$URL" --head "$strict_head" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C9 strict readiness must block certified in-gate no-mistakes PASS when readiness.json is absent"
  expect_not_qualified "$out" "guard readiness gate failed" "C9 strict readiness"
  strict_rec="$case_dir/home/data/task-x1"
  printf '# Design\nHarm: irreversible.\n' > "$strict_rec/design.md"
  cat > "$strict_rec/case-plan.json" <<JSON
{"schema":"fm-case-plan.v1","callers":["bin/x.py"],"routes":["x"],"states":["absent"],"contract_criteria":[{"id":"C1","description":"Guard"}],"required_cases":[{"id":"R1","source":"C1","description":"Case"}],"decision_points":[{"id":"D1","location":"guard_check.txt::guard_token","branch":"check"}]}
JSON
  plan_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$strict_rec/case-plan.json")
  design_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$strict_rec/design.md")
  cfg_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$strict_cfg")
  printf '%s  case-plan.json\n' "$plan_sha" > "$strict_rec/case-plan.sha256"
  printf 'Model: gpt-5.4\nVerdict: PASS\nPlan-SHA256: %s\nDesign-SHA256: %s\n' "$plan_sha" "$design_sha" > "$strict_rec/pre-code-check.md"
  python3 - "$strict_rec/case-plan.json" "$strict_rec/case-plan.sha256" "$strict_rec/design.md" "$strict_rec/pre-code-check.md" <<'PY'
import os, sys
for p in sys.argv[1:]:
    os.utime(p, (1600000000, 1600000000))
PY
  cat > "$strict_rec/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$BASE","head_sha":"$strict_head","plan_sha256":"$plan_sha","config_sha256":"$cfg_sha","harm_record":"design.md:2","author_models":["claude-opus-4-6"],"late_plan":false,"late_reason":"","pre_code_probe":{"command":"true","observed":"ok"},"criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"bash t.sh","observed":"ok","result":"pass"}],"decision_point_faults":[{"decision_id":"D1","location":"guard_check.txt::guard_token","branch":"check","fault_kind":"malformed","test_command":"bash t.sh","observed":"ok","result":"pass","control_command":"bash c.sh","control_observed":"fail"}]}
JSON
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" FM_GUARD_READINESS_CONFIG="$strict_cfg" "$RECORD" verify \
    --pr "$URL" --head "$strict_head" --task task-x1 --base "$BASE" --json) \
    || fail "C9 strict readiness valid must pass certified in-gate no-mistakes run: $out"
  "$JQ_BIN" -e '.ok == true and .source == "no-mistakes" and .report == "no-mistakes:run-strict-nm"' <<<"$out" >/dev/null \
    || fail "C9 strict readiness calibrated envelope mismatch: $out"

  pass "C9: calibrated gate fails closed across same-family, protected_class, widens_guard, served_model, DB integrity, lifecycle, and standing external FAIL"
}

test_nm_unknown_pipeline_writer_needs_external_read() {
  local case_dir nm head tree out rc=0
  # An unrecorded pipeline writer (no-mistakes:unknown) gets no single-reader relief from the in-gate reader itself.
  case_dir=$(make_case c7-unknown-writer claude-opus-4-6)
  nm="$case_dir/nm"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=claude-opus-4-6" "branch=fm/fixture" "mode=no-mistakes"
  cgit "$case_dir" commit -q --amend --allow-empty -m 'no-mistakes(lint): formatting pass'
  head=$(cgit "$case_dir" rev-parse HEAD)
  tree=$(cgit "$case_dir" rev-parse "${head}^{tree}")
  write_calibrated_nm_db "$nm/state.sqlite" "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$case_dir/wt")" fm/fixture "$URL" '
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("""INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
           ("run-uw", "r1", branch, pr_url, "running", 100, params[0], params[0], params[1],
            "gpt-5.4", "openai", "no", "no", "no", "no", 1700000100))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)", ("run-uw", "fix", "codex", "", "", "completed", "writer"))
db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)", ("run-uw", "review", "codex", "gpt-5.4", "openai", "completed", "reader"))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)", ("run-uw", "review", "completed", None))
' "$head" "$tree"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$head" --task task-x1 --base "$BASE" --json) || rc=$?
  expect_code 1 "$rc" "C7 in-gate reader alone must not cover an unrecorded pipeline writer"
  expect_not_qualified "$out" "uncovered commit group no-mistakes:unknown" "C7 unknown pipeline writer"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$head" --task task-x1 --base "$BASE") \
    || fail "C7 unknown pipeline writer plan failed: $out"
  "$JQ_BIN" -e '[.uncovered[] | del(.prefer_outside, .known_reader_outside)] == [{"group":"no-mistakes:unknown","families":["unknown"],"reader_outside":["openai"]}]' <<<"$out" >/dev/null \
    || fail "C7: plan must owe no-mistakes:unknown a reader outside openai: $out"
  record_review "$case_dir" "$head" PASS claude-sonnet-4-5 '{"ship":["claude-opus-4-6"],"no-mistakes:unknown":["unknown"]}' >/dev/null \
    || fail "C7 second-family external read record failed"
  out=$(NM_HOME="$nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$head" --task task-x1 --base "$BASE" --json) \
    || fail "C7 in-gate openai plus external anthropic read must cover the unknown pipeline writer: $out"
  "$JQ_BIN" -e '.ok == true and .source == "no-mistakes" and .report == "no-mistakes:run-uw" and (has("facts") | not) and .at > 1700000100' <<<"$out" >/dev/null \
    || fail "C7 two-family unknown pipeline coverage envelope mismatch (at must be when the combination completed): $out"
  pass "C7: in-gate reader alone never earns unknown pipeline-writer relief; a second known-family external read covers it"
}

# params: head tree run-id served provider protected [agent:model:provider writer rows...]; empty pr_url stores NULL.
CERT_SQL='
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wt))
db.execute("INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
           (params[2], "r1", branch, pr_url or None, "completed", 100, params[0], params[0], params[1],
            params[3], params[4], "no", "no", "no", params[5], 1700000100))
db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?)", (params[2], "review", "completed", None))
for spec in params[6:]:
    db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)", (params[2], "fix", *spec.split(":"), "completed", "writer"))
'

verify_json() {  # <case_dir> <head> <base> [extra flags...]
  local case_dir=$1 head=$2 base=$3
  shift 3
  NM_HOME="$case_dir/nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$head" --task task-x1 --base "$base" --json "$@"
}

test_nm_certification_scope_and_carry_regressions() {
  local case_dir tree out rc live
  # A run bound to a different PR on the same branch never certifies this PR; an unbound run on the branch still does.
  case_dir=$(make_case c10-other-pr claude-opus-4-6)
  tree=$(cgit "$case_dir" rev-parse "${HEAD1}^{tree}")
  write_calibrated_nm_db "$case_dir/nm/state.sqlite" "$case_dir/wt" fm/fixture "${URL%/9}/10" "$CERT_SQL" "$HEAD1" "$tree" run-other gpt-5.4 openai no
  rc=0; out=$(verify_json "$case_dir" "$HEAD1" "$BASE") || rc=$?
  expect_code 1 "$rc" "C10 a run bound to another PR must not certify this PR"
  expect_not_qualified "$out" "review record is missing" "C10 other-PR run"
  write_calibrated_nm_db "$case_dir/nm/state.sqlite" "$case_dir/wt" fm/fixture "" "$CERT_SQL" "$HEAD1" "$tree" run-unbound gpt-5.4 openai no
  out=$(verify_json "$case_dir" "$HEAD1" "$BASE") || fail "C10 an unbound run on this branch must still certify: $out"

  # Author evidence that cannot be queried withdraws in-gate credit, so it cannot pair with an external read.
  case_dir=$(make_case c10-no-provider claude-opus-4-6)
  write_calibrated_nm_db "$case_dir/nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" "$CERT_SQL" "$HEAD1" "$tree" run-np gpt-5.4 openai no
  python3 -c 'import sqlite3, sys; sqlite3.connect(sys.argv[1]).executescript("DROP TABLE agent_invocations; CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT);")' "$case_dir/nm/state.sqlite"
  record_review "$case_dir" "$HEAD1" PASS gemini-3-pro '{"ship":["claude-opus-4-6"],"no-mistakes:unknown":["unknown"]}' >/dev/null || fail "C10 no-provider external PASS failed"
  rc=0; out=$(verify_json "$case_dir" "$HEAD1" "$BASE") || rc=$?
  expect_code 1 "$rc" "C10 unreadable author schema must withdraw in-gate credit"
  expect_not_qualified "$out" "uncovered commit group no-mistakes:unknown" "C10 unreadable author schema"

  # protected_class=yes holds with code=protected_class even when a standing external FAIL exists.
  case_dir=$(make_case c10-protected-fail claude-opus-4-6)
  write_calibrated_nm_db "$case_dir/nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" "$CERT_SQL" "$HEAD1" "$tree" run-pf gpt-5.4 openai yes
  record_review "$case_dir" "$HEAD1" FAIL gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C10 protected FAIL record failed"
  rc=0; out=$(verify_json "$case_dir" "$HEAD1" "$BASE") || rc=$?
  expect_code 1 "$rc" "C10 protected run with a standing FAIL must hold"
  "$JQ_BIN" -e '.ok == false and .error.code == "protected_class"' <<<"$out" >/dev/null \
    || fail "C10 protected hold must win over a standing external FAIL: $out"

  # A delayed ancestor review row does not hide the newest live-head review's yes trigger under --review-only.
  case_dir=$(make_case c10-ancestor-row claude-opus-4-6)
  write_calibrated_nm_db "$case_dir/nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" "$CERT_SQL" "$HEAD1" "$tree" run-ar gpt-5.4 openai no
  record_review "$case_dir" "$HEAD1" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' --widens-guard yes >/dev/null || fail "C10 yes-trigger PASS failed"
  record_review "$case_dir" "$BASE" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C10 ancestor PASS failed"
  rc=0; out=$(verify_json "$case_dir" "$HEAD1" "$BASE" --review-only) || rc=$?
  expect_code 1 "$rc" "C10 --review-only must see the live-head yes trigger"
  expect_not_qualified "$out" "widens_guard is yes" "C10 ancestor row trigger"

  # With no in-gate credit, a delayed ancestor row does not hide a covering live-head PASS.
  case_dir=$(make_case c10-ancestor-row-no-nm claude-opus-4-6)
  record_review "$case_dir" "$HEAD1" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C10 no-nm live-head PASS failed"
  record_review "$case_dir" "$BASE" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C10 no-nm ancestor PASS failed"
  out=$(verify_json "$case_dir" "$HEAD1" "$BASE") || fail "C10 live-head PASS must verify despite a later ancestor row: $out"
  # shellcheck disable=SC2016
  "$JQ_BIN" -e --arg head "$HEAD1" '.ok == true and .head == $head and .reader_model == "gemini-3-pro" and (has("carried_from") | not)' <<<"$out" >/dev/null \
    || fail "C10 no-nm ancestor-row envelope mismatch: $out"
  out=$(verify_json "$case_dir" "$HEAD1" "$BASE" --review-only) || fail "C10 --review-only must accept the live-head PASS despite a later ancestor row: $out"

  # A protected tree at R holds only after the carry proof succeeds; an unprovable H needs its own read.
  case_dir=$(make_carry_case c10-protected-no-carry claude-opus-4-6)
  carry_refs "$case_dir"
  tree=$(cgit "$case_dir" rev-parse "${REVIEWED}^{tree}")
  write_calibrated_nm_db "$case_dir/nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" "$CERT_SQL" "$REVIEWED" "$tree" run-pr gpt-5.4 openai yes
  record_review "$case_dir" "$REVIEWED" PASS gpt-5.4 '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C10 protected-R PASS failed"
  cgit "$case_dir" checkout -q pr
  printf 'four\n' >> "$case_dir/wt/app.txt"
  cgit "$case_dir" commit -qam 'unread change'
  live=$(cgit "$case_dir" rev-parse HEAD)
  rc=0; out=$(verify_json "$case_dir" "$live" "$TRUNK") || rc=$?
  expect_code 1 "$rc" "C10 unprovable carry must fail"
  "$JQ_BIN" -e '.ok == false and (.error | has("code") | not) and (.error.message | contains("no carry-over"))' <<<"$out" >/dev/null \
    || fail "C10 an unprovable carry must ask for a fresh read, not hold protected: $out"

  # A carried certification keeps the external author declarations recorded at R.
  case_dir=$(make_carry_case c10-carry-declared claude-opus-4-6)
  carry_refs "$case_dir"
  tree=$(cgit "$case_dir" rev-parse "${REVIEWED}^{tree}")
  write_calibrated_nm_db "$case_dir/nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" "$CERT_SQL" "$REVIEWED" "$tree" run-cd gpt-5.4 openai no
  record_review "$case_dir" "$REVIEWED" PASS gpt-5.4 '{"ship":["claude-opus-4-6","gpt-5.4"]}' >/dev/null || fail "C10 declaring PASS failed"
  live=$(merge_trunk_into_pr "$case_dir")
  rc=0; out=$(verify_json "$case_dir" "$live" "$TRUNK") || rc=$?
  expect_code 1 "$rc" "C10 carried certification must keep the openai author declared at R"
  expect_not_qualified "$out" "uncovered commit group ship, family openai" "C10 carried declaration"

  # A delayed ancestor row neither forces an external carry nor hides the carried head's newest trigger.
  case_dir=$(make_carry_case c10-carry-ancestor-row claude-opus-4-6)
  carry_refs "$case_dir"
  tree=$(cgit "$case_dir" rev-parse "${REVIEWED}^{tree}")
  write_calibrated_nm_db "$case_dir/nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" "$CERT_SQL" "$REVIEWED" "$tree" run-ca gpt-5.4 openai no
  record_review "$case_dir" "$REVIEWED" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' --widens-guard yes >/dev/null || fail "C10 carried yes-trigger PASS failed"
  record_review "$case_dir" "$BASE" PASS gemini-3-pro '{"ship":["claude-opus-4-6"]}' >/dev/null || fail "C10 carried ancestor PASS failed"
  live=$(merge_trunk_into_pr "$case_dir")
  out=$(verify_json "$case_dir" "$live" "$TRUNK") || fail "C10 carried head with a delayed ancestor row must verify: $out"
  # shellcheck disable=SC2016
  "$JQ_BIN" -e --arg reviewed "$REVIEWED" '.ok == true and .carried_from == $reviewed and .reader_model == "gemini-3-pro"' <<<"$out" >/dev/null \
    || fail "C10 carried ancestor-row envelope mismatch: $out"
  rc=0; out=$(verify_json "$case_dir" "$live" "$TRUNK" --review-only) || rc=$?
  expect_code 1 "$rc" "C10 --review-only must see the carried head's yes trigger"
  expect_not_qualified "$out" "widens_guard is yes" "C10 carried ancestor-row trigger"

  # Complementary external and in-gate reads at R together cover the carried live head. The pipeline writer's
  # family is unknown, so the two-reader rule, not the mixed-family rule, decides: neither read covers alone.
  case_dir=$(make_carry_case c10-carry-combined claude-opus-4-6)
  carry_refs "$case_dir"
  tree=$(cgit "$case_dir" rev-parse "${REVIEWED}^{tree}")
  write_calibrated_nm_db "$case_dir/nm/state.sqlite" "$case_dir/wt" fm/fixture "$URL" "$CERT_SQL" "$REVIEWED" "$tree" run-cc gpt-5.4 openai no codex:mystery-9:
  record_review "$case_dir" "$REVIEWED" PASS claude-sonnet-4-5 '{"ship":["claude-opus-4-6"],"no-mistakes:unknown":["mystery-9"]}' \
    --covered-groups '["no-mistakes:unknown"]' >/dev/null || fail "C10 complementary PASS failed"
  live=$(merge_trunk_into_pr "$case_dir")
  out=$(verify_json "$case_dir" "$live" "$TRUNK") || fail "C10 complementary reads at R must cover the carried head: $out"
  # shellcheck disable=SC2016
  "$JQ_BIN" -e --arg reviewed "$REVIEWED" '.ok == true and .source == "no-mistakes" and .carried_from == $reviewed and .at > 1700000100' <<<"$out" >/dev/null \
    || fail "C10 complementary carried envelope mismatch: $out"
  pass "C10: PR-bound certification, unreadable author schema, protected precedence, newest live-head triggers, and carried R evidence"
}

fm_test_run_cases \
  test_nm_reader_writer_role_separation \
  test_nm_unknown_pipeline_writer_needs_external_read \
  test_nm_calibrated_review_certification_and_carryover \
  test_nm_calibrated_review_fails_closed \
  test_nm_certification_scope_and_carry_regressions -- "$@"
