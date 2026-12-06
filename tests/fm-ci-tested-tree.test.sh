#!/usr/bin/env bash
# bin/fm-ci-tested-tree.py against a fake gh and a fixture merge commit.
#
# Invariant: a ci/tested-tree record exists only for a green gate on the full
# route of a same-repository pull_request whose merge commit keeps main's
# ci.yml, and it names the tree that merge commit holds; lookup returns its run
# only for a commit with that same tree and ci.yml blob, and only from a status
# github-actions posted. The closest legitimate case, a squash landing whose
# tree equals the tested merge tree, must still find the run.
# Authority: the U1 and U2 items of the CI reuse plan, and the helper's header.
# Boundary: the status GitHub receives (the fake gh's POST) and what lookup
# prints from GitHub's answers.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-ci-tested-tree)
trap fm_test_cleanup EXIT

HELPER="$ROOT/bin/fm-ci-tested-tree.py"
REPO=o/r
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
export FAKE_GH_DIR="$TMP_ROOT/gh" PATH="$FAKEBIN:$PATH" PYTHONDONTWRITEBYTECODE=1
cat >"$FAKEBIN/gh" <<'PY'
#!/usr/bin/env python3
"""A GitHub of statuses and commit-to-pull links kept under $FAKE_GH_DIR."""
import json, os, re, sys
store = os.environ['FAKE_GH_DIR']
args = sys.argv[1:]
with open(os.path.join(store, 'calls.log'), 'a') as log:
    log.write(' '.join(args) + '\n')
def load(kind, sha):
    path = os.path.join(store, kind, sha + '.json')
    return json.load(open(path)) if os.path.exists(path) else []
endpoint = next(a for a in args if a.startswith('repos/'))
post = re.fullmatch(r'repos/o/r/statuses/([0-9a-f]{40})', endpoint)
read = re.fullmatch(r'repos/o/r/commits/([0-9a-f]{40})/(statuses|pulls)\?per_page=100', endpoint)
if post and args[args.index('--method') + 1] == 'POST':
    if os.path.exists(os.path.join(store, 'fail-post')):
        sys.exit(1)
    status = dict(a.split('=', 1) for a in args[args.index(endpoint) + 1:] if a != '-f')
    status['creator'] = {'login': os.environ.get('FAKE_GH_LOGIN', 'github-actions[bot]')}
    rows = [status] + load('statuses', post.group(1))
    json.dump(rows, open(os.path.join(store, 'statuses', post.group(1) + '.json'), 'w'))
elif read and '--paginate' in args and '--slurp' in args:
    print(json.dumps([load(read.group(2), read.group(1))]))
else:
    sys.exit(f'fake gh: unexpected call {args}')
PY
chmod +x "$FAKEBIN/gh"

git_fx() { git -C "$TMP_ROOT/repo" "$@"; }
reset_github() { rm -rf "$FAKE_GH_DIR"; mkdir -p "$FAKE_GH_DIR/statuses" "$FAKE_GH_DIR/pulls"; }

# main holds ci.yml and app, then moves on after both PRs branch, so a merge
# tree differs from its PR head's tree. One PR changes app, another ci.yml.
git init -q -b main "$TMP_ROOT/repo"
git_fx config user.name fixture
git_fx config user.email fixture@example.invalid
mkdir -p "$TMP_ROOT/repo/.github/workflows"
printf 'name: CI\n' >"$TMP_ROOT/repo/.github/workflows/ci.yml"
printf 'one\n' >"$TMP_ROOT/repo/app"
git_fx add -A && git_fx commit -qm base
BASE=$(git_fx rev-parse HEAD)
printf 'later\n' >"$TMP_ROOT/repo/other"
git_fx add other && git_fx commit -qm 'main moves on'
MAIN=$(git_fx rev-parse HEAD)
WORKFLOW_BLOB=$(printf 'name: CI\n' | git hash-object --stdin)
pr_merge() {  # <branch> <path> <content>: prints the head and its --no-ff merge into main
  git_fx checkout -qb "$1" "$BASE"
  printf '%s\n' "$3" >"$TMP_ROOT/repo/$2"
  git_fx commit -qam "$1"
  git_fx rev-parse HEAD
  git_fx checkout -q --detach "$MAIN"
  git_fx merge -q --no-ff -m "merge $1" "$1"
  git_fx rev-parse HEAD
}
{ read -r PR_HEAD; read -r PR_MERGE; } < <(pr_merge app-pr app two)
{ read -r WF_HEAD; read -r WF_MERGE; } < <(pr_merge workflow-pr .github/workflows/ci.yml 'name: CI changed')
MERGE_TREE=$(git_fx rev-parse "$PR_MERGE^{tree}")
[ "$MERGE_TREE" != "$(git_fx rev-parse "$PR_HEAD^{tree}")" ] || fail "fixture: the merge tree must differ from the head tree"
# A squash landing of app-pr has the tested tree; one byte more does not.
LANDED=$(git_fx commit-tree "$MERGE_TREE" -p "$MAIN" -m 'squash app-pr')
git_fx checkout -q --detach "$PR_MERGE"
printf 'two!\n' >"$TMP_ROOT/repo/app"
LANDED_OFF_BY_ONE=$(git_fx commit-tree "$(git_fx add app && git_fx write-tree)" -p "$MAIN" -m 'squash app-pr, edited')
git_fx checkout -q -f --detach "$PR_MERGE"

record() {  # <merge commit> [flag value]...: the CI defaults, overridden by later flags
  local merge=$1
  shift
  (cd "$TMP_ROOT/repo" && git checkout -q --detach "$merge" && python3 "$HELPER" record --repo "$REPO" \
    --event pull_request --head-repo "$REPO" --head-sha "$PR_HEAD" --run-id 4242 --gate success --run-full true "$@")
}
lookup() {  # <landed commit>, linked to app-pr: prints the source run
  printf '[{"number": 7, "head": {"sha": "%s"}}]' "$PR_HEAD" >"$FAKE_GH_DIR/pulls/$1.json"
  (cd "$TMP_ROOT/repo" && python3 "$HELPER" lookup --repo "$REPO" --commit "$1")
}
assert_no_record() {  # <label> <merge commit> [flag value]...
  local label=$1 out
  shift
  reset_github
  out=$(record "$@") || fail "$label: record exited $?"
  case "$out" in "no tested-tree record: "*) ;; *) fail "$label: expected a refusal, got: $out" ;; esac
  ! grep -q -- '--method POST' "$FAKE_GH_DIR/calls.log" 2>/dev/null || fail "$label: a status was written"
  ! lookup "$LANDED" >/dev/null 2>&1 || fail "$label: lookup found a record"
  pass "$label writes no record"
}

test_green_full_route_run_records_its_merge_tree() {
  local out
  reset_github
  out=$(record "$PR_MERGE") || fail "record exited $?: $out"
  python3 - "$FAKE_GH_DIR/statuses/$PR_HEAD.json" "$MERGE_TREE" "$WORKFLOW_BLOB" <<'PY' || fail "the posted status is wrong"
import json, sys
rows, tree, blob = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3]
assert len(rows) == 1, rows
assert {k: rows[0][k] for k in ('context', 'state', 'description', 'target_url')} == {
    'context': 'ci/tested-tree', 'state': 'success',
    'description': f'tree={tree} workflow={blob} route=full run=4242',
    'target_url': 'https://github.com/o/r/actions/runs/4242'}, rows[0]
PY
  [ "$(lookup "$LANDED")" = 4242 ] || fail "lookup did not return the run for a landing of the tested tree"
  pass "a green full-route same-repository run records its merge tree, and a landing of that tree finds the run"
}

test_red_gate_writes_no_record() { assert_no_record "a red gate" "$PR_MERGE" --gate failure; }
test_changed_route_writes_no_record() { assert_no_record "a changed-file route" "$PR_MERGE" --run-full false; }
test_fork_writes_no_record() { assert_no_record "a fork pull request" "$PR_MERGE" --head-repo fork/r; }
test_push_event_writes_no_record() { assert_no_record "a push event" "$PR_MERGE" --event push; }
test_changed_workflow_writes_no_record() {
  assert_no_record "a pull request that changes ci.yml" "$WF_MERGE" --head-sha "$WF_HEAD"
}

test_lookup_refuses_other_trees_and_writers() {
  reset_github
  record "$PR_MERGE" >/dev/null || fail "record failed"
  ! lookup "$LANDED_OFF_BY_ONE" >/dev/null 2>&1 || fail "lookup matched a tree one byte off"
  reset_github
  FAKE_GH_LOGIN=octocat record "$PR_MERGE" >/dev/null || fail "record failed"
  ! lookup "$LANDED" >/dev/null 2>&1 || fail "lookup trusted a status a person posted"
  pass "lookup refuses a tree one byte off and a status github-actions did not post"
}

test_failed_status_write_exits_nonzero() {
  local rc=0
  reset_github
  : >"$FAKE_GH_DIR/fail-post"
  record "$PR_MERGE" >/dev/null 2>"$TMP_ROOT/stderr" || rc=$?
  [ "$rc" -eq 1 ] || fail "a failed status write exited $rc, expected 1"
  grep -q 'ci/tested-tree status could not be written' "$TMP_ROOT/stderr" || fail "the write failure was not named"
  pass "a failed status write exits 1 and says so"
}

fm_test_run_cases \
  test_green_full_route_run_records_its_merge_tree \
  test_red_gate_writes_no_record \
  test_changed_route_writes_no_record \
  test_fork_writes_no_record \
  test_push_event_writes_no_record \
  test_changed_workflow_writes_no_record \
  test_lookup_refuses_other_trees_and_writers \
  test_failed_status_write_exits_nonzero \
  -- "$@"
