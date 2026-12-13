"""Symlink-safe regular-file I/O and strict JSON scalar helpers."""

from __future__ import annotations

import os
from pathlib import Path
import stat
from typing import Any
import uuid


class SafeIOError(OSError):
    """Raised when a path fails regular-file or O_NOFOLLOW safety invariants."""

    def __init__(self, code: str, detail: str) -> None:
        super().__init__(detail)
        self.code = code
        self.detail = detail


def is_strict_int(val: Any) -> bool:
    """Return True for plain int values and False for booleans."""
    return isinstance(val, int) and not isinstance(val, bool)


def read_regular_bytes(path: str | Path) -> bytes:
    """Read a regular non-symlink file via O_NOFOLLOW | O_NONBLOCK without following leaf links."""
    target = Path(path)
    flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(str(target), flags)
    except OSError as exc:
        raise SafeIOError("open_failed", f"cannot open {target}: {exc}") from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise SafeIOError("not_regular_file", f"{target} is not a regular file")
        chunks: list[bytes] = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        os.close(fd)


def read_regular_text(path: str | Path, *, encoding: str = "utf-8") -> str:
    """Read a regular non-symlink UTF-8 text file safely."""
    raw = read_regular_bytes(path)
    try:
        return raw.decode(encoding)
    except UnicodeDecodeError as exc:
        raise SafeIOError("decode_failed", f"cannot decode {path} as {encoding}: {exc}") from exc


def _guard_target_kind(target: Path) -> None:
    """Reject a symlink, FIFO, socket, or directory already sitting at target."""
    if not os.path.lexists(str(target)):
        return
    st = os.lstat(str(target))
    if stat.S_ISLNK(st.st_mode):
        raise SafeIOError("symlink_target_refused", f"refusing atomic write over symlink {target}")
    if not stat.S_ISREG(st.st_mode):
        raise SafeIOError(
            "non_regular_target_refused",
            f"refusing atomic write over non-regular file {target}",
        )


def atomic_write_bytes(path: str | Path, payload: bytes, *, mode: int = 0o600) -> None:
    """Write payload to a sibling temp file with O_EXCL, fsync, and atomic os.replace."""
    target = Path(path)
    parent = target.parent
    _guard_target_kind(target)
    tmp_name = f".{target.name}.tmp.{os.getpid()}.{uuid.uuid4().hex[:10]}"
    tmp_path = parent / tmp_name
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(str(tmp_path), flags, mode)
    try:
        tmp_st = os.fstat(fd)
        if not stat.S_ISREG(tmp_st.st_mode):
            raise SafeIOError("not_regular_temp", f"temporary write target {tmp_path} is not a regular file")
        view = memoryview(payload)
        written = 0
        while written < len(payload):
            n = os.write(fd, view[written:])
            written += n
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        try:
            os.unlink(str(tmp_path))
        except OSError:
            pass
        raise
    os.close(fd)
    try:
        _guard_target_kind(target)
    except BaseException:
        try:
            os.unlink(str(tmp_path))
        except OSError:
            pass
        raise
    os.replace(str(tmp_path), str(target))
