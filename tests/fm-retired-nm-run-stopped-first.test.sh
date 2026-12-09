#!/usr/bin/env bash
# Retirement test for nm-run-stopped-first: --mode no-mistakes and
# bin/fm-nm-run-lib.sh are retired, so bin/fm-teardown.sh no longer aborts or
# refuses on parked no-mistakes runs, and ship dispatch refuses --mode no-mistakes.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ ! -e "$ROOT/bin/fm-nm-run-lib.sh" ] || fail "bin/fm-nm-run-lib.sh must be removed"
[ ! -e "$ROOT/bin/fm-pipeline-spend.sh" ] || fail "bin/fm-pipeline-spend.sh must be removed"
pass "retired no-mistakes run-lib and pipeline-spend scripts are absent"

out=$("$ROOT/bin/fm-brief.sh" t1 proj --mode no-mistakes 2>&1) && fail "fm-brief.sh accepted retired --mode no-mistakes"
assert_contains "$out" "has been retired" "fm-brief.sh refusal must report --mode no-mistakes retired"
pass "fm-brief.sh refuses retired --mode no-mistakes"
