#!/usr/bin/env python3
"""Authoritative Vernant & Firstmate enforcement-plane path classifier and scope guard.

Single owner of:
  - Protected enforcement-plane path classification (Vernant & Firstmate + enclosing dirs).
  - Component-wise O_NOFOLLOW regular-file contract validation under data/<task>/
    and single-read SHA-256 verification against state/<task-id>.meta contract=<path>@<sha256>.
  - Strict fail-closed whitelist grammar for Scope: and Excluded:/Out of scope overrides.
  - Sanitized merge_base..head git diff enforcement (--no-renames, zero two-dot misses).
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
from pathlib import Path


FM_PROTECTED_FILES = frozenset({
    # Spawn / promote / control / DoD / hold gates
    "bin/fm-enforcement-plane.py",
    "bin/fm-dod-lib.sh",
    "bin/fm-dod-registry.py",
    "bin/fm-slot-provision-lib.sh",
    "bin/fm-spawn.sh",
    "bin/fm-promote.sh",
    "bin/fm-control.sh",
    "bin/fm-role-lib.sh",
    "bin/fm-afk-contract.sh",
    "bin/fm-lease-lib.sh",
    "bin/fm-captain-hold.sh",
    "bin/fm-procevent.sh",
    "bin/fm-procevent-lib.sh",
    "bin/fm-procevent-lavish.sh",
    "bin/fm_slack_watch.py",
    # Preflight / CI / static guard / lint gates (fm-test-size-guard.sh is advisory only)
    "bin/fm-prepush-check.sh",
    "bin/fm-prepush-hook.sh",
    "bin/fm-fast-guards.sh",
    "bin/fm-pr-guards.sh",
    "bin/fm-guard-readiness.py",
    "bin/fm-guard-lint.sh",
    "bin/fm-guard-sites.py",
    "bin/fm-guard-refcheck.sh",
    "bin/fm-guard-registry-lib.sh",
    "bin/fm-defaults-lint.py",
    "bin/fm-correct-lint.py",
    "bin/fm-sweep-config-lint.py",
    "bin/fm-doc-audience-check.sh",
    "bin/fm-lint.sh",
    "bin/fm-lint-workflows.sh",
    "bin/fm-test-run.sh",
    "bin/fm-test-fixed-waits.py",
    # Review / merge / Cold-Verifier gates & registries
    "bin/fm-pr-auto-review.py",
    "bin/fm-pr-ready-reconcile.sh",
    "bin/fm-pr-merge.sh",
    "bin/fm-merge-local.sh",
    "bin/fm-pr-check.sh",
    "bin/fm-pr-lib.sh",
    "bin/fm-review-record.py",
    "bin/fm-review-runner.py",
    "bin/fm-review-diff.sh",
    "bin/fm-premise-redesign-check.py",
    "bin/fm-evidence-receipt.py",
    "bin/fm-merge-authority-lib.sh",
    "docs/cold-verifier-constitution.md",
    "docs/guards/registry.json",
    "docs/defaults/registry.json",
    ".agents/skills/agent-skill-trigger-index/triggers.json",
})

STATIC_GATE_PREFIXES = (
    ".github/workflows",
    ".github/v3",
    "scripts/ci",
)

STATIC_ENCLOSING_DIRS = frozenset({
    ".",
    ".github",
    ".github/workflows",
    ".github/v3",
    "scripts/ci",
    "bin",
    "docs",
    "docs/guards",
    "docs/defaults",
    ".agents",
    ".agents/skills",
    ".agents/skills/agent-skill-trigger-index",
})

EXCLUSION_TOP_DIRS = frozenset({"bin", "docs", "scripts", ".github", ".agents"})

ALLOWED_SCOPE_CONNECTORS = frozenset({
    "and", "or", "only", "limited", "to", "files", "paths", "in", "under",
})

SAFE_PATH_RE = re.compile(r"^[A-Za-z0-9._/*?-]+$")
ROOT_FILENAME_RE = re.compile(r"^\.?[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+$")
HEX64_RE = re.compile(r"^[0-9a-fA-F]{64}$")
COMMIT_SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$|^[0-9a-fA-F]{64}$")

SCOPE_FIELD_RE = re.compile(
    r"^[ \t]*(?:[-*+][ \t]+)?\*{0,2}Scope\*{0,2}[ \t]*:(.*)$"
)
SCOPE_HEADING_RE = re.compile(r"^#{1,6}[ \t]+Scope(?:\s*:)?[ \t]*$")
ANY_HEADING_RE = re.compile(r"^#{1,6}[ \t]+\S")
EXCL_FIELD_RE = re.compile(
    r"^[ \t]*(?:[-*+][ \t]+)?\*{0,2}(?:Excluded|Out[ \t]+of[ \t]+scope)\*{0,2}[ \t]*:(.*)$",
    re.I,
)
EXCL_HEADING_RE = re.compile(
    r"^#{1,6}[ \t]+(?:Excluded|Out[ \t]+of[ \t]+scope)(?:[ \t]*:|\b|$)",
    re.I,
)
ANY_NAMED_FIELD_RE = re.compile(
    r"^[ \t]*(?:[-*+][ \t]+)?\*{0,2}[A-Za-z][A-Za-z0-9 _/-]*\*{0,2}[ \t]*:"
)
INLINE_EXCL_SPLIT_RE = re.compile(
    r"(?i)(?:^|[.;\s])(?:Excluded|Out[ \t]+of[ \t]+scope)[ \t]*:"
)

POLICY_SCRIPT_EXT_RE = re.compile(
    r"(?<![A-Za-z0-9_./-])(?:\./)?([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+\.(?:py|sh|bash|ts|js|mjs|rb|pl))(?![A-Za-z0-9_./-])"
)
POLICY_RUNNER_RE = re.compile(
    r"\b(?:python3?|bash|sh|node|bun|deno)(?:\s+-\S+)*\s+(?:\./)?([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+)"
)


class EnforcementPlaneError(Exception):
    """Structured fail-closed enforcement-plane refusal error."""

    def __init__(self, code: str, message: str, targets: list[str] | None = None):
        super().__init__(message)
        self.code = code
        self.message = message
        self.targets = targets or []


def _clean_git_env() -> dict[str, str]:
    strip_exact = {
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_CONFIG",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
        "GIT_GRAFT_FILE",
    }
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in strip_exact
        and not k.startswith("GIT_CONFIG_KEY_")
        and not k.startswith("GIT_CONFIG_VALUE_")
    }
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = os.devnull
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = os.devnull
    env["GIT_CONFIG_COUNT"] = "1"
    env["GIT_CONFIG_KEY_0"] = "diff.renames"
    env["GIT_CONFIG_VALUE_0"] = "false"
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def _git_run(repo_dir: str | Path, *args: str, decode: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", str(repo_dir), *args],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=decode,
        check=False,
        env=_clean_git_env(),
    )


def normalize_repo_path(raw: str, *, allow_glob: bool = False) -> tuple[str, str, bool]:
    """Validate and normalize a repo-relative path or optional directory/glob spec."""
    if not isinstance(raw, str):
        raise EnforcementPlaneError("INVALID_PATH", f"non-string path target: {raw!r}")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in raw) or "\x00" in raw:
        raise EnforcementPlaneError("INVALID_PATH", f"path contains control characters: {raw!r}")
    text = raw.strip()
    if not text or "\\" in text:
        raise EnforcementPlaneError("INVALID_PATH", f"empty or backslash path: {raw!r}")
    if text.startswith("/") or text.startswith("~"):
        raise EnforcementPlaneError("INVALID_PATH", f"non-repo-relative path: {raw!r}")
    while text.startswith("./") and len(text) > 2:
        text = text[2:]
    if text in (".", "./"):
        return ".", ".", True
    is_dir = text.endswith("/")
    trimmed = text.rstrip("/")
    if not trimmed or "//" in trimmed:
        raise EnforcementPlaneError("INVALID_PATH", f"malformed path segments: {raw!r}")
    parts = trimmed.split("/")
    for seg in parts:
        if not seg or seg in (".", ".."):
            raise EnforcementPlaneError("INVALID_PATH", f"traversal or empty segment in path: {raw!r}")
        if not allow_glob and ("*" in seg or "?" in seg):
            continue
    norm = "/".join(parts)
    return norm, norm.lower(), is_dir


def _o_nofollow_open_under_root(root_dir: str | Path, rel_path: str) -> bytes | None:
    """Walk rel_path from root_dir using O_NOFOLLOW; return bytes or None if absent."""
    root_str = os.fspath(root_dir)
    if not os.path.isdir(root_str):
        return None
    parts = rel_path.split("/")
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    cur_fd = -1
    try:
        cur_fd = os.open(root_str, os.O_RDONLY | os.O_DIRECTORY)
        for idx, comp in enumerate(parts):
            last = idx == len(parts) - 1
            flags = os.O_RDONLY | nofollow | (0 if last else os.O_DIRECTORY)
            try:
                nxt_fd = os.open(comp, flags, dir_fd=cur_fd)
            except FileNotFoundError:
                return None
            except OSError as exc:
                raise EnforcementPlaneError(
                    "PR_POLICY_GATE_UNREADABLE",
                    f"blocked symlink or unreadable gate component {comp!r} under {root_str}: {exc}",
                ) from exc
            finally:
                os.close(cur_fd)
                cur_fd = -1
            cur_fd = nxt_fd
        info = os.fstat(cur_fd)
        if not stat.S_ISREG(info.st_mode):
            raise EnforcementPlaneError(
                "PR_POLICY_GATE_UNREADABLE",
                f"{rel_path} under {root_str} is not a regular file",
            )
        chunks = []
        while True:
            chunk = os.read(cur_fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        if cur_fd >= 0:
            os.close(cur_fd)


def _extract_gate_scripts_from_yaml(text: str, source_label: str) -> set[str]:
    scripts: set[str] = set()
    for raw_line in text.splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        code = stripped.split(" #", 1)[0]
        candidates = set(POLICY_SCRIPT_EXT_RE.findall(code))
        candidates.update(POLICY_RUNNER_RE.findall(code))
        for cand in candidates:
            norm, low, _ = normalize_repo_path(cand)
            if norm == ".":
                raise EnforcementPlaneError(
                    "PR_POLICY_GATE_UNSAFE_PATH",
                    f"unsafe script reference {cand!r} in {source_label}",
                )
            scripts.add(low)
    return scripts


def _collect_pr_policy_gate_scripts(
    repo_dirs: list[str | Path],
    refs: list[str] | None,
) -> set[str]:
    gate_rel = ".github/workflows/pr-policy-gate.yml"
    scripts: set[str] = set()
    seen_roots: list[str] = []
    for cand_dir in repo_dirs:
        if not cand_dir:
            continue
        cand_str = os.fspath(cand_dir)
        if cand_str in seen_roots or not os.path.isdir(cand_str):
            continue
        seen_roots.append(cand_str)
        raw = _o_nofollow_open_under_root(cand_str, gate_rel)
        if raw is not None:
            try:
                text = raw.decode("utf-8")
            except UnicodeDecodeError as exc:
                raise EnforcementPlaneError(
                    "PR_POLICY_GATE_UNREADABLE",
                    f"{gate_rel} is not valid UTF-8: {exc}",
                ) from exc
            scripts.update(_extract_gate_scripts_from_yaml(text, gate_rel))
        if refs:
            for ref in refs:
                if not ref or re.fullmatch(r"0+", ref):
                    continue
                tree = _git_run(cand_str, "ls-tree", "-z", ref, "--", gate_rel)
                if tree.returncode == 0 and tree.stdout:
                    entry = tree.stdout.split("\x00", 1)[0]
                    if entry.startswith("120000 "):
                        raise EnforcementPlaneError(
                            "PR_POLICY_GATE_SYMLINK",
                            f"{gate_rel} at ref {ref} is a symlink (mode 120000)",
                        )
                    shown = _git_run(cand_str, "show", f"{ref}:{gate_rel}")
                    if shown.returncode != 0:
                        raise EnforcementPlaneError(
                            "PR_POLICY_GATE_UNREADABLE",
                            f"cannot read {gate_rel} at ref {ref}",
                        )
                    scripts.update(
                        _extract_gate_scripts_from_yaml(shown.stdout, f"{ref}:{gate_rel}")
                    )
    return scripts


def _dir_has_vernant_markers(repo_dirs: list[str | Path]) -> tuple[bool, set[str]]:
    """Detect Vernant repository markers and tracked baseline/allowlist paths."""
    has_vernant = False
    extra_dirs: set[str] = set()
    for d in repo_dirs:
        if not d or not os.path.isdir(os.fspath(d)):
            continue
        p = Path(d)
        for marker in ("scripts/ci", ".github/v3", ".github/workflows/pr-policy-gate.yml"):
            if os.path.lexists(str(p / marker)):
                has_vernant = True
        listed = _git_run(p, "ls-files", "-z", "--", "scripts", ".github")
        if listed.returncode == 0 and listed.stdout:
            for rel in listed.stdout.split("\x00"):
                if not rel:
                    continue
                low = rel.lower()
                if (
                    low.startswith("scripts/ci/")
                    or low.startswith(".github/v3/")
                    or low == ".github/workflows/pr-policy-gate.yml"
                ):
                    has_vernant = True
                if "baseline" in low or "allowlist" in low:
                    parts = low.split("/")
                    for i in range(1, len(parts)):
                        extra_dirs.add("/".join(parts[:i]))
    return has_vernant, extra_dirs


def _target_looks_like_dir(norm: str, is_dir: bool, repo_dirs: list[str | Path], known_dirs: set[str]) -> bool:
    if is_dir or norm == "." or norm.lower() in known_dirs:
        return True
    for d in repo_dirs:
        if d and os.path.isdir(os.path.join(os.fspath(d), norm)):
            return True
    return False


def _match_prefix_wildcard(low_target: str, known_dirs: set[str]) -> bool:
    if "*" not in low_target and "?" not in low_target:
        return False
    segs = low_target.split("/")
    for d in known_dirs:
        if d == ".":
            return True
        if _segment_glob_match(segs, d.split("/")):
            return True
    for pf in FM_PROTECTED_FILES:
        if _segment_glob_match(segs, pf.split("/")):
            return True
    for gp in STATIC_GATE_PREFIXES:
        gp_segs = gp.split("/")
        if _segment_glob_match(segs, gp_segs) or _segment_glob_match(segs, gp_segs + ["placeholder"]):
            return True
    return False


def classify_enforcement_paths(
    targets: list[str],
    repo_dir: str | Path | None = None,
    worktree_dir: str | Path | None = None,
    refs: list[str] | None = None,
) -> dict[str, object]:
    """Classify repo-relative targets against Vernant and Firstmate enforcement-plane classes."""
    repo_dirs = [d for d in (repo_dir, worktree_dir) if d]
    gate_scripts = _collect_pr_policy_gate_scripts(repo_dirs, refs)
    has_vernant, extra_dirs = _dir_has_vernant_markers(repo_dirs)

    enclosing_dirs = set(STATIC_ENCLOSING_DIRS) | extra_dirs
    for script in gate_scripts:
        parts = script.split("/")
        for i in range(1, len(parts)):
            enclosing_dirs.add("/".join(parts[:i]))
        if parts[0] == "scripts":
            has_vernant = True
    if has_vernant:
        enclosing_dirs.add("scripts")

    protected_exact = set(FM_PROTECTED_FILES) | gate_scripts
    results = []
    protected_targets = []
    dir_targets = set()

    for raw in targets:
        norm, low, is_dir = normalize_repo_path(raw, allow_glob=True)
        treat_as_dir = _target_looks_like_dir(norm, is_dir, repo_dirs, enclosing_dirs)
        reason = None
        if norm == ".":
            reason = "enclosing_root_dir"
        elif low in protected_exact:
            reason = "protected_file_or_gate_script"
        elif any(low == p or low.startswith(p + "/") for p in STATIC_GATE_PREFIXES):
            reason = "protected_subtree"
        elif "baseline" in low or "allowlist" in low:
            reason = "protected_baseline_or_allowlist"
        elif low in enclosing_dirs and treat_as_dir:
            reason = "protected_parent_dir"
        elif _match_prefix_wildcard(low, enclosing_dirs):
            reason = "protected_wildcard_target"
        elif any(low.startswith(s + "/") for s in gate_scripts):
            reason = "protected_gate_script"
        if reason is not None:
            protected_targets.append(norm)
            if treat_as_dir:
                dir_targets.add(low)
        results.append({
            "raw": raw,
            "norm": norm,
            "low": low,
            "is_dir": treat_as_dir,
            "protected": reason is not None,
            "reason": reason,
        })

    return {
        "entries": results,
        "protected": protected_targets,
        "dir_targets": dir_targets,
        "gate_scripts": sorted(gate_scripts),
        "enclosing_dirs": sorted(enclosing_dirs),
    }


def _strip_fences_and_comments(text: str) -> str:
    """Remove Markdown fenced blocks, HTML comments, and blank-line 4-space code blocks."""
    out_lines: list[str] = []
    in_fence = False
    fence_char = ""
    fence_len = 0
    for line in text.split("\n"):
        if not in_fence:
            m = re.match(r"^ {0,3}(`{3,}|~{3,})", line)
            if m:
                marker = m.group(1)
                if marker[0] == "`" and "`" in line[m.end():]:
                    out_lines.append(line)
                    continue
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
                continue
            out_lines.append(line)
        else:
            m = re.match(rf"^ {{0,3}}{re.escape(fence_char)}{{{fence_len},}}[ \t]*$", line)
            if m:
                in_fence = False
                fence_char = ""
                fence_len = 0
    if in_fence:
        raise EnforcementPlaneError(
            "CONTRACT_UNCLOSED_FENCE",
            "contract contains an unclosed fenced code block",
        )
    joined = "\n".join(out_lines)
    # Strip balanced HTML comments outside fenced blocks.
    cleaned_parts: list[str] = []
    pos = 0
    while True:
        start = joined.find("<!--", pos)
        if start == -1:
            cleaned_parts.append(joined[pos:])
            break
        cleaned_parts.append(joined[pos:start])
        end = joined.find("-->", start + 4)
        if end == -1:
            raise EnforcementPlaneError(
                "CONTRACT_UNCLOSED_COMMENT",
                "contract contains an unclosed HTML comment",
            )
        pos = end + 3
    lines = "".join(cleaned_parts).split("\n")
    # Drop standalone indented code blocks that appear immediately after a blank line.
    final_lines: list[str] = []
    prev_blank = True
    in_indented_code = False
    for line in lines:
        if not line.strip():
            in_indented_code = False
            prev_blank = True
            final_lines.append(line)
            continue
        is_indented = line.startswith("    ") or line.startswith("\t")
        if in_indented_code:
            if is_indented:
                continue
            in_indented_code = False
        elif prev_blank and is_indented and not re.match(r"^[ \t]*[-*+][ \t]+", line):
            in_indented_code = True
            continue
        prev_blank = False
        final_lines.append(line)
    return "\n".join(final_lines)


def _extract_scope_and_excluded_blocks(cleaned: str) -> tuple[str, list[str]]:
    """Extract the unique Scope: block and all Excluded / Out-of-scope text blocks."""
    lines = cleaned.split("\n")
    scope_blocks: list[str] = []
    excluded_blocks: list[str] = []
    idx = 0
    total = len(lines)
    while idx < total:
        line = lines[idx]
        m_scope_hdr = SCOPE_HEADING_RE.match(line)
        if m_scope_hdr:
            buf: list[str] = []
            idx += 1
            while idx < total and not ANY_HEADING_RE.match(lines[idx]):
                buf.append(lines[idx])
                idx += 1
            scope_blocks.append("\n".join(buf))
            continue

        m_excl_hdr = EXCL_HEADING_RE.match(line)
        if m_excl_hdr:
            buf = []
            idx += 1
            while idx < total and not ANY_HEADING_RE.match(lines[idx]):
                buf.append(lines[idx])
                idx += 1
            excluded_blocks.append("\n".join(buf))
            continue

        m_excl_field = EXCL_FIELD_RE.match(line)
        if m_excl_field:
            buf = [m_excl_field.group(1)]
            idx += 1
            while idx < total:
                nxt = lines[idx]
                if not nxt.strip():
                    idx += 1
                    break
                if ANY_HEADING_RE.match(nxt) or ANY_NAMED_FIELD_RE.match(nxt):
                    break
                if re.match(r"^[-*+][ \t]+", nxt):
                    break
                buf.append(nxt)
                idx += 1
            excluded_blocks.append("\n".join(buf))
            continue

        m_scope_field = SCOPE_FIELD_RE.match(line)
        if m_scope_field:
            buf = [m_scope_field.group(1)]
            idx += 1
            while idx < total:
                nxt = lines[idx]
                if not nxt.strip():
                    idx += 1
                    break
                if ANY_HEADING_RE.match(nxt) or ANY_NAMED_FIELD_RE.match(nxt):
                    break
                if re.match(r"^[-*+][ \t]+", nxt):
                    break
                buf.append(nxt)
                idx += 1
            scope_blocks.append("\n".join(buf))
            continue

        idx += 1

    if len(scope_blocks) == 0:
        raise EnforcementPlaneError("CONTRACT_SCOPE_EMPTY", "contract declares no Scope: block")
    if len(scope_blocks) > 1:
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_AMBIGUOUS",
            f"contract declares {len(scope_blocks)} Scope: blocks; expected exactly 1",
        )
    raw_scope = scope_blocks[0]
    m_split = INLINE_EXCL_SPLIT_RE.search(raw_scope)
    if m_split:
        scope_part = raw_scope[: m_split.start()]
        excluded_blocks.append(raw_scope[m_split.end():])
    else:
        scope_part = raw_scope
    return scope_part, excluded_blocks


def _tokenize_scope_text(text: str, *, strict_mode: bool) -> list[tuple[str, bool]]:
    """Tokenize Scope or Excluded text, preserving backtick delimiters for strict validation."""
    if strict_mode:
        if text.count("`") % 2 != 0:
            raise EnforcementPlaneError("CONTRACT_SCOPE_AMBIGUOUS", "unbalanced backticks in Scope:")
        if any(ch in text for ch in "()[]"):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_AMBIGUOUS",
                "parentheses or brackets are forbidden in strict Scope: grammar",
            )
    tokens: list[tuple[str, bool]] = []
    for raw_line in text.splitlines():
        line = re.sub(r"^[ \t]*[-*+][ \t]+", "", raw_line)
        pos = 0
        n = len(line)
        while pos < n:
            ch = line[pos]
            if ch.isspace() or ch in ",;":
                pos += 1
                continue
            if ch == "`":
                end = line.find("`", pos + 1)
                if end == -1:
                    pos += 1
                    continue
                inner = line[pos + 1:end]
                pos = end + 1
                while pos < n and line[pos] in ".,;:!?":
                    pos += 1
                if strict_mode:
                    if not inner or any(c.isspace() or c in ",;()[]" for c in inner):
                        raise EnforcementPlaneError(
                            "CONTRACT_SCOPE_AMBIGUOUS",
                            f"invalid backticked Scope token `{inner}`",
                        )
                if inner:
                    tokens.append((inner, True))
                continue
            start = pos
            while pos < n and not line[pos].isspace() and line[pos] not in ",;`":
                pos += 1
            raw_tok = line[start:pos]
            if raw_tok:
                tokens.append((raw_tok, False))
    return tokens


def _validate_scope_path_spec(tok: str, was_backticked: bool) -> tuple[str, bool]:
    """Validate and normalize one strict Scope path/glob pattern."""
    raw = tok
    if not was_backticked:
        if raw in (".", "./", "..", ".*", "*."):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_OVERBROAD",
                f"overbroad wildcard/root token {tok!r} in Scope:",
            )
        raw = raw.rstrip(".,;:!?")
        if raw in ("", ".", "./", "..", ".*", "*."):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_OVERBROAD",
                f"overbroad or empty path token {tok!r} in Scope:",
            )
    if not raw or "\\" in raw or raw.startswith("/") or raw.startswith("~") or "//" in raw:
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_AMBIGUOUS",
            f"invalid repo path spec {tok!r} in Scope:",
        )
    if not SAFE_PATH_RE.fullmatch(raw):
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_AMBIGUOUS",
            f"unsupported characters in Scope token {tok!r}",
        )
    is_dir_spec = raw.endswith("/")
    trimmed = raw.rstrip("/")
    segs = trimmed.split("/")
    if any(not s or s in (".", "..") for s in segs):
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_OVERBROAD" if trimmed in (".", "..") else "CONTRACT_SCOPE_AMBIGUOUS",
            f"invalid segment in Scope token {tok!r}",
        )
    seg0 = segs[0]
    if "*" in seg0 or "?" in seg0 or seg0 in (".", "..", ".*"):
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_OVERBROAD",
            f"unanchored wildcard or overbroad first segment in Scope token {tok!r}",
        )
    if not was_backticked and not is_dir_spec and "/" not in trimmed and not ROOT_FILENAME_RE.fullmatch(trimmed):
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_AMBIGUOUS",
            f"unrecognized bare word {tok!r} violates strict Scope: whitelist grammar",
        )
    return trimmed.lower(), is_dir_spec


def _extract_excluded_spec(tok: str, was_backticked: bool) -> tuple[str, bool] | None:
    raw = tok if was_backticked else tok.rstrip(".,;:!?")
    if not raw or raw in (".", "./", "..") or "\\" in raw or "//" in raw:
        return None
    if not SAFE_PATH_RE.fullmatch(raw) or raw.startswith("/") or raw.startswith("~"):
        return None
    is_dir_spec = raw.endswith("/")
    trimmed = raw.rstrip("/")
    segs = trimmed.split("/")
    if any(not s or s in (".", "..") for s in segs):
        return None
    low = trimmed.lower()
    if (
        was_backticked
        or "/" in low
        or "*" in low
        or "?" in low
        or ROOT_FILENAME_RE.fullmatch(low)
        or low in EXCLUSION_TOP_DIRS
    ):
        return low, is_dir_spec
    return None


def parse_contract_scope_bytes(raw_bytes: bytes) -> tuple[list[tuple[str, bool]], list[tuple[str, bool]]]:
    """Decode and parse Scope: and Excluded:/Out of scope from exact contract bytes."""
    if b"\x00" in raw_bytes:
        raise EnforcementPlaneError("CONTRACT_UNREADABLE", "contract contains NUL bytes")
    try:
        text = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise EnforcementPlaneError("CONTRACT_UNREADABLE", f"contract is not UTF-8: {exc}") from exc
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    cleaned = _strip_fences_and_comments(text)
    scope_text, excluded_blocks = _extract_scope_and_excluded_blocks(cleaned)

    scope_patterns: list[tuple[str, bool]] = []
    for tok, was_bt in _tokenize_scope_text(scope_text, strict_mode=True):
        if not was_bt and tok.lower() in ALLOWED_SCOPE_CONNECTORS:
            continue
        scope_patterns.append(_validate_scope_path_spec(tok, was_bt))

    if not scope_patterns:
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_EMPTY",
            "contract Scope: contains zero authorized file or directory patterns",
        )

    excluded_patterns: list[tuple[str, bool]] = []
    for block in excluded_blocks:
        for tok, was_bt in _tokenize_scope_text(block, strict_mode=False):
            spec = _extract_excluded_spec(tok, was_bt)
            if spec is not None:
                excluded_patterns.append(spec)
    return scope_patterns, excluded_patterns


def _segment_glob_match(pat_segs: list[str], path_segs: list[str]) -> bool:
    """Segment-aware glob matching supporting ** over zero or more path segments."""
    memo: dict[tuple[int, int], bool] = {}

    def dfs(pi: int, ti: int) -> bool:
        key = (pi, ti)
        if key in memo:
            return memo[key]
        if pi == len(pat_segs) and ti == len(path_segs):
            res = True
        elif pi == len(pat_segs):
            res = False
        elif pat_segs[pi] == "**":
            res = dfs(pi + 1, ti) or (ti < len(path_segs) and dfs(pi, ti + 1))
        elif ti == len(path_segs):
            res = False
        else:
            res = fnmatch.fnmatchcase(path_segs[ti], pat_segs[pi]) and dfs(pi + 1, ti + 1)
        memo[key] = res
        return res

    return dfs(0, 0)


def _pattern_matches_file(pattern: str, is_dir_spec: bool, target_low: str) -> bool:
    if pattern == target_low:
        return True
    if "*" not in pattern and "?" not in pattern:
        return target_low.startswith(pattern + "/")
    if is_dir_spec and target_low.startswith(pattern + "/"):
        return True
    return _segment_glob_match(pattern.split("/"), target_low.split("/"))


def _pattern_covers_directory(pattern: str, is_dir_spec: bool, dir_low: str) -> bool:
    """True only when Scope covers the entire directory dir_low (never just one child file)."""
    if dir_low == ".":
        return False
    if pattern == dir_low or pattern == f"{dir_low}/**":
        return True
    if "*" not in pattern and "?" not in pattern:
        return dir_low.startswith(pattern + "/")
    dir_segs = dir_low.split("/")
    pat_segs = pattern.split("/")
    if pat_segs and pat_segs[-1] == "**":
        prefix_segs = pat_segs[:-1]
        if len(prefix_segs) <= len(dir_segs) and _segment_glob_match(prefix_segs, dir_segs[: len(prefix_segs)]):
            return True
    if is_dir_spec and len(pat_segs) == len(dir_segs):
        return _segment_glob_match(pat_segs, dir_segs)
    return _segment_glob_match(pat_segs, dir_segs + ["__any__"]) and _segment_glob_match(
        pat_segs, dir_segs + ["__sub__", "__any__"]
    )


def _exclusion_blocks_directory(excl: str, is_dir_spec: bool, dir_low: str) -> bool:
    if dir_low == ".":
        return True
    if excl == dir_low or excl.startswith(dir_low + "/"):
        return True
    return _pattern_covers_directory(excl, is_dir_spec, dir_low) or _pattern_matches_file(
        excl, is_dir_spec, dir_low
    )


def _pattern_list_covers_target(
    scope_patterns: list[tuple[str, bool]],
    excluded_patterns: list[tuple[str, bool]],
    target_low: str,
    treat_as_dir: bool,
) -> bool:
    if treat_as_dir:
        if any(_exclusion_blocks_directory(ep, ed, target_low) for ep, ed in excluded_patterns):
            return False
        return any(_pattern_covers_directory(sp, sd, target_low) for sp, sd in scope_patterns)
    if any(_pattern_matches_file(ep, ed, target_low) for ep, ed in excluded_patterns):
        return False
    return any(_pattern_matches_file(sp, sd, target_low) for sp, sd in scope_patterns)


def _resolve_meta_data_dir(meta_path: str | Path, data_dir: str | Path | None) -> Path:
    if data_dir:
        return Path(data_dir)
    env_data = os.environ.get("FM_DATA_OVERRIDE")
    if env_data:
        return Path(env_data)
    env_home = os.environ.get("FM_HOME")
    if env_home:
        return Path(env_home) / "data"
    return Path(meta_path).resolve().parent.parent / "data"


def _read_authoritative_meta_contract(meta_path: str | Path) -> str:
    """Open regular non-symlink meta_path and extract unique contract=<path>@<sha256>."""
    if not meta_path:
        raise EnforcementPlaneError("CONTRACT_META_MISSING", "missing state/<task-id>.meta path")
    meta_str = os.fspath(meta_path)
    if not os.path.lexists(meta_str):
        raise EnforcementPlaneError("CONTRACT_META_MISSING", f"task meta absent: {meta_str}")
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(meta_str, os.O_RDONLY | nofollow)
    except OSError as exc:
        raise EnforcementPlaneError("CONTRACT_META_UNREADABLE", f"cannot open meta {meta_str}: {exc}") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise EnforcementPlaneError("CONTRACT_META_UNREADABLE", f"meta is not a regular file: {meta_str}")
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        content = b"".join(chunks).decode("utf-8", errors="strict")
    except (OSError, UnicodeDecodeError) as exc:
        raise EnforcementPlaneError("CONTRACT_META_UNREADABLE", f"unreadable meta {meta_str}: {exc}") from exc
    finally:
        os.close(fd)

    pins: list[str] = []
    for line in content.replace("\r\n", "\n").splitlines():
        if line.startswith("contract="):
            pins.append(line.split("=", 1)[1].strip())
    if not pins or not any(pins):
        raise EnforcementPlaneError(
            "CONTRACT_PIN_MISSING",
            f"task meta {meta_str} pins no contract=<path>@<sha256>",
        )
    unique = list(dict.fromkeys(pins))
    if len(unique) != 1 or len(pins) != 1:
        raise EnforcementPlaneError(
            "CONTRACT_PIN_CONFLICT",
            f"task meta {meta_str} contains conflicting or duplicate contract= lines",
        )
    pin = unique[0]
    if "@" not in pin:
        raise EnforcementPlaneError(
            "CONTRACT_PIN_MALFORMED",
            f"contract pin in {meta_str} must be <path>@<64-hex-sha256>: {pin!r}",
        )
    cpath, csha = pin.rsplit("@", 1)
    if not cpath or not HEX64_RE.fullmatch(csha):
        raise EnforcementPlaneError(
            "CONTRACT_PIN_MALFORMED",
            f"contract pin in {meta_str} lacks valid 64-hex SHA-256: {pin!r}",
        )
    return pin


def _open_verified_contract_bytes(contract_pin: str, data_dir: Path) -> bytes:
    """Walk component-by-component with O_NOFOLLOW inside data_dir and read+hash exact bytes once."""
    cpath_raw, expected_sha = contract_pin.rsplit("@", 1)
    if "\x00" in cpath_raw or not cpath_raw.strip():
        raise EnforcementPlaneError("CONTRACT_OUTSIDE_DATA_DIR", f"invalid contract path: {cpath_raw!r}")
    if not os.path.isdir(str(data_dir)):
        raise EnforcementPlaneError("CONTRACT_OUTSIDE_DATA_DIR", f"missing data directory: {data_dir}")

    abs_data = os.path.abspath(str(data_dir))
    if os.path.islink(abs_data):
        raise EnforcementPlaneError(
            "CONTRACT_SYMLINK_OR_UNREADABLE",
            f"data directory {data_dir} must not be a symlink",
        )
    canon_data = os.path.realpath(abs_data)
    abs_cpath = os.path.abspath(cpath_raw)
    rel = None
    if abs_cpath.startswith(abs_data + os.sep):
        rel = os.path.relpath(abs_cpath, abs_data)
    elif abs_cpath.startswith(canon_data + os.sep):
        rel = os.path.relpath(abs_cpath, canon_data)
    else:
        # Handle OS ancestor symlinks (e.g. /tmp vs /private/tmp) above data_dir without following links inside data_dir.
        cparts = Path(abs_cpath).parts
        dname = os.path.basename(canon_data)
        for i in range(1, len(cparts)):
            if cparts[i] != dname:
                continue
            cand_prefix = os.path.join(*cparts[: i + 1])
            if not os.path.islink(cand_prefix):
                try:
                    if os.path.samefile(cand_prefix, canon_data):
                        rel = os.path.join(*cparts[i + 1 :]) if i + 1 < len(cparts) else ""
                        break
                except OSError:
                    continue
    if not rel:
        raise EnforcementPlaneError(
            "CONTRACT_OUTSIDE_DATA_DIR",
            f"contract path {cpath_raw} is outside data directory {data_dir}",
        )
    rel_parts = rel.split(os.sep)
    if len(rel_parts) < 2 or any(p in ("", ".", "..") for p in rel_parts):
        raise EnforcementPlaneError(
            "CONTRACT_OUTSIDE_DATA_DIR",
            f"contract path {cpath_raw} must live inside a task subdirectory of {data_dir}",
        )

    nofollow = getattr(os, "O_NOFOLLOW", 0)
    cur_fd = -1
    leaf_fd = -1
    try:
        cur_fd = os.open(canon_data, os.O_RDONLY | os.O_DIRECTORY)
        for comp in rel_parts[:-1]:
            try:
                nxt_fd = os.open(comp, os.O_RDONLY | os.O_DIRECTORY | nofollow, dir_fd=cur_fd)
            except OSError as exc:
                raise EnforcementPlaneError(
                    "CONTRACT_SYMLINK_OR_UNREADABLE",
                    f"contract parent component {comp!r} under {data_dir} is a symlink or unreadable: {exc}",
                ) from exc
            finally:
                os.close(cur_fd)
                cur_fd = -1
            cur_fd = nxt_fd
        try:
            leaf_fd = os.open(rel_parts[-1], os.O_RDONLY | nofollow, dir_fd=cur_fd)
        except OSError as exc:
            raise EnforcementPlaneError(
                "CONTRACT_SYMLINK_OR_UNREADABLE",
                f"contract file {cpath_raw} is a symlink or unreadable: {exc}",
            ) from exc
        finally:
            os.close(cur_fd)
            cur_fd = -1

        st = os.fstat(leaf_fd)
        if not stat.S_ISREG(st.st_mode):
            raise EnforcementPlaneError("CONTRACT_UNREADABLE", f"{cpath_raw} is not a regular file")

        # Reject hard-link aliasing against sibling or task brief.md.
        brief_candidates = [
            os.path.join(canon_data, *rel_parts[:-1], "brief.md"),
            os.path.join(canon_data, rel_parts[0], "brief.md"),
        ]
        for brief_cand in dict.fromkeys(brief_candidates):
            try:
                bst = os.lstat(brief_cand)
            except OSError:
                continue
            if (bst.st_dev, bst.st_ino) == (st.st_dev, st.st_ino):
                raise EnforcementPlaneError(
                    "CONTRACT_HARDLINK_TO_BRIEF",
                    f"contract {cpath_raw} is hard-linked to {brief_cand}",
                )

        chunks = []
        while True:
            chunk = os.read(leaf_fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        raw_bytes = b"".join(chunks)
    finally:
        if cur_fd >= 0:
            os.close(cur_fd)
        if leaf_fd >= 0:
            os.close(leaf_fd)

    actual_sha = hashlib.sha256(raw_bytes).hexdigest()
    if actual_sha != expected_sha.lower():
        raise EnforcementPlaneError(
            "CONTRACT_SHA256_MISMATCH",
            f"contract SHA-256 mismatch for {cpath_raw}: expected {expected_sha.lower()}, got {actual_sha}",
        )
    return raw_bytes


def format_remedy(code: str, detail: str, paths: list[str], task_id: str = "<task-id>") -> str:
    """Return consistent plain-English block diagnostic and contract-repin remedy."""
    listed = ", ".join(paths) if paths else "<protected enforcement-plane>"
    return (
        f"enforcement-plane refused ({code}): {detail} [targets: {listed}]. "
        f"Open a plain-English hold escalation (bin/fm-captain-hold.sh hold {task_id} ...); "
        f"once approved, have the unconfined supervisor amend contract.md (Scope: + - Amendment:) "
        f"and update contract=<path>@<new_sha256> in state/{task_id}.meta."
    )


def verify_contract_pin_scope(
    meta_path: str | Path | None,
    requested_paths: list[str],
    data_dir: str | Path | None = None,
    repo_dir: str | Path | None = None,
    worktree_dir: str | Path | None = None,
    gate_refs: list[str] | None = None,
) -> dict[str, object]:
    """Verify every protected requested_path against meta_path's pinned contract Scope:."""
    classified = classify_enforcement_paths(
        requested_paths,
        repo_dir=repo_dir,
        worktree_dir=worktree_dir,
        refs=gate_refs,
    )
    if os.environ.get("FM_SLOT_CONTRACT_PIN", "").strip():
        raise EnforcementPlaneError(
            "AMBIENT_CONTRACT_PIN_FORBIDDEN",
            "ambient FM_SLOT_CONTRACT_PIN environment override is forbidden; state/<task-id>.meta owns contract=",
        )
    protected = classified["protected"]
    if not protected:
        return {"ok": True, "status": "non_protected", "protected": [], "unauthorized": []}

    if not meta_path:
        raise EnforcementPlaneError(
            "CONTRACT_META_MISSING",
            f"protected path(s) {protected} require pinned task meta contract=<path>@<sha256>",
        )
    pin = _read_authoritative_meta_contract(meta_path)
    resolved_data = _resolve_meta_data_dir(meta_path, data_dir)
    raw_bytes = _open_verified_contract_bytes(pin, resolved_data)
    scope_patterns, excluded_patterns = parse_contract_scope_bytes(raw_bytes)

    unauthorized = []
    for entry in classified["entries"]:
        if not entry["protected"]:
            continue
        if not _pattern_list_covers_target(
            scope_patterns, excluded_patterns, entry["low"], entry["is_dir"]
        ):
            unauthorized.append(entry["norm"])

    if unauthorized:
        raise EnforcementPlaneError(
            "SCOPE_NOT_AUTHORIZED",
            f"protected enforcement-plane path(s) {unauthorized} are excluded or absent from pinned contract Scope:",
            targets=unauthorized,
        )
    return {
        "ok": True,
        "status": "authorized",
        "protected": protected,
        "unauthorized": [],
        "contract": pin,
    }


def _resolve_merge_base(repo_dir: Path, base_ref: str, head: str, fetch_missing: bool) -> str:
    if fetch_missing:
        for ref in (base_ref, head):
            chk = _git_run(repo_dir, "cat-file", "-e", f"{ref}^{{commit}}")
            if chk.returncode != 0:
                _git_run(repo_dir, "fetch", "--quiet", "--no-tags", "origin", ref)
    mb = _git_run(repo_dir, "merge-base", base_ref, head)
    mb_sha = mb.stdout.strip()
    if mb.returncode != 0 or not COMMIT_SHA_RE.fullmatch(mb_sha):
        raise EnforcementPlaneError(
            "GIT_MERGE_BASE_FAILED",
            f"failed to resolve git merge-base {base_ref}..{head} in {repo_dir}: {mb.stderr.strip() or f'exit {mb.returncode}'}",
        )
    return mb_sha


def check_git_diff(
    repo_dir: str | Path,
    base_ref: str,
    head: str,
    meta_path: str | Path | None = None,
    data_dir: str | Path | None = None,
    taskless: bool = False,
    fetch_missing: bool = True,
) -> dict[str, object]:
    """Diff merge_base..head with --no-renames and enforce contract Scope: on changed files."""
    if not repo_dir or not os.path.isdir(os.fspath(repo_dir)):
        raise EnforcementPlaneError("GIT_REPO_UNAVAILABLE", f"missing git checkout {repo_dir!r}")
    if not base_ref or not head:
        raise EnforcementPlaneError("GIT_REFS_MISSING", "both --base and --head are required")

    repo = Path(repo_dir)
    merge_base = _resolve_merge_base(repo, base_ref, head, fetch_missing)
    diff = _git_run(repo, "diff", "--name-only", "--no-renames", "-z", merge_base, head, decode=False)
    if diff.returncode != 0:
        err = diff.stderr.decode("utf-8", errors="replace").strip()
        raise EnforcementPlaneError(
            "GIT_DIFF_FAILED",
            f"git diff {merge_base}..{head} failed (exit {diff.returncode}): {err}",
        )
    raw_stdout = diff.stdout or b""
    changed_files = [
        chunk.decode("utf-8", errors="strict")
        for chunk in raw_stdout.split(b"\x00")
        if chunk
    ]
    if not changed_files:
        return {"ok": True, "status": "empty_diff", "changed": [], "protected": [], "merge_base": merge_base}

    effective_meta = None if taskless else meta_path
    refs = [r for r in (base_ref, merge_base, head) if r and not re.fullmatch(r"0+", r)]
    res = verify_contract_pin_scope(
        meta_path=effective_meta,
        requested_paths=changed_files,
        data_dir=data_dir,
        repo_dir=repo,
        gate_refs=refs,
    )
    res["changed"] = changed_files
    res["merge_base"] = merge_base
    return res


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Firstmate enforcement-plane owned-paths and PR-diff guard")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_cls = sub.add_parser("classify", help="Classify target paths")
    p_cls.add_argument("--repo", default="")
    p_cls.add_argument("--worktree", default="")
    p_cls.add_argument("--ref", action="append", default=[])
    p_cls.add_argument("--target", action="append", required=True)
    p_cls.add_argument("--json", action="store_true")

    p_scope = sub.add_parser("check-scope", help="Check requested paths against pinned contract meta")
    p_scope.add_argument("--meta", default="")
    p_scope.add_argument("--data-dir", default="")
    p_scope.add_argument("--repo", default="")
    p_scope.add_argument("--worktree", default="")
    p_scope.add_argument("--task-id", default="<task-id>")
    p_scope.add_argument("--ref", action="append", default=[])
    p_scope.add_argument("--target", action="append", default=[])
    p_scope.add_argument("--targets-file", default="")
    p_scope.add_argument("--json", action="store_true")

    p_diff = sub.add_parser("check-diff", help="Check PR merge_base..head diff against pinned contract meta")
    p_diff.add_argument("--repo", required=True)
    p_diff.add_argument("--base", required=True)
    p_diff.add_argument("--head", required=True)
    p_diff.add_argument("--meta", default="")
    p_diff.add_argument("--data-dir", default="")
    p_diff.add_argument("--task-id", default="<task-id>")
    p_diff.add_argument("--taskless", action="store_true")
    p_diff.add_argument("--no-fetch", action="store_true")
    p_diff.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    try:
        if args.cmd == "classify":
            res = classify_enforcement_paths(
                args.target,
                repo_dir=args.repo or None,
                worktree_dir=args.worktree or None,
                refs=args.ref or None,
            )
            if args.json:
                print(json.dumps(res))
            else:
                for p in res["protected"]:
                    print(p)
            return 0

        if args.cmd == "check-scope":
            targets = list(args.target)
            if args.targets_file:
                with open(args.targets_file, encoding="utf-8") as handle:
                    targets.extend(line.rstrip("\n") for line in handle if line.strip())
            res = verify_contract_pin_scope(
                meta_path=args.meta or None,
                requested_paths=targets,
                data_dir=args.data_dir or None,
                repo_dir=args.repo or None,
                worktree_dir=args.worktree or None,
                gate_refs=args.ref or None,
            )
            if args.json:
                print(json.dumps(res))
            return 0

        if args.cmd == "check-diff":
            res = check_git_diff(
                repo_dir=args.repo,
                base_ref=args.base,
                head=args.head,
                meta_path=args.meta or None,
                data_dir=args.data_dir or None,
                taskless=args.taskless,
                fetch_missing=not args.no_fetch,
            )
            if args.json:
                print(json.dumps(res))
            return 0

    except EnforcementPlaneError as exc:
        err_targets = exc.targets or getattr(args, "target", []) or []
        msg = format_remedy(exc.code, exc.message, err_targets, getattr(args, "task_id", "<task-id>"))
        if getattr(args, "json", False):
            print(json.dumps({"ok": False, "code": exc.code, "error": msg}))
        print(f"error: {msg}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
