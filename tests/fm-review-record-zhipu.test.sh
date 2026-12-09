#!/usr/bin/env bash
# Behavior tests for Zhipu/GLM model-family classification and provider
# resolution in bin/fm-review-record.py (and bin/fm-guard-readiness.py).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

RECORD="$ROOT/bin/fm-review-record.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-review-record-zhipu)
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
  local name=$1 author=${2:-claude-opus-5-5} case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/home/state"
  cp -R "$TEMPLATE_WT" "$case_dir/wt"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=$author" "branch=fm/fixture" "mode=direct-PR"
  printf '%s\n' "$case_dir"
}

record_review() {  # <case_dir> <head> <verdict> <reader> <authors-json>
  local case_dir=$1 head=$2 verdict=$3 reader=$4 authors=$5
  printf 'VERDICT: %s head=%s\nIndependent reader evidence.\n' "$verdict" "$head" > "$case_dir/report.md"
  FM_HOME="$case_dir/home" "$RECORD" review --pr "$URL" --head "$head" --verdict "$verdict" \
    --reader-model "$reader" --author-groups "$authors" \
    --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
    --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 --report "$case_dir/report.md" "${@:6}"
}

run_verify() {  # <case_dir> <head> [flags...]
  local case_dir=$1 head=$2
  shift 2
  NM_HOME="$NM_FIXTURE" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$head" \
    --task task-x1 --base "$BASE" "$@"
}

test_zhipu_glm_reader_covers_cross_family_and_blocks_self_review() {
  local case_dir out rc reader bad_reader

  for reader in "zai/glm-5.4" "ZAI/GLM-5.4" "z-ai/glm-5.4" "zhipu/glm-4.5" "zhipuai/glm-5.4" "glm-5.4"; do
    case_dir=$(make_case "cover-$(printf '%s' "$reader" | tr '/:.' '_')" claude-opus-5-5)
    record_review "$case_dir" "$HEAD1" PASS "$reader" '{"ship":["claude-opus-5-5"]}' >/dev/null \
      || fail "record PASS for $reader"
    rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
    expect_code 0 "$rc" "$reader PASS must cover anthropic ship author: $out"
    "$JQ_BIN" -e '.ok == true and .reader_family == "zhipu" and .author_groups.ship[0].family == "anthropic"' \
      <<<"$out" >/dev/null || fail "$reader did not classify as zhipu: $out"
    out=$(NM_HOME="$NM_FIXTURE" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" \
      --task task-x1 --base "$BASE") || fail "plan failed after $reader PASS"
    "$JQ_BIN" -e '.uncovered == []' <<<"$out" >/dev/null || fail "plan must report no uncovered groups for $reader: $out"
  done

  # Same-family zhipu self-review is rejected.
  case_dir=$(make_case zhipu-self-review glm-5.4)
  record_review "$case_dir" "$HEAD1" PASS zai/glm-5.4 '{"ship":["glm-5.4"]}' >/dev/null \
    || fail "record same-family zhipu PASS"
  rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
  expect_code 1 "$rc" "same-family zhipu self-review must not qualify"
  "$JQ_BIN" -e '.ok == false and .error.kind == "not-qualified" and (.error.message | contains("uncovered commit group ship, family zhipu"))' \
    <<<"$out" >/dev/null || fail "expected uncovered zhipu self-review error: $out"

  # F2: Bare provider names, malformed/non-ASCII IDs, AND Zhipu-prefixed foreign-family tails
  # (zai/gpt-5, zai/gpt-5<long-s>, z-ai/claude-opus-4-5, zhipu/gpt-5, zhipuai/claude-sonnet-4, zai/o3)
  # must all be rejected by rejected_id and classify as unknown BEFORE foreign-family fallback.
  for bad_reader in \
    "zhipu" "zai" "z-ai" "zhipuai" "zai/" "z-ai/mystery-1" "zai/glm@@" \
    "zai/gpt-5" "$(printf 'zai/gpt-5\xc5\xbf')" "z-ai/claude-opus-4-5" \
    "zhipu/gpt-5" "zhipuai/claude-sonnet-4" "zai/o3" \
    "$(printf 'glm-5.4\xc5\xbf')" "$(printf 'z\xc3\xa4i/glm-5.4')" \
    "$(printf 'z\xc3\xa4i/gpt-5')"; do
    case_dir=$(make_case "bad-$(printf '%s' "$bad_reader" | od -An -tx1 | tr -d ' \n')" claude-opus-5-5)
    record_review "$case_dir" "$HEAD1" PASS "$bad_reader" '{"ship":["claude-opus-5-5"]}' >/dev/null \
      || fail "record review for $bad_reader"
    rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
    expect_code 1 "$rc" "rejected Zhipu/foreign-tail reader '$bad_reader' must stay unknown and fail verify: $out"
    "$JQ_BIN" -e '.ok == false and (.error.message | contains("model family unknown"))' \
      <<<"$out" >/dev/null || fail "expected unknown reader family for '$bad_reader': $out"

    # Also verify as a ship author: must require two distinct known reader families (unknown author rule),
    # never treated as known openai or anthropic!
    case_dir=$(make_case "author-$(printf '%s' "$bad_reader" | od -An -tx1 | tr -d ' \n')" "$bad_reader")
    out=$(NM_HOME="$NM_FIXTURE" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" \
      --task task-x1 --base "$BASE") || fail "plan failed for author $bad_reader"
    "$JQ_BIN" -e '.groups.ship[0].family == "unknown"' <<<"$out" >/dev/null \
      || fail "author '$bad_reader' must classify as unknown, got: $out"
  done

  python3 - "$RECORD" <<'PY' || fail "direct rejected_id and model() boundary check failed"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("fm_rr", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
for bad in ("zai/gpt-5", "zai/gpt-5\u017f", "z-ai/claude-opus-4-5", "zhipu/gpt-5", "zhipuai/o3", "glm-5.4\u017f", "z\u00e4i/gpt-5", "gpt-5\u017f"):
    assert mod.rejected_id(bad) is True, f"expected rejected_id({bad!r}) == True"
    assert mod.model(bad, "model") == "unknown", f"expected model({bad!r}) == 'unknown', got {mod.model(bad, 'model')!r}"
for good in ("zai/glm-5.4", "z-ai/glm-5.4", "zhipu/glm-4.5", "zhipuai/glm-5.4", "glm-5.4"):
    assert mod.rejected_id(good) is False, f"expected rejected_id({good!r}) == False"
    assert mod.model(good, "model") == "zhipu", f"expected model({good!r}) == 'zhipu'"
PY

  pass "fm-review-record: zai/glm-5.4 classifies as zhipu, blocks self-review, and rejects foreign-family or non-ASCII Zhipu IDs as unknown"
}

test_zhipu_provider_resolution_in_pipeline_and_certified_runs() {
  local case_dir nm_db head_tree out rc

  case_dir=$(make_case zhipu-pipeline claude-opus-5-5)
  printf 'mode=no-mistakes\n' >> "$case_dir/home/state/task-x1.meta"
  nm_db="$TMP_ROOT/nm-zhipu"
  mkdir -p "$nm_db"
  head_tree=$(git -C "$case_dir/wt" rev-parse "$HEAD1^{tree}")

  python3 - "$nm_db/state.sqlite" "$case_dir/wt" "$URL" "$HEAD1" "$head_tree" <<'PY'
import sqlite3, sys
db_path, wt, pr, head, tree = sys.argv[1:6]
db = sqlite3.connect(db_path)
db.executescript("""
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
CREATE TABLE runs (
  id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT, status TEXT,
  review_approved_head_sha TEXT, reviewed_head TEXT, reviewed_tree TEXT,
  served_model TEXT, served_model_provider TEXT,
  loosens_deny_allow_list TEXT, widens_guard TEXT,
  customer_data_billing_spend TEXT, protected_class TEXT,
  review_certified_at INTEGER, created_at INTEGER
);
CREATE TABLE step_results (run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT);
CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT, role TEXT);
""")
db.execute("INSERT INTO repos VALUES ('repo1', ?)", (wt,))
db.execute("""INSERT INTO runs VALUES (
  'run1', 'repo1', 'fm/fixture', ?, 'completed',
  ?, ?, ?, 'zai/glm-5.4', 'zai',
  'no', 'no', 'no', 'no', 1700002000, 1700002000
)""", (pr, head, head, tree))
db.execute("INSERT INTO step_results VALUES ('run1', 'review', 'completed', '')")
db.execute("INSERT INTO agent_invocations VALUES ('run1', 'claude', 'claude-opus-5-5', 'anthropic', 'writer')")
db.execute("INSERT INTO agent_invocations VALUES ('run1', 'omp', 'zai/glm-5.4', 'zai', 'reader')")
db.commit()
PY

  rc=0
  out=$(NM_HOME="$nm_db" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
    --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 0 "$rc" "in-gate zai/glm-5.4 with provider=zai must certify anthropic ship+pipeline PR: $out"
  "$JQ_BIN" -e '.ok == true and .source == "no-mistakes" and .reader_family == "zhipu"' <<<"$out" >/dev/null \
    || fail "expected in-gate source=no-mistakes reader_family=zhipu: $out"

  # Provider boundary: empty model + zai and mystery + z-ai fill zhipu, while malformed glm, zai/gpt-5<long-s> and non-ASCII ids stay unknown.
  local nm_prov="$TMP_ROOT/nm-prov-bounds"
  mkdir -p "$nm_prov"
  python3 - "$nm_prov/state.sqlite" "$case_dir/wt" "$URL" <<'PY'
import sqlite3, sys
db_path, wt, pr = sys.argv[1:4]
db = sqlite3.connect(db_path)
db.executescript("""
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT);
CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);
""")
db.execute("INSERT INTO repos VALUES ('repo1', ?)", (wt,))
db.execute("INSERT INTO runs VALUES ('r1', 'repo1', 'fm/fixture', ?)", (pr,))
db.execute("INSERT INTO agent_invocations VALUES ('r1', 'pi', '', 'zai')")
db.execute("INSERT INTO agent_invocations VALUES ('r1', 'pi', 'mystery-12', 'z-ai')")
db.execute("INSERT INTO agent_invocations VALUES ('r1', 'pi', 'glm---', 'openai')")
db.execute("INSERT INTO agent_invocations VALUES ('r1', 'pi', 'zai/gpt-5\u017f', 'openai')")
db.execute("INSERT INTO agent_invocations VALUES ('r1', 'pi', 'myst\u00e9ry-12', 'openai')")
db.commit()
PY

  out=$(NM_HOME="$nm_prov" FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" \
    --task task-x1 --base "$BASE") || fail "plan failed on provider-bounds db"
  "$JQ_BIN" -e '(.groups["no-mistakes:zhipu"] | length == 2) and (.groups["no-mistakes:unknown"] | length == 3) and .groups["no-mistakes:openai"] == null' \
    <<<"$out" >/dev/null || fail "empty+zai and mystery+z-ai should map to zhipu while glm---, zai/gpt-5<long-s>, and non-ASCII ids stay unknown: $out"

  case_dir=$(make_case zhipu-evidence claude-opus-5-5)
  local nm_evidence="$TMP_ROOT/nm-prov-evidence"
  mkdir -p "$nm_evidence"
  python3 - "$nm_evidence/state.sqlite" "$case_dir/wt" "$URL" <<'PY'
import sqlite3, sys
db_path, wt, pr = sys.argv[1:4]
db = sqlite3.connect(db_path)
db.executescript("""
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT);
CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);
""")
db.execute("INSERT INTO repos VALUES ('repo1', ?)", (wt,))
db.execute("INSERT INTO runs VALUES ('r1', 'repo1', 'fm/fixture', ?)", (pr,))
db.execute("INSERT INTO agent_invocations VALUES ('r1', 'pi', 'mystery-12', 'z-ai')")
db.commit()
PY
  record_review "$case_dir" "$HEAD1" PASS gpt-5 \
    '{"ship":["claude-opus-5-5"],"no-mistakes:zhipu":["mystery-12"]}' >/dev/null \
    || fail "record external PASS of a provider-resolved author"
  rc=0; out=$(NM_HOME="$nm_evidence" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
    --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 0 "$rc" "external PASS must cover the provider-resolved zhipu author: $out"
  "$JQ_BIN" -e '.author_groups["no-mistakes:zhipu"] == [{"model":"mystery-12","family":"zhipu"}]' \
    <<<"$out" >/dev/null || fail "verification evidence must keep the provider-derived author family: $out"

  pass "fm-review-record: zai/z-ai/zhipu/zhipuai provider resolution credits valid GLM runs and bounds foreign/malformed IDs"
}

test_reclassified_pipeline_group_fail_clears_under_current_name() {
  local case_dir nm_db out rc typed

  case_dir=$(make_case reclassified-fail claude-opus-5-5)
  nm_db="$TMP_ROOT/nm-reclassified"
  mkdir -p "$nm_db"
  python3 - "$nm_db/state.sqlite" "$case_dir/wt" "$URL" <<'PY'
import sqlite3, sys
db_path, wt, pr = sys.argv[1:4]
db = sqlite3.connect(db_path)
db.executescript("""
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT);
CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);
""")
db.execute("INSERT INTO repos VALUES ('repo1', ?)", (wt,))
db.execute("INSERT INTO runs VALUES ('r1', 'repo1', 'fm/fixture', ?)", (pr,))
db.execute("INSERT INTO agent_invocations VALUES ('r1', 'omp', 'glm-5.4', '')")
db.commit()
PY

  record_review "$case_dir" "$HEAD1" FAIL gpt-5 \
    '{"ship":["claude-opus-5-5"],"no-mistakes:unknown":["glm-5.4"]}' >/dev/null \
    || fail "record FAIL under the earlier pipeline group name"
  record_review "$case_dir" "$HEAD1" PASS gpt-5 '{"ship":["claude-opus-5-5"]}' >/dev/null \
    || fail "record ship-only PASS"
  rc=0; out=$(NM_HOME="$nm_db" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
    --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 1 "$rc" "FAIL must stand until its pipeline authors are reread: $out"
  "$JQ_BIN" -e '.error.message | contains("verdict is FAIL") and contains("group no-mistakes:zhipu")' \
    <<<"$out" >/dev/null || fail "FAIL must be owed under the current pipeline group: $out"

  typed='{"ship":["claude-opus-5-5"],"no-mistakes:zhipu":["glm-5.4"]}'
  record_review "$case_dir" "$HEAD1" PASS gpt-5 "$typed" >/dev/null || fail "record PASS under current group names"
  rc=0; out=$(NM_HOME="$nm_db" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
    --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 0 "$rc" "later PASS under the current group name must clear the earlier FAIL: $out"

  case_dir=$(make_case unlocated-fail claude-opus-5-5)
  record_review "$case_dir" "$HEAD1" FAIL gpt-5 \
    '{"ship":["claude-opus-5-5"],"no-mistakes:unknown":["glm-5.4","mystery-9"]}' >/dev/null \
    || fail "record FAIL naming an id absent from the pipeline"
  record_review "$case_dir" "$HEAD1" PASS gpt-5 "$typed" >/dev/null || fail "record PASS under current group names"
  rc=0; out=$(NM_HOME="$nm_db" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
    --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 1 "$rc" "FAIL with an id in no derived pipeline group must not be dropped: $out"
  "$JQ_BIN" -e '.error.message | contains("verdict is FAIL") and contains("group no-mistakes:unknown")' \
    <<<"$out" >/dev/null || fail "unlocated FAIL id must stay owed under its recorded group: $out"

  local covered reader both
  both='{"ship":["claude-opus-5-5"],"no-mistakes:unknown":["glm-5.4","mystery-9"],"no-mistakes:zhipu":["glm-5.4"]}'
  for covered in '["no-mistakes:unknown"]' '["all"]'; do
    case_dir=$(make_case "partial-fail-$(printf '%s' "$covered" | tr -cd '[:lower:]')" claude-opus-5-5)
    record_review "$case_dir" "$HEAD1" FAIL gpt-5 \
      '{"ship":["claude-opus-5-5"],"no-mistakes:unknown":["glm-5.4","mystery-9"]}' \
      --covered-groups "$covered" >/dev/null || fail "record partially located FAIL covering $covered"
    record_review "$case_dir" "$HEAD1" PASS gpt-5 \
      '{"ship":["claude-opus-5-5"],"no-mistakes:unknown":["glm-5.4"],"no-mistakes:zhipu":["glm-5.4"]}' >/dev/null \
      || fail "record PASS omitting the unlocated id"
    rc=0; out=$(NM_HOME="$nm_db" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
      --task task-x1 --base "$BASE" --review-only --json) || rc=$?
    expect_code 1 "$rc" "PASS omitting the unlocated id must not clear FAIL covering $covered: $out"
    "$JQ_BIN" -e '.error.message | contains("verdict is FAIL") and contains("group no-mistakes:unknown") and contains("unknown")' \
      <<<"$out" >/dev/null || fail "unlocated author must stay owed for FAIL covering $covered: $out"

    for reader in gpt-5 gemini-3; do
      record_review "$case_dir" "$HEAD1" PASS "$reader" "$both" >/dev/null || fail "record $reader PASS of every FAIL author"
    done
    rc=0; out=$(NM_HOME="$nm_db" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
      --task task-x1 --base "$BASE" --review-only --json) || rc=$?
    expect_code 0 "$rc" "two reader families reading every author must clear FAIL covering $covered: $out"
  done

  pass "fm-review-record: a FAIL follows its pipeline authors across a family reclassification without being dropped"
}

make_pipeline_db() {  # <nm_dir> <worktree> <model|provider>...
  mkdir -p "$1"
  python3 - "$1/state.sqlite" "$2" "$URL" "${@:3}" <<'PY'
import sqlite3, sys
db_path, wt, pr = sys.argv[1:4]
db = sqlite3.connect(db_path)
db.executescript("""
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT);
CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);
""")
db.execute("INSERT INTO repos VALUES ('repo1', ?)", (wt,))
db.execute("INSERT INTO runs VALUES ('r1', 'repo1', 'fm/fixture', ?)", (pr,))
for spec in sys.argv[4:]:
    name, provider = spec.split("|")
    db.execute("INSERT INTO agent_invocations VALUES ('r1', 'omp', ?, ?)", (name, provider))
db.commit()
PY
}

test_unlocated_fail_author_gets_no_absent_author_relief() {
  local case_dir out rc covered reads
  reads='{"ship":["claude-opus-5-5"],"no-mistakes:unknown":["unknown"],"no-mistakes:zhipu":["glm-5.4"]}'
  for covered in '["no-mistakes:unknown"]' '["all"]'; do
    case_dir=$(make_case "relief-$(printf '%s' "$covered" | tr -cd '[:lower:]')" claude-opus-5-5)
    make_pipeline_db "$case_dir/nm" "$case_dir/wt" 'glm-5.4|' '|'
    record_review "$case_dir" "$HEAD1" FAIL gpt-5 \
      '{"ship":["claude-opus-5-5"],"no-mistakes:unknown":["glm-5.4","mystery-9"]}' \
      --covered-groups "$covered" >/dev/null || fail "record FAIL covering $covered"
    record_review "$case_dir" "$HEAD1" PASS gpt-5 "$reads" >/dev/null || fail "record single outside-ship PASS"
    rc=0; out=$(NM_HOME="$case_dir/nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
      --task task-x1 --base "$BASE" --review-only --json) || rc=$?
    expect_code 1 "$rc" "one reader must not clear an unlocated unknown FAIL author ($covered): $out"
    "$JQ_BIN" -e '.error.message | contains("verdict is FAIL") and contains("two different known reader families") and (contains("outside every ship family") | not)' \
      <<<"$out" >/dev/null || fail "FAIL must owe two reader families: $out"
    record_review "$case_dir" "$HEAD1" PASS gemini-3 "$reads" >/dev/null || fail "record second reader PASS"
    rc=0; out=$(NM_HOME="$case_dir/nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
      --task task-x1 --base "$BASE" --review-only --json) || rc=$?
    expect_code 0 "$rc" "two reader families must clear the FAIL ($covered): $out"
  done
  pass "fm-review-record: a FAIL's unlocated unknown author never takes absent-author relief"
}

test_fail_keeps_every_recorded_author_owed() {
  local case_dir out rc spec name authors group
  for spec in 'all|{"all":["claude-opus-5-5","mystery-9"]}|declared:all' \
    'ship|{"ship":["claude-opus-5-5","mystery-9"]}|ship' \
    'shipall|{"ship":["claude-opus-5-5","mystery-9"]}|ship'; do
    IFS='|' read -r name authors group <<<"$spec"
    case_dir=$(make_case "recorded-$name" claude-opus-5-5)
    if [ "$name" = shipall ]; then
      record_review "$case_dir" "$HEAD1" FAIL gpt-5 "$authors" --covered-groups '["all"]' >/dev/null || fail "record $name FAIL"
    else
      record_review "$case_dir" "$HEAD1" FAIL gpt-5 "$authors" >/dev/null || fail "record $name FAIL"
    fi
    record_review "$case_dir" "$HEAD1" PASS gpt-5 '{"ship":["claude-opus-5-5"]}' >/dev/null || fail "record narrow PASS"
    rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
    expect_code 1 "$rc" "a PASS omitting a recorded FAIL author must not clear it ($name): $out"
    # shellcheck disable=SC2016 # jq, not the shell, expands $group.
    "$JQ_BIN" -e --arg group "$group" '.error.message | contains("verdict is FAIL") and contains("group " + $group + ", family ") and contains("unknown")' \
      <<<"$out" >/dev/null || fail "recorded FAIL author must stay owed in $group: $out"
    for out in gpt-5 gemini-3; do
      # shellcheck disable=SC2016 # jq, not the shell, expands $group.
      record_review "$case_dir" "$HEAD1" PASS "$out" \
        "$(printf '%s' "$authors" | "$JQ_BIN" -c --arg group "$group" '{ship: ["claude-opus-5-5"]} + {($group): [.[][]]}')" >/dev/null \
        || fail "record full PASS"
    done
    rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
    expect_code 0 "$rc" "two reader families reading every recorded author must clear the FAIL ($name): $out"
  done
  pass "fm-review-record: a FAIL keeps every author it recorded owed"
}

test_fail_placeholder_author_never_moves_to_a_provider_group() {
  local case_dir out rc spec name authors covered owed reads reader
  for spec in 'named|{"ship":["claude-opus-5-5"],"no-mistakes:unknown":["unknown"]}|["no-mistakes:unknown"]|no-mistakes:unknown' \
    'covered|{"ship":["claude-opus-5-5"],"no-mistakes:unknown":["unknown"]}|["all"]|no-mistakes:unknown' \
    'all|{"all":["claude-opus-5-5","unknown"]}|["all"]|declared:all'; do
    IFS='|' read -r name authors covered owed <<<"$spec"
    case_dir=$(make_case "placeholder-$name" claude-opus-5-5)
    make_pipeline_db "$case_dir/nm" "$case_dir/wt" '|zai'
    record_review "$case_dir" "$HEAD1" FAIL gpt-5 "$authors" --covered-groups "$covered" >/dev/null \
      || fail "record $name placeholder FAIL"
    # shellcheck disable=SC2016 # jq, not the shell, expands $owed.
    reads=$("$JQ_BIN" -cn --arg owed "$owed" \
      '{ship: ["claude-opus-5-5"], "no-mistakes:zhipu": ["unknown"]} + {($owed): ["unknown"]}')
    for reader in gpt-5 gemini-3; do
      record_review "$case_dir" "$HEAD1" PASS "$reader" "$reads" >/dev/null || fail "record $reader PASS"
      rc=0; out=$(NM_HOME="$case_dir/nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
        --task task-x1 --base "$BASE" --review-only --json) || rc=$?
      if [ "$reader" = gpt-5 ]; then
        expect_code 1 "$rc" "one reader must not clear a placeholder FAIL author ($name): $out"
        # shellcheck disable=SC2016 # jq, not the shell, expands $owed.
        "$JQ_BIN" -e --arg owed "$owed" '.error.message | contains("verdict is FAIL") and contains("group " + $owed + ", family ")' \
          <<<"$out" >/dev/null || fail "placeholder FAIL author must stay owed in $owed: $out"
      else
        expect_code 0 "$rc" "two reader families must clear the placeholder FAIL ($name): $out"
      fi
    done
  done
  pass "fm-review-record: a FAIL's placeholder author is never satisfied by a provider-only group"
}

test_named_declaration_beside_all_covers_its_group() {
  local case_dir out rc
  case_dir=$(make_case mixed-all claude-opus-5-5)
  make_pipeline_db "$case_dir/nm" "$case_dir/wt" 'glm-5.4|'
  record_review "$case_dir" "$HEAD1" PASS gpt-5 \
    '{"all":["claude-opus-5-5","glm-5.4"],"ship":["claude-opus-5-5"]}' >/dev/null || fail "record mixed PASS"
  rc=0; out=$(NM_HOME="$case_dir/nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
    --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 0 "$rc" "a named declaration beside all must cover its group: $out"
  pass "fm-review-record: a named declaration beside all covers its own group"
}

test_fail_stays_on_its_group_while_the_alias_remains_there() {
  local case_dir out rc
  case_dir=$(make_case shared-alias claude-opus-5-5)
  make_pipeline_db "$case_dir/nm" "$case_dir/wt" 'mystery-12|openai' 'mystery-12|google'
  record_review "$case_dir" "$HEAD1" PASS gpt-5 \
    '{"ship":["claude-opus-5-5"],"no-mistakes:google":["mystery-12"]}' >/dev/null || fail "record google-group PASS"
  record_review "$case_dir" "$HEAD1" FAIL gemini-3 \
    '{"ship":["claude-opus-5-5"],"no-mistakes:openai":["mystery-12"]}' \
    --covered-groups '["no-mistakes:openai"]' >/dev/null || fail "record openai-group FAIL"
  record_review "$case_dir" "$HEAD1" PASS gemini-3 \
    '{"no-mistakes:openai":["mystery-12"]}' >/dev/null || fail "record openai-group PASS"
  rc=0; out=$(NM_HOME="$case_dir/nm" FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
    --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 0 "$rc" "clearing the named group must clear the FAIL: $out"
  pass "fm-review-record: a FAIL stays on the group it read while its model remains there"
}

fm_test_run_cases \
  test_reclassified_pipeline_group_fail_clears_under_current_name \
  test_unlocated_fail_author_gets_no_absent_author_relief \
  test_fail_stays_on_its_group_while_the_alias_remains_there \
  test_fail_keeps_every_recorded_author_owed \
  test_named_declaration_beside_all_covers_its_group \
  test_fail_placeholder_author_never_moves_to_a_provider_group \
  test_zhipu_glm_reader_covers_cross_family_and_blocks_self_review \
  test_zhipu_provider_resolution_in_pipeline_and_certified_runs \
  -- "$@"
