#!/usr/bin/env bash
# Behavior tests for --max-silent-seconds and FM_DURATION_MAX_SILENT_SECS in bin/fm-duration.py.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-duration-max-silent)
export FM_DURATION_TEST_ROOT="$ROOT" FM_DURATION_TEST_TMP="$TMP_ROOT"

"$ROOT/bin/fm-proc-budget.sh" -- python3 - <<'PY'
import contextlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

root = Path(os.environ['FM_DURATION_TEST_ROOT'])
tmp = Path(os.environ['FM_DURATION_TEST_TMP'])
helper = root / 'bin/fm-duration.py'
ledger = tmp / 'durations.jsonl'
workrepo = tmp / 'workrepo'
workrepo.mkdir()
subprocess.run(['git', 'init', '-q', str(workrepo)], check=True)
for name in ('data', 'config', 'state'):
    (tmp / name).mkdir()
(tmp / 'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')

env = dict(
    os.environ,
    FM_DURATION_FILE=str(ledger),
    FM_HOME=str(tmp),
    FM_DATA_OVERRIDE=str(tmp / 'data'),
    FM_CONFIG_OVERRIDE=str(tmp / 'config'),
    FM_STATE_OVERRIDE=str(tmp / 'state'),
    FM_CPU_POOL_DIR=str(tmp / 'cpu-pool'),
)
for k in ('FM_CPU_PASS_HELD', 'FM_TEST_SLOT_HELD', 'FM_TEST_SLOT_PIDS', 'FM_CPU_PASS_TOKENS', 'FM_DURATION_MAX_SILENT_SECS'):
    env.pop(k, None)


def rows():
    if not ledger.exists():
        return []
    return [json.loads(line) for line in ledger.read_text().splitlines() if line.strip()]


# 1a. CPU-spinning silent child is stopped promptly at --max-silent-seconds 2 (run mode).
pid_file = tmp / 'spin-run.pid'
spin_script = (
    'import os, pathlib, sys, time\n'
    'pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n'
    'while True:\n'
    '    end = time.monotonic() + 0.05\n'
    '    while time.monotonic() < end:\n'
    '        pass\n'
    '    time.sleep(0.05)\n'
)
begun = time.monotonic()
res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '2', 'spin.silent', '--',
     sys.executable, '-c', spin_script, str(pid_file)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='120'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
elapsed = time.monotonic() - begun
assert res.returncode == 124, (res.returncode, res.stderr)
assert elapsed < 10, f'silent CPU spinner took too long to stop: {elapsed:.1f}s'
assert 'fm-duration: command produced no output for ' in res.stderr and '(--max-silent-seconds=2)' in res.stderr, res.stderr
snap_match = re.search(r'^max_silent: .*snapshot=([^"]+)"$', res.stderr, re.M)
assert snap_match and Path(snap_match.group(1)).is_file(), res.stderr
assert 'rule: max_silent' in Path(snap_match.group(1)).read_text(), Path(snap_match.group(1)).read_text()
assert any(r.get('event') == 'timeout' and r.get('key') == 'spin.silent' for r in rows()), rows()
child_pid = int(pid_file.read_text())
with contextlib.suppress(ProcessLookupError):
    os.kill(child_pid, 0)
    raise AssertionError(f'silent CPU-spinning child {child_pid} survived --max-silent-seconds stop')

# 1b. Same behavior via FM_DURATION_MAX_SILENT_SECS=2 in keep-going mode (record-free),
# including initial output followed by silence and ignoring SIGTERM until SIGKILL cleanup.
kg_pid_file = tmp / 'spin-kg.pid'
ignore_term_spin = (
    'import os, pathlib, signal, sys, time\n'
    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
    'pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n'
    'print("started", flush=True)\n'
    'while True:\n'
    '    end = time.monotonic() + 0.05\n'
    '    while time.monotonic() < end:\n'
    '        pass\n'
    '    time.sleep(0.05)\n'
)
begun = time.monotonic()
kg_res = subprocess.run(
    [sys.executable, str(helper), 'keep-going', '60', '--',
     sys.executable, '-c', ignore_term_spin, str(kg_pid_file)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='2'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
kg_elapsed = time.monotonic() - begun
assert kg_res.returncode == 124, (kg_res.returncode, kg_res.stderr)
assert 'started\n' == kg_res.stdout, kg_res.stdout
assert kg_elapsed < 12, f'keep-going silent spinner took too long: {kg_elapsed:.1f}s'
assert 'fm-duration: command produced no output for ' in kg_res.stderr and '(--max-silent-seconds=2)' in kg_res.stderr, kg_res.stderr
kg_pid = int(kg_pid_file.read_text())
with contextlib.suppress(ProcessLookupError):
    os.kill(kg_pid, 0)
    raise AssertionError(f'keep-going silent child {kg_pid} survived stop')

# 2. Child emitting periodic output completes 0 under --max-silent-seconds 2 (stdout and stderr).
out_done = tmp / 'periodic.done'
periodic_script = (
    'import pathlib, sys, time\n'
    'for i in range(4):\n'
    '    stream = sys.stdout if i % 2 == 0 else sys.stderr\n'
    '    print(f"tick-{i}", file=stream, flush=True)\n'
    '    time.sleep(0.7)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
ok_run = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '2', 'periodic.ok', '--',
     sys.executable, '-c', periodic_script, str(out_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert ok_run.returncode == 0 and out_done.exists(), (ok_run.returncode, ok_run.stderr)
assert 'tick-0\n' in ok_run.stdout and 'tick-1\n' in ok_run.stderr, (ok_run.stdout, ok_run.stderr)
assert 'max_silent' not in ok_run.stderr, ok_run.stderr

# 3a. Without --max-silent-seconds (default off=0), a silent 2s command completes 0 unchanged.
silent_done = tmp / 'silent-default.done'
silent_ok = subprocess.run(
    [sys.executable, str(helper), 'run', 'silent.default', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(silent_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert silent_ok.returncode == 0 and silent_done.exists(), (silent_ok.returncode, silent_ok.stderr)

# 3b. Explicit --max-silent-seconds 0 disables FM_DURATION_MAX_SILENT_SECS=1.
override_done = tmp / 'silent-override-zero.done'
override_ok = subprocess.run(
    [sys.executable, str(helper), 'keep-going', '--max-silent-seconds', '0', '10', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(override_done)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='1'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert override_ok.returncode == 0 and override_done.exists(), (override_ok.returncode, override_ok.stderr)

# 4. Negative --max-silent-seconds is rejected with exit 2.
bad = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '-1', 'bad.silent', '--', 'true'],
    env=env, cwd=workrepo, capture_output=True, text=True, timeout=15,
)
assert bad.returncode == 2, (bad.returncode, bad.stderr)
PY

pass "fm-duration --max-silent-seconds detects silent zombies while leaving default silent runs unchanged"
