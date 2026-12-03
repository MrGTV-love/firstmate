#!/usr/bin/env bash
# Run a repository's local pre-push hooks against merge-base..HEAD before
# invoking no-mistakes so push-time failures (complexity, scope-title, etc.)
# surface locally in seconds instead of parking a full pipeline run.
#
# Usage:
#   fm-prepush-check.sh [--base <ref>] [-h|--help]
#
# Behavior:
#   - Checks the git worktree containing the current directory.
#   - Exits 0 if the repo has no .pre-commit-config.yaml or if HEAD equals merge-base.
#   - Prefers `uv run pre-commit` when `uv run pre-commit --version` succeeds;
#     otherwise uses `pre-commit`.
#   - Fails closed (exit 1) when .pre-commit-config.yaml exists but no pre-commit
#     runner is available (hooks can inherit their stages from defaults or remote
#     manifests), or when no merge-base can be resolved.
#   - Runs `pre-commit run --hook-stage pre-push --from-ref <base-sha> --to-ref <head-sha> ...`
#     with the full ref names and remote push URL pre-commit receives on git push.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: fm-prepush-check.sh [--base <ref>] [-h|--help]

Run the current worktree's local pre-push hooks against merge-base..HEAD before
starting a new no-mistakes run.

Options:
  --base <ref>   Base ref for merge-base calculation (default: origin/HEAD, origin/main, origin/master, main, master)
  -h, --help     Show this help message
EOF
}

BASE_REF=""

while [ $# -gt 0 ]; do
  case "$1" in
    --base)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --base requires an argument" >&2; exit 2; }
      BASE_REF=$2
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
cd "$TOPLEVEL"

if [ ! -f .pre-commit-config.yaml ]; then
  echo "fm-prepush-check: no .pre-commit-config.yaml in $TOPLEVEL; nothing to run"
  exit 0
fi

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
