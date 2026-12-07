#!/usr/bin/env python3
"""fm-discard-lint.py - ratcheted lint for discard calls in bin/ scripts.

Usage:
  fm-discard-lint.py check [PATH...]
  fm-discard-lint.py report [PATH...]

Fails on any new (non-allowlisted) function in bin/ that runs a discard command
(treehouse return|destroy, git worktree remove, git branch -D, git update-ref -d,
git reset --hard, or git clean -ff*) without calling fm-custody.sh prove (or
fm_custody_prove when bin/fm-custody.sh is sourced).
"""
from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXEMPT_FILES = {"bin/fm-custody.sh"}

DISCARD_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("treehouse-return", re.compile(r"\btreehouse\b[^#\n]*\breturn\b")),
    ("treehouse-destroy", re.compile(r"\btreehouse\b[^#\n]*\bdestroy\b")),
    ("git-worktree-remove", re.compile(r"\bgit\b[^#\n]*\bworktree\s+remove\b")),
    ("git-branch-delete", re.compile(r"\bgit\b[^#\n]*\bbranch\s+(?:-[A-Za-z]*D\b|--delete\s+--force\b|--force\s+--delete\b)")),
    ("git-update-ref-delete", re.compile(r"\bgit\b[^#\n]*\bupdate-ref\b[^#\n]*\s-d\b")),
    ("git-reset-hard", re.compile(r"\bgit\b[^#\n]*\breset\b[^#\n]*\s--hard\b")),
    ("git-clean-ff", re.compile(r"\bgit\b[^#\n]*\bclean\b[^#\n]*\s-ff[a-zA-Z]*\b")),
]

PROVE_RE = re.compile(r"(?:fm-custody\.sh[\"']?\s+prove\b|\bfm_custody_prove\b)")
FUNC_START_RE = re.compile(r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*(?:\(\s*\))?\s*\{")
HEREDOC_RE = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
MESSAGE_CMD_RE = re.compile(r"^\s*(?:echo|printf|warn|die|log_line|retain|backoff|fm_mp_verdict)\b")

# Legacy sites present before H4b (e.g., fm-teardown.sh before H4a, disposable
# lab/seed helpers, temporary ref cleanup in fm-spawn.sh). New sites fail.
ALLOWLIST: set[tuple[str, str, str]] = {
    ("bin/fm-home-seed.sh", "seed_return_treehouse_home", "treehouse-return"),
    ("bin/fm-live-lab.sh", "check_treehouse", "treehouse-return"),
    ("bin/fm-spawn.sh", "spawn_abort_cleanup", "git-update-ref-delete"),
    ("bin/fm-task-copy-lib.sh", "fm_task_copy_treehouse_pool_dir", "treehouse-return"),
    ("bin/fm-teardown-nested-lib.sh", "teardown_foreign_copy_dispose", "git-worktree-remove"),
    ("bin/fm-teardown.sh", "<top-level>", "git-branch-delete"),
    ("bin/fm-teardown.sh", "reap_task_archive_branches", "git-update-ref-delete"),
    ("bin/fm-teardown.sh", "teardown_lease_slot_by_path", "treehouse-return"),
    ("bin/fm-teardown.sh", "teardown_nested_slot", "git-branch-delete"),
    ("bin/fm-teardown.sh", "teardown_release_misdirected_leases", "treehouse-return"),
    ("bin/fm-teardown.sh", "teardown_remove_own_nested_copies", "git-worktree-remove"),
    ("bin/fm-teardown.sh", "teardown_reserve_pool_slot", "treehouse-return"),
    ("bin/fm-teardown.sh", "teardown_scrub_scratch_copy", "git-clean-ff"),
    ("bin/fm-teardown.sh", "teardown_skipped_copies", "treehouse-return"),
    ("bin/fm-teardown.sh", "teardown_treehouse_return", "treehouse-return"),
}


def strip_comment(line: str) -> str:
    in_sq = False
    in_dq = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and not in_sq:
            escaped = True
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
        elif ch == '"' and not in_sq:
            in_dq = not in_dq
        elif ch == "#" and not in_sq and not in_dq:
            if idx == 0 or line[idx - 1].isspace() or line[idx - 1] in ";|&(":
                return line[:idx]
    return line


def strip_quoted_strings(line: str) -> str:
    out: list[str] = []
    in_sq = False
    in_dq = False
    escaped = False
    for ch in line:
        if escaped:
            escaped = False
            continue
        if ch == "\\" and not in_sq:
            escaped = True
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
            out.append(" ")
            continue
        if ch == '"' and not in_sq:
            in_dq = not in_dq
            out.append(" ")
            continue
        if in_sq or in_dq:
            out.append(" ")
        else:
            out.append(ch)
    return "".join(out)


def brace_delta(code: str) -> int:
    cleaned = strip_quoted_strings(code)
    # Ignore ${...} parameter expansions
    cleaned = re.sub(r"\$\{[^}]*\}", "", cleaned)
    return cleaned.count("{") - cleaned.count("}")


def scan_file(path: pathlib.Path, rel: str) -> list[tuple[str, int, str, str]]:
    if rel in EXEMPT_FILES:
        return []
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    scopes: dict[str, list[tuple[int, str]]] = {"<top-level>": []}
    cur_func: str | None = None
    depth = 0
    heredoc_delim: str | None = None
    heredoc_strip_tabs = False

    for lineno, raw in enumerate(lines, start=1):
        if heredoc_delim is not None:
            candidate = raw.lstrip("\t") if heredoc_strip_tabs else raw
            if candidate == heredoc_delim:
                heredoc_delim = None
            continue

        code = strip_comment(raw)
        if not code.strip():
            continue

        if cur_func is None:
            m = FUNC_START_RE.match(code)
            if m:
                cur_func = m.group(1)
                scopes.setdefault(cur_func, [])
                depth = brace_delta(code)
                scopes[cur_func].append((lineno, code))
                if depth <= 0:
                    cur_func = None
                    depth = 0
            else:
                scopes["<top-level>"].append((lineno, code))
        else:
            scopes[cur_func].append((lineno, code))
            depth += brace_delta(code)
            if depth <= 0:
                cur_func = None
                depth = 0

        hm = HEREDOC_RE.search(code)
        if hm and "<<<" not in code:
            heredoc_delim = hm.group(2)
            heredoc_strip_tabs = "<<-" in code

    violations: list[tuple[str, int, str, str]] = []
    for func_name, entries in scopes.items():
        has_prove = any(PROVE_RE.search(c) for _, c in entries)
        if has_prove:
            continue
        for lineno, code in entries:
            if MESSAGE_CMD_RE.match(code):
                continue
            # Ignore pure variable assignments whose RHS is a quoted string (e.g., msg="... treehouse return ...")
            if re.match(r"^\s*(?:local\s+)?[A-Za-z_][A-Za-z0-9_]*=", code):
                rhs = code.split("=", 1)[1]
                if not ("$(" in rhs or "`" in rhs):
                    continue
            for kind, pat in DISCARD_PATTERNS:
                if pat.search(code):
                    violations.append((rel, lineno, func_name, kind))
    return violations


def default_targets() -> list[pathlib.Path]:
    targets: list[pathlib.Path] = []
    for pattern in ("bin/*.sh", "bin/backends/*.sh"):
        targets.extend(sorted(ROOT.glob(pattern)))
    return targets


def main(argv: list[str]) -> int:
    if len(argv) < 2 or argv[1] not in ("check", "report"):
        sys.stderr.write("usage: fm-discard-lint.py <check|report> [PATH...]\n")
        return 2
    action = argv[1]
    raw_paths = argv[2:]
    paths = [pathlib.Path(p) for p in raw_paths] if raw_paths else default_targets()
    failed = 0
    for path in paths:
        if not path.is_file():
            continue
        try:
            rel = path.resolve().relative_to(ROOT).as_posix()
        except ValueError:
            rel = path.as_posix()
        for v_rel, lineno, func_name, kind in scan_file(path, rel):
            if action == "report":
                tag = "allowlisted" if (v_rel, func_name, kind) in ALLOWLIST else "NEW"
                print(f"{tag}\t{v_rel}:{lineno}\t{func_name}\t{kind}")
            else:
                if (v_rel, func_name, kind) not in ALLOWLIST:
                    sys.stderr.write(
                        f"fm-discard-lint: {v_rel}:{lineno}: {func_name}: {kind} without fm-custody.sh prove\n"
                    )
                    failed += 1
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
