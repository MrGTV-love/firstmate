#!/usr/bin/env bash
# Run a repository's local pre-push hooks against merge-base..HEAD before
# invoking no-mistakes so push-time failures (complexity, scope-title, etc.)
# surface locally in seconds instead of parking a full pipeline run.
#
# Usage:
#   fm-prepush-check.sh [--base <ref>] [--repo <dir>] [--hook <id>]... [--dry-run] [-h|--help]
#
# Behavior:
#   - Resolves the target git worktree (--repo or current directory).
#   - Exits 0 if the repo has no .pre-commit-config.yaml or if HEAD equals merge-base.
#   - Prefers `uv run pre-commit` when uv is available and the repo has pyproject.toml
#     or .venv and `uv run pre-commit --version` succeeds; otherwise uses `pre-commit`.
#   - Fails closed (exit 1) when .pre-commit-config.yaml configures pre-push hooks
#     but no pre-commit runner is available, or when no merge-base can be resolved.
#   - Runs `pre-commit run --hook-stage pre-push --from-ref <base-sha> --to-ref HEAD ...`
#     with the same branch and remote metadata pre-commit supplies on git push.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: fm-prepush-check.sh [--base <ref>] [--repo <dir>] [--hook <id>]... [--dry-run] [-h|--help]

Run a repository's local pre-push hooks against merge-base..HEAD before starting
a new no-mistakes run.

Options:
  --base <ref>   Base ref for merge-base calculation (default: origin/HEAD, origin/main, origin/master, main, master)
  --repo <dir>   Target git repository or worktree (default: current directory)
  --hook <id>    Run only the named pre-commit hook id (repeatable)
  --dry-run      Print the resolved runner, base SHA, and command without running hooks
  -h, --help     Show this help message
EOF
}

BASE_REF=""
REPO_DIR="."
DRY_RUN=0
HOOKS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --base)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --base requires an argument" >&2; exit 2; }
      BASE_REF=$2
      shift 2
      ;;
    --repo)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --repo requires an argument" >&2; exit 2; }
      REPO_DIR=$2
      shift 2
      ;;
    --hook)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --hook requires an argument" >&2; exit 2; }
      HOOKS+=("$2")
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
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

if [ ! -d "$REPO_DIR" ]; then
  echo "fm-prepush-check: repo directory does not exist: $REPO_DIR" >&2
  exit 1
fi

TOPLEVEL=$(git -C "$REPO_DIR" rev-parse --show-toplevel 2>/dev/null || true)
if [ -z "$TOPLEVEL" ]; then
  echo "fm-prepush-check: not a git repository: $REPO_DIR" >&2
  exit 1
fi

CONFIG_FILE="$TOPLEVEL/.pre-commit-config.yaml"
if [ ! -f "$CONFIG_FILE" ]; then
  echo "fm-prepush-check: no .pre-commit-config.yaml in $TOPLEVEL; nothing to run"
  exit 0
fi

resolve_base_ref() {
  local dir=$1
  local explicit=$2
  local candidate origin_head
  if [ -n "$explicit" ]; then
    if git -C "$dir" rev-parse --verify --quiet "$explicit^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$explicit"
      return 0
    fi
    return 1
  fi
  origin_head=$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  for candidate in "$origin_head" origin/main origin/master main master; do
    [ -n "$candidate" ] || continue
    if git -C "$dir" rev-parse --verify --quiet "$candidate^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

RESOLVED_BASE=$(resolve_base_ref "$TOPLEVEL" "$BASE_REF" || true)
if [ -z "$RESOLVED_BASE" ]; then
  echo "fm-prepush-check: unable to resolve base ref (tried explicit '${BASE_REF:-none}', origin/HEAD, origin/main, origin/master, main, master)" >&2
  exit 1
fi

BASE_SHA=$(git -C "$TOPLEVEL" merge-base HEAD "$RESOLVED_BASE" 2>/dev/null || true)
if [ -z "$BASE_SHA" ]; then
  echo "fm-prepush-check: no merge-base between HEAD and $RESOLVED_BASE" >&2
  exit 1
fi

HEAD_SHA=$(git -C "$TOPLEVEL" rev-parse HEAD)
if [ "$BASE_SHA" = "$HEAD_SHA" ]; then
  echo "fm-prepush-check: HEAD matches merge-base $BASE_SHA ($RESOLVED_BASE); nothing to check"
  exit 0
fi

RUNNER=()
if command -v uv >/dev/null 2>&1 && { [ -f "$TOPLEVEL/pyproject.toml" ] || [ -d "$TOPLEVEL/.venv" ]; }; then
  if (cd "$TOPLEVEL" && uv run pre-commit --version >/dev/null 2>&1); then
    RUNNER=(uv run pre-commit)
  fi
fi

if [ ${#RUNNER[@]} -eq 0 ] && command -v pre-commit >/dev/null 2>&1; then
  RUNNER=(pre-commit)
fi

if [ ${#RUNNER[@]} -eq 0 ]; then
  if grep -q 'pre-push' "$CONFIG_FILE" 2>/dev/null; then
    echo "fm-prepush-check: .pre-commit-config.yaml references pre-push hooks, but neither 'uv run pre-commit' nor 'pre-commit' is available" >&2
    exit 1
  fi
  echo "fm-prepush-check: pre-commit not installed and .pre-commit-config.yaml has no pre-push hooks; skipping"
  exit 0
fi

BRANCH=$(git -C "$TOPLEVEL" symbolic-ref --quiet --short HEAD 2>/dev/null || printf 'HEAD')
REMOTE_URL=$(git -C "$TOPLEVEL" remote get-url origin 2>/dev/null || true)

run_one() {
  local cmd=("${RUNNER[@]}" run --hook-stage pre-push --from-ref "$BASE_SHA" --to-ref HEAD --local-branch "$BRANCH" --remote-branch "$BRANCH" --remote-name origin --remote-url "$REMOTE_URL")
  if [ $# -gt 0 ]; then
    cmd+=("$1")
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'fm-prepush-check: dry-run base=%s (%s) cmd=' "$BASE_SHA" "$RESOLVED_BASE"
    printf '%q ' "${cmd[@]}"
    printf '\n'
    return 0
  fi
  (cd "$TOPLEVEL" && "${cmd[@]}")
}

if [ ${#HOOKS[@]} -gt 0 ]; then
  rc=0
  for hook in "${HOOKS[@]}"; do
    run_one "$hook" || rc=1
  done
  exit "$rc"
fi

run_one
