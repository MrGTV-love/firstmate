#!/usr/bin/env python3
"""Semantic guard refusal formatting helper for Python runtime modules.

Provides control-character-safe formatting and emission of canonical
``REFUSED [<guard_id>]: <message>`` lines so callers and ``bin/fm_guard_audit.py``
bind guard enforcement by stable semantic ID rather than prose substrings.
"""
from __future__ import annotations

import re
import sys
from typing import Any, TextIO

_GUARD_ID_RE = re.compile(r"^(?:[a-z0-9][a-z0-9-]*|FM-[A-Z0-9-]+)\Z")
_CTRL_RE = re.compile(r"[\x00-\x1f\x7f-\x9f]")
_DEFAULT_STDERR: Any = object()


def fm_refuse_text(text: str) -> str:
    """Return text with every control character (including newlines) replaced by '?'."""
    return _CTRL_RE.sub("?", str(text))


def fm_refuse(
    guard_id: str,
    message: str,
    *,
    remedy: str | None = None,
    file: TextIO | None = _DEFAULT_STDERR,
) -> str:
    """Format a semantic refusal, optionally write it to ``file`` (default stderr), and return it."""
    if not isinstance(guard_id, str) or not _GUARD_ID_RE.match(guard_id):
        raise ValueError(f"invalid guard_id {guard_id!r}: expected lowercase-kebab or FM-* identifier")
    formatted = f"REFUSED [{guard_id}]: {fm_refuse_text(message)}"
    if remedy is not None and remedy != "":
        formatted += f"\nremedy: {fm_refuse_text(remedy)}"
    target: TextIO | None = sys.stderr if file is _DEFAULT_STDERR else file
    if target is not None:
        target.write(formatted + "\n")
    return formatted
