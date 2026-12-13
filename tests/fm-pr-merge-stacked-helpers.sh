# shellcheck shell=bash
# Shared helpers for the stacked-PR restack, GraphQL pagination, custody,
# and crash/teardown recovery test suites (tests/fm-pr-merge-stacked*.test.sh).
#
# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

pty_pr_merge() {
  local saved=$PR_MERGE wrapper="$TMP_ROOT/.pty-pr-merge-main.py" rc=0
  if [ ! -x "$wrapper" ]; then
    cat > "$wrapper" <<'PY'
#!/usr/bin/env python3
import os, pty, subprocess, sys
master, slave = pty.openpty()
try:
    proc = subprocess.Popen([os.environ["FM_PTY_REAL_PR_MERGE"], *sys.argv[1:]], stdin=slave)
    os.close(slave); slave = -1; rc = proc.wait()
finally:
    if slave >= 0: os.close(slave)
    os.close(master)
raise SystemExit(rc)
PY
    chmod +x "$wrapper"
  fi
  PR_MERGE="$wrapper"
  FM_PTY_REAL_PR_MERGE="$saved" run_pr_merge "$@" || rc=$?
  PR_MERGE=$saved
  return "$rc"
}

# Write a PR JSON descriptor in $case_dir/prs/<num>.json.
# Args: <case_dir> <num> <url> <state> <head_ref> <head_oid> <base_ref> <base_oid> <cross_repo> <head_owner> <head_repo> [<base_repo>] [<created_seq>]
stack_write_pr_json() {
  local case_dir=$1 num=$2 url=$3 state=$4 href=$5 hoid=$6 bref=$7 boid=$8
  local cross=$9 howner=${10} hrepo=${11} brepo=${12:-example/repo} seq=${13:-$num}
  mkdir -p "$case_dir/prs"
  # shellcheck disable=SC2016 # jq variables are intentional single-quoted syntax.
  "$JQ_BIN" -n \
    --arg id "PR_$num" \
    --argjson number "$num" \
    --arg url "$url" \
    --arg state "$state" \
    --arg href "$href" \
    --arg hoid "$hoid" \
    --arg bref "$bref" \
    --arg boid "$boid" \
    --argjson cross "$cross" \
    --arg howner "$howner" \
    --arg hrepo "$hrepo" \
    --arg brepo "$brepo" \
    --argjson seq "$seq" \
    '{
      id: $id,
      number: $number,
      url: $url,
      state: $state,
      isDraft: false,
      mergeable: "MERGEABLE",
      mergeStateStatus: "CLEAN",
      headRefName: $href,
      headRefOid: $hoid,
      baseRefName: $bref,
      baseRefOid: $boid,
      isCrossRepository: $cross,
      headRepositoryOwner: {login: $howner},
      headRepository: {name: $hrepo},
      baseRepository: $brepo,
      createdSeq: $seq,
      mergedAt: (if $state == "MERGED" then "2026-12-12T00:00:00Z" else null end),
      mergeCommit: null,
      isInMergeQueue: false,
      body: "",
      statusCheckRollup: [{__typename:"CheckRun",name:"ci",status:"COMPLETED",conclusion:"SUCCESS"}]
    }' > "$case_dir/prs/$num.json"
  if [ -d "$case_dir/origin.git" ] && [ -n "$hoid" ] \
    && git -C "$case_dir/origin.git" cat-file -e "$hoid^{commit}" 2>/dev/null; then
    git -C "$case_dir/origin.git" update-ref "refs/pull/$num/head" "$hoid"
  fi
}

# Install GraphQL-capable stacked PR gh mock in $case_dir/fakebin/gh.
# Uses FM_TEST_STACK_PRS_DIR, FM_TEST_ORIGIN_GIT, FM_TEST_GH_LOG, FM_TEST_GH_RULES,
# FM_TEST_GH_BRANCH, FM_TEST_GH_REQUIRED_RULES, and optional hooks:
#   FM_TEST_STACK_GQL_HOOK, FM_TEST_STACK_VIEW_HOOK, FM_TEST_STACK_EDIT_HOOK, FM_TEST_STACK_MERGE_HOOK
#   FM_TEST_STACK_GQL_FAIL, FM_TEST_STACK_GQL_PAGE2_ERROR, FM_TEST_STACK_GQL_TOTAL_SHIFT
stack_install_gh_mock() {
  local case_dir=$1
  mkdir -p "$case_dir/prs"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
set -u
JQ_EXE=${FM_TEST_JQ:-jq}
PRS_DIR=${FM_TEST_STACK_PRS_DIR:?}
ORIGIN_GIT=${FM_TEST_ORIGIN_GIT:-}
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"

pr_file_for_ref() {
  local ref=$1 num
  num=${ref##*/}
  if [ -f "$PRS_DIR/$num.json" ]; then
    printf '%s\n' "$PRS_DIR/$num.json"
    return 0
  fi
  return 1
}

case "${1:-} ${2:-}" in
  "pr view")
    shift 2
    target=${1:-}
    shift || true
    if [ -n "${FM_TEST_STACK_VIEW_HOOK:-}" ] && [ -x "${FM_TEST_STACK_VIEW_HOOK}" ]; then
      "$FM_TEST_STACK_VIEW_HOOK" "$target" "$@" || exit $?
    fi
    jq_expr=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -q|--jq) jq_expr=${2:-}; shift 2 ;;
        --jq=*) jq_expr=${1#--jq=}; shift ;;
        *) shift ;;
      esac
    done
    pr_json=$(pr_file_for_ref "$target") || pr_json=${FM_TEST_GH_VIEW_JSON:-}
    [ -n "$pr_json" ] && [ -f "$pr_json" ] || { echo "pr not found: $target" >&2; exit 1; }
    if [ -n "$jq_expr" ]; then
      "$JQ_EXE" -r "$jq_expr" "$pr_json"
    else
      cat "$pr_json"
    fi
    exit $?
    ;;
  "pr edit")
    shift 2
    target=${1:-}
    shift || true
    if [ -n "${FM_TEST_STACK_EDIT_HOOK:-}" ] && [ -x "${FM_TEST_STACK_EDIT_HOOK}" ]; then
      "$FM_TEST_STACK_EDIT_HOOK" "$target" "$@" || exit $?
    fi
    new_base=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --base) new_base=${2:-}; shift 2 ;;
        --base=*) new_base=${1#--base=}; shift ;;
        *) shift ;;
      esac
    done
    pr_json=$(pr_file_for_ref "$target") || exit 1
    if [ -n "$new_base" ]; then
      tmp_p="$pr_json.tmp.$$"
      "$JQ_EXE" -c --arg b "$new_base" '.baseRefName = $b' "$pr_json" > "$tmp_p" && mv "$tmp_p" "$pr_json"
    fi
    exit 0
    ;;
  "pr merge")
    shift 2
    target=${1:-}
    shift || true
    if [ -n "${FM_TEST_STACK_MERGE_HOOK:-}" ] && [ -x "${FM_TEST_STACK_MERGE_HOOK}" ]; then
      "$FM_TEST_STACK_MERGE_HOOK" "$target" "$@" || exit $?
    fi
    case " $* " in
      *" --disable-auto "*) exit 0 ;;
    esac
    method=merge
    auto_req=false
    for arg in "$@"; do
      case "$arg" in
        --squash) method=squash ;;
        --rebase) method=rebase ;;
        --merge) method=merge ;;
        --auto) auto_req=true ;;
      esac
    done
    pr_json=$(pr_file_for_ref "$target") || exit 1
    href=$("$JQ_EXE" -r '.headRefName' "$pr_json")
    bref=$("$JQ_EXE" -r '.baseRefName' "$pr_json")
    has_queue=false
    if [ "$auto_req" = true ] && [ -n "${FM_TEST_GH_RULES:-}" ] && grep -q 'merge_method=' "$FM_TEST_GH_RULES" 2>/dev/null; then
      has_queue=true
    fi
    if [ "$has_queue" = true ]; then
      tmp_p="$pr_json.tmp.$$"
      "$JQ_EXE" -c '.isInMergeQueue = true' "$pr_json" > "$tmp_p" && mv "$tmp_p" "$pr_json"
      printf 'state=OPEN\nmerged=false\nqueued=true\nbase=%s\n' "$bref" > "$FM_TEST_GH_OUTCOME"
      printf 'queued:\n  number: %s\n' "${target##*/}"
      exit 0
    fi
    if [ -n "$ORIGIN_GIT" ] && [ -d "$ORIGIN_GIT" ]; then
      mtmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-gh-merge.XXXXXX")
      git clone -q -b "$bref" "$ORIGIN_GIT" "$mtmp/repo"
      git -C "$mtmp/repo" config user.name "GitHub Merge"
      git -C "$mtmp/repo" config user.email "merge@example.invalid"
      case "$method" in
        squash)
          git -C "$mtmp/repo" merge --squash -q "origin/$href"
          git -C "$mtmp/repo" commit -qm "Squash PR #${target##*/}"
          ;;
        rebase)
          git -C "$mtmp/repo" rebase -q "origin/$bref" "origin/$href"
          git -C "$mtmp/repo" checkout -q -B "$bref"
          ;;
        *)
          git -C "$mtmp/repo" merge --no-ff -q -m "Merge PR #${target##*/}" "origin/$href"
          ;;
      esac
      new_base_sha=$(git -C "$mtmp/repo" rev-parse HEAD)
      git -C "$mtmp/repo" push -q origin "$bref"
      git -C "$mtmp/repo" push -q origin --delete "$href" >/dev/null 2>&1 || true
      rm -rf "$mtmp"
      tmp_p="$pr_json.tmp.$$"
      "$JQ_EXE" -c --arg mc "$new_base_sha" \
        '.state = "MERGED" | .mergedAt = "2026-12-12T00:00:00Z" | .mergeCommit = {oid: $mc}' \
        "$pr_json" > "$tmp_p" && mv "$tmp_p" "$pr_json"
    fi
    printf 'state=MERGED\nmerged=true\nqueued=false\nbase=%s\n' "$bref" > "$FM_TEST_GH_OUTCOME"
    printf 'merged:\n  number: %s\n  status: ok\n' "${target##*/}"
    exit 0
    ;;
  "api graphql")
    shift 2
    if printf '%s' "$*" | grep -q 'pullRequests(states:'; then
      if [ -n "${FM_TEST_STACK_GQL_HOOK:-}" ] && [ -x "${FM_TEST_STACK_GQL_HOOK}" ]; then
        "$FM_TEST_STACK_GQL_HOOK" "$@" || exit $?
      fi
      if [ -f "${FM_TEST_STACK_GQL_FAIL:-/nonexistent}" ]; then
        echo "HTTP 502: GraphQL pullRequests failed" >&2
        exit 1
      fi
      owner='' repo='' base='' end_cursor='' jq_expr=''
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -F|-f)
            kv=${2:-}
            case "$kv" in
              owner=*) owner=${kv#owner=} ;;
              repo=*) repo=${kv#repo=} ;;
              base=*) base=${kv#base=} ;;
              endCursor=*) end_cursor=${kv#endCursor=} ;;
            esac
            shift 2 ;;
          --jq|-q) jq_expr=${2:-}; shift 2 ;;
          *) shift ;;
        esac
      done
      python3 - "$PRS_DIR" "$owner/$repo" "$base" "$end_cursor" \
        "${FM_TEST_GQL_PAGE_SIZE:-100}" "${FM_TEST_STACK_GQL_PAGE2_ERROR:-}" \
        "${FM_TEST_STACK_GQL_TOTAL_SHIFT:-}" <<'PY'
import glob, json, os, sys
prs_dir, target_repo, base_ref, end_cursor, page_size_s, p2_err_f, shift_f = sys.argv[1:8]
page_size = int(page_size_s)
nodes = []
for p in sorted(glob.glob(os.path.join(prs_dir, "*.json"))):
    with open(p, encoding="utf-8") as fh:
        d = json.load(fh)
    if d.get("state") == "OPEN" and d.get("baseRefName") == base_ref and d.get("baseRepository", "example/repo").lower() == target_repo.lower():
        nodes.append(d)
nodes.sort(key=lambda x: (x.get("createdSeq", x.get("number", 0)), x.get("number", 0)))
total = len(nodes)
p2_err = bool(p2_err_f and os.path.exists(p2_err_f))
shift = bool(shift_f and os.path.exists(shift_f))

def emit_page(chunk, tot, has_next, cursor):
    payload = {
        "data": {
            "repository": {
                "pullRequests": {
                    "totalCount": tot,
                    "pageInfo": {"hasNextPage": has_next, "endCursor": cursor},
                    "nodes": [
                        {
                            "id": n["id"],
                            "number": n["number"],
                            "url": n["url"],
                            "headRefName": n["headRefName"],
                            "headRefOid": n["headRefOid"],
                            "baseRefName": n["baseRefName"],
                            "isCrossRepository": n["isCrossRepository"],
                            "headRepositoryOwner": n["headRepositoryOwner"],
                            "headRepository": n["headRepository"],
                        }
                        for n in chunk
                    ],
                }
            }
        }
    }
    print(json.dumps(payload))

if total == 0:
    emit_page([], 0, False, None)
    sys.exit(0)

pages = [nodes[i:i + page_size] for i in range(0, total, page_size)]
start_idx = 0
if end_cursor and end_cursor.startswith("cursor-"):
    start_idx = int(end_cursor.split("-", 1)[1])
for idx in range(start_idx, len(pages)):
    if idx > 0 and p2_err:
        sys.stderr.write("HTTP 502: GraphQL page 2 error\n")
        sys.exit(1)
    tot = total - 1 if (idx > 0 and shift) else total
    has_next = idx + 1 < len(pages)
    cursor = f"cursor-{idx + 1}" if has_next else None
    emit_page(pages[idx], tot, has_next, cursor)
    if end_cursor:
        break
PY
      exit $?
    fi
    if printf '%s' "$*" | grep -q 'contexts(first:'; then
      head=''
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -F|-f)
            case "${2:-}" in head=*) head=${2#head=} ;; esac
            shift 2 ;;
          *) shift ;;
        esac
      done
      [ -n "$head" ] || head=$(cat "$FM_TEST_GH_HEAD" 2>/dev/null || echo "")
      printf '{"data":{"repository":{"object":{"oid":"%s","statusCheckRollup":{"contexts":{"totalCount":1,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"CheckRun","id":"ci-1","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-12T00:00:00Z"}]}}}}}}\n' "$head"
      exit 0
    fi
    if printf '%s' "$*" | grep -q 'pullRequest(number:'; then
      if [ -f "${FM_TEST_GH_GRAPHQL_FAIL:-/nonexistent}" ]; then
        echo 'error: could not reach the GitHub API' >&2
        exit 1
      fi
      num='' jq_expr=''
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -F|-f)
            case "${2:-}" in number=*) num=${2#number=} ;; esac
            shift 2 ;;
          --jq|-q) jq_expr=${2:-}; shift 2 ;;
          *) shift ;;
        esac
      done
      if [ -n "$num" ] && [ -f "$PRS_DIR/$num.json" ] && [ -n "$jq_expr" ]; then
        "$JQ_EXE" -r '{data:{repository:{pullRequest:{state:.state,merged:(.state=="MERGED"),isInMergeQueue:(.isInMergeQueue//false),baseRefName:.baseRefName}}}} | ('"$jq_expr"')' "$PRS_DIR/$num.json"
        exit $?
      fi
      cat "$FM_TEST_GH_OUTCOME"
      exit 0
    fi
    if printf '%s' "$*" | grep -q 'autoMergeRequest'; then
      echo disarmed
      exit 0
    fi
    cat "$FM_TEST_GH_OUTCOME"
    exit 0
    ;;
  "api "*)
    case " $* " in
      *" repos/"*"/rules/branches/"*merge_queue*)
        if [ -f "${FM_TEST_GH_RULES:-}" ]; then cat "$FM_TEST_GH_RULES"; fi
        exit 0
        ;;
      *" repos/"*"/rules/branches/"*)
        cat "${FM_TEST_GH_REQUIRED_RULES:-}"
        exit 0
        ;;
      *" repos/"*"/branches/"*)
        cat "${FM_TEST_GH_BRANCH:-}"
        exit 0
        ;;
    esac
    cat "${FM_TEST_GH_RULES:-/dev/null}"
    exit 0
    ;;
esac
echo "unexpected gh call: $*" >&2
exit 1
SH
  chmod +x "$case_dir/fakebin/gh"
}

# Initialize a bare origin, seed checkout, project checkout, and task worktree for stacked tests.
stack_init_repo() {
  local case_dir=$1 origin="$1/origin.git" seed="$1/seed" proj="$1/project" wt="$1/wt"
  rm -rf "$wt" "$proj" "$origin" "$seed"
  git init -q --bare -b main "$origin"
  git init -q -b main "$seed"
  git -C "$seed" config user.name "Firstmate Tests"
  git -C "$seed" config user.email "tests@example.invalid"
  printf 'line1\nline2\nline3\nline4\n' > "$seed/shared.txt"
  printf 'base-conflict\n' > "$seed/conflict.txt"
  git -C "$seed" add shared.txt conflict.txt
  git -C "$seed" commit -qm "base main"
  git -C "$seed" remote add origin "$origin"
  git -C "$seed" push -q -u origin main
  git clone -q -b main "$origin" "$proj"
  git -C "$proj" config user.name "Firstmate Tests"
  git -C "$proj" config user.email "tests@example.invalid"
}

stack_run_merge() {
  local case_dir=$1
  shift
  if [ -d "$case_dir/origin.git" ]; then
    [ ! -d "$case_dir/project/.git" ] || git -C "$case_dir/project" fetch -q "$case_dir/origin.git" '+refs/heads/*:refs/remotes/origin/*' 2>/dev/null || true
    [ ! -d "$case_dir/wt/.git" ] || git -C "$case_dir/wt" fetch -q "$case_dir/origin.git" '+refs/heads/*:refs/remotes/origin/*' 2>/dev/null || true
  fi
  FM_TEST_JQ="$JQ_BIN" \
  FM_TEST_STACK_PRS_DIR="$case_dir/prs" \
  FM_TEST_ORIGIN_GIT="$case_dir/origin.git" \
  FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    run_pr_merge "$case_dir" "$@"
}

stack_run_pty_merge() {
  local case_dir=$1
  shift
  FM_TEST_JQ="$JQ_BIN" \
  FM_TEST_STACK_PRS_DIR="$case_dir/prs" \
  FM_TEST_ORIGIN_GIT="$case_dir/origin.git" \
  FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    pty_pr_merge "$case_dir" "$@"
}
