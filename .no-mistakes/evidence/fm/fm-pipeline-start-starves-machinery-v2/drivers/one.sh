#!/usr/bin/env bash
# Run one fm-cpu-pass python test under the repo's tests/lib.sh environment.
set -u
cd "$1"
. tests/lib.sh
unset FM_CPU_PASS_HELD FM_CPU_PASS_TOKENS FM_CPU_POOL_DIR FM_TEST_SLOT_HELD FM_TEST_SLOT_PIDS
TMP_ROOT=$(fm_test_tmproot fm-cpu-pass-one)
REAL_PYTHON=$(python3 -c 'import sys; print(sys.executable)')
script=$2; shift 2
if [ "$script" = tests/fm-cpu-pass-attribution.py ]; then
  python3 "$ROOT/$script" "$ROOT" "$TMP_ROOT"
else
  python3 "$ROOT/$script" "$ROOT" "$TMP_ROOT" "$REAL_PYTHON"
fi
rc=$?
echo "rc=$rc"
fm_test_cleanup 2>/dev/null || true
exit $rc
