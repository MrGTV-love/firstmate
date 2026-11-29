#!/usr/bin/env bash
# Run selected functions of the unmodified tests/fm-watch-checkpoint.test.sh (its definitions are loaded with the trailing call list removed).
# Usage: ROOT=<worktree> run-checkpoint-subset.sh <function>...
set -u
SRC="$ROOT/tests/fm-watch-checkpoint.test.sh"
DEFS=$(mktemp "$ROOT/tests/.checkpoint-defs.XXXXXX")   # beside the original so its dirname-relative sources resolve; removed on exit
trap 'rm -f "$DEFS"' EXIT
awk '/^test_quiet_checkpoint_exits_124_cleanly$/ {exit} {print}' "$SRC" > "$DEFS"
cd "$ROOT"
# shellcheck disable=SC1090
. "$DEFS"
rm -f "$DEFS"   # loaded; the sourced test file may replace the EXIT trap
for f in "$@"; do "$f"; done
