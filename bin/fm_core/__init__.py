"""Shared core primitives for Firstmate Python modules (safe I/O, TaskRecord meta, project hooks)."""

from __future__ import annotations

from fm_core.project_hooks import ProjectHooks
from fm_core.safe_io import (
    SafeIOError,
    atomic_write_bytes,
    is_strict_int,
    read_regular_bytes,
    read_regular_text,
)
from fm_core.task_meta import (
    ParsedPrUrl,
    TaskMeta,
    parse_pr_url,
    read_task_meta,
)

__all__ = [
    "ParsedPrUrl",
    "ProjectHooks",
    "SafeIOError",
    "TaskMeta",
    "atomic_write_bytes",
    "is_strict_int",
    "parse_pr_url",
    "read_regular_bytes",
    "read_regular_text",
    "read_task_meta",
]
