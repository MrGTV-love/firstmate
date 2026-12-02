#!/usr/bin/env bash
# A root pid that is not in the process table. Usage: absent-root.sh <worktree> <base-bin-parent> <scratch>
set -u
W=$1 BASE=$2 T=$3
E=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "$T/home"
/bin/sleep 0.2 &
GONE=$!
wait "$GONE"
echo "absent root pid: $GONE"

check() { # <label> <runner>
  local rc=0
  : > "$T/calls"
  rm -f "$T/record"
  FM_TEST_NATIVE= FM_TEST_PS_CALLS="$T/calls" FM_DURATION_FILE=off FM_HOME="$T/home" \
    python3 -B "$E/wrap.py" "$2" progress-check "$T/record" "$GONE" 2 > "$T/out" 2> "$T/err" || rc=$?
  echo "$1 progress-check: rc=$rc ps_table_calls=$(wc -l < "$T/calls" | tr -d ' ') stdout=[$(tr '\n' ' ' < "$T/out")] stderr=[$(tr '\n' ' ' < "$T/err")]"
}
check "base 0e177dda1" "$BASE/bin/fm-duration.py"
check "head a42fd8261" "$W/bin/fm-duration.py"

python3 -B - "$W/bin/fm-duration.py" "$GONE" <<'PY'
import importlib.util, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
print('direct native_tree_rows(absent pid):', m.native_tree_rows(int(sys.argv[2])))
print('direct native_tree_rows(own pid) is None (control):', m.native_tree_rows(os.getpid()) is None)
PY
