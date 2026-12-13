#!/usr/bin/env bash
# fm-pr-guards.sh - the one guard entrypoint for a branch, run by the no-mistakes
# lint step (.no-mistakes.yaml commands.lint) and by CI's test-coverage job, so a
# guard violation fails locally, where lint auto-fix can repair it before push.
#
# Usage:
#   bin/fm-pr-guards.sh [--base <git-ref>] [-h|--help]
#
# --base names the branch the work merges into; the touched-guard ratchet runs
# against the merge-base of that ref and HEAD.
# The default is origin/main when it resolves, else main.
# CI passes HEAD^1, the base side of the pull request merge commit.
#
# Checks, all run in this order even after one fails, so one pass reports every
# violation (each script's header owns its contract):
#   size              bin/fm-test-size-guard.sh --base <merge-base> (advisory; never fails)
#   ratchet           bin/fm-size-ratchet.py check --root <root> --base <merge-base>
#   ratchet-baseline  merge_base:bin/fm_size_ratchet_baseline.py raise-check (or HEAD on bootstrap)
#   refcheck          bin/fm-guard-refcheck.sh
#   sweep             bin/fm-sweep-config-lint.py
#   defaults          bin/fm-defaults-lint.py --base <merge-base>
#   correct           bin/fm-correct-lint.py --base <merge-base>
#   enforce           bin/fm-guard-lint.sh --mode enforce --counts
#   touched           bin/fm-guard-lint.sh --mode new-or-touched --base <merge-base>
# The two guard-lint runs each take one CPU pass (docs/cpu-pass-pool.md).
#
# Output: each check's own output, then one line per check and a summary:
#   PR_GUARD <check> rc=<n>
#   PR_GUARDS_SUMMARY checks=<n> failed=<n> base=<merge-base>
#
# Exit: 0 every check passed; 1 a check failed; 2 usage error or no merge-base.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }
die_usage() { echo "fm-pr-guards: $*" >&2; exit 2; }

base_ref=''
while [ $# -gt 0 ]; do
  case "$1" in
    --base) [ $# -ge 2 ] || die_usage "--base needs a git ref"; base_ref=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "unknown argument '$1'" ;;
  esac
done

if [ -z "$base_ref" ]; then
  for candidate in origin/main main; do
    if git -C "$ROOT" rev-parse --verify -q "$candidate^{commit}" >/dev/null 2>&1; then
      base_ref=$candidate
      break
    fi
  done
  [ -n "$base_ref" ] || die_usage "neither origin/main nor main resolves; pass --base <git-ref>"
fi
merge_base=$(git -C "$ROOT" merge-base "$base_ref" HEAD 2>/dev/null) \
  || die_usage "no merge-base between '$base_ref' and HEAD; pass --base <git-ref>"

checks=0
failed=0
run_check() {  # <check> <command...>
  local check=$1 rc=0
  shift
  "$@" || rc=$?
  checks=$((checks + 1))
  [ "$rc" -eq 0 ] || failed=$((failed + 1))
  printf 'PR_GUARD %s rc=%s\n' "$check" "$rc"
}

run_ratchet_baseline_check() {
  local ls_out='' mode='' tmpdir='' rc=0
  if ! ls_out=$(git -C "$ROOT" ls-tree "$merge_base" -- bin/fm_size_ratchet_baseline.py 2>/dev/null); then
    echo "fm-pr-guards: failed to inspect $merge_base:bin/fm_size_ratchet_baseline.py" >&2
    return 2
  fi
  if [ -n "$ls_out" ]; then
    mode=${ls_out%% *}
    case "$mode" in
      100644|100755) ;;
      120000)
        echo "SIZE_RATCHET REFUSED: $merge_base:bin/fm_size_ratchet_baseline.py is a symlink (mode 120000)" >&2
        return 1
        ;;
      *)
        echo "fm-pr-guards: unexpected git mode '$mode' for $merge_base:bin/fm_size_ratchet_baseline.py" >&2
        return 1
        ;;
    esac
    (
      tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/fm-ratchet-base.XXXXXX") || exit 2
      trap 'rm -rf "$tmpdir"' EXIT
      git -C "$ROOT" cat-file -p "${merge_base}:bin/fm_size_ratchet_baseline.py" >"$tmpdir/fm_size_ratchet_baseline.py" || exit 2
      python3 "$tmpdir/fm_size_ratchet_baseline.py" raise-check --repo "$ROOT" --base "$merge_base"
    ) || rc=$?
    return "$rc"
  fi
  if [ -L "$SCRIPT_DIR/fm_size_ratchet_baseline.py" ] || [ ! -f "$SCRIPT_DIR/fm_size_ratchet_baseline.py" ]; then
    echo "SIZE_RATCHET REFUSED: missing or symlinked helper $SCRIPT_DIR/fm_size_ratchet_baseline.py" >&2
    return 1
  fi
  python3 "$SCRIPT_DIR/fm_size_ratchet_baseline.py" raise-check --repo "$ROOT" --base "$merge_base"
}

run_check size "$SCRIPT_DIR/fm-test-size-guard.sh" --base "$merge_base"
run_check ratchet python3 "$SCRIPT_DIR/fm-size-ratchet.py" check --root "$ROOT" --base "$merge_base"
run_check ratchet-baseline run_ratchet_baseline_check
run_check refcheck "$SCRIPT_DIR/fm-guard-refcheck.sh"
run_check sweep python3 "$SCRIPT_DIR/fm-sweep-config-lint.py" --root "$ROOT"
run_check defaults python3 "$SCRIPT_DIR/fm-defaults-lint.py" --root "$ROOT" --base "$merge_base"
run_check correct python3 "$SCRIPT_DIR/fm-correct-lint.py" --root "$ROOT" --base "$merge_base"
shared_sites=$(mktemp "${TMPDIR:-/tmp}/fm-pr-guards-sites.XXXXXX") || shared_sites=''
trap '[ -z "${shared_sites:-}" ] || rm -f "$shared_sites"' EXIT
if [ -n "$shared_sites" ] && [ -f "$ROOT/docs/guards/registry.json" ] \
  && "$SCRIPT_DIR/fm-cpu-pass.sh" run --label 'fm-pr-guards sites' -- \
    python3 "$SCRIPT_DIR/fm-guard-sites.py" --root "$ROOT" --registry "$ROOT/docs/guards/registry.json" --touched-since "$merge_base" >"$shared_sites" 2>/dev/null; then
  run_check enforce "$SCRIPT_DIR/fm-guard-lint.sh" --mode enforce --counts --sites-json "$shared_sites"
  run_check touched "$SCRIPT_DIR/fm-guard-lint.sh" --mode new-or-touched --base "$merge_base" --sites-json "$shared_sites"
else
  run_check enforce "$SCRIPT_DIR/fm-cpu-pass.sh" run --label 'fm-pr-guards enforce' -- \
    "$SCRIPT_DIR/fm-guard-lint.sh" --mode enforce --counts
  run_check touched "$SCRIPT_DIR/fm-cpu-pass.sh" run --label 'fm-pr-guards touched' -- \
    "$SCRIPT_DIR/fm-guard-lint.sh" --mode new-or-touched --base "$merge_base"
fi

printf 'PR_GUARDS_SUMMARY checks=%s failed=%s base=%s\n' "$checks" "$failed" "$merge_base"
[ "$failed" -eq 0 ]
