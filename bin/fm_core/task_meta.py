"""Canonical TaskRecord (state/<id>.meta) parser and forge PR URL parser."""

from __future__ import annotations

import dataclasses
from pathlib import Path
import re
from typing import Any

from fm_core.safe_io import is_strict_int, read_regular_text

_STRICT_INT_RE = re.compile(r"^[+-]?[0-9]+$")


def parse_strict_meta_int(raw: Any) -> int:
    """Parse an integer metadata value strictly, rejecting bools and boolean strings."""
    if isinstance(raw, bool):
        raise ValueError("boolean value rejected where int is required")
    if is_strict_int(raw):
        return int(raw)
    if isinstance(raw, str):
        s = raw.strip()
        if _STRICT_INT_RE.fullmatch(s):
            return int(s)
    raise ValueError(f"invalid integer metadata value: {raw!r}")

_PR_URL_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("github", re.compile(r"^https://github\.com/([^/]+/[^/]+)/pull/([1-9][0-9]*)/?$")),
    ("gitlab", re.compile(r"^https://([^/]+)/(.+?)/-/merge_requests/([1-9][0-9]*)/?$")),
    ("forgejo", re.compile(r"^https://([^/]+)/([^/]+/[^/]+)/pulls/([1-9][0-9]*)/?$")),
)


@dataclasses.dataclass(frozen=True)
class ParsedPrUrl:
    """Normalized forge pull-request or merge-request coordinates."""

    provider: str
    host: str
    repo_path: str
    number: int


def parse_pr_url(url: str) -> ParsedPrUrl | None:
    """Parse canonical GitHub, GitLab, or Forgejo PR/MR URLs without shell hops."""
    cleaned = url.strip()
    for provider, pattern in _PR_URL_PATTERNS:
        match = pattern.fullmatch(cleaned)
        if not match:
            continue
        if provider == "github":
            return ParsedPrUrl(provider="github", host="github.com", repo_path=match.group(1), number=int(match.group(2)))
        return ParsedPrUrl(provider=provider, host=match.group(1), repo_path=match.group(2), number=int(match.group(3)))
    return None


@dataclasses.dataclass(frozen=True)
class TaskMeta:
    """Parsed view of a state/<task-id>.meta TaskRecord."""

    path: Path
    fields: dict[str, str]
    multi_fields: dict[str, tuple[str, ...]]

    def get(self, key: str, default: str = "") -> str:
        return self.fields.get(key, default)

    def get_all(self, key: str) -> tuple[str, ...]:
        return self.multi_fields.get(key, ())

    def get_int(self, key: str, default: int | None = None) -> int | None:
        if key not in self.fields:
            if default is not None and not is_strict_int(default):
                raise ValueError("boolean default rejected where int is required")
            return default
        return parse_strict_meta_int(self.fields[key])

    @property
    def backend(self) -> str:
        raw = self.fields.get("backend", "").strip()
        return raw if raw else "tmux"

    @property
    def target(self) -> str:
        backend = self.backend
        if backend == "herdr":
            sess = self.fields.get("herdr_session", "").strip()
            pane = self.fields.get("herdr_pane_id", "").strip()
            if sess and pane:
                return f"{sess}:{pane}"
        return self.fields.get("window", "").strip()

    @property
    def normalized_mode(self) -> str:
        """Normalize legacy mode=no-mistakes records passively to direct-PR."""
        raw = self.fields.get("mode", "").strip()
        if raw == "no-mistakes":
            return "direct-PR"
        return raw


def read_task_meta(path: str | Path) -> TaskMeta:
    """Read state/<id>.meta safely via O_NOFOLLOW, retaining last-wins scalars and multi-value lists."""
    meta_path = Path(path)
    raw = read_regular_text(meta_path)
    scalars: dict[str, str] = {}
    multi: dict[str, list[str]] = {}
    for line in raw.splitlines():
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        k = key.strip()
        if not k:
            continue
        v = val.strip()
        scalars[k] = v
        multi.setdefault(k, []).append(v)
    frozen_multi = {k: tuple(vals) for k, vals in multi.items()}
    return TaskMeta(path=meta_path, fields=scalars, multi_fields=frozen_multi)
