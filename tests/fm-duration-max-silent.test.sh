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

# 1b. FM_DURATION_MAX_SILENT_SECS=2 in keep-going mode stops a silent child after initial output;
# when that child sleeps ignoring SIGTERM, existing no_progress cleanup escalates to SIGKILL.
kg_pid_file = tmp / 'sleep-kg.pid'
ignore_term_sleep = (
    'import os, pathlib, signal, sys, time\n'
    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
    'pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n'
    'print("started", flush=True)\n'
    'while True:\n'
    '    time.sleep(0.2)\n'
)
begun = time.monotonic()
kg_res = subprocess.run(
    [sys.executable, str(helper), 'keep-going', '2', '--',
     sys.executable, '-c', ignore_term_sleep, str(kg_pid_file)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='2'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
kg_elapsed = time.monotonic() - begun
assert kg_res.returncode == 124, (kg_res.returncode, kg_res.stderr)
assert 'started\n' == kg_res.stdout, kg_res.stdout
assert kg_elapsed < 15, f'keep-going silent sleeper took too long: {kg_elapsed:.1f}s'
assert 'fm-duration: command produced no output for ' in kg_res.stderr and '(--max-silent-seconds=2)' in kg_res.stderr, kg_res.stderr
kg_pid = int(kg_pid_file.read_text())
with contextlib.suppress(ProcessLookupError):
    os.kill(kg_pid, 0)
    raise AssertionError(f'keep-going silent child {kg_pid} survived stop')

# 1c. Productive CPU-making silent cleanup after max_silent SIGTERM is NOT killed by max_silent.
cleanup_done = tmp / 'cleanup.done'
cleanup_script = (
    'import pathlib, signal, sys, time\n'
    'stop = False\n'
    'def on_term(_sig, _frame):\n'
    '    global stop\n'
    '    stop = True\n'
    'signal.signal(signal.SIGTERM, on_term)\n'
    'while not stop:\n'
    '    end = time.monotonic() + 0.05\n'
    '    while time.monotonic() < end:\n'
    '        pass\n'
    '    time.sleep(0.05)\n'
    '# Silent CPU-making cleanup longer than max_silent (1s) but under keep-going no_progress (10s).\n'
    'clean_end = time.monotonic() + 2.2\n'
    'while time.monotonic() < clean_end:\n'
    '    pass\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
cleanup_res = subprocess.run(
    [sys.executable, str(helper), 'keep-going', '--max-silent-seconds', '1', '10', '--',
     sys.executable, '-c', cleanup_script, str(cleanup_done)],
    env=env, cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert cleanup_res.returncode == 124, (cleanup_res.returncode, cleanup_res.stderr)
assert 'fm-duration: command produced no output for ' in cleanup_res.stderr, cleanup_res.stderr
assert cleanup_done.exists(), 'productive silent CPU cleanup was killed before finishing'

# 2a. Slow CPU sampling never causes a false max_silent trip when output arrived while sampling ran.
slow_sampler_wrapper = tmp / 'slow-sampler-wrapper.py'
slow_sampler_wrapper.write_text(
    'import importlib.util, sys, time\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'real_tree_cpu = module.tree_cpu\n'
    'calls = [0]\n'
    'def slow_tree_cpu(pid, observed):\n'
    '    calls[0] += 1\n'
    '    if calls[0] == 1:\n'
    '        time.sleep(2.2)\n'
    '    return real_tree_cpu(pid, observed)\n'
    'module.tree_cpu = slow_tree_cpu\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
slow_sampler_done = tmp / 'slow-sampler.done'
slow_sampler_child = (
    'import pathlib, sys, time\n'
    'for i in range(4):\n'
    '    time.sleep(0.7)\n'
    '    print(f"hb-{i}", flush=True)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
slow_sampler_res = subprocess.run(
    [sys.executable, str(slow_sampler_wrapper), str(helper), 'keep-going', '--max-silent-seconds', '1.5', '10', '--',
     sys.executable, '-c', slow_sampler_child, str(slow_sampler_done)],
    env=env, cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert slow_sampler_res.returncode == 0 and slow_sampler_done.exists(), (slow_sampler_res.returncode, slow_sampler_res.stderr)
assert 'hb-0\n' in slow_sampler_res.stdout and 'max_silent' not in slow_sampler_res.stderr, (slow_sampler_res.stdout, slow_sampler_res.stderr)

# 2b. Wedged CPU sampler that never returns cannot prevent max_silent from stopping a silent child.
wedged_sampler_wrapper = tmp / 'wedged-sampler-wrapper.py'
wedged_sampler_wrapper.write_text(
    'import importlib.util, sys, threading\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'stuck = threading.Event()\n'
    'module.tree_cpu = lambda pid, observed: (stuck.wait(), (None, False))[1]\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
begun = time.monotonic()
wedged_res = subprocess.run(
    [sys.executable, str(wedged_sampler_wrapper), str(helper), 'keep-going', '--max-silent-seconds', '1.5', '10', '--',
     'sleep', '30'],
    env=env, cwd=workrepo, capture_output=True, text=True, timeout=15,
)
wedged_elapsed = time.monotonic() - begun
assert wedged_res.returncode == 124 and wedged_elapsed < 8, (wedged_res.returncode, wedged_elapsed, wedged_res.stderr)
assert 'fm-duration: command produced no output for ' in wedged_res.stderr, wedged_res.stderr

# 3. Child emitting periodic output completes 0 under --max-silent-seconds 2 (stdout and stderr).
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

# 4a. Without --max-silent-seconds (default off=0), a silent 2s command completes 0 unchanged.
silent_done = tmp / 'silent-default.done'
silent_ok = subprocess.run(
    [sys.executable, str(helper), 'run', 'silent.default', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(silent_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert silent_ok.returncode == 0 and silent_done.exists(), (silent_ok.returncode, silent_ok.stderr)

# 4b. Explicit --max-silent-seconds 0 disables FM_DURATION_MAX_SILENT_SECS=1.
override_done = tmp / 'silent-override-zero.done'
override_ok = subprocess.run(
    [sys.executable, str(helper), 'keep-going', '--max-silent-seconds', '0', '10', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(override_done)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='1'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert override_ok.returncode == 0 and override_done.exists(), (override_ok.returncode, override_ok.stderr)

# 5. Negative --max-silent-seconds is rejected with exit 2.
bad = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '-1', 'bad.silent', '--', 'true'],
    env=env, cwd=workrepo, capture_output=True, text=True, timeout=15,
)
assert bad.returncode == 2, (bad.returncode, bad.stderr)
PY

pass "fm-duration --max-silent-seconds detects silent zombies while preserving cleanup and sampler bounds"
