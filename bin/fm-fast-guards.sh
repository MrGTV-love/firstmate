#!/bin/bash -p
case ":${SHELLOPTS-}:" in *:privileged:*) ;; *) printf '%s: refused: invoke directly or via /bin/bash -p (privileged mode required)\n' "$0" >&2; exit 2 ;; esac
# fm-fast-guards.sh - single canonical fast CI guards entrypoint shared by
# local git pre-push hooks (bin/fm-prepush-hook.sh), bin/fm-prepush-check.sh,
# repair-lane merge checks, and CI's test-coverage job.
#
# Usage:
#   bin/fm-fast-guards.sh [--base <git-ref>] [--root <dir>] [--record-dir <dir>] [--repair-lane] [--ci] [--skip-lint] [-h|--help]
#
# Checks (every check runs even after an earlier one fails so one pass reports
# every violation):
#   design-readiness  bin/fm-guard-readiness.py check-worktree (local)
#                     or classify-diff manifest/blob integrity check (--ci)
#   coverage          bin/fm-test-run.sh --check-coverage
#   partitions        env -u FM_TEST_ONLY bash tests/fm-test-run-splits.test.sh <partition cases>
#   pr-guards         bin/fm-pr-guards.sh --base <base>
#   doc-audience      bin/fm-doc-audience-check.sh
#   lint-changed      bin/fm-lint.sh --fast <changed-shell-files> and workflow lint
#                     (skipped with --ci or --skip-lint; CI runs its own lint jobs)
#   --ci              Fail closed unless every required fast-guard script exists and
#                     is executable inside --root (no silent skips in CI/plan-policy).
#
# Output:
#   FAST_GUARD <check> rc=<n>
#   FAST_GUARDS_SUMMARY checks=<n> failed=<n> base=<merge-base>
#
# Exit: 0 all checks passed; 1 one or more checks failed; 2 usage or base error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

usage() { sed -n '3,26p' "$0" | sed 's/^# \{0,1\}//'; }
die_usage() { echo "fm-fast-guards: $*" >&2; exit 2; }

base_ref=''
ci_mode=0
skip_lint=0
record_dir=''
repair_lane=0

while [ $# -gt 0 ]; do
  case "$1" in
    --base) [ $# -ge 2 ] || die_usage "--base needs a git ref"; base_ref=$2; shift 2 ;;
    --root) [ $# -ge 2 ] || die_usage "--root needs a directory"; ROOT=$2; shift 2 ;;
    --record-dir) [ $# -ge 2 ] || die_usage "--record-dir needs a directory"; record_dir=$2; shift 2 ;;
    --repair-lane) repair_lane=1; shift ;;
    --ci) ci_mode=1; shift ;;
    --skip-lint) skip_lint=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "unknown argument '$1'" ;;
  esac
done

[ -d "$ROOT" ] || die_usage "root directory does not exist: $ROOT"
ROOT=$(cd "$ROOT" && pwd -P)

git_safe() {
  /usr/bin/git --no-replace-objects -c core.useReplaceRefs=false -C "$ROOT" "$@"
}

explicit_base_ref=$base_ref
auth_base_ref=''
for candidate in origin/main main origin/master master; do
  if git_safe rev-parse --verify -q "$candidate^{commit}" >/dev/null 2>&1; then
    auth_base_ref=$candidate
    break
  fi
done
if [ -z "$base_ref" ]; then
  base_ref=$auth_base_ref
  [ -n "$base_ref" ] || die_usage "neither origin/main nor main resolves in $ROOT; pass --base <git-ref>"
fi

merge_base=$(git_safe merge-base "$base_ref" HEAD 2>/dev/null) \
  || die_usage "no merge-base between '$base_ref' and HEAD in $ROOT; pass --base <git-ref>"
head_sha=$(git_safe rev-parse --verify "HEAD^{commit}" 2>/dev/null) \
  || die_usage "cannot resolve HEAD commit in $ROOT"

readiness_base=$merge_base
if [ "$ci_mode" -eq 0 ] && [ -n "$explicit_base_ref" ] && [ -n "$auth_base_ref" ]; then
  auth_merge_base=$(git_safe merge-base "$auth_base_ref" HEAD 2>/dev/null || true)
  resolved_sym=$(git_safe rev-parse --symbolic-full-name "$explicit_base_ref" 2>/dev/null || true)
  case "$resolved_sym" in
    refs/remotes/*) ;;
    *)
      if [ -n "$auth_merge_base" ] && [ "$auth_merge_base" != "$merge_base" ] \
        && git_safe merge-base --is-ancestor "$auth_merge_base" "$merge_base" 2>/dev/null; then
        readiness_base=$auth_merge_base
      fi
      ;;
  esac
fi

checks=0
failed=0
run_check() {  # <name> <command...>
  local name=$1 rc=0
  shift
  (cd "$ROOT" && "$@") || rc=$?
  checks=$((checks + 1))
  [ "$rc" -eq 0 ] || failed=$((failed + 1))
  printf 'FAST_GUARD %s rc=%s\n' "$name" "$rc"
}

run_design_readiness_guard() {
  local helper=""
  if [ -f "$SCRIPT_DIR/fm-guard-readiness.py" ]; then
    helper="$SCRIPT_DIR/fm-guard-readiness.py"
  elif [ -f "$ROOT/bin/fm-guard-readiness.py" ]; then
    helper="$ROOT/bin/fm-guard-readiness.py"
  fi
  if [ -z "$helper" ]; then
    if [ "$ci_mode" -eq 1 ] && { [ -f "$ROOT/docs/guards/registry.json" ] || [ -f "$ROOT/ci/pr-gate.py" ] || [ -f "$ROOT/bin/fm-test-run.sh" ]; }; then
      checks=$((checks + 1))
      failed=$((failed + 1))
      printf 'fm-fast-guards: --ci missing bin/fm-guard-readiness.py in governed repository\n' >&2
      printf 'FAST_GUARD design-readiness rc=1\n'
    fi
    return 0
  fi
  if [ "$ci_mode" -eq 1 ]; then
    run_check design-readiness /usr/bin/python3 -IB "$helper" classify-diff --resolve-trusted --repo-dir "$ROOT" --base "$merge_base" --head "$head_sha" --json
    return 0
  fi
  local -a r_args=(check-worktree --resolve-trusted --repo-dir "$ROOT" --base "$readiness_base" --head "$head_sha" --json)
  [ -z "$record_dir" ] || r_args+=(--record-dir "$record_dir")
  [ "$repair_lane" -eq 0 ] || r_args+=(--repair-lane)
  if [ -n "${FM_GUARD_READINESS_CONFIG:-}" ]; then
    r_args+=(--config-file "$FM_GUARD_READINESS_CONFIG")
  fi
  run_check design-readiness /usr/bin/python3 -IB "$helper" "${r_args[@]}"
}

if [ "$ci_mode" -eq 1 ]; then
  missing_ci_deps=""
  if [ ! -f "$ROOT/bin/fm-pr-guards.sh" ] || [ ! -x "$ROOT/bin/fm-pr-guards.sh" ]; then
    missing_ci_deps="bin/fm-pr-guards.sh"
  fi
  if [ -f "$ROOT/ci/pr-gate.py" ] || [ -f "$ROOT/bin/fm-test-run.sh" ] \
    || [ -f "$ROOT/tests/fm-test-run-helpers.sh" ] || [ -f "$ROOT/bin/fm-doc-audience-check.sh" ]; then
    for dep in \
      bin/fm-test-run.sh \
      bin/fm-doc-audience-check.sh \
      bin/fm-test-size-guard.sh \
      bin/fm-size-ratchet.py \
      bin/fm_size_ratchet_baseline.py \
      bin/fm-guard-refcheck.sh \
      bin/fm-guard-readiness.py \
      bin/fm-sweep-config-lint.py \
      bin/fm-defaults-lint.py \
      bin/fm-correct-lint.py \
      bin/fm-guard-lint.sh \
      tests/fm-test-run-splits.test.sh
    do
      if [ ! -f "$ROOT/$dep" ] || [ ! -x "$ROOT/$dep" ]; then
        missing_ci_deps="${missing_ci_deps:+$missing_ci_deps }$dep"
      fi
    done
  fi
  if [ -n "$missing_ci_deps" ]; then
    checks=$((checks + 1))
    failed=$((failed + 1))
    printf 'fm-fast-guards: --ci requires executable guard dependencies: %s\n' "$missing_ci_deps" >&2
    printf 'FAST_GUARD ci-deps rc=1\n'
  fi
fi

run_design_readiness_guard

if [ -x "$ROOT/bin/fm-test-run.sh" ]; then
  run_check coverage bash "$ROOT/bin/fm-test-run.sh" --check-coverage
fi

if [ -x "$ROOT/bin/fm-pr-guards.sh" ]; then
  run_check pr-guards bash "$ROOT/bin/fm-pr-guards.sh" --base "$base_ref"
elif [ "$ci_mode" -eq 0 ] && [ -x "$SCRIPT_DIR/fm-pr-guards.sh" ]; then
  # Older branch without fm-pr-guards.sh: run individual guards against $ROOT.
  if [ -x "$ROOT/bin/fm-test-size-guard.sh" ]; then
    run_check pr-size bash "$ROOT/bin/fm-test-size-guard.sh" --root "$ROOT"
  fi
  if [ -x "$ROOT/bin/fm-guard-refcheck.sh" ]; then
    run_check pr-refcheck bash "$ROOT/bin/fm-guard-refcheck.sh" --root "$ROOT"
  fi
  if [ -x "$ROOT/bin/fm-guard-lint.sh" ]; then
    run_check pr-touched bash "$ROOT/bin/fm-guard-lint.sh" --root "$ROOT" --mode new-or-touched --base "$merge_base"
  fi
fi

if [ -x "$ROOT/bin/fm-doc-audience-check.sh" ]; then
  run_check doc-audience bash "$ROOT/bin/fm-doc-audience-check.sh" --root "$ROOT"
fi

run_partition_checks() {
  local splits="$ROOT/tests/fm-test-run-splits.test.sh"
  if [ ! -f "$splits" ]; then
    if [ -f "$ROOT/bin/fm-test-run.sh" ] || [ -f "$ROOT/tests/fm-test-run-helpers.sh" ]; then
      checks=$((checks + 1))
      failed=$((failed + 1))
      printf 'fm-fast-guards: missing split-suite partition test %s\n' "$splits" >&2
      printf 'FAST_GUARD partitions rc=1\n'
    fi
    return 0
  fi
  run_check partitions env -u FM_TEST_ONLY bash "$splits" \
    test_teardown_groups_register_each_case_once \
    test_control_relaunch_groups_partition_one_inventory \
    test_watch_triage_waits_groups_partition_one_inventory \
    test_pr_merge_groups_partition_one_inventory \
    test_fm_lint_groups_partition_one_inventory
}

run_partition_checks

if [ "$ci_mode" -eq 0 ] && [ "$skip_lint" -eq 0 ] && [ -x "$ROOT/bin/fm-lint.sh" ]; then
  changed_shell=()
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ -f "$ROOT/$rel" ] || continue
    changed_shell+=("$rel")
  done < <(
    {
      git_safe diff --name-only --diff-filter=ACMR "$merge_base" HEAD -- 'bin/*.sh' 'bin/backends/*.sh' 'tests/*.sh' 2>/dev/null || true
      git_safe diff --name-only --diff-filter=ACMR -- 'bin/*.sh' 'bin/backends/*.sh' 'tests/*.sh' 2>/dev/null || true
      git_safe ls-files --others --exclude-standard -- 'bin/*.sh' 'bin/backends/*.sh' 'tests/*.sh' 2>/dev/null || true
    } | sort -u
  )
  if [ "${#changed_shell[@]}" -gt 0 ]; then
    run_check lint-changed bash "$ROOT/bin/fm-lint.sh" --fast "${changed_shell[@]}"
  fi
  changed_wf=$(
    {
      git_safe diff --name-only "$merge_base" HEAD -- '.github/workflows/*' 2>/dev/null || true
      git_safe diff --name-only -- '.github/workflows/*' 2>/dev/null || true
      git_safe ls-files --others --exclude-standard -- '.github/workflows/*' 2>/dev/null || true
    } | head -n 1
  )
  if [ -n "$changed_wf" ] && [ -x "$ROOT/bin/fm-lint-workflows.sh" ]; then
    run_check lint-workflows bash "$ROOT/bin/fm-lint-workflows.sh"
  fi
fi

printf 'FAST_GUARDS_SUMMARY checks=%s failed=%s base=%s\n' "$checks" "$failed" "$merge_base"
[ "$failed" -eq 0 ]
