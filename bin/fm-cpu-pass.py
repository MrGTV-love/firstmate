#!/usr/bin/env python3
"""Thin CLI dispatcher forwarding to fm_cpu_semaphore and fm_pipeline_admission."""

from __future__ import annotations

import sys

sys.dont_write_bytecode = True

import argparse
from pathlib import Path
from typing import Sequence

_BIN_DIR = Path(__file__).resolve().parent
if str(_BIN_DIR) not in sys.path:
    sys.path.insert(0, str(_BIN_DIR))

import fm_cpu_semaphore  # noqa: E402
import fm_pipeline_admission  # noqa: E402

_SEMAPHORE_SUBCOMMANDS = frozenset({"run", "status", "size", "guard"})
_ADMISSION_SUBCOMMANDS = frozenset({"pipeline-start", "exec-intercept", "launch-gate", "activate"})


def _build_help_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="fm-cpu-pass.sh",
        description="Host-wide CPU pass pool and memory-calibrated pipeline admission.",
    )
    sub = parser.add_subparsers(dest="action")
    sub.add_parser("run", help="hold passes while running a command")
    sub.add_parser("pipeline-start", help="queue a fresh pipeline start before its execution clock")
    sub.add_parser("exec-intercept", help="run as no-mistakes from a route's exec interception")
    sub.add_parser("launch-gate", help="secure capacity for a CI fix agent before it starts")
    sub.add_parser("activate", help="write the pool's gate activation record once")
    sub.add_parser("status", help="report held and free passes")
    sub.add_parser("size", help="print the pool size")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if args:
        first = args[0]
        if first in _SEMAPHORE_SUBCOMMANDS:
            return fm_cpu_semaphore.main(args)
        if first in _ADMISSION_SUBCOMMANDS:
            return fm_pipeline_admission.main(args)
    parser = _build_help_parser()
    try:
        parser.parse_args(args)
    except SystemExit as exc:
        return 0 if exc.code == 0 else 125
    parser.print_help(sys.stderr)
    return 125


if __name__ == "__main__":
    sys.exit(main())
