#!/usr/bin/env python3
"""fm-correct-lint.py - block recurring quality, boundary, and coupling mistakes.

Enforces three recurring mistake classes found in Firstmate PR reviews, with
error messages that name the exact fix:
  1. Bash 3.2 `set -u` empty-array expansion (diff-ratchet on new/modified
     lines in bin/*.sh and bin/backends/*.sh): refuses unguarded "${ARR[@]}"
     or ${#ARR[@]} on arrays initialized as ARR=().
  2. Python bool-as-int in JSON parsers (diff-ratchet on new/modified lines in
     bin/*.py and ci/*.py that call json.load/json.loads): refuses
     isinstance(v, int) without excluding bool.
  3. Protected-class single-source drift (always-on): verifies
     bin/fm-pr-auto-review.py CLASSES matches the protected classes named in
     bin/fm-review-runner.py.
  4. Stage 2 read-only reviewer capability boundary (always-on): verifies
     bin/fm-review-runner.py never grants shell execution tools (Bash/bash) to
     isolated reviewers.

Usage:
  fm-correct-lint.py [--root DIR] [--base REF] [-h|--help]

Exit: 0 clean; 1 violation; 2 usage or git error.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

SET_U_RE = re.compile(r"(?m)^\s*set\s+-[a-zA-Z]*u\b")
EMPTY_ARRAY_INIT_RE = re.compile(r"(?m)\b([A-Za-z_][A-Za-z0-9_]*)=\(\s*\)")
ISINSTANCE_INT_RE = re.compile(r"isinstance\([^,]+,\s*(\([^)]*\bint\b[^)]*\)|int)\)")
CLASSES_TUPLE_RE = re.compile(r"CLASSES\s*=\s*\(([^)]+)\)")
TOOLS_TUPLE_RE = re.compile(r"(?m)^TOOLS\s*=\s*\(([^)]+)\)")
OMP_TOOLS_RE = re.compile(r'"--tools"\s*,\s*"([^"]+)"')
KNOWN_PROTECTED_CLASSES = ("destructive", "irreversible", "security-sensitive")


def git_changed_lines(root: Path, base_ref: str, rel_paths: list[str]) -> dict[str, set[int]]:
    """Return {rel_path: set(1-based added/modified line numbers)} vs base_ref + working tree."""
    if not rel_paths:
        return {}
    changed: dict[str, set[int]] = {}
    diff_cmds = [
        ["git", "-C", str(root), "diff", "-U0", "--no-color", base_ref, "--", *rel_paths],
    ]
    for cmd in diff_cmds:
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            raise RuntimeError(proc.stderr.strip() or f"git diff failed (rc={proc.returncode})")
        current_file = None
        for line in proc.stdout.splitlines():
            if line.startswith("+++ b/"):
                current_file = line[6:]
            elif line.startswith("@@ ") and current_file:
                m = re.search(r"\+(\d+)(?:,(\d+))?", line)
                if not m:
                    continue
                start = int(m.group(1))
                count = int(m.group(2)) if m.group(2) is not None else 1
                if count > 0:
                    changed.setdefault(current_file, set()).update(range(start, start + count))

    # Also include untracked files matching rel_paths globs
    untracked = subprocess.run(
        ["git", "-C", str(root), "ls-files", "--others", "--exclude-standard", "--", *rel_paths],
        capture_output=True,
        text=True,
    )
    if untracked.returncode == 0:
        for rel in untracked.stdout.splitlines():
            rel = rel.strip()
            if not rel:
                continue
            p = root / rel
            if p.is_file():
                line_count = len(p.read_text(encoding="utf-8", errors="replace").splitlines())
                changed.setdefault(rel, set()).update(range(1, line_count + 1))
    return changed


def check_bash32_empty_array(root: Path, changed_shell: dict[str, set[int]]) -> list[str]:
    findings: list[str] = []
    for rel, touched_lines in sorted(changed_shell.items()):
        p = root / rel
        if not p.is_file():
            continue
        src = p.read_text(encoding="utf-8", errors="replace")
        if not SET_U_RE.search(src):
            continue
        empty_inits = set(EMPTY_ARRAY_INIT_RE.findall(src))
        if not empty_inits:
            continue
        for lineno, line in enumerate(src.splitlines(), 1):
            if lineno not in touched_lines:
                continue
            if line.lstrip().startswith("#"):
                continue
            for arr in sorted(empty_inits):
                cleaned = re.sub(rf"\$\{{{arr}\[@\]\+[^}}]*\}}", "", line)
                if re.search(rf"\$\{{#{arr}\[@\]\}}", cleaned):
                    findings.append(
                        f"{rel}:{lineno}: unguarded ${{#{arr}[@]}} under set -u crashes Bash 3.2 when {arr}=(); "
                        f"track count with a counter or loop over ${{{arr}[@]+\"${{{arr}[@]}}\"}}"
                    )
                elif re.search(rf'"\$\{{{arr}\[@\]\}}"', cleaned):
                    findings.append(
                        f"{rel}:{lineno}: unguarded \"${{{arr}[@]}}\" under set -u crashes Bash 3.2 when {arr}=(); "
                        f"use ${{{arr}[@]+\"${{{arr}[@]}}\"}}"
                    )
    return findings


def check_strict_int_json(root: Path, changed_py: dict[str, set[int]]) -> list[str]:
    findings: list[str] = []
    for rel, touched_lines in sorted(changed_py.items()):
        p = root / rel
        if not p.is_file():
            continue
        src = p.read_text(encoding="utf-8", errors="replace")
        if "json.load" not in src and "json.loads" not in src:
            continue
        lines = src.splitlines()
        for lineno, line in enumerate(lines, 1):
            if lineno not in touched_lines:
                continue
            if line.lstrip().startswith("#"):
                continue
            if ISINSTANCE_INT_RE.search(line):
                window = "\n".join(lines[max(0, lineno - 2):min(len(lines), lineno + 2)])
                if "bool" not in window:
                    findings.append(
                        f"{rel}:{lineno}: isinstance(..., int) accepts bool (True/False) in JSON parsers; "
                        f"use (isinstance(v, int) and not isinstance(v, bool))"
                    )
    return findings


def check_protected_classes_alignment(root: Path) -> list[str]:
    auto_path = root / "bin/fm-pr-auto-review.py"
    runner_path = root / "bin/fm-review-runner.py"
    if not auto_path.is_file() or not runner_path.is_file():
        return []
    auto_src = auto_path.read_text(encoding="utf-8", errors="replace")
    runner_src = runner_path.read_text(encoding="utf-8", errors="replace")
    m = CLASSES_TUPLE_RE.search(auto_src)
    if not m:
        return [
            "bin/fm-pr-auto-review.py: missing CLASSES tuple; define CLASSES once and keep bin/fm-review-runner.py aligned"
        ]
    auto_set = {a or b for a, b in re.findall(r'"([^"]+)"|\'([^\']+)\'', m.group(1))}
    runner_set = {
        cls
        for cls in KNOWN_PROTECTED_CLASSES
        if re.search(rf"protected[^\n]*\b{re.escape(cls)}\b|\b{re.escape(cls)}\b[^\n]*protected", runner_src, re.I)
    }
    if runner_set and runner_set != auto_set:
        return [
            f"protected-class drift between bin/fm-pr-auto-review.py ({sorted(auto_set)}) and "
            f"bin/fm-review-runner.py ({sorted(runner_set)}); keep both aligned or import from one shared source"
        ]
    return []


def check_review_runner_no_shell_tools(root: Path) -> list[str]:
    runner_path = root / "bin/fm-review-runner.py"
    if not runner_path.is_file():
        return []
    src = runner_path.read_text(encoding="utf-8", errors="replace")
    findings: list[str] = []
    m = TOOLS_TUPLE_RE.search(src)
    if m:
        tools = {a or b for a, b in re.findall(r'"([^"]+)"|\'([^\']+)\'', m.group(1))}
        if "Bash" in tools or "bash" in tools:
            findings.append(
                "bin/fm-review-runner.py: TOOLS grants Bash to Stage 2 reviewers; remove Bash so isolated reviewers stay read-only and cannot run test suites"
            )
    for omp_m in OMP_TOOLS_RE.finditer(src):
        omp_tools = {t.strip().lower() for t in omp_m.group(1).split(",") if t.strip()}
        if "bash" in omp_tools or "shell" in omp_tools:
            findings.append(
                "bin/fm-review-runner.py: Omp --tools grants bash/shell to Stage 2 reviewers; remove bash so isolated reviewers stay read-only"
            )
    return findings


def resolve_base(root: Path, explicit_base: str | None) -> str:
    if explicit_base:
        base_ref = explicit_base
    else:
        base_ref = ""
        for candidate in ("origin/main", "main"):
            proc = subprocess.run(
                ["git", "-C", str(root), "rev-parse", "--verify", "-q", f"{candidate}^{{commit}}"],
                capture_output=True,
                text=True,
            )
            if proc.returncode == 0:
                base_ref = candidate
                break
        if not base_ref:
            raise RuntimeError("neither origin/main nor main resolves; pass --base <git-ref>")
    mb = subprocess.run(
        ["git", "-C", str(root), "merge-base", base_ref, "HEAD"],
        capture_output=True,
        text=True,
    )
    if mb.returncode != 0 or not mb.stdout.strip():
        raise RuntimeError(f"no merge-base between '{base_ref}' and HEAD")
    return mb.stdout.strip()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Lint recurring Firstmate quality, boundary, and coupling mistakes.")
    parser.add_argument("--root", default=None, help="Repository root directory")
    parser.add_argument("--base", default=None, help="Git ref to ratchet new/modified lines against")
    args = parser.parse_args(argv)

    root = Path(args.root).resolve() if args.root else Path(__file__).resolve().parent.parent
    if not root.is_dir():
        print(f"fm-correct-lint: root directory does not exist: {root}", file=sys.stderr)
        return 2

    try:
        merge_base = resolve_base(root, args.base)
        changed_shell = git_changed_lines(root, merge_base, ["bin/*.sh", "bin/backends/*.sh"])
        changed_py = git_changed_lines(root, merge_base, ["bin/*.py", "ci/*.py"])
    except RuntimeError as exc:
        print(f"fm-correct-lint: {exc}", file=sys.stderr)
        return 2

    findings: list[str] = []
    findings.extend(check_bash32_empty_array(root, changed_shell))
    findings.extend(check_strict_int_json(root, changed_py))
    findings.extend(check_protected_classes_alignment(root))
    findings.extend(check_review_runner_no_shell_tools(root))

    if findings:
        for item in findings:
            print(f"fm-correct-lint: {item}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
