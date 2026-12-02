#!/usr/bin/env bash
# The process-tree CPU sample on macOS starts no process when the tree can be read
# in this process, and is the ps sample in every other case. Each case runs the real
# keep-going entry point; the count is of ps_table calls, the only door to ps for a
# sample, taken by a wrapper around the loaded runner. A ps shim cannot count here:
# a ps that is not the system's is itself one of the cases that selects the ps sample.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-duration-native-sample)
RUNNER="$ROOT/bin/fm-duration.py"
WRAP="$TMP_ROOT/wrap.py"
CALLS="$TMP_ROOT/ps-calls"
FAILED=0

cat > "$WRAP" <<'PY'
import importlib.util, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules['fm_duration'] = module
spec.loader.exec_module(module)
mode = os.environ.get('FM_TEST_NATIVE', '')
asked = module.ps_table
def ps_table(*args, **kwargs):
    with open(os.environ['FM_TEST_PS_CALLS'], 'a') as log:
        log.write('ps\n')
    return asked(*args, **kwargs)
module.ps_table = ps_table
if mode == 'probe':
    rows = module.native_tree_rows(os.getpid())
    print('rows' if rows is not None else 'none', 'loaded' if module.NATIVE_ROWS['module'] is not None else 'unloaded')
    sys.exit(0)
if mode == 'off':
    module.native_tree_rows = lambda pid: None
elif mode == 'loadfail':
    module.PROC_INFO = module.PROC_INFO.with_name('no-such-helper.py')
elif mode in ('unreadable', 'partial'):
    module.native_tree_rows(os.getpid())
    info = module.NATIVE_ROWS['module']
    if mode == 'partial':
        def torn():
            raise OSError('process table read is not a whole number of records')
        info.kinfo_table = torn
    else:
        read, me = info.cpu_ticks, os.getpid()
        def cpu_ticks(pid):
            # The runner's own rows stay readable; a member of the command's tree does not.
            if pid != me:
                raise LookupError(pid)
            return read(pid)
        info.cpu_ticks = cpu_ticks
sys.argv = sys.argv[1:]
sys.exit(module.main())
PY

# keep_going <mode> <limit> <command...>: sets RC and PS_CALLS.
keep_going() {
  local mode=$1 limit=$2
  shift 2
  : > "$CALLS"
  RC=0
  FM_TEST_NATIVE=$mode FM_TEST_PS_CALLS=$CALLS FM_DURATION_FILE=off FM_HOME="$TMP_ROOT/home" \
    python3 -B "$WRAP" "$RUNNER" keep-going "$limit" -- "$@" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" || RC=$?
  PS_CALLS=$(wc -l < "$CALLS" | tr -d ' ')
}

# max_silent <mode> <limit> <command...>: the same through run's sampler thread.
max_silent() {
  local mode=$1 limit=$2
  shift 2
  : > "$CALLS"
  RC=0
  FM_TEST_NATIVE=$mode FM_TEST_PS_CALLS=$CALLS FM_DURATION_FILE=off FM_HOME="$TMP_ROOT/home" \
    python3 -B "$WRAP" "$RUNNER" run --max-silent-seconds "$limit" native-sample.test -- "$@" \
    > "$TMP_ROOT/out" 2> "$TMP_ROOT/err" || RC=$?
  PS_CALLS=$(wc -l < "$CALLS" | tr -d ' ')
}

check() {  # <description> <test...>
  local what=$1
  shift
  if "$@"; then
    pass "$what"
  else
    printf 'not ok - %s (rc=%s ps_calls=%s)\n' "$what" "$RC" "$PS_CALLS" >&2
    FAILED=1
  fi
}

mkdir -p "$TMP_ROOT/home"
BUSY='import time
end = time.monotonic() + 7
while time.monotonic() < end:
    pass'
ZOMBIE='import os, time
if os.fork() == 0:
    os._exit(0)
time.sleep(30)'

if [ "$(uname -s)" != Darwin ] || [ "$(command -v ps)" != /bin/ps ]; then
  # A host with /proc, or with its own ps first on PATH, never asks the in-process reader.
  PROBE=$(FM_TEST_NATIVE=probe FM_TEST_PS_CALLS=$CALLS python3 -B "$WRAP" "$RUNNER")
  RC=0 PS_CALLS=0
  check "the in-process reader is not used here ($PROBE)" [ "$PROBE" = 'none unloaded' ]
  exit "$FAILED"
fi

keep_going '' 3 /bin/sleep 30
check 'an idle tree stops at its limit' [ "$RC" = 124 ]
check 'the idle tree was sampled without a ps start' [ "$PS_CALLS" = 0 ]

keep_going '' 3 python3 -c "$BUSY"
check 'a tree that burns CPU is not stopped' [ "$RC" = 0 ]
check 'the busy tree was sampled without a ps start' [ "$PS_CALLS" = 0 ]

# Sensitivity control: without the reader the same run must ask ps, so the zero above is the reader's doing.
keep_going off 3 /bin/sleep 30
check 'control: with the reader off the idle tree still stops' [ "$RC" = 124 ]
check 'control: with the reader off the samples start ps' [ "$PS_CALLS" -ge 1 ]

keep_going unreadable 3 /bin/sleep 30
check 'a member that cannot be read sends the sample to ps' [ "$PS_CALLS" -ge 1 ]
check 'the tree with an unreadable member still stops at its limit' [ "$RC" = 124 ]

keep_going unreadable 3 python3 -c "$BUSY"
check 'a busy tree with an unreadable member is not stopped' [ "$RC" = 0 ]

keep_going partial 3 /bin/sleep 30
check 'a table read that is not whole sends the sample to ps' [ "$PS_CALLS" -ge 1 ]
check 'the idle tree still stops after a torn table read' [ "$RC" = 124 ]

keep_going loadfail 3 /bin/sleep 30
check 'a helper that cannot be loaded sends the sample to ps' [ "$PS_CALLS" -ge 1 ]
check 'the idle tree still stops without the helper' [ "$RC" = 124 ]

keep_going '' 3 python3 -c "$ZOMBIE"
check 'a zombie member sends the sample to ps' [ "$PS_CALLS" -ge 1 ]
check 'the tree with a zombie member still stops at its limit' [ "$RC" = 124 ]

max_silent '' 3 /bin/sleep 30
check 'a silent tree under run --max-silent-seconds stops at its limit' [ "$RC" = 124 ]
check 'the sampler thread sampled it without a ps start' [ "$PS_CALLS" = 0 ]
max_silent off 3 /bin/sleep 30
check 'control: with the reader off the sampler thread starts ps' [ "$PS_CALLS" -ge 1 ]

mkdir -p "$TMP_ROOT/shim"
cat > "$TMP_ROOT/shim/ps" <<SH
#!/bin/sh
echo shim >> "$TMP_ROOT/shim-calls"
exec /bin/ps "\$@"
SH
chmod +x "$TMP_ROOT/shim/ps"
: > "$TMP_ROOT/shim-calls"
PATH="$TMP_ROOT/shim:$PATH" keep_going '' 3 /bin/sleep 30
check 'a ps of the caller first on PATH is asked for the sample' [ "$PS_CALLS" -ge 1 ]
check 'that ps ran' [ -s "$TMP_ROOT/shim-calls" ]
check 'the idle tree still stops under that ps' [ "$RC" = 124 ]

# The in-process rows name the same processes, parents and start identities as ps.
EQUAL=$(python3 -B - "$RUNNER" <<'PY'
import importlib.util, os, subprocess, sys, time
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
kids = [subprocess.Popen(['/bin/sleep', '30']), subprocess.Popen(['/bin/sh', '-c', '/bin/sleep 30; :'])]
try:
    time.sleep(0.5)
    rows, table = module.native_tree_rows(kids[1].pid), module.ps_table()
    if rows is None or table is None:
        print('unread')
    else:
        wrong = [pid for pid in rows if pid not in table or rows[pid][0] != table[pid][0] or rows[pid][2] != table[pid][2]]
        # The sh and its sleep: two rows, and the CPU sum of this idle tree equals base's ps and libproc sum.
        base, _ = module.tree_cpu_from_table(kids[1].pid, table, {}, module.darwin_cpu_reader())
        here, _ = module.tree_cpu_from_table(kids[1].pid, rows, {}, None)
        same = base is not None and abs(base - here) < 0.011
        print('equal' if not wrong and len(rows) == 2 and same else f'differ {wrong} rows={len(rows)} base={base} here={here}')
finally:
    for kid in kids:
        kid.kill()
PY
)
RC=0 PS_CALLS=0
check "in-process rows equal the ps rows for a live tree ($EQUAL)" [ "$EQUAL" = equal ]

exit "$FAILED"
