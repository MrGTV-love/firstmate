#!/usr/bin/env bash
# Behavior tests for --max-silent-seconds and FM_DURATION_MAX_SILENT_SECS in bin/fm-duration.py run.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-duration-max-silent)
export FM_DURATION_TEST_ROOT="$ROOT" FM_DURATION_TEST_TMP="$TMP_ROOT"

"$ROOT/bin/fm-proc-budget.sh" -- python3 - <<'PY'
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import socket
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


# 1a. CPU-spinning silent child is stopped promptly near --max-silent-seconds 1.5 (not doubled to ~3s).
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
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'spin.silent', '--',
     sys.executable, '-c', spin_script, str(pid_file)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='120'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
elapsed = time.monotonic() - begun
assert res.returncode == 124, (res.returncode, res.stderr)
assert 1.3 <= elapsed < 6.0, f'initial silence window drifted (expected ~1.5s + snapshot): {elapsed:.2f}s'
assert 'fm-duration: command produced no output for ' in res.stderr and '(--max-silent-seconds=1.5)' in res.stderr, res.stderr
snap_match = re.search(r'^max_silent: .*snapshot=([^"]+)"$', res.stderr, re.M)
assert snap_match and Path(snap_match.group(1)).is_file(), res.stderr
snap_text = Path(snap_match.group(1)).read_text()
assert 'rule: max_silent' in snap_text, snap_text
silent_match = re.search(r'^silent_secs: ([0-9.]+)$', snap_text, re.M)
assert silent_match and 1.4 <= float(silent_match.group(1)) <= 2.3, snap_text
assert any(r.get('event') == 'timeout' and r.get('key') == 'spin.silent' for r in rows()), rows()
child_pid = int(pid_file.read_text())
with contextlib.suppress(ProcessLookupError):
    os.kill(child_pid, 0)
    raise AssertionError(f'silent CPU-spinning child {child_pid} survived --max-silent-seconds stop')

# 1b. FM_DURATION_MAX_SILENT_SECS=1 on run: a SIGTERM-ignoring CPU spinner is bounded by run's absolute cleanup.
ign_pid_file = tmp / 'spin-ign.pid'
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
ign_res = subprocess.run(
    [sys.executable, str(helper), 'run', 'spin.ignore-term', '--',
     sys.executable, '-c', ignore_term_spin, str(ign_pid_file)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='1', FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='4'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
ign_elapsed = time.monotonic() - begun
assert ign_res.returncode == 124, (ign_res.returncode, ign_res.stderr)
assert 'started\n' == ign_res.stdout, ign_res.stdout
assert ign_elapsed < 10, f'SIGTERM-ignoring silent spinner survived absolute cleanup: {ign_elapsed:.1f}s'
assert 'fm-duration: command produced no output for ' in ign_res.stderr and '(--max-silent-seconds=1)' in ign_res.stderr, ign_res.stderr
ign_pid = int(ign_pid_file.read_text())
with contextlib.suppress(ProcessLookupError):
    os.kill(ign_pid, 0)
    raise AssertionError(f'SIGTERM-ignoring spinner {ign_pid} survived stop')

# 1c. Productive CPU-making silent cleanup after max_silent SIGTERM finishes when under run's absolute limit.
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
    'clean_end = time.monotonic() + 2.2\n'
    'while time.monotonic() < clean_end:\n'
    '    pass\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
cleanup_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1', 'spin.cleanup', '--',
     sys.executable, '-c', cleanup_script, str(cleanup_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='10'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert cleanup_res.returncode == 124, (cleanup_res.returncode, cleanup_res.stderr)
assert 'fm-duration: command produced no output for ' in cleanup_res.stderr, cleanup_res.stderr
assert cleanup_done.exists(), 'productive silent CPU cleanup was killed before finishing'

# 1d. Hung SIGTERM-ignoring ps + SIGTERM-ignoring sleeping child still trigger cleanup SIGKILL via kernel probe and reap ps.
hang_ps_ign_bin = tmp / 'hang-ps-ign-bin'
hang_ps_ign_bin.mkdir()
hang_ps_pid_file = tmp / 'hang-ps-ign.pid'
hang_ps_ign = hang_ps_ign_bin / 'ps'
hang_ps_ign.write_text(
    f'#!{sys.executable}\n'
    'import os, pathlib, signal, time\n'
    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
    f'pathlib.Path({str(hang_ps_pid_file)!r}).write_text(str(os.getpid()))\n'
    'time.sleep(30)\n'
)
hang_ps_ign.chmod(0o755)
ignore_term_sleep = (
    'import os, pathlib, signal, sys, time\n'
    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
    'pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n'
    'time.sleep(60)\n'
)
ign_hang_child_pid = tmp / 'ign-hang-child.pid'
begun = time.monotonic()
ign_hang_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1', 'ps.hang.ign-child', '--',
     sys.executable, '-c', ignore_term_sleep, str(ign_hang_child_pid)],
    env=dict(
        env,
        PATH=f'{hang_ps_ign_bin}:{env["PATH"]}',
        FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'),
        FM_DURATION_NO_PROGRESS_SECS='2',
    ),
    cwd=workrepo, capture_output=True, text=True, timeout=20,
)
ign_hang_elapsed = time.monotonic() - begun
assert ign_hang_res.returncode == 124 and ign_hang_elapsed < 10, (
    ign_hang_res.returncode, ign_hang_elapsed, ign_hang_res.stderr,
)
assert 'fm-duration: command produced no output for ' in ign_hang_res.stderr, ign_hang_res.stderr
with contextlib.suppress(ProcessLookupError):
    os.kill(int(ign_hang_child_pid.read_text()), 0)
    raise AssertionError('SIGTERM-ignoring sleeping child survived cleanup SIGKILL under hung ps')
if hang_ps_pid_file.exists():
    with contextlib.suppress(ProcessLookupError):
        os.kill(int(hang_ps_pid_file.read_text()), 0)
        raise AssertionError('hung SIGTERM-ignoring ps survived kill_active_ps SIGKILL')

# 1e. Slow ps (3.0s > FM_DURATION_NO_PROGRESS_SECS=2) does NOT SIGKILL a 4.5s CPU-active cleanup after SIGTERM.
slow_ps_bin = tmp / 'slow-ps-bin'
slow_ps_bin.mkdir()
slow_ps = slow_ps_bin / 'ps'
slow_ps.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(3.0)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
slow_ps.chmod(0o755)
slow_ps_env = dict(env, PATH=f'{slow_ps_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))

slow_np2_clean_done = tmp / 'slow-ps-np2-cleanup.done'
slow_np2_clean_script = cleanup_script.replace('time.monotonic() + 2.2', 'time.monotonic() + 4.5')
slow_np2_clean_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1', 'ps.slow.np2.cleanup', '--',
     sys.executable, '-c', slow_np2_clean_script, str(slow_np2_clean_done)],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='2', FM_DURATION_ABSOLUTE_SECS='20'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert slow_np2_clean_res.returncode == 124 and slow_np2_clean_done.exists(), (
    slow_np2_clean_res.returncode, slow_np2_clean_res.stderr,
)
assert 'fm-duration: command produced no output for ' in slow_np2_clean_res.stderr, slow_np2_clean_res.stderr
assert 'cpu_telemetry_unavailable' not in slow_np2_clean_res.stderr, slow_np2_clean_res.stderr

# 2a. Slow ps (3s) does NOT trigger blind telemetry when max_silent == 0 (timeout=None) or max_silent > 0 (budget >= 10s),
# while a genuinely hung ps (30s) is still bounded so max_silent + trip snapshot complete promptly.

# With max_silent=0 and 3s ps, a sleeping child is still stopped by no_progress once the slow ps sample finishes (not blinded!).
slow_ps_stall = subprocess.run(
    [sys.executable, str(helper), 'run', 'ps.slow.default', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='30'),
    cwd=workrepo, capture_output=True, text=True, timeout=20,
)
assert slow_ps_stall.returncode == 124 and 'no_progress' in slow_ps_stall.stderr, (slow_ps_stall.returncode, slow_ps_stall.stderr)
assert 'cpu_telemetry_unavailable' not in slow_ps_stall.stderr, slow_ps_stall.stderr

# With max_silent=1.5 and a genuinely hung ps (30s), ps_budget bounds ps and stops the silent child cleanly.
hang_ps_bin = tmp / 'hang-ps-bin'
hang_ps_bin.mkdir()
hang_ps = hang_ps_bin / 'ps'
hang_ps.write_text(f'#!{sys.executable}\nimport time\ntime.sleep(30)\n')
hang_ps.chmod(0o755)
hang_ps_env = dict(env, PATH=f'{hang_ps_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))
begun = time.monotonic()
ps_hang_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'ps.hang.stop', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=dict(hang_ps_env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
ps_hang_elapsed = time.monotonic() - begun
assert ps_hang_res.returncode == 124 and ps_hang_elapsed < 22, (ps_hang_res.returncode, ps_hang_elapsed, ps_hang_res.stderr)
assert 'fm-duration: command produced no output for ' in ps_hang_res.stderr, ps_hang_res.stderr

# 2b. Slow ps (2.2s) neither causes false max_silent trips during heartbeats nor hides an intervening silent gap.
slow_ps_mid_bin = tmp / 'slow-ps-mid-bin'
slow_ps_mid_bin.mkdir()
slow_ps_mid = slow_ps_mid_bin / 'ps'
slow_ps_mid.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(2.2)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
slow_ps_mid.chmod(0o755)
slow_ps_mid_env = dict(env, PATH=f'{slow_ps_mid_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))

slow_sampler_done = tmp / 'slow-sampler.done'
slow_sampler_child = (
    'import pathlib, sys, time\n'
    'for i in range(4):\n'
    '    time.sleep(0.7)\n'
    '    print(f"hb-{i}", flush=True)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
slow_sampler_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'slow.sampler', '--',
     sys.executable, '-c', slow_sampler_child, str(slow_sampler_done)],
    env=dict(slow_ps_mid_env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert slow_sampler_res.returncode == 0 and slow_sampler_done.exists(), (slow_sampler_res.returncode, slow_sampler_res.stderr)
assert 'hb-0\n' in slow_sampler_res.stdout and 'max_silent' not in slow_sampler_res.stderr, (slow_sampler_res.stdout, slow_sampler_res.stderr)

slow_ps_gap_bin = tmp / 'slow-ps-gap-bin'
slow_ps_gap_bin.mkdir()
slow_ps_gap = slow_ps_gap_bin / 'ps'
slow_ps_gap.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(1.1)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
slow_ps_gap.chmod(0o755)
slow_ps_gap_env = dict(env, PATH=f'{slow_ps_gap_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))

gap_done = tmp / 'slow-ps-gap.done'
gap_child = (
    'import pathlib, sys, time\n'
    'time.sleep(0.4)\n'
    'print("a", flush=True)\n'
    'time.sleep(1.7)\n'
    'print("b", flush=True)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
gap_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'slow.ps.gap', '--',
     sys.executable, '-c', gap_child, str(gap_done)],
    env=dict(slow_ps_gap_env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=20,
)
assert gap_res.returncode == 124 and not gap_done.exists(), (gap_res.returncode, gap_res.stdout, gap_res.stderr)
assert 'a\n' in gap_res.stdout and 'b' not in gap_res.stdout, (gap_res.stdout, gap_res.stderr)
assert 'fm-duration: command produced no output for ' in gap_res.stderr, gap_res.stderr

# 2c. Slow ps (3s) cannot hide a 2.2s silence interval before a late print under --max-silent-seconds 1.5.
late_done = tmp / 'late-print.done'
begun = time.monotonic()
late_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'ps.slow.hide', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2.2); print("late", flush=True); pathlib.Path(sys.argv[1]).touch()', str(late_done)],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=20,
)
late_elapsed = time.monotonic() - begun
assert late_res.returncode == 124 and not late_done.exists(), (late_res.returncode, late_res.stdout, late_res.stderr)
assert 'late' not in late_res.stdout and late_elapsed < 10, (late_elapsed, late_res.stdout, late_res.stderr)
assert 'fm-duration: command produced no output for ' in late_res.stderr, late_res.stderr

# 2d. Slow valid ps (3s) with --max-silent-seconds 120 neither blinds no_progress nor stops CPU-active cleanup.
begun = time.monotonic()
slow_np_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '120', 'ps.slow.noprogress', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='4', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=25,
)
slow_np_elapsed = time.monotonic() - begun
assert slow_np_res.returncode == 124 and slow_np_elapsed < 14, (slow_np_res.returncode, slow_np_elapsed, slow_np_res.stderr)
assert 'no_progress:' in slow_np_res.stderr and 'max_silent:' not in slow_np_res.stderr, slow_np_res.stderr
assert 'cpu_telemetry_unavailable' not in slow_np_res.stderr, slow_np_res.stderr

slow_clean_done = tmp / 'slow-ps-cleanup.done'
slow_clean_script = cleanup_script.replace('time.monotonic() + 2.2', 'time.monotonic() + 5.0')
slow_clean_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1', 'ps.slow.cleanup', '--',
     sys.executable, '-c', slow_clean_script, str(slow_clean_done)],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='4', FM_DURATION_ABSOLUTE_SECS='15'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert slow_clean_res.returncode == 124 and slow_clean_done.exists(), (slow_clean_res.returncode, slow_clean_res.stderr)
assert 'cpu_telemetry_unavailable' not in slow_clean_res.stderr, slow_clean_res.stderr

# 2e. Slow /proc scan (proc_table taking 1.6s or 10s) neither blocks output relay nor suspends post-SIGTERM absolute cleanup SIGKILL.
slow_proc_wrapper = tmp / 'slow-proc-wrapper.py'
slow_proc_wrapper.write_text(
    'import importlib.util, os, sys, time\n'
    'delay = float(os.environ.get("FM_TEST_PROC_SLEEP", "1.6"))\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'def slow_proc_table(pid):\n'
    '    time.sleep(delay)\n'
    '    return {pid: (1, 0.0, ("proc", "1"), False)}\n'
    'module.proc_table = slow_proc_table\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
slow_proc_done = tmp / 'slow-proc.done'
slow_proc_child = (
    'import pathlib, sys, time\n'
    'for i in range(10):\n'
    '    time.sleep(0.2)\n'
    '    print(f"p-{i}", flush=True)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
slow_proc_res = subprocess.run(
    [sys.executable, str(slow_proc_wrapper), str(helper), 'run', '--max-silent-seconds', '1.0', 'proc.slow.ok', '--',
     sys.executable, '-c', slow_proc_child, str(slow_proc_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=20,
)
assert slow_proc_res.returncode == 0 and slow_proc_done.exists(), (slow_proc_res.returncode, slow_proc_res.stderr)
assert 'p-9\n' in slow_proc_res.stdout and 'max_silent' not in slow_proc_res.stderr, (slow_proc_res.stdout, slow_proc_res.stderr)

slow_proc_abs_pid = tmp / 'slow-proc-abs.pid'
begun = time.monotonic()
slow_proc_abs = subprocess.run(
    [sys.executable, str(slow_proc_wrapper), str(helper), 'run', '--max-silent-seconds', '1.0', 'proc.slow.abs-cleanup', '--',
     sys.executable, '-c', ignore_term_sleep, str(slow_proc_abs_pid)],
    env=dict(env, FM_TEST_PROC_SLEEP='10.0', FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='2'),
    cwd=workrepo, capture_output=True, text=True, timeout=15,
)
slow_proc_abs_elapsed = time.monotonic() - begun
assert slow_proc_abs.returncode == 124 and 2.5 <= slow_proc_abs_elapsed < 6.5, (slow_proc_abs.returncode, slow_proc_abs_elapsed, slow_proc_abs.stderr)
assert 'max_silent:' in slow_proc_abs.stderr, slow_proc_abs.stderr
with contextlib.suppress(ProcessLookupError):
    os.kill(int(slow_proc_abs_pid.read_text()), 0)
    raise AssertionError('SIGTERM-ignoring child survived 2s cleanup absolute limit under 10s proc_table scan')

# 2f. ps closing stdout immediately and hanging (SIGTERM-ignored) never blocks max_silent and is reaped on exit.
eof_hang_bin = tmp / 'eof-hang-ps-bin'
eof_hang_bin.mkdir()
eof_hang_pid = tmp / 'eof-hang-ps.pid'
eof_hang_ps = eof_hang_bin / 'ps'
eof_hang_ps.write_text(
    f'#!{sys.executable}\n'
    'import os, pathlib, signal, sys, time\n'
    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
    f'pathlib.Path({str(eof_hang_pid)!r}).write_text(str(os.getpid()))\n'
    'os.close(1)\n'
    'time.sleep(30)\n'
)
eof_hang_ps.chmod(0o755)
begun = time.monotonic()
eof_hang_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'ps.eof.hang', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=dict(env, PATH=f'{eof_hang_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'),
             FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=15,
)
eof_hang_elapsed = time.monotonic() - begun
assert eof_hang_res.returncode == 124 and eof_hang_elapsed < 8, (eof_hang_res.returncode, eof_hang_elapsed, eof_hang_res.stderr)
assert 'fm-duration: command produced no output for ' in eof_hang_res.stderr, eof_hang_res.stderr
if eof_hang_pid.exists():
    with contextlib.suppress(ProcessLookupError):
        os.kill(int(eof_hang_pid.read_text()), 0)
        raise AssertionError('EOF-then-hang ps survived kill_active_ps SIGKILL')

# 2g (S1). Valid 11s ps (>10s) with --max-silent-seconds 120 is NOT cut off and still stops idle child via no_progress.
ps11_bin = tmp / 'ps11-bin'
ps11_bin.mkdir()
ps11 = ps11_bin / 'ps'
ps11.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(11.0)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
ps11.chmod(0o755)
ps11_env = dict(env, PATH=f'{ps11_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))
begun = time.monotonic()
ps11_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '120', 'ps.11s.noprogress', '--',
     sys.executable, '-c', 'import time; time.sleep(90)'],
    env=dict(ps11_env, FM_DURATION_NO_PROGRESS_SECS='13', FM_DURATION_ABSOLUTE_SECS='120'),
    cwd=workrepo, capture_output=True, text=True, timeout=70,
)
ps11_elapsed = time.monotonic() - begun
assert ps11_res.returncode == 124 and ps11_elapsed < 60, (ps11_res.returncode, ps11_elapsed, ps11_res.stderr)
assert 'no_progress:' in ps11_res.stderr and 'max_silent:' not in ps11_res.stderr, ps11_res.stderr
assert 'cpu_telemetry_unavailable' not in ps11_res.stderr, ps11_res.stderr

# 2h (C2). --max-silent-seconds 10, no_progress=2, 2.5s slow ps: CPU-burning child after initial print completes 0.
ps25_bin = tmp / 'ps25-bin'
ps25_bin.mkdir()
ps25 = ps25_bin / 'ps'
ps25.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(2.5)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
ps25.chmod(0o755)
ps25_env = dict(env, PATH=f'{ps25_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))
c2_done = tmp / 'c2-cpu.done'
c2_child = (
    'import pathlib, sys, time\n'
    'time.sleep(0.1)\n'
    'print("c2-start", flush=True)\n'
    'end = time.monotonic() + 3.5\n'
    'while time.monotonic() < end:\n'
    '    pass\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
c2_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '10', 'c2.slowps.cpu', '--',
     sys.executable, '-c', c2_child, str(c2_done)],
    env=dict(ps25_env, FM_DURATION_NO_PROGRESS_SECS='2', FM_DURATION_ABSOLUTE_SECS='30'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert c2_res.returncode == 0 and c2_done.exists(), (c2_res.returncode, c2_res.stderr)
assert 'no_progress:' not in c2_res.stderr, c2_res.stderr

# 3a. Temporary downstream backpressure (>150KB across a slow reader paused 2.2s > max_silent=1.5 and > no_progress=1)
# neither false-trips max_silent/no_progress while paused nor truncates output after exit 0.
expected_payload = ('0123456789abcdef' * 10240).encode('ascii')  # 160 KiB (> 64 KiB pipe + 64 KiB buffer)
slow_bp_proc = subprocess.Popen(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'bp.complete', '--',
     sys.executable, '-c', 'import sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush()'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
time.sleep(2.2)
got_stdout, got_stderr = slow_bp_proc.communicate(timeout=20)
assert slow_bp_proc.returncode == 0, (slow_bp_proc.returncode, got_stderr.decode('utf-8', 'replace'))
assert 'max_silent' not in got_stderr.decode('utf-8', 'replace'), got_stderr
assert got_stdout == expected_payload, f'truncated output under slow reader: got {len(got_stdout)} expected {len(expected_payload)}'

# 3b. Unread downstream pipe below pause threshold (4 KiB, portable across 8 KiB+ OS pipes) + silent child still fires max_silent.
bp_r, bp_w = os.pipe()
bp_err_r, bp_err_w = os.pipe()
try:
    begun = time.monotonic()
    bp_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'bp.silent', '--',
         sys.executable, '-c', 'import sys, time; sys.stdout.write("x" * 4096); sys.stdout.flush(); time.sleep(30)'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=bp_w, stderr=bp_err_w,
    )
    os.close(bp_w)
    os.close(bp_err_w)
    bp_code = bp_proc.wait(timeout=15)
    bp_elapsed = time.monotonic() - begun
    bp_stderr = os.read(bp_err_r, 65536).decode('utf-8', 'replace')
    assert bp_code == 124 and bp_elapsed < 6, (bp_code, bp_elapsed, bp_stderr)
    assert 'fm-duration: command produced no output for ' in bp_stderr, bp_stderr
finally:
    for fd in (bp_r, bp_err_r):
        with contextlib.suppress(OSError):
            os.close(fd)

# 3c. Full stderr buffer on timeout still delivers max_silent diagnostic when reader drains after pause.
err_bp_proc = subprocess.Popen(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'bp.stderr', '--',
     sys.executable, '-c', 'import sys, time; sys.stderr.write("e" * 70000); sys.stderr.flush(); time.sleep(30)'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
time.sleep(2.2)
_, err_bp_stderr = err_bp_proc.communicate(timeout=20)
err_bp_text = err_bp_stderr.decode('utf-8', 'replace')
assert err_bp_proc.returncode == 124, (err_bp_proc.returncode, err_bp_text[-500:])
assert 'fm-duration: command produced no output for ' in err_bp_text, err_bp_text[-500:]

# 3d (C4 + F1 + F6). Unread full stderr with checkout-local defaults (in isolated temp copy, never touching real data/)
# exits 124 promptly without holding ledger lock AND delivers max_silent diagnostic when reader drains after exit.
fake_repo = tmp / 'fake-repo'
(fake_repo / 'bin').mkdir(parents=True)
shutil.copy2(helper, fake_repo / 'bin/fm-duration.py')
shutil.copy2(root / 'bin/fm-proc-info.py', fake_repo / 'bin/fm-proc-info.py')
subprocess.run(['git', 'init', '-q', str(fake_repo)], check=True)
s1, s2 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
local_env = dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60')
for k in ('FM_DURATION_FILE', 'FM_DURATION_HOME', 'FM_HOME', 'FM_DATA_OVERRIDE'):
    local_env.pop(k, None)
try:
    s1.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    s2.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    s2.setblocking(False)
    with contextlib.suppress(BlockingIOError):
        while True:
            s2.send(b'p' * 4096)
    s2.setblocking(True)
    begun = time.monotonic()
    unread_err_proc = subprocess.Popen(
        [sys.executable, str(fake_repo / 'bin/fm-duration.py'), 'run', '--max-silent-seconds', '1.0', 'bp.stderr.unread', '--',
         sys.executable, '-c', 'import time; time.sleep(30)'],
        env=local_env, cwd=fake_repo, stdout=subprocess.DEVNULL, stderr=s2,
    )
    s2.close()
    unread_code = unread_err_proc.wait(timeout=15)
    unread_elapsed = time.monotonic() - begun
    assert unread_code == 124 and unread_elapsed < 10, (unread_code, unread_elapsed)
    lock_file = fake_repo / 'data/command-durations.jsonl.lock'
    assert lock_file.exists(), 'checkout-local ledger lock should exist in temp fake-repo'
    lock_fd = os.open(lock_file, os.O_RDWR)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
    finally:
        os.close(lock_fd)
    s1.settimeout(5)
    drained = bytearray()
    while True:
        chunk = s1.recv(65536)
        if not chunk:
            break
        drained.extend(chunk)
    assert b'max_silent:' in drained and b'bp.stderr.unread' in drained, drained[-400:]
finally:
    for sock in (s1, s2):
        with contextlib.suppress(OSError):
            sock.close()

# Start a second full-stderr timeout whose reader stays delayed >15s while remaining cases run concurrently,
# plus one whose reader closes immediately without draining (proving detached writer neither abandons at 15s nor leaks).
delayed_s1, delayed_s2 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
delayed_s1.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
delayed_s2.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
delayed_s2.setblocking(False)
with contextlib.suppress(BlockingIOError):
    while True:
        delayed_s2.send(b'q' * 4096)
delayed_s2.setblocking(True)
delayed_err_proc = subprocess.Popen(
    [sys.executable, str(fake_repo / 'bin/fm-duration.py'), 'run', '--max-silent-seconds', '1.0', 'bp.stderr.delayed15s', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=local_env, cwd=fake_repo, stdout=subprocess.DEVNULL, stderr=delayed_s2,
)
delayed_s2.close()
assert delayed_err_proc.wait(timeout=15) == 124
delayed_exited_at = time.monotonic()

closed_s1, closed_s2 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    closed_s1.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    closed_s2.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    closed_s2.setblocking(False)
    with contextlib.suppress(BlockingIOError):
        while True:
            closed_s2.send(b'z' * 4096)
    closed_s2.setblocking(True)
    closed_err_proc = subprocess.Popen(
        [sys.executable, str(fake_repo / 'bin/fm-duration.py'), 'run', '--max-silent-seconds', '1.0', 'bp.stderr.readerclosed', '--',
         sys.executable, '-c', 'import time; time.sleep(30)'],
        env=local_env, cwd=fake_repo, stdout=subprocess.DEVNULL, stderr=closed_s2,
    )
    closed_s2.close()
    assert closed_err_proc.wait(timeout=15) == 124
finally:
    closed_s1.close()

# 3e (C3). Blocked downstream backpressure does NOT pause no_progress cleanup after SIGTERM when child ignores SIGTERM.
c3_r, c3_w = os.pipe()
c3_err_r, c3_err_w = os.pipe()
c3_ready = tmp / 'c3.ready'
try:
    c3_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'bp.cleanup.noprogress', '--',
         sys.executable, '-c',
         f'import pathlib, signal, sys; signal.signal(signal.SIGTERM, signal.SIG_IGN); pathlib.Path({str(c3_ready)!r}).touch(); sys.stdout.write("x" * 200000); sys.stdout.flush()'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='2', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=c3_w, stderr=c3_err_w,
    )
    os.close(c3_w)
    os.close(c3_err_w)
    deadline = time.monotonic() + 5
    while not c3_ready.exists() and time.monotonic() < deadline:
        time.sleep(0.05)
    assert c3_ready.exists(), 'c3 child failed to start'
    time.sleep(0.3)
    begun = time.monotonic()
    c3_proc.send_signal(signal.SIGTERM)
    c3_code = c3_proc.wait(timeout=10)
    c3_elapsed = time.monotonic() - begun
    assert c3_code == 143 and c3_elapsed < 6, (c3_code, c3_elapsed)
finally:
    for fd in (c3_r, c3_err_r):
        with contextlib.suppress(OSError):
            os.close(fd)

# 3f (C5). Concurrent --max-silent-seconds runners never mutate shared stdout/stderr O_NONBLOCK flags.
c5_r, c5_w = os.pipe()
try:
    c5_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'c5.blocking', '--',
         sys.executable, '-c', 'import sys, time; [print(f"line-{i}", flush=True) or time.sleep(0.1) for i in range(15)]'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='30'),
        cwd=workrepo, stdout=c5_w, stderr=subprocess.DEVNULL,
    )
    os.close(c5_w)
    while c5_proc.poll() is None:
        assert os.get_blocking(c5_r) is True, 'shared pipe read fd changed to nonblocking'
        with contextlib.suppress(BlockingIOError):
            pass
        time.sleep(0.05)
    assert c5_proc.wait(timeout=10) == 0
finally:
    with contextlib.suppress(OSError):
        os.close(c5_r)

# 3g (C8). After 2.2s downstream backpressure clears, child still gets the full 1.5s silence window before exit.
c8_done = tmp / 'c8-after-bp.done'
c8_child = (
    'import pathlib, sys, time\n'
    'sys.stdout.write("0123456789abcdef" * 10240)\n'
    'sys.stdout.flush()\n'
    'time.sleep(0.8)\n'
    'print("after-bp", flush=True)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
c8_proc = subprocess.Popen(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'c8.bp.window', '--',
     sys.executable, '-c', c8_child, str(c8_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
time.sleep(2.2)
c8_out, c8_err = c8_proc.communicate(timeout=20)
assert c8_proc.returncode == 0 and c8_done.exists(), (c8_proc.returncode, c8_err.decode('utf-8', 'replace'))
assert b'after-bp\n' in c8_out, len(c8_out)

# 3h (F3). Prolonged downstream backpressure (3.5s > no_progress=1 and > max_silent=1.5) pauses BOTH clocks cleanly.
f3_done = tmp / 'f3-bp.done'
f3_proc = subprocess.Popen(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'f3.bp.noprogress', '--',
     sys.executable, '-c', f'import pathlib, sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush(); pathlib.Path({str(f3_done)!r}).touch()'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
time.sleep(3.5)
f3_out, f3_err = f3_proc.communicate(timeout=20)
assert f3_proc.returncode == 0 and f3_done.exists(), (f3_proc.returncode, f3_err.decode('utf-8', 'replace'))
assert f3_out == expected_payload, len(f3_out)

# 3i (F4). Full small-buffer (4 KiB) stderr sink does NOT block stdout delivery or normal exit when consumer awaits stdout marker first.
f4_err_r, f4_err_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    f4_err_r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    f4_err_w.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    f4_child = (
        'import os, threading, time\n'
        'started = threading.Event()\n'
        'def fill_stderr():\n'
        '    started.set()\n'
        '    payload = b"E" * 70000\n'
        '    pos = 0\n'
        '    while pos < len(payload):\n'
        '        pos += os.write(2, payload[pos:pos + 4096])\n'
        'worker = threading.Thread(target=fill_stderr)\n'
        'worker.start()\n'
        'started.wait()\n'
        'time.sleep(0.2)\n'
        'print("READY", flush=True)\n'
        'worker.join()\n'
    )
    f4_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'f4.independent.streams', '--',
         sys.executable, '-c', f4_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=subprocess.PIPE, stderr=f4_err_w,
    )
    f4_err_w.close()
    readable, _, _ = select.select([f4_proc.stdout], [], [], 10)
    assert readable, 'stdout READY marker blocked behind full 4 KiB stderr sink'
    ready_line = f4_proc.stdout.readline()
    assert ready_line == b'READY\n', ready_line
    f4_err_r.settimeout(15)
    f4_err_chunks = bytearray()
    while True:
        chunk = f4_err_r.recv(65536)
        if not chunk:
            break
        f4_err_chunks.extend(chunk)
    assert f4_proc.wait(timeout=15) == 0
    assert f4_proc.stdout.read() == b''
    f4_proc.stdout.close()
    assert f4_err_chunks.count(b'E') == 70000, len(f4_err_chunks)
finally:
    for sock in (f4_err_r, f4_err_w):
        with contextlib.suppress(OSError):
            sock.close()

# 3j (F5a). Inherited non-blocking stdout sink hitting EAGAIN retries via EVENT_WRITE without dropping chunks.
f5_r, f5_w = os.pipe()
try:
    os.set_blocking(f5_w, False)
    f5_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '2.0', 'f5.nonblock.sink', '--',
         sys.executable, '-c', 'import sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush()'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=f5_w, stderr=subprocess.PIPE,
    )
    os.close(f5_w)
    chunks = bytearray()
    while True:
        time.sleep(0.02)
        try:
            chunk = os.read(f5_r, 8192)
        except BlockingIOError:
            continue
        if not chunk:
            break
        chunks.extend(chunk)
    _, f5_err = f5_proc.communicate(timeout=20)
    assert f5_proc.returncode == 0 and bytes(chunks) == expected_payload, (f5_proc.returncode, len(chunks), f5_err)
finally:
    for fd in (f5_r, f5_w):
        with contextlib.suppress(OSError):
            os.close(fd)

# 3k (F5b). Early closed downstream stdout (EPIPE) closes child pipe so producer stops promptly instead of hanging.
epipe_r, epipe_w = os.pipe()
os.close(epipe_r)
begun = time.monotonic()
epipe_proc = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '10', 'f5.epipe', '--',
     sys.executable, '-c', 'import sys; sys.stdout.write("x" * 200000); sys.stdout.flush()'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, stdout=epipe_w, stderr=subprocess.PIPE, timeout=10,
)
os.close(epipe_w)
epipe_elapsed = time.monotonic() - begun
assert epipe_elapsed < 5, (epipe_proc.returncode, epipe_elapsed)

# 4. Child emitting periodic output completes 0 under --max-silent-seconds 2 (stdout and stderr).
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

# 5a. Without --max-silent-seconds (default off=0), a silent 2s command completes 0 unchanged.
silent_done = tmp / 'silent-default.done'
silent_ok = subprocess.run(
    [sys.executable, str(helper), 'run', 'silent.default', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(silent_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert silent_ok.returncode == 0 and silent_done.exists(), (silent_ok.returncode, silent_ok.stderr)

# 5b. Explicit --max-silent-seconds 0 disables FM_DURATION_MAX_SILENT_SECS=1.
override_done = tmp / 'silent-override-zero.done'
override_ok = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '0', 'silent.zero', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(override_done)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='1', FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert override_ok.returncode == 0 and override_done.exists(), (override_ok.returncode, override_ok.stderr)

# 5c. keep-going ignores FM_DURATION_MAX_SILENT_SECS and rejects --max-silent-seconds.
kg_done = tmp / 'kg-unchanged.done'
kg_ok = subprocess.run(
    [sys.executable, str(helper), 'keep-going', '10', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(kg_done)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='1'),
    cwd=workrepo, capture_output=True, text=True, timeout=30,
)
assert kg_ok.returncode == 0 and kg_done.exists(), (kg_ok.returncode, kg_ok.stderr)
kg_bad = subprocess.run(
    [sys.executable, str(helper), 'keep-going', '--max-silent-seconds', '1', '10', '--', 'true'],
    env=env, cwd=workrepo, capture_output=True, text=True, timeout=15,
)
assert kg_bad.returncode == 2, (kg_bad.returncode, kg_bad.stderr)

# 5d (S2). keep-going recovering from initial blind telemetry does not treat 0.0 CPU as growth from -1.
blind_rec_wrapper = tmp / 'blind-rec-wrapper.py'
blind_rec_wrapper.write_text(
    'import importlib.util, sys\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'calls = [0]\n'
    'def flaky_tree_cpu(pid, observed):\n'
    '    calls[0] += 1\n'
    '    if calls[0] <= 2:\n'
    '        return None, False\n'
    '    return 0.0, False\n'
    'module.tree_cpu = flaky_tree_cpu\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
begun = time.monotonic()
kg_rec = subprocess.run(
    [sys.executable, str(blind_rec_wrapper), str(helper), 'keep-going', '2', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=env, cwd=workrepo, capture_output=True, text=True, timeout=15,
)
kg_rec_elapsed = time.monotonic() - begun
assert kg_rec.returncode == 124 and kg_rec_elapsed < 6, (kg_rec.returncode, kg_rec_elapsed, kg_rec.stderr)

# 5e (C1). Default run (max_silent=0) with 2.5s first ps while sleeping child prints 0.2s heartbeats completes 0.
c1_done = tmp / 'c1-heartbeats.done'
c1_child = (
    'import pathlib, sys, time\n'
    'for i in range(18):\n'
    '    time.sleep(0.2)\n'
    '    print(f"c1-{i}", flush=True)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
c1_res = subprocess.run(
    [sys.executable, str(helper), 'run', 'c1.default.heartbeats', '--',
     sys.executable, '-c', c1_child, str(c1_done)],
    env=dict(ps25_env, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='30'),
    cwd=workrepo, capture_output=True, text=True, timeout=25,
)
assert c1_res.returncode == 0 and c1_done.exists(), (c1_res.returncode, c1_res.stderr)

# 3l. Regular-file stdout/stderr redirections (> out.log 2> err.log) preserve all output and timeout diagnostics,
# including when selector/poll registration raises EPERM on regular files (as Linux epoll does) or non-blocking fds.
eperm_sel_wrapper = tmp / 'eperm-sel-wrapper.py'
eperm_sel_wrapper.write_text(
    'import errno, importlib.util, os, select, selectors, stat, sys\n'
    'force_all = os.environ.get("FM_TEST_EPERM_ALL_WRITE_POLL") == "1"\n'
    'def check_eperm(fileobj, events=None):\n'
    '    fd = fileobj if isinstance(fileobj, int) else fileobj.fileno()\n'
    '    if force_all or stat.S_ISREG(os.fstat(fd).st_mode):\n'
    '        raise PermissionError(errno.EPERM, "Operation not permitted")\n'
    'for cls_name in ("DefaultSelector", "SelectSelector", "PollSelector", "EpollSelector", "KqueueSelector"):\n'
    '    cls = getattr(selectors, cls_name, None)\n'
    '    if cls is not None and "register" in cls.__dict__:\n'
    '        orig_reg = cls.register\n'
    '        def make_reg(orig):\n'
    '            def wrapped(self, fileobj, events, data=None):\n'
    '                if events & selectors.EVENT_WRITE:\n'
    '                    check_eperm(fileobj, events)\n'
    '                return orig(self, fileobj, events, data)\n'
    '            return wrapped\n'
    '        cls.register = make_reg(orig_reg)\n'
    'if hasattr(select, "poll"):\n'
    '    orig_poll = select.poll\n'
    '    class EpermPoll:\n'
    '        def __init__(self):\n'
    '            self._inner = orig_poll()\n'
    '        def register(self, fd, eventmask=select.POLLIN | select.POLLPRI | select.POLLOUT):\n'
    '            if eventmask & select.POLLOUT:\n'
    '                check_eperm(fd, eventmask)\n'
    '            return self._inner.register(fd, eventmask)\n'
    '        def poll(self, *args):\n'
    '            return self._inner.poll(*args)\n'
    '    select.poll = EpermPoll\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
reg_out_ok = tmp / 'reg-ok.out.log'
reg_err_ok = tmp / 'reg-ok.err.log'
with open(reg_out_ok, 'wb') as out_fh, open(reg_err_ok, 'wb') as err_fh:
    reg_ok = subprocess.run(
        [sys.executable, str(eperm_sel_wrapper), str(helper), 'run', '--max-silent-seconds', '2.0', 'regfile.ok', '--',
         sys.executable, '-c', 'import sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush(); sys.stderr.write("reg-stderr-line\\n"); sys.stderr.flush()'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=out_fh, stderr=err_fh, timeout=20,
    )
assert reg_ok.returncode == 0, (reg_ok.returncode, reg_err_ok.read_text())
assert reg_out_ok.read_bytes() == expected_payload, len(reg_out_ok.read_bytes())
assert 'reg-stderr-line\n' in reg_err_ok.read_text(), reg_err_ok.read_text()

reg_out_to = tmp / 'reg-timeout.out.log'
reg_err_to = tmp / 'reg-timeout.err.log'
with open(reg_out_to, 'wb') as out_fh, open(reg_err_to, 'wb') as err_fh:
    reg_to = subprocess.run(
        [sys.executable, str(eperm_sel_wrapper), str(helper), 'run', '--max-silent-seconds', '1.0', 'regfile.timeout', '--',
         sys.executable, '-c', 'import sys, time; print("before-silence", flush=True); time.sleep(30)'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=out_fh, stderr=err_fh, timeout=20,
    )
assert reg_to.returncode == 124, (reg_to.returncode, reg_err_to.read_text())
assert reg_out_to.read_text() == 'before-silence\n', reg_out_to.read_text()
assert 'max_silent:' in reg_err_to.read_text() and '(--max-silent-seconds=1)' in reg_err_to.read_text(), reg_err_to.read_text()

# Also prove EAGAIN + EPERM on write-poller registration retries os.write without dropping data.
ep_r, ep_w = os.pipe()
try:
    os.set_blocking(ep_w, False)
    ep_proc = subprocess.Popen(
        [sys.executable, str(eperm_sel_wrapper), str(helper), 'run', '--max-silent-seconds', '2.0', 'eperm.nonblock.sink', '--',
         sys.executable, '-c', 'import sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush()'],
        env=dict(env, FM_TEST_EPERM_ALL_WRITE_POLL='1', FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=ep_w, stderr=subprocess.PIPE,
    )
    os.close(ep_w)
    ep_chunks = bytearray()
    while True:
        time.sleep(0.01)
        try:
            chunk = os.read(ep_r, 16384)
        except BlockingIOError:
            continue
        if not chunk:
            break
        ep_chunks.extend(chunk)
    _, ep_err = ep_proc.communicate(timeout=20)
    assert ep_proc.returncode == 0 and bytes(ep_chunks) == expected_payload, (ep_proc.returncode, len(ep_chunks), ep_err)
finally:
    for fd in (ep_r, ep_w):
        with contextlib.suppress(OSError):
            os.close(fd)

# 6. Negative --max-silent-seconds is rejected with exit 2.
bad = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '-1', 'bad.silent', '--', 'true'],
    env=env, cwd=workrepo, capture_output=True, text=True, timeout=15,
)
assert bad.returncode == 2, (bad.returncode, bad.stderr)

# Complete the >15s delayed stderr drain started in section 3: proves detached writer has no 15s abandonment cutoff.
try:
    rem_delay = 15.6 - (time.monotonic() - delayed_exited_at)
    if rem_delay > 0:
        time.sleep(rem_delay)
    delayed_s1.settimeout(5)
    delayed_drained = bytearray()
    while True:
        chunk = delayed_s1.recv(65536)
        if not chunk:
            break
        delayed_drained.extend(chunk)
    assert b'max_silent:' in delayed_drained and b'bp.stderr.delayed15s' in delayed_drained, delayed_drained[-400:]
finally:
    delayed_s1.close()
PY

pass "fm-duration run --max-silent-seconds handles silence, cleanup, bounded ps, and backpressure without touching keep-going"
