"""Fixture-only virtual clock for Python tests (mirrors FakeClock.pm)."""
import atexit
import os
import sys
import time

START = 1_000_000_000.0
_now = START


def _note(text: str) -> None:
    path = os.environ.get("FM_FAKE_CLOCK_LOG", "")
    if not path:
        return
    try:
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(f"vt={_now - START:.1f}\t{text}")
    except OSError:
        pass


_real_sleep = time.sleep
_calls = 0


def _fake_sleep(seconds: float) -> None:
    global _now, _calls
    if seconds and seconds > 0:
        _now += seconds
    _calls += 1
    # Yield only periodically so long virtual waits advance far faster than real holder sleeps.
    if _calls % 100 == 0:
        _real_sleep(0.0005)


def _fake_time() -> float:
    return _now


time.sleep = _fake_sleep
time.time = _fake_time


class _StderrTee:
    def __init__(self, wrapped):
        self._wrapped = wrapped

    def write(self, text: str) -> int:
        _note(text)
        return self._wrapped.write(text)

    def flush(self) -> None:
        self._wrapped.flush()

    def __getattr__(self, name: str):
        return getattr(self._wrapped, name)


sys.stderr = _StderrTee(sys.stderr)
atexit.register(lambda: _note("end\n"))
