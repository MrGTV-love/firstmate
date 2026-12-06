#!/usr/bin/env bash
# bin/fm-ci-tested-tree.py against a fixture merge commit and a fake gh that
# serves the read-only Actions API.
#
# Invariant: record names an artifact only for a passed gate on the full route
# of a same-repository pull_request whose merge commit keeps main's ci.yml, and
# the name binds that merge tree and ci.yml blob. lookup returns a run only for
# a commit that keeps its parent's ci.yml, from an artifact named for the
# commit's tree and blob, whose run is this repository's own pull_request CI run
# and whose CI gate passed in the run's current attempt. The closest legitimate
# case, a squash landing of the tested merge tree, must still find the run.
# Authority: the U1 and U2 items of the CI reuse plan, and the helper's header.
# Boundary: the name record prints for the upload step, and what lookup prints
# from GitHub's answers.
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
"""Read-only Actions API answers kept as JSON files under $FAKE_GH_DIR."""
import json, os, re, sys
store = os.environ['FAKE_GH_DIR']
args = sys.argv[1:]
with open(os.path.join(store, 'calls.log'), 'a') as log:
    log.write(' '.join(args) + '\n')
endpoint = args[-1]
routes = (
    (r'repos/o/r/actions/artifacts\?name=([\w-]+)&per_page=100', 'artifacts', True),
    (r'repos/o/r/actions/runs/(\d+)', 'runs', False),
    (r'repos/o/r/actions/runs/(\d+)/attempts/(\d+)/jobs\?per_page=100', 'jobs', True),
)
for pattern, kind, paged in routes:
    match = re.fullmatch(pattern, endpoint)
    if match and args[0] == 'api' and (('--slurp' in args) == paged):
        path = os.path.join(store, kind, '-'.join(match.groups()) + '.json')
        if os.path.exists(path):
            body = json.load(open(path))
        elif kind == 'artifacts':  # GitHub answers an unknown name with an empty list.
            body = {'total_count': 0, 'artifacts': []}
        else:
            sys.exit(1)
        print(json.dumps([body] if paged else body))
        sys.exit(0)
sys.exit(f'fake gh: unexpected call {args}')
PY
chmod +x "$FAKEBIN/gh"

git_fx() { git -C "$TMP_ROOT/repo" "$@"; }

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
pr_merge() {  # <branch> <path> <content>: prints the --no-ff merge of the PR into main
  git_fx checkout -qb "$1" "$BASE"
  printf '%s\n' "$3" >"$TMP_ROOT/repo/$2"
  git_fx commit -qam "$1"
  git_fx checkout -q --detach "$MAIN"
  git_fx merge -q --no-ff -m "merge $1" "$1"
  git_fx rev-parse HEAD
}
PR_MERGE=$(pr_merge app-pr app two)
WF_MERGE=$(pr_merge workflow-pr .github/workflows/ci.yml 'name: CI changed')
MERGE_TREE=$(git_fx rev-parse "$PR_MERGE^{tree}")
[ "$MERGE_TREE" != "$(git_fx rev-parse "$PR_MERGE^2^{tree}")" ] || fail "fixture: the merge tree must differ from the head tree"
RECORD_NAME="fm-ci-tested-tree-$MERGE_TREE-wf-$WORKFLOW_BLOB"
# A squash landing of app-pr has the tested tree; one byte more does not, and
# a landing of workflow-pr changes ci.yml.
LANDED=$(git_fx commit-tree "$MERGE_TREE" -p "$MAIN" -m 'squash app-pr')
LANDED_WF=$(git_fx commit-tree "$(git_fx rev-parse "$WF_MERGE^{tree}")" -p "$MAIN" -m 'squash workflow-pr')
git_fx checkout -q --detach "$PR_MERGE"
printf 'two!\n' >"$TMP_ROOT/repo/app"
LANDED_OFF_BY_ONE=$(git_fx commit-tree "$(git_fx add app && git_fx write-tree)" -p "$MAIN" -m 'squash app-pr, edited')
git_fx checkout -q -f --detach "$PR_MERGE"

record() {  # <merge commit> [flag value]...: the CI defaults, overridden by later flags
  local merge=$1
  shift
  rm -f "$TMP_ROOT/record.out"
  (cd "$TMP_ROOT/repo" && git checkout -q --detach "$merge" && python3 "$HELPER" record --repo "$REPO" \
    --event pull_request --head-repo "$REPO" --gate success --run-full true --out "$TMP_ROOT/record.out" "$@")
}
lookup() {  # <commit>
  (cd "$TMP_ROOT/repo" && python3 "$HELPER" lookup --repo "$REPO" --commit "$1")
}
# github_run <run id> <artifact name> [head repo id] [path] [current attempt] [gate conclusion]
github_run() {
  local id=$1 name=$2 head_id=${3:-1} path=${4:-.github/workflows/ci.yml} attempt=${5:-1} gate=${6:-success}
  local head_name=o/r
  [ "$head_id" = 1 ] || head_name=fork/r
  rm -rf "$FAKE_GH_DIR"
  mkdir -p "$FAKE_GH_DIR/artifacts" "$FAKE_GH_DIR/runs" "$FAKE_GH_DIR/jobs"
  printf '{"total_count":1,"artifacts":[{"name":"%s","expired":false,"workflow_run":{"id":%s,"repository_id":1,"head_repository_id":%s}}]}' \
    "$name" "$id" "$head_id" >"$FAKE_GH_DIR/artifacts/$name.json"
  printf '{"id":%s,"path":"%s","event":"pull_request","run_attempt":%s,"repository":{"full_name":"o/r"},"head_repository":{"full_name":"%s"}}' \
    "$id" "$path" "$attempt" "$head_name" >"$FAKE_GH_DIR/runs/$id.json"
  printf '{"total_count":2,"jobs":[{"name":"Plan PR gate","run_attempt":%s,"conclusion":"success"},{"name":"CI gate","run_attempt":%s,"conclusion":"%s"}]}' \
    "$attempt" "$attempt" "$gate" >"$FAKE_GH_DIR/jobs/$id-$attempt.json"
  # An earlier attempt whose gate passed must not stand in for the current one.
  [ "$attempt" = 1 ] || printf '{"total_count":1,"jobs":[{"name":"CI gate","run_attempt":1,"conclusion":"success"}]}' \
    >"$FAKE_GH_DIR/jobs/$id-1.json"
}

test_green_full_route_run_names_its_merge_tree() {
  local out
  out=$(record "$PR_MERGE") || fail "record exited $?: $out"
  [ "$out" = "name=$RECORD_NAME" ] || fail "record printed '$out', expected name=$RECORD_NAME"
  [ "$(cat "$TMP_ROOT/record.out")" = "tree=$MERGE_TREE workflow=$WORKFLOW_BLOB base=$MAIN" ] \
    || fail "the record file is wrong: $(cat "$TMP_ROOT/record.out")"
  github_run 4242 "${out#name=}"
  [ "$(lookup "$LANDED")" = 4242 ] || fail "lookup did not return the run for a landing of the tested tree"
  pass "a green full-route same-repository run names its merge tree, and a landing of that tree finds the run"
}

assert_no_record() {  # <label> <merge commit> [flag value]...
  local label=$1 out
  shift
  out=$(record "$@" 2>"$TMP_ROOT/record.err") || fail "$label: record exited $?"
  [ -z "$out" ] || fail "$label: record printed $out"
  [ ! -e "$TMP_ROOT/record.out" ] || fail "$label: record wrote a file"
  grep -q '^no tested-tree record: ' "$TMP_ROOT/record.err" || fail "$label: record gave no reason"
  pass "$label names no record"
}
test_red_gate_names_no_record() { assert_no_record "a gate that did not pass" "$PR_MERGE" --gate cancelled; }
test_changed_route_names_no_record() { assert_no_record "a changed-file route" "$PR_MERGE" --run-full false; }
test_fork_names_no_record() { assert_no_record "a fork pull request" "$PR_MERGE" --head-repo fork/r; }
test_push_event_names_no_record() { assert_no_record "a push event" "$PR_MERGE" --event push; }
test_changed_workflow_names_no_record() { assert_no_record "a pull request that changes ci.yml" "$WF_MERGE"; }

assert_lookup_refuses() {  # <label> <commit>
  ! lookup "$2" >/dev/null 2>"$TMP_ROOT/lookup.err" || fail "lookup accepted $1"
  pass "lookup refuses $1"
}
test_lookup_refuses_a_fork_run() {
  github_run 4243 "$RECORD_NAME" 2
  assert_lookup_refuses "a fork run" "$LANDED"
}
test_lookup_refuses_a_cancelled_gate() {
  github_run 4244 "$RECORD_NAME" 1 .github/workflows/ci.yml 1 cancelled
  assert_lookup_refuses "a run whose CI gate was cancelled" "$LANDED"
}
test_lookup_reads_the_current_attempt() {
  github_run 4245 "$RECORD_NAME" 1 .github/workflows/ci.yml 2 failure
  assert_lookup_refuses "a run whose current attempt's CI gate failed" "$LANDED"
}
test_lookup_refuses_another_workflow() {
  github_run 4246 "$RECORD_NAME" 1 .github/workflows/other.yml
  assert_lookup_refuses "a run of another workflow" "$LANDED"
}
test_lookup_refuses_a_ci_yml_change() {
  github_run 4247 "fm-ci-tested-tree-$(git_fx rev-parse "$LANDED_WF^{tree}")-wf-$(git_fx rev-parse "$LANDED_WF:.github/workflows/ci.yml")"
  assert_lookup_refuses "a landing that changes ci.yml" "$LANDED_WF"
}
test_lookup_refuses_another_tree() {
  github_run 4248 "$RECORD_NAME"
  assert_lookup_refuses "a tree one byte off" "$LANDED_OFF_BY_ONE"
}

fm_test_run_cases \
  test_green_full_route_run_names_its_merge_tree \
  test_red_gate_names_no_record \
  test_changed_route_names_no_record \
  test_fork_names_no_record \
  test_push_event_names_no_record \
  test_changed_workflow_names_no_record \
  test_lookup_refuses_a_fork_run \
  test_lookup_refuses_a_cancelled_gate \
  test_lookup_reads_the_current_attempt \
  test_lookup_refuses_another_workflow \
  test_lookup_refuses_a_ci_yml_change \
  test_lookup_refuses_another_tree \
  -- "$@"
