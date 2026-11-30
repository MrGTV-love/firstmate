#!/usr/bin/env bash
# Relay, backpressure, regular-file sink, sink-error, and post-exit signal tests for fm-duration.py --max-silent-seconds.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-duration-max-silent-relay)
export FM_DURATION_TEST_ROOT="$ROOT" FM_DURATION_TEST_TMP="$TMP_ROOT"

"$ROOT/bin/fm-proc-budget.sh" -- python3 - <<'PY'
import contextlib
import fcntl
import json
import os
from pathlib import Path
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


expected_payload = ('0123456789abcdef' * 10240).encode('ascii')  # 160 KiB (> 64 KiB pipe + 64 KiB buffer)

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

# 3a. Temporary downstream backpressure (>150KB across a slow reader paused 2.2s > max_silent=1.5 and > no_progress=1)
# neither false-trips max_silent/no_progress while paused nor truncates output after exit 0.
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

# Pump-only drain (> max_silent) after child already finished writing first burst still grants full fresh silence window.
seq_r, seq_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
seq_ready = tmp / 'seq-bp.ready'
seq_done = tmp / 'seq-bp.done'
try:
    seq_r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    seq_w.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    seq_child = (
        'import os, pathlib, time\n'
        'os.write(1, b"Q" * 24576)\n'
        f'pathlib.Path({str(seq_ready)!r}).touch()\n'
        'time.sleep(2.8)\n'
        'os.write(1, b"AFTER_DRAIN_OK\\n")\n'
        f'pathlib.Path({str(seq_done)!r}).touch()\n'
    )
    seq_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'seq.bp.fresh.window', '--',
         sys.executable, '-c', seq_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=seq_w, stderr=subprocess.PIPE,
    )
    seq_w.close()
    deadline_sq = time.monotonic() + 8
    while not seq_ready.exists() and time.monotonic() < deadline_sq:
        time.sleep(0.03)
    assert seq_ready.exists(), 'seq_child did not finish initial 24 KiB write'
    time.sleep(2.0)  # Exceed 1.5s max_silent while bytes sit strictly in SinkPump!
    seq_r.settimeout(5)
    seq_buf = bytearray()
    while len(seq_buf) < 24576:
        part = seq_r.recv(65536)
        assert part, len(seq_buf)
        seq_buf.extend(part)
    while True:
        part = seq_r.recv(65536)
        if not part:
            break
        seq_buf.extend(part)
    _, seq_err = seq_proc.communicate(timeout=10)
    assert seq_proc.returncode == 0 and seq_done.exists(), (seq_proc.returncode, seq_err)
    assert bytes(seq_buf) == (b'Q' * 24576 + b'AFTER_DRAIN_OK\n'), len(seq_buf)
finally:
    for sock in (seq_r, seq_w):
        with contextlib.suppress(OSError):
            sock.close()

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

# 3j (F5a). Inherited non-blocking stdout sink hitting EAGAIN retries without dropping chunks.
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

# 3k (F5b + Finding #3). Early closed downstream stdout (EPIPE) and ENOSPC sink failures exit nonzero and never record exit 0.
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
assert epipe_proc.returncode != 0 and epipe_elapsed < 5, (epipe_proc.returncode, epipe_elapsed)
assert not any(r.get('key') == 'f5.epipe' and r.get('exit') == 0 for r in rows()), rows()

enospc_wrapper = tmp / 'enospc-sink-wrapper.py'
enospc_wrapper.write_text(
    'import errno, importlib.util, os, sys\n'
    'orig_write = os.write\n'
    'stdout_fd = sys.stdout.fileno()\n'
    'def failing_write(fd, data):\n'
    '    if fd == stdout_fd:\n'
    '        raise OSError(errno.ENOSPC, "No space left on device")\n'
    '    return orig_write(fd, data)\n'
    'os.write = failing_write\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
enospc_out = tmp / 'enospc.out'
with open(enospc_out, 'wb') as out_fh:
    enospc_res = subprocess.run(
        [sys.executable, str(enospc_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'sink.enospc', '--',
         sys.executable, '-c', 'print("important-result")'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=out_fh, stderr=subprocess.PIPE, timeout=15,
    )
assert enospc_res.returncode != 0, (enospc_res.returncode, enospc_res.stderr)
assert not any(r.get('key') == 'sink.enospc' and r.get('exit') == 0 for r in rows()), rows()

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

# 3m (Finding #4). Blocked relay after leader exit 0 remains responsive to SIGTERM (returns 143 without waiting on reader).
post_r, post_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
post_exited = tmp / 'post-leader.exited'
try:
    post_r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    post_w.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    post_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'post.exit.term', '--',
         sys.executable, '-c', f'import os, pathlib; os.write(1, b"X" * 32768); pathlib.Path({str(post_exited)!r}).touch()'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=post_w, stderr=subprocess.PIPE,
    )
    post_w.close()
    deadline = time.monotonic() + 8
    while not post_exited.exists() and time.monotonic() < deadline:
        time.sleep(0.05)
    assert post_exited.exists(), 'leader did not finish writing buffered payload'
    time.sleep(0.2)
    assert post_proc.poll() is None, 'wrapper should still be blocked on unread downstream socket before SIGTERM'
    begun = time.monotonic()
    post_proc.send_signal(signal.SIGTERM)
    post_code = post_proc.wait(timeout=5)
    post_elapsed = time.monotonic() - begun
    assert post_code == 143 and post_elapsed < 2.0, (post_code, post_elapsed)
finally:
    for sock in (post_r, post_w):
        with contextlib.suppress(OSError):
            sock.close()

# 3n. Failed relay poll setup (EMFILE) propagates non-zero instead of losing output and returning 0.
emfile_wrapper = tmp / 'emfile-poll-wrapper.py'
emfile_wrapper.write_text(
    'import errno, importlib.util, sys\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'orig_poll_readable = module.poll_fd_readable\n'
    'calls = [0]\n'
    'def fail_relay_poll(fd, wait_secs):\n'
    '    calls[0] += 1\n'
    '    if calls[0] == 1:\n'
    '        raise OSError(errno.EMFILE, "Too many open files")\n'
    '    return orig_poll_readable(fd, wait_secs)\n'
    'module.poll_fd_readable = fail_relay_poll\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
emfile_res = subprocess.run(
    [sys.executable, str(emfile_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'relay.emfile', '--',
     sys.executable, '-c', 'print("must-not-vanish")'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=15,
)
assert emfile_res.returncode != 0, (emfile_res.returncode, emfile_res.stdout, emfile_res.stderr)
assert not any(r.get('key') == 'relay.emfile' and r.get('exit') == 0 for r in rows()), rows()

# Failed SinkPump second-fork handshake through real __main__ CLI fails closed promptly even on stalled regular-file stdout or full unread socketpairs.
site_dir = tmp / 'site-hooks'
site_dir.mkdir()
(site_dir / 'sitecustomize.py').write_text(
    'import errno, os, time\n'
    'if os.environ.pop("FM_TEST_SITE_ACTIVE", None) == "1":\n'
    '    if os.environ.get("FM_TEST_FAIL_SECOND_FORK") == "1":\n'
    '        orig_fork = os.fork\n'
    '        depth = [0]\n'
    '        def fail_second_fork():\n'
    '            depth[0] += 1\n'
    '            if depth[0] == 2:\n'
    '                raise OSError(errno.EAGAIN, "Resource temporarily unavailable")\n'
    '            pid = orig_fork()\n'
    '            if pid == 0:\n'
    '                depth[0] = 1\n'
    '            return pid\n'
    '        os.fork = fail_second_fork\n'
    '    if os.environ.get("FM_TEST_STALL_STDOUT_WRITE") == "1":\n'
    '        orig_write = os.write\n'
    '        def stall_stdout(fd, data):\n'
    '            if fd == 1:\n'
    '                time.sleep(30)\n'
    '            return orig_write(fd, data)\n'
    '        os.write = stall_stdout\n'
)
hook_py_path = f'{site_dir}{os.pathsep}{env["PYTHONPATH"]}' if env.get('PYTHONPATH') else str(site_dir)
with open(tmp / 'cli-stall.out', 'wb') as cli_out_fh:
    begun = time.monotonic()
    ff_reg = subprocess.run(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.handshake.reg.stall', '--', 'true'],
        env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_FAIL_SECOND_FORK='1', FM_TEST_STALL_STDOUT_WRITE='1'),
        cwd=workrepo, stdout=cli_out_fh, stderr=subprocess.PIPE, timeout=6,
    )
    assert ff_reg.returncode != 0 and (time.monotonic() - begun) < 2.5 and b'error:' in ff_reg.stderr, (ff_reg.returncode, ff_reg.stderr)

ff_r, ff_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
fe_r, fe_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    for s_a, s_b in ((ff_r, ff_w), (fe_r, fe_w)):
        s_a.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        s_b.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
        s_b.setblocking(False)
        with contextlib.suppress(BlockingIOError):
            while True:
                s_b.send(b'f' * 4096)
        s_b.setblocking(True)
    begun = time.monotonic()
    ff_res = subprocess.run(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.handshake.fail', '--',
         sys.executable, '-c', 'import os; os.write(1, b"X" * 32768)'],
        env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_FAIL_SECOND_FORK='1'),
        cwd=workrepo, stdout=ff_w, stderr=fe_w, timeout=6,
    )
    assert ff_res.returncode != 0 and (time.monotonic() - begun) < 2.5, ff_res.returncode
    assert not any(r.get('key') in ('pump.handshake.fail', 'pump.handshake.reg.stall') and r.get('exit') == 0 for r in rows()), rows()
finally:
    for sock in (ff_r, ff_w, fe_r, fe_w):
        with contextlib.suppress(OSError):
            sock.close()

pump_die_wrapper = tmp / 'pump-die-wrapper.py'
pump_die_wrapper.write_text(
    'import importlib.util, os, signal, sys\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'orig_start = module.start_sink_pump\n'
    'killed_one = [False]\n'
    'def kill_first_pump(*args, **kwargs):\n'
    '    pump = orig_start(*args, **kwargs)\n'
    '    if not killed_one[0]:\n'
    '        killed_one[0] = True\n'
    '        os.kill(pump.pid, signal.SIGKILL)\n'
    '    return pump\n'
    'module.start_sink_pump = kill_first_pump\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
pd_res = subprocess.run(
    [sys.executable, str(pump_die_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'pump.unexpected.exit', '--',
     sys.executable, '-c', 'print("must-not-vanish")'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True, timeout=10,
)
assert pd_res.returncode != 0, (pd_res.returncode, pd_res.stdout, pd_res.stderr)
assert not any(r.get('key') == 'pump.unexpected.exit' and r.get('exit') == 0 for r in rows()), rows()

# 3o. Full unread stdout sink never hides stderr EPIPE sink failure after leader exit.
blk_r, blk_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
err_pipe_r, err_pipe_w = os.pipe()
os.close(err_pipe_r)
try:
    blk_r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    blk_w.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    begun = time.monotonic()
    cross_res = subprocess.run(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'cross.sink.err', '--',
         sys.executable, '-c', 'import os; os.write(1, b"S" * 32768); os.write(2, b"boom\\n")'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=blk_w, stderr=err_pipe_w, timeout=8,
    )
    cross_elapsed = time.monotonic() - begun
    assert cross_res.returncode != 0 and cross_elapsed < 4.0, (cross_res.returncode, cross_elapsed)
    assert not any(r.get('key') == 'cross.sink.err' and r.get('exit') == 0 for r in rows()), rows()
finally:
    for obj in (blk_r, blk_w):
        with contextlib.suppress(OSError):
            obj.close()
    with contextlib.suppress(OSError):
        os.close(err_pipe_w)

# 3p. Backpressured earlier chunk + buffered SIGTERM cleanup marker are BOTH preserved when reader drains >0.8s after exit.
cb_out_r, cb_out_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
cb_err_r, cb_err_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
cb_ready = tmp / 'cleanup-bp.ready'
try:
    for s_r, s_w in ((cb_out_r, cb_out_w), (cb_err_r, cb_err_w)):
        s_r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        s_w.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    bp_cleanup_child = (
        'import os, pathlib, signal, time\n'
        'def on_term(_s, _f):\n'
        '    os.write(1, b"CLEANUP_DONE\\n")\n'
        '    os._exit(0)\n'
        'signal.signal(signal.SIGTERM, on_term)\n'
        'os.write(1, b"E" * 20480)\n'
        f'pathlib.Path({str(cb_ready)!r}).touch()\n'
        'time.sleep(30)\n'
    )
    cb_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'cleanup.bp.term', '--',
         sys.executable, '-c', bp_cleanup_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=cb_out_w, stderr=cb_err_w,
    )
    cb_out_w.close()
    cb_err_w.close()
    deadline_cb = time.monotonic() + 8
    while not cb_ready.exists() and time.monotonic() < deadline_cb:
        time.sleep(0.05)
    assert cb_ready.exists(), 'child did not reach backpressured ready marker'
    time.sleep(0.2)
    cb_proc.send_signal(signal.SIGTERM)
    cb_code = cb_proc.wait(timeout=5)
    assert cb_code == 143, cb_code
    time.sleep(0.8)  # Exceed 0.25s post-exit flush deadline before draining!
    cb_out_r.settimeout(5)
    cb_drained = bytearray()
    while True:
        chunk = cb_out_r.recv(65536)
        if not chunk:
            break
        cb_drained.extend(chunk)
    assert bytes(cb_drained) == (b'E' * 20480 + b'CLEANUP_DONE\n'), (len(cb_drained), cb_drained[-64:])
finally:
    for sock in (cb_out_r, cb_out_w, cb_err_r, cb_err_w):
        with contextlib.suppress(OSError):
            sock.close()

to_out_r, to_out_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
to_err_r, to_err_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    for s_r, s_w in ((to_out_r, to_out_w), (to_err_r, to_err_w)):
        s_r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        s_w.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    to_cleanup_child = (
        'import os, signal, time\n'
        'def on_term(_s, _f):\n'
        '    os.write(1, b"M" * 20480 + b"CLEANUP_DONE\\n")\n'
        '    os.write(2, b"CLEANUP_ERR_DONE\\n")\n'
        '    os._exit(0)\n'
        'signal.signal(signal.SIGTERM, on_term)\n'
        'time.sleep(30)\n'
    )
    to_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'cleanup.buffered.out', '--',
         sys.executable, '-c', to_cleanup_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=to_out_w, stderr=to_err_w,
    )
    to_out_w.close()
    to_err_w.close()
    to_code = to_proc.wait(timeout=6)
    assert to_code == 124, to_code
    time.sleep(0.8)  # Exceed 0.25s post-exit flush deadline before draining!
    to_out_r.settimeout(5)
    to_err_r.settimeout(5)
    to_out_bytes = bytearray()
    while True:
        chunk = to_out_r.recv(65536)
        if not chunk:
            break
        to_out_bytes.extend(chunk)
    to_err_bytes = bytearray()
    while True:
        chunk = to_err_r.recv(65536)
        if not chunk:
            break
        to_err_bytes.extend(chunk)
    assert bytes(to_out_bytes) == (b'M' * 20480 + b'CLEANUP_DONE\n'), (len(to_out_bytes), to_out_bytes[-64:])
    assert b'max_silent:' in to_err_bytes and b'CLEANUP_ERR_DONE\n' in to_err_bytes, bytes(to_err_bytes[-200:])
finally:
    for sock in (to_out_r, to_out_w, to_err_r, to_err_w):
        with contextlib.suppress(OSError):
            sock.close()

# 3q. Competing pipe writer filling sink between poll_fd_writable and blocking os.write never loses or replays chunks.
comp_wrapper = tmp / 'competing-writer-wrapper.py'
comp_wrapper.write_text(
    'import importlib.util, os, sys\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'orig_poll = module.poll_fd_writable\n'
    'out_fd = sys.stdout.fileno()\n'
    'filled = [False]\n'
    'def competing_poll(fd, wait_secs):\n'
    '    res = orig_poll(fd, wait_secs)\n'
    '    if fd == out_fd and res == "ready" and not filled[0]:\n'
    '        filled[0] = True\n'
    '        dup_out = os.dup(fd)\n'
    '        was_blocking = os.get_blocking(dup_out)\n'
    '        os.set_blocking(dup_out, False)\n'
    '        try:\n'
    '            while True:\n'
    '                os.write(dup_out, b"P" * 4096)\n'
    '        except BlockingIOError:\n'
    '            pass\n'
    '        finally:\n'
    '            os.set_blocking(dup_out, was_blocking)\n'
    '            os.close(dup_out)\n'
    '        assert os.get_blocking(fd) is True\n'
    '    return res\n'
    'module.poll_fd_writable = competing_poll\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
cw_r, cw_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
cw_ready = tmp / 'competing.ready'
try:
    cw_r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    cw_w.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    cw_child = (
        'import os, pathlib, signal, time\n'
        'def on_term(_s, _f):\n'
        '    os.write(1, b"CLEANUP_DONE\\n")\n'
        '    os._exit(0)\n'
        'signal.signal(signal.SIGTERM, on_term)\n'
        'os.write(1, b"FIRST_CHUNK_DATA\\n")\n'
        f'pathlib.Path({str(cw_ready)!r}).touch()\n'
        'time.sleep(30)\n'
    )
    cw_proc = subprocess.Popen(
        [sys.executable, str(comp_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'competing.pipe.out', '--',
         sys.executable, '-c', cw_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=cw_w, stderr=subprocess.PIPE,
    )
    cw_w.close()
    deadline_cw = time.monotonic() + 8
    while not cw_ready.exists() and time.monotonic() < deadline_cw:
        time.sleep(0.05)
    assert cw_ready.exists(), 'competing-writer child did not start'
    time.sleep(0.2)
    cw_proc.send_signal(signal.SIGTERM)
    cw_code = cw_proc.wait(timeout=5)
    assert cw_code == 143, cw_code
    time.sleep(0.5)
    cw_r.settimeout(5)
    cw_bytes = bytearray()
    while True:
        chunk = cw_r.recv(65536)
        if not chunk:
            break
        cw_bytes.extend(chunk)
    stripped = bytes(cw_bytes).lstrip(b'P')
    assert stripped == b'FIRST_CHUNK_DATA\nCLEANUP_DONE\n', (len(cw_bytes), stripped)
finally:
    for sock in (cw_r, cw_w):
        with contextlib.suppress(OSError):
            sock.close()

# 3r. Stalled regular-file stdout sink + forwarded SIGTERM + child cleanup output exits promptly without hanging on fallback drain.
stall_reg_out_wrapper = tmp / 'stall-reg-out-wrapper.py'
stall_reg_out_wrapper.write_text(
    'import importlib.util, os, sys, time\n'
    'orig_write = os.write\n'
    'out_fd = sys.stdout.fileno()\n'
    'def slow_out_write(fd, data):\n'
    '    if fd == out_fd:\n'
    '        time.sleep(30)\n'
    '    return orig_write(fd, data)\n'
    'os.write = slow_out_write\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
stall_out_file = tmp / 'stall-reg.out.log'
sr_ready = tmp / 'stall-reg.ready'
sr_child = (
    'import os, pathlib, signal, time\n'
    'def on_term(_s, _f):\n'
    '    os.write(1, b"CLEANUP_AFTER_TERM\\n")\n'
    '    os._exit(0)\n'
    'signal.signal(signal.SIGTERM, on_term)\n'
    'os.write(1, b"INITIAL_DATA\\n")\n'
    f'pathlib.Path({str(sr_ready)!r}).touch()\n'
    'time.sleep(30)\n'
)
with open(stall_out_file, 'wb') as sr_fh:
    sr_proc = subprocess.Popen(
        [sys.executable, str(stall_reg_out_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'regfile.stalled.out', '--',
         sys.executable, '-c', sr_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=sr_fh, stderr=subprocess.PIPE,
    )
    deadline_sr = time.monotonic() + 8
    while not sr_ready.exists() and time.monotonic() < deadline_sr:
        time.sleep(0.05)
    assert sr_ready.exists(), 'stalled regular-file child did not start'
    time.sleep(0.15)
    begun = time.monotonic()
    sr_proc.send_signal(signal.SIGTERM)
    sr_code = sr_proc.wait(timeout=5)
    sr_elapsed = time.monotonic() - begun
    assert sr_code == 143 and sr_elapsed < 2.5, (sr_code, sr_elapsed)

# 3s. Failed stderr sink (EPIPE) after a forwarded SIGTERM never discards buffered or cleanup stdout bytes.
ep_out_r, ep_out_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
ep_err_r, ep_err_w = os.pipe()
ep_sig_ready = tmp / 'stderr-epipe-sig.ready'
try:
    ep_out_r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    ep_out_w.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    ep_sig_child = (
        'import os, pathlib, signal, time\n'
        'def on_term(_s, _f):\n'
        '    time.sleep(0.08)\n'
        '    os.write(2, b"err-after-term\\n")\n'
        '    os.write(1, b"CLEANUP_DONE\\n")\n'
        '    os._exit(0)\n'
        'signal.signal(signal.SIGTERM, on_term)\n'
        'os.write(1, b"K" * 20480)\n'
        f'pathlib.Path({str(ep_sig_ready)!r}).touch()\n'
        'time.sleep(30)\n'
    )
    ep_sig_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'stderr.epipe.stdout.preserved', '--',
         sys.executable, '-c', ep_sig_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=ep_out_w, stderr=ep_err_w,
    )
    ep_out_w.close()
    os.close(ep_err_w)
    ep_err_w = -1
    deadline_ep = time.monotonic() + 8
    while not ep_sig_ready.exists() and time.monotonic() < deadline_ep:
        time.sleep(0.05)
    assert ep_sig_ready.exists(), 'stderr-epipe-sig child did not reach ready marker'
    time.sleep(0.2)
    ep_sig_proc.send_signal(signal.SIGTERM)
    os.close(ep_err_r)
    ep_err_r = -1
    ep_sig_code = ep_sig_proc.wait(timeout=5)
    assert ep_sig_code == 143, ep_sig_code
    time.sleep(0.5)
    ep_out_r.settimeout(5)
    ep_out_bytes = bytearray()
    while True:
        chunk = ep_out_r.recv(65536)
        if not chunk:
            break
        ep_out_bytes.extend(chunk)
    assert bytes(ep_out_bytes) == (b'K' * 20480 + b'CLEANUP_DONE\n'), (len(ep_out_bytes), ep_out_bytes[-64:])
finally:
    for sock in (ep_out_r, ep_out_w):
        with contextlib.suppress(OSError):
            sock.close()
    for fd_val in (ep_err_r, ep_err_w):
        if fd_val >= 0:
            with contextlib.suppress(OSError):
                os.close(fd_val)

# Complete the >15s delayed stderr drain started in 3d: proves detached writer has no 15s abandonment cutoff.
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

pass "fm-duration run --max-silent-seconds relay handles backpressure, regular-file sinks, sink errors, and post-exit SIGTERM"
