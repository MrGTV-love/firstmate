#!/bin/bash -p
case ":${SHELLOPTS-}:" in *:privileged:*) ;; *) printf '%s: refused: invoke directly or via /bin/bash -p (privileged mode required)\n' "$0" >&2; exit 2 ;; esac
# Report the diff size, check the merge with current base, verify Row 1-3
# design-gate readiness via single-owner bin/fm-guard-readiness.py check-worktree,
# run the repository's own fast CI guards, and then run its local pre-push hooks
# against merge-base..HEAD before pushing.
#
# Usage:
#   fm-prepush-check.sh [--base <ref>] [--record-dir <dir>] [--repair-lane] [-h|--help]
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: fm-prepush-check.sh [--base <ref>] [--record-dir <dir>] [--repair-lane] [-h|--help]

Report the current worktree's diff size, check its merge with base, enforce Row 1-3
design-gate readiness on matching diffs, run the repository's own fast CI guards when
it ships them, then run its local pre-push hooks against merge-base..HEAD before pushing.

Options:
  --base <ref>         Base ref for merge-base and merge checks (default: origin/HEAD, origin/main, origin/master, main, master)
  --record-dir <dir>   Task readiness record directory (default: resolved from FM_TASK_ID, state/*.meta, or branch)
  --repair-lane        Explicit gate-removal repair-lane verification (fails closed on remote-backed governed repos)
  -h, --help           Show this help message
EOF
}

fm_prepush_self_dir=${BASH_SOURCE[0]%/*}
[ "$fm_prepush_self_dir" != "${BASH_SOURCE[0]}" ] || fm_prepush_self_dir=.
SCRIPT_DIR="$(cd "$fm_prepush_self_dir" && pwd -P)"
BASE_REF=""
RECORD_DIR=""
REPAIR_LANE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --base)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --base requires an argument" >&2; exit 2; }
      BASE_REF=$2
      shift 2
      ;;
    --record-dir)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --record-dir requires an argument" >&2; exit 2; }
      RECORD_DIR=$2
      shift 2
      ;;
    --record-dir=*)
      RECORD_DIR=${1#--record-dir=}
      shift
      ;;
    --repair-lane)
      REPAIR_LANE=1
      shift
      ;;
    --brief)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --brief requires an argument" >&2; exit 2; }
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

git_safe() {
  /usr/bin/git --no-replace-objects -c core.useReplaceRefs=false "$@"
}

TOPLEVEL=$(git_safe rev-parse --show-toplevel 2>/dev/null || true)
if [ -z "$TOPLEVEL" ]; then
  echo "fm-prepush-check: not a git repository: $PWD" >&2
  exit 1
fi
cd "$TOPLEVEL"

resolve_base_ref() {
  local explicit=$1
  local candidate origin_head
  if [ -n "$explicit" ]; then
    if git_safe rev-parse --verify --quiet "$explicit^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$explicit"
      return 0
    fi
    return 1
  fi
  origin_head=$(git_safe symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  for candidate in "$origin_head" origin/main origin/master main master; do
    [ -n "$candidate" ] || continue
    if git_safe rev-parse --verify --quiet "$candidate^{commit}" >/dev/null 2>&1; then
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

BASE_SHA=$(git_safe merge-base HEAD "$RESOLVED_BASE" 2>/dev/null || true)
if [ -z "$BASE_SHA" ]; then
  echo "fm-prepush-check: no merge-base between HEAD and $RESOLVED_BASE" >&2
  exit 1
fi

HEAD_SHA=$(git_safe rev-parse HEAD)
AUTH_BASE_REF=$(resolve_base_ref "" || true)
AUTH_BASE_SHA=""
if [ -n "$AUTH_BASE_REF" ]; then
  AUTH_BASE_SHA=$(git_safe merge-base HEAD "$AUTH_BASE_REF" 2>/dev/null || true)
fi

if [ "$BASE_SHA" = "$HEAD_SHA" ]; then
  if [ -n "$BASE_REF" ] && [ -n "$AUTH_BASE_SHA" ] && [ "$AUTH_BASE_SHA" != "$HEAD_SHA" ]; then
    echo "fm-prepush-check: FAIL: explicit --base '$BASE_REF' collapses to HEAD ($HEAD_SHA) while commits exist relative to '$AUTH_BASE_REF' ($AUTH_BASE_SHA)" >&2
    exit 1
  fi
  echo "fm-prepush-check: HEAD matches merge-base $BASE_SHA ($RESOLVED_BASE); nothing to check"
  exit 0
fi

READINESS_BASE=$BASE_SHA
if [ -n "$BASE_REF" ] && [ -n "$AUTH_BASE_SHA" ] && [ "$AUTH_BASE_SHA" != "$BASE_SHA" ]; then
  BASE_FULL_REF=$(git_safe rev-parse --symbolic-full-name "$RESOLVED_BASE" 2>/dev/null || true)
  case "$BASE_FULL_REF" in
    refs/remotes/*) ;;
    *)
      if git_safe merge-base --is-ancestor "$AUTH_BASE_SHA" "$BASE_SHA" 2>/dev/null; then
        READINESS_BASE=$AUTH_BASE_SHA
      fi
      ;;
  esac
fi

TAB=$(printf '\t')
NUMSTAT=$(git_safe diff --numstat -M "$BASE_SHA" "$HEAD_SHA") || {
  echo "fm-prepush-check: cannot diff $BASE_SHA..$HEAD_SHA" >&2
  exit 1
}
SIZES=$(printf '%s\n' "$NUMSTAT" | awk -F '\t' 'NF >= 3 { printf "%d\t%s\n", ($1 == "-" ? 0 : $1) + ($2 == "-" ? 0 : $2), $3 }')
CHANGED=$(printf '%s\n' "$SIZES" | awk -F '\t' '{ t += $1 } END { print t + 0 }')
echo "fm-prepush-check: changed lines $CHANGED (merge-base $BASE_SHA..HEAD), reported for the reviewer; largest files:"
printf '%s\n' "$SIZES" | sort -t "$TAB" -k1,1nr | awk -F '\t' 'NF && NR <= 10 { printf "  %7d  %s\n", $1, $2 }'

BASE_TIP=$(git_safe rev-parse --verify "$RESOLVED_BASE^{commit}")
MERGE_RC=0
MERGE_OUT=$(git_safe merge-tree --write-tree --name-only --no-messages "$BASE_TIP" "$HEAD_SHA" 2>&1) || MERGE_RC=$?
case "$MERGE_RC" in
  0)
    echo "fm-prepush-check: HEAD merges cleanly with $RESOLVED_BASE ($BASE_TIP)"
    echo "merge_tree=${MERGE_OUT%%$'\n'*}"
    ;;
  1)
    echo "fm-prepush-check: FAIL: HEAD conflicts with $RESOLVED_BASE ($BASE_TIP); merge or rebase onto it and resolve these paths:" >&2
    printf '%s\n' "$MERGE_OUT" | awk 'NR > 1 && NF { print "  " $0 }' >&2
    exit 1
    ;;
  *)
    echo "fm-prepush-check: git merge-tree --write-tree failed (exit $MERGE_RC; needs git 2.38+): $MERGE_OUT" >&2
    exit 1
    ;;
esac

check_diff_design_readiness() {
  local helper="" readiness_py="" check_err=""
  local -a check_args=()

  if [ -f "$SCRIPT_DIR/fm-guard-readiness.py" ]; then
    helper="$SCRIPT_DIR/fm-guard-readiness.py"
  elif [ -f "$TOPLEVEL/bin/fm-guard-readiness.py" ]; then
    helper="$TOPLEVEL/bin/fm-guard-readiness.py"
  else
    echo "fm-prepush-check: FAIL: fm-guard-readiness.py missing; cannot verify design-gate readiness" >&2
    return 1
  fi

  readiness_py=$(/usr/bin/python3 -IB "$helper" resolve-engine --repo-dir "$TOPLEVEL" 2>&1) || {
    echo "fm-prepush-check: FAIL: cannot resolve trusted readiness engine: $readiness_py" >&2
    return 1
  }
  if [ -z "$readiness_py" ] || [ ! -f "$readiness_py" ]; then
    echo "fm-prepush-check: FAIL: resolved readiness engine missing: $readiness_py" >&2
    return 1
  fi

  check_args=(check-worktree --pre-push --repo-dir "$TOPLEVEL" --base "$READINESS_BASE" --head "$HEAD_SHA" --json)
  [ -z "$RECORD_DIR" ] || check_args+=(--record-dir "$RECORD_DIR")
  [ "$REPAIR_LANE" -eq 0 ] || check_args+=(--repair-lane)
  if [ -n "${FM_GUARD_READINESS_CONFIG:-}" ]; then
    check_args+=(--config-file "$FM_GUARD_READINESS_CONFIG")
  fi

  if ! check_err=$(/usr/bin/python3 -IB - "$readiness_py" "${check_args[@]}" <<'PY'
import json, subprocess, sys
proc = subprocess.run(["/usr/bin/python3", "-I", "-B", *sys.argv[1:]], capture_output=True, text=True, check=False)
raw = proc.stdout
err_txt = proc.stderr.strip()
try:
    doc = json.loads(raw)
except ValueError:
    detail = (err_txt or raw.strip())[:240]
    print(f"unparseable fm-guard-readiness.py output (rc={proc.returncode}): {detail}")
    sys.exit(1)
if not isinstance(doc, dict) or doc.get("schema") != "fm-guard-readiness-result.v1":
    print("invalid fm-guard-readiness.py output schema")
    sys.exit(1)
if proc.returncode != 0 or doc.get("ok") is not True:
    reasons = doc.get("reasons") or [err_txt or f"exit {proc.returncode}"]
    print("; ".join(str(r) for r in reasons))
    sys.exit(1)
if doc.get("exempt") == "scout":
    print("EXEMPT:scout")
sys.exit(0)
PY
  ); then
    echo "fm-prepush-check: FAIL: design-gate readiness refused push: $check_err" >&2
    echo "fm-prepush-check: remedy: complete pre-code design/case/eval artifacts, run supervisor '/usr/bin/python3 -IB bin/fm-guard-readiness.py run-pre-code-check' before committing, write verified readiness.json (or pass --record-dir <dir>; --repair-lane is restricted to offline local-only or non-governed repos)" >&2
    return 1
  fi
  if [ "$check_err" = "EXEMPT:scout" ]; then
    echo "fm-prepush-check: design-gate readiness exempted for kind=scout"
  fi
}

check_diff_design_readiness || exit 1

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
  fast_args=(--base "$RESOLVED_BASE" --root "$TOPLEVEL" --skip-lint)
  [ -z "$RECORD_DIR" ] || fast_args+=(--record-dir "$RECORD_DIR")
  [ "$REPAIR_LANE" -eq 0 ] || fast_args+=(--repair-lane)
  run_ci_guard bin/fm-fast-guards.sh "${fast_args[@]}"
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

BRANCH_REF=$(git_safe symbolic-ref --quiet HEAD 2>/dev/null || printf 'HEAD')
REMOTE_URL=$(git_safe remote get-url --push origin 2>/dev/null || true)

"${RUNNER[@]}" run --hook-stage pre-push --from-ref "$BASE_SHA" --to-ref "$HEAD_SHA" --local-branch "$BRANCH_REF" --remote-branch "$BRANCH_REF" --remote-name origin --remote-url "$REMOTE_URL"
