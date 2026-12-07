#!/usr/bin/env bash
# Run fast branch-fit checks, the repository's own fast CI guards, and then its
# local pre-push hooks against merge-base..HEAD before pushing or invoking
# no-mistakes, so oversized diffs, merges that conflict with current base, guard
# and coverage-partition failures, and push-time hook failures (complexity,
# scope-title, etc.) surface locally in minutes instead of parking a full
# pipeline run or failing a CI cycle.
#
# Usage:
#   fm-prepush-check.sh [--base <ref>] [--max-changed-lines <N> | --brief <path>] [-h|--help]
#
# Behavior:
#   - Checks the git worktree containing the current directory.
#   - Fails closed (exit 1) when no base ref or merge-base can be resolved.
#     Pass a freshly fetched base (the brief-rendered preflight fetches it into
#     FETCH_HEAD); a stale base makes both branch-fit checks judge stale history.
#   - Exits 0 when HEAD equals merge-base.
#   - Size: counts changed lines (added + deleted, `git diff --numstat -M`
#     merge-base..HEAD; binary files count 0) and prints the count, the budget,
#     and the 10 largest files. The budget is --max-changed-lines, else the
#     brief's declared `PR size budget` read through
#     `bin/fm-dod-lib.sh --pr-size-budget`, else that file's ceiling (3000).
#   - Merge: runs `git merge-tree --write-tree <base> HEAD` (git 2.38+). A
#     conflict prints the conflicting paths; a clean merge prints
#     `merge_tree=<tree-id>` so callers can run CI-parity checks on that tree.
#   - Both checks run and either failure exits 1 before any guard or hook runs.
#   - CI guards: when the checked repository ships them (firstmate does), runs
#     its `bin/fm-pr-guards.sh --base <merge-base>`,
#     `bin/fm-test-run.sh --check-coverage`, and
#     `bin/fm-lint.sh --changed-base <merge-base>` - the fast checks its CI runs -
#     printing each one's own output, then `CI_GUARD <script> rc=<n> secs=<n>`.
#     All three run even after one fails; any failure exits 1 before any hook
#     runs. A repository without a script skips that check.
#   - Then exits 0 if the repo has no .pre-commit-config.yaml.
#   - Prefers `uv run pre-commit` when `uv run pre-commit --version` succeeds;
#     otherwise uses `pre-commit`.
#   - Fails closed (exit 1) when .pre-commit-config.yaml exists but no pre-commit
#     runner is available (hooks can inherit their stages from defaults or remote
#     manifests).
#   - Runs `pre-commit run --hook-stage pre-push --from-ref <base-sha> --to-ref <head-sha> ...`
#     with the full ref names and remote push URL pre-commit receives on git push.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: fm-prepush-check.sh [--base <ref>] [--max-changed-lines <N> | --brief <path>] [-h|--help]

Check the current worktree's diff size and merge with base, run the repository's
own fast CI guards when it ships them, then run its local pre-push hooks against
merge-base..HEAD before pushing or starting a new no-mistakes run.

Options:
  --base <ref>              Base ref for merge-base and merge checks (default: origin/HEAD, origin/main, origin/master, main, master)
  --max-changed-lines <N>   Changed-line budget (added + deleted) for merge-base..HEAD
  --brief <path>            Read the budget from the brief's `PR size budget:` line (default: the 3000-line ceiling)
  -h, --help                Show this help message
EOF
}

BASE_REF=""
BUDGET=""
BRIEF=""

while [ $# -gt 0 ]; do
  case "$1" in
    --base)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --base requires an argument" >&2; exit 2; }
      BASE_REF=$2
      shift 2
      ;;
    --max-changed-lines|--brief)
      [ $# -ge 2 ] || { echo "fm-prepush-check: $1 requires an argument" >&2; exit 2; }
      if [ "$1" = --brief ]; then BRIEF=$2; else BUDGET=$2; fi
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "fm-prepush-check: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

TOPLEVEL=$(git rev-parse --show-toplevel 2>/dev/null || true)
if [ -z "$TOPLEVEL" ]; then
  echo "fm-prepush-check: not a git repository: $PWD" >&2
  exit 1
fi

if [ -n "$BUDGET" ] && [ -n "$BRIEF" ]; then
  echo "fm-prepush-check: give --max-changed-lines or --brief, not both" >&2
  exit 2
fi
if [ -z "$BUDGET" ]; then
  # A relative --brief resolves from the caller's directory, before the cd below.
  SCRIPT_DIR=$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "$d" && pwd)
  BUDGET=$("$BASH" "$SCRIPT_DIR/fm-dod-lib.sh" --pr-size-budget ${BRIEF:+"$BRIEF"}) || {
    echo "fm-prepush-check: cannot resolve the PR size budget${BRIEF:+ from $BRIEF}" >&2
    exit 1
  }
fi
case "$BUDGET" in
  ''|*[!0-9]*|0*|??????????*) echo "fm-prepush-check: changed-line budget must be a positive integer: '$BUDGET'" >&2; exit 2 ;;
esac
cd "$TOPLEVEL"

resolve_base_ref() {
  local explicit=$1
  local candidate origin_head
  if [ -n "$explicit" ]; then
    if git rev-parse --verify --quiet "$explicit^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$explicit"
      return 0
    fi
    return 1
  fi
  origin_head=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  for candidate in "$origin_head" origin/main origin/master main master; do
    [ -n "$candidate" ] || continue
    if git rev-parse --verify --quiet "$candidate^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

RESOLVED_BASE=$(resolve_base_ref "$BASE_REF" || true)
if [ -z "$RESOLVED_BASE" ]; then
  echo "fm-prepush-check: unable to resolve base ref (tried explicit '${BASE_REF:-none}', origin/HEAD, origin/main, origin/master, main, master)" >&2
  exit 1
fi

BASE_SHA=$(git merge-base HEAD "$RESOLVED_BASE" 2>/dev/null || true)
if [ -z "$BASE_SHA" ]; then
  echo "fm-prepush-check: no merge-base between HEAD and $RESOLVED_BASE" >&2
  exit 1
fi

HEAD_SHA=$(git rev-parse HEAD)
if [ "$BASE_SHA" = "$HEAD_SHA" ]; then
  echo "fm-prepush-check: HEAD matches merge-base $BASE_SHA ($RESOLVED_BASE); nothing to check"
  exit 0
fi

# Branch fit: both checks report before either failure stops the run.
FIT_FAILED=0
TAB=$(printf '\t')
NUMSTAT=$(git diff --numstat -M "$BASE_SHA" "$HEAD_SHA") || {
  echo "fm-prepush-check: cannot diff $BASE_SHA..$HEAD_SHA" >&2
  exit 1
}
SIZES=$(printf '%s\n' "$NUMSTAT" | awk -F '\t' 'NF >= 3 { printf "%d\t%s\n", ($1 == "-" ? 0 : $1) + ($2 == "-" ? 0 : $2), $3 }')
CHANGED=$(printf '%s\n' "$SIZES" | awk -F '\t' '{ t += $1 } END { print t + 0 }')
echo "fm-prepush-check: changed lines $CHANGED, budget $BUDGET (merge-base $BASE_SHA..HEAD); largest files:"
printf '%s\n' "$SIZES" | sort -t "$TAB" -k1,1nr | awk -F '\t' 'NF && NR <= 10 { printf "  %7d  %s\n", $1, $2 }'
if [ "$CHANGED" -gt "$BUDGET" ]; then
  echo "fm-prepush-check: FAIL: $CHANGED changed lines exceed the budget of $BUDGET; split the change into stacked slices, each within its own budget, or report the overrun to firstmate" >&2
  FIT_FAILED=1
fi

BASE_TIP=$(git rev-parse --verify "$RESOLVED_BASE^{commit}")
MERGE_RC=0
MERGE_OUT=$(git merge-tree --write-tree --name-only --no-messages "$BASE_TIP" "$HEAD_SHA" 2>&1) || MERGE_RC=$?
case "$MERGE_RC" in
  0)
    echo "fm-prepush-check: HEAD merges cleanly with $RESOLVED_BASE ($BASE_TIP)"
    echo "merge_tree=${MERGE_OUT%%$'\n'*}"
    ;;
  1)
    echo "fm-prepush-check: FAIL: HEAD conflicts with $RESOLVED_BASE ($BASE_TIP); merge or rebase onto it and resolve these paths:" >&2
    printf '%s\n' "$MERGE_OUT" | awk 'NR > 1 && NF { print "  " $0 }' >&2
    FIT_FAILED=1
    ;;
  *)
    echo "fm-prepush-check: git merge-tree --write-tree failed (exit $MERGE_RC; needs git 2.38+): $MERGE_OUT" >&2
    exit 1
    ;;
esac
[ "$FIT_FAILED" -eq 0 ] || exit 1

GUARD_FAILED=0
run_ci_guard() {  # <repo-relative script> <args...>
  local script=$1 rc=0 start=$SECONDS
  shift
  [ -x "$script" ] || return 0
  echo "fm-prepush-check: running $script $*"
  "./$script" "$@" || rc=$?
  echo "CI_GUARD $script rc=$rc secs=$((SECONDS - start))"
  [ "$rc" -eq 0 ] || GUARD_FAILED=1
}
if [ -x "$TOPLEVEL/bin/fm-fast-guards.sh" ]; then
  run_ci_guard bin/fm-fast-guards.sh --base "$RESOLVED_BASE" --root "$TOPLEVEL" --skip-lint
else
  run_ci_guard bin/fm-pr-guards.sh --base "$BASE_SHA"
  run_ci_guard bin/fm-test-run.sh --check-coverage
fi
run_ci_guard bin/fm-lint.sh --changed-base "$BASE_SHA"
if [ "$GUARD_FAILED" -ne 0 ]; then
  echo "fm-prepush-check: FAIL: a CI guard above failed, so CI would fail the same way; fix it before pushing" >&2
  exit 1
fi

if [ ! -f .pre-commit-config.yaml ]; then
  echo "fm-prepush-check: no .pre-commit-config.yaml in $TOPLEVEL; nothing to run"
  exit 0
fi

if command -v uv >/dev/null 2>&1 && uv run pre-commit --version >/dev/null 2>&1; then
  RUNNER=(uv run pre-commit)
elif command -v pre-commit >/dev/null 2>&1; then
  RUNNER=(pre-commit)
else
  echo "fm-prepush-check: .pre-commit-config.yaml exists, but neither 'uv run pre-commit' nor 'pre-commit' is available" >&2
  exit 1
fi

BRANCH_REF=$(git symbolic-ref --quiet HEAD 2>/dev/null || printf 'HEAD')
REMOTE_URL=$(git remote get-url --push origin 2>/dev/null || true)

"${RUNNER[@]}" run --hook-stage pre-push --from-ref "$BASE_SHA" --to-ref "$HEAD_SHA" --local-branch "$BRANCH_REF" --remote-branch "$BRANCH_REF" --remote-name origin --remote-url "$REMOTE_URL"
