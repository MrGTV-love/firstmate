#!/usr/bin/env bash
# Manual live checks. Usage: manual-checks.sh <worktree> <base-bin-parent> <scratch>
set -u
W=$1 BASE=$2 T=$3
E=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "$T/home" "$T/emptyproc"
now() { python3 -c 'import time;print(time.time())'; }
since() { python3 -c "import time;print(round(time.time()-$1,2))"; }

run() { # <label> <runner> <env assignments...>
  local label=$1 runner=$2 rc=0 s
  shift 2
  : > "$T/calls"
  s=$(now)
  env "$@" FM_TEST_PS_CALLS="$T/calls" FM_DURATION_FILE=off FM_HOME="$T/home" \
    python3 -B "$E/wrap.py" "$runner" keep-going 3 -- /bin/sleep 30 > /dev/null 2> "$T/err" || rc=$?
  echo "$label: rc=$rc ps_table_calls=$(wc -l < "$T/calls" | tr -d ' ') elapsed_s=$(since "$s")"
}

echo "== before/after: keep-going 3 -- /bin/sleep 30 (idle tree); the wrapper counts ps_table calls"
run "base 0e177dda1    " "$BASE/bin/fm-duration.py" FM_TEST_NATIVE=
run "head a42fd8261    " "$W/bin/fm-duration.py" FM_TEST_NATIVE=
run "base 0e177dda1 (2)" "$BASE/bin/fm-duration.py" FM_TEST_NATIVE=
run "head a42fd8261 (2)" "$W/bin/fm-duration.py" FM_TEST_NATIVE=

echo "== FM_PROC_ROOT_OVERRIDE set (an empty directory): the reader must not be used"
printf 'probe with override: '
FM_PROC_ROOT_OVERRIDE="$T/emptyproc" FM_TEST_NATIVE=probe FM_TEST_PS_CALLS="$T/calls" python3 -B "$E/wrap.py" "$W/bin/fm-duration.py"
printf 'probe without override (control): '
FM_TEST_NATIVE=probe FM_TEST_PS_CALLS="$T/calls" python3 -B "$E/wrap.py" "$W/bin/fm-duration.py"
run "head + override   " "$W/bin/fm-duration.py" FM_TEST_NATIVE= FM_PROC_ROOT_OVERRIDE="$T/emptyproc"

echo "== unwrapped CLI at head, no wrapper"
cd "$W"
s=$(now); rc=0
FM_DURATION_FILE=off FM_HOME="$T/home" python3 -B bin/fm-duration.py keep-going 3 -- /bin/sleep 30 || rc=$?
echo "idle unwrapped: rc=$rc elapsed_s=$(since "$s")"
s=$(now); rc=0
FM_DURATION_FILE=off FM_HOME="$T/home" python3 -B bin/fm-duration.py keep-going 3 -- python3 -c 'import time
end = time.monotonic() + 7
while time.monotonic() < end:
    pass' || rc=$?
echo "busy unwrapped: rc=$rc elapsed_s=$(since "$s")"

echo "== cost of one sample at head"
python3 -B "$E/sample-cost.py" "$W/bin/fm-duration.py"
