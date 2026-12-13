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
  5. Heavy pull_request workflow matrix guard (always-on): when
     .github/workflows/pr-gate.yml exists, refuses pull_request triggers on
     .github/workflows/ci.yml (or any ci-main-full rolling-main matrix) unless
     the pull_request line carries a non-expired human-approved exception:
     # correct-lint: allow-pr-matrix reason=<...> expires=<YYYY-MM-DD> approved-by=<human>

Usage:
  fm-correct-lint.py [--root DIR] [--base REF] [--today YYYY-MM-DD] [-h|--help]

Exit: 0 clean; 1 violation; 2 usage or git error.
"""
from __future__ import annotations

import argparse
import ast
import datetime
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

try:
    import yaml
except ImportError:  # pragma: no cover
    yaml = None

SET_U_RE = re.compile(r"(?m)^\s*set\s+-[a-zA-Z]*u\b")
EMPTY_ARRAY_INIT_RE = re.compile(r"(?m)\b([A-Za-z_][A-Za-z0-9_]*)=\(\s*\)")
ISINSTANCE_INT_RE = re.compile(r"isinstance\([^,]+,\s*(\([^)]*\bint\b[^)]*\)|int)\)")
CLASSES_TUPLE_RE = re.compile(r"CLASSES\s*=\s*\(([^)]+)\)")
TOOLS_TUPLE_RE = re.compile(r"(?m)^TOOLS\s*=\s*\(([^)]+)\)")
OMP_TOOLS_RE = re.compile(r'"--tools"\s*,\s*"([^"]+)"')
ALLOW_PR_MATRIX_RE = re.compile(
    r"correct-lint:\s*allow-pr-matrix\s+reason=(\S+.*?)\s+expires=(\d{4}-\d{2}-\d{2})\s+approved-by=([A-Za-z0-9._-]+)(?:\s|$)"
)
DISALLOWED_APPROVERS = frozenset({
    "bot", "agent", "claude", "codex", "gemini", "github-actions", "dependabot", "renovate",
})
INLINE_ON_PR_RE = re.compile(r"^\s*['\"]?on['\"]?\s*:\s*.*?\bpull_request(?:_target)?\b")
PR_TRIGGER_LINE_RE = re.compile(r"^\s*(?:-\s*)?['\"]?pull_request(?:_target)?['\"]?(?:\s*:|\s*$)")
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
    banned = {"bash", "shell", "exec", "pwsh", "run_command"}
    try:
        tree = ast.parse(src, filename=str(runner_path))
    except SyntaxError as exc:
        return [f"bin/fm-review-runner.py: cannot parse Python AST to verify read-only reviewer tools: {exc}"]
    def walk_tools(node: ast.AST, enclosing_class: str | None) -> None:
        if isinstance(node, ast.ClassDef):
            for child in ast.iter_child_nodes(node):
                walk_tools(child, node.name)
            return
        tools_expr = None
        if isinstance(node, ast.Assign):
            if any(isinstance(t, ast.Name) and t.id == "TOOLS" for t in node.targets):
                tools_expr = node.value
        elif isinstance(node, ast.AugAssign):
            if isinstance(node.target, ast.Name) and node.target.id == "TOOLS":
                tools_expr = node.value
        if tools_expr is not None:
            vals = [
                sub.value
                for sub in ast.walk(tools_expr)
                if isinstance(sub, ast.Constant) and isinstance(sub.value, str)
            ]
            bad = [v for v in vals if v.lower() in banned]
            if bad:
                findings.append(
                    f"bin/fm-review-runner.py: TOOLS grants shell tool(s) ({', '.join(bad)}) to Stage 2 reviewers; "
                    "remove Bash so isolated reviewers stay read-only and cannot run test suites"
                )
        if isinstance(node, (ast.List, ast.Tuple)):
            elts = node.elts
            for idx, elt in enumerate(elts[:-1]):
                if isinstance(elt, ast.Constant) and elt.value == "--tools":
                    nxt = elts[idx + 1]
                    if enclosing_class == "Claude" and isinstance(nxt, ast.Name) and nxt.id == "tools":
                        # Claude passes "--tools", tools where tools = ",".join(TOOLS), checked by the TOOLS AST rule above.
                        continue
                    if not (isinstance(nxt, ast.Constant) and isinstance(nxt.value, str)):
                        findings.append(
                            "bin/fm-review-runner.py: Omp --tools must be a literal string allowlist with no shell tools; "
                            "non-literal expressions fail closed so bash cannot be composed dynamically"
                        )
                        continue
                    omp_tools = [t.strip() for t in nxt.value.split(",") if t.strip()]
                    bad = [t for t in omp_tools if t.lower() in banned]
                    if bad:
                        findings.append(
                            f"bin/fm-review-runner.py: Omp --tools grants shell tool(s) ({', '.join(bad)}) to Stage 2 reviewers; "
                            "remove bash so isolated reviewers stay read-only"
                        )
        for child in ast.iter_child_nodes(node):
            walk_tools(child, enclosing_class)

    walk_tools(tree, None)
    return findings


def _workflow_has_pull_request_trigger(text: str) -> bool:
    if yaml is not None:
        try:
            doc = yaml.safe_load(text)
        except Exception:
            doc = None
        if isinstance(doc, dict):
            triggers = doc.get("on")
            if triggers is None and True in doc:
                triggers = doc[True]
            if isinstance(triggers, dict):
                return "pull_request" in triggers or "pull_request_target" in triggers
            if isinstance(triggers, list):
                return "pull_request" in triggers or "pull_request_target" in triggers
            if isinstance(triggers, str):
                return triggers in ("pull_request", "pull_request_target")
            return False
    in_on = False
    in_on_flow = False
    for raw in text.splitlines():
        code = raw.split("#", 1)[0].rstrip()
        if not code.strip():
            continue
        indent = len(code) - len(code.lstrip(" "))
        if indent == 0:
            if INLINE_ON_PR_RE.match(code):
                return True
            in_on = bool(re.match(r"^['\"]?on['\"]?\s*:", code))
            in_on_flow = in_on and "[" in code and "]" not in code
            continue
        if in_on and not in_on_flow and "[" in code:
            in_on_flow = True
        if in_on_flow:
            if re.search(r"\bpull_request(?:_target)?\b", code):
                return True
            if "]" in code:
                in_on_flow = False
        if in_on and PR_TRIGGER_LINE_RE.match(code):
            return True
    return False


def check_no_heavy_pr_matrix_workflow(root: Path, today: datetime.date) -> list[str]:
    wf_dir = root / ".github/workflows"
    if not wf_dir.is_dir() or not (wf_dir / "pr-gate.yml").is_file():
        return []
    findings: list[str] = []
    for path in sorted(wf_dir.glob("*.y*ml")):
        if path.name == "pr-gate.yml":
            continue
        src = path.read_text(encoding="utf-8", errors="replace")
        is_heavy_main = path.name == "ci.yml" or "ci-main-full" in src
        if not is_heavy_main:
            continue
        if not _workflow_has_pull_request_trigger(src):
            continue
        lines = src.splitlines()
        rel = path.relative_to(root).as_posix()
        trigger_lines: list[int] = []
        in_on = False
        in_on_flow = False
        for idx, line in enumerate(lines, 1):
            code = line.split("#", 1)[0].rstrip()
            if not code.strip():
                continue
            indent = len(code) - len(code.lstrip(" "))
            if indent == 0:
                if INLINE_ON_PR_RE.match(code):
                    trigger_lines.append(idx)
                in_on = bool(re.match(r"^['\"]?on['\"]?\s*:", code))
                in_on_flow = in_on and "[" in code and "]" not in code
                continue
            if not in_on:
                continue
            if not in_on_flow and "[" in code:
                in_on_flow = True
            if in_on_flow:
                if re.search(r"\bpull_request(?:_target)?\b", code) and idx not in trigger_lines:
                    trigger_lines.append(idx)
                if "]" in code:
                    in_on_flow = False
            elif PR_TRIGGER_LINE_RE.match(code) and idx not in trigger_lines:
                trigger_lines.append(idx)
        if not trigger_lines:
            # Fail closed when pull_request is detected by YAML parsing without a matching line;
            # never fall back to line 1 where an unrelated comment could live.
            findings.append(
                f"{rel}:1: heavy rolling-main workflow defines pull_request while .github/workflows/pr-gate.yml is active; "
                f"keep pull_request on .github/workflows/pr-gate.yml (or add a dated exception: "
                f"# correct-lint: allow-pr-matrix reason=<why> expires=YYYY-MM-DD approved-by=<human>)"
            )
            continue
        for pr_lineno in trigger_lines:
            own_line = lines[pr_lineno - 1]
            prev_line = lines[pr_lineno - 2] if pr_lineno >= 2 else ""
            # Only a standalone comment line immediately above a trigger counts as its exception,
            # so an inline exception on trigger A can never bleed onto trigger B on the next line.
            window = own_line if not prev_line.lstrip().startswith("#") else f"{prev_line}\n{own_line}"
            m = ALLOW_PR_MATRIX_RE.search(window)
            if not m:
                findings.append(
                    f"{rel}:{pr_lineno}: heavy rolling-main workflow defines pull_request while .github/workflows/pr-gate.yml is active; "
                    f"keep pull_request on .github/workflows/pr-gate.yml (or add a dated exception: "
                    f"# correct-lint: allow-pr-matrix reason=<why> expires=YYYY-MM-DD approved-by=<human>)"
                )
                continue
            expires_str = m.group(2)
            approver = m.group(3)
            if approver.lower() in DISALLOWED_APPROVERS or approver.lower().endswith("-bot"):
                findings.append(
                    f"{rel}:{pr_lineno}: allow-pr-matrix approver '{approver}' is not a human approver; "
                    f"record a real human approver in approved-by=<human>"
                )
                continue
            try:
                expires = datetime.date.fromisoformat(expires_str)
            except ValueError:
                findings.append(
                    f"{rel}:{pr_lineno}: invalid allow-pr-matrix expiry date '{expires_str}'; use YYYY-MM-DD"
                )
                continue
            if expires < today:
                findings.append(
                    f"{rel}:{pr_lineno}: allow-pr-matrix exception expired on {expires_str}; "
                    f"remove pull_request from {rel} and use .github/workflows/pr-gate.yml"
                )
    return findings


_GH_VALUE_FLAGS = frozenset({
    "-R", "--repo", "-H", "--hostname", "-q", "--jq", "-t", "--template",
    "-F", "-f", "-X", "--method", "--header", "--input",
    "-b", "--body", "--body-file", "--subject", "--match-head-commit",
    "--author-email", "--title", "--base", "--head",
})
_SHELL_SEPARATORS = frozenset({";", "&&", "||", "|", "&", "\n", "(", ")", "{", "}"})
_SHELL_KEYWORDS = frozenset({"if", "then", "elif", "else", "do", "while", "until", "!", "{"})
_ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
_HEREDOC_START_RE = re.compile(r"""<<-?\s*(?:'([^']+)'|"([^"]+)"|\\?([A-Za-z0-9_.-]+))""")


def _strip_quotes(tok: str) -> str:
    if len(tok) >= 2 and tok[0] == tok[-1] and tok[0] in ("'", '"'):
        return tok[1:-1]
    return tok


def _tokens_invoke_gh_pr_merge(tokens: list[str]) -> bool:
    """Return True if a simple command token sequence invokes gh or gh-axi `pr merge`."""
    idx = 0
    n = len(tokens)
    while idx < n:
        raw = tokens[idx]
        t = _strip_quotes(raw)
        if not t:
            idx += 1
            continue
        if t in _SHELL_KEYWORDS or _ENV_ASSIGN_RE.match(t):
            idx += 1
            continue
        base = os.path.basename(t)
        if base == "command":
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                opt = _strip_quotes(tokens[idx])
                if opt == "--":
                    idx += 1
                    break
                # `command -v` / `command -V` only probes existence, never executes.
                if "v" in opt or "V" in opt:
                    return False
                idx += 1
            continue
        if base == "env":
            idx += 1
            while idx < n:
                opt = _strip_quotes(tokens[idx])
                if opt == "--":
                    idx += 1
                    break
                if opt == "-S":
                    if idx + 1 < n and _shell_line_invokes_gh_pr_merge(_strip_quotes(tokens[idx + 1])):
                        return True
                    idx += 2
                    continue
                if opt.startswith("-S") and len(opt) > 2:
                    if _shell_line_invokes_gh_pr_merge(opt[2:]):
                        return True
                    idx += 1
                    continue
                if opt in ("-u", "-C"):
                    idx += 2
                    continue
                if opt.startswith("-") or _ENV_ASSIGN_RE.match(opt):
                    idx += 1
                    continue
                break
            continue
        if base in ("bash", "sh", "zsh", "dash", "ksh"):
            j = idx + 1
            while j < n:
                opt = _strip_quotes(tokens[j])
                if opt == "--":
                    break
                if opt.startswith("-") and "c" in opt.lstrip("-"):
                    if j + 1 < n and _shell_line_invokes_gh_pr_merge(_strip_quotes(tokens[j + 1])):
                        return True
                    break
                if opt.startswith("-"):
                    j += 1
                    continue
                break
            return False
        if base == "eval":
            rest = " ".join(_strip_quotes(x) for x in tokens[idx + 1:])
            return bool(rest) and _shell_line_invokes_gh_pr_merge(rest)
        if base in ("exec", "nohup", "time", "builtin"):
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                opt = _strip_quotes(tokens[idx])
                idx += 1
                if opt == "--":
                    break
            continue
        if base == "sudo":
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                opt = _strip_quotes(tokens[idx])
                if opt == "--":
                    idx += 1
                    break
                if opt in ("-u", "-g", "-C", "-h", "-p", "-r", "-t"):
                    idx += 2
                    continue
                idx += 1
            continue
        if base == "timeout":
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                opt = _strip_quotes(tokens[idx])
                if opt == "--":
                    idx += 1
                    break
                if opt in ("-k", "-s", "--kill-after", "--signal"):
                    idx += 2
                    continue
                idx += 1
            # Skip duration argument.
            if idx < n:
                idx += 1
            continue
        break

    if idx >= n:
        return False
    cmd = os.path.basename(_strip_quotes(tokens[idx]))
    if cmd not in ("gh", "gh-axi"):
        return False
    idx += 1

    # Walk arguments to find first two positional subcommands: must be `pr` then `merge`,
    # unless `--help` / `-h` / `--version` makes the invocation non-executing.
    positionals: list[str] = []
    skip_next = False
    has_help = False
    while idx < n:
        tok = _strip_quotes(tokens[idx])
        idx += 1
        if skip_next:
            skip_next = False
            continue
        if not tok:
            continue
        if tok == "--":
            break
        if tok in ("--help", "-h", "--version"):
            has_help = True
            continue
        if tok.startswith("-"):
            if "=" in tok:
                continue
            if tok in _GH_VALUE_FLAGS:
                skip_next = True
            continue
        if len(positionals) < 2:
            positionals.append(tok)
    if has_help:
        return False
    return len(positionals) >= 2 and positionals[0] == "pr" and positionals[1] == "merge"


def _extract_command_substitutions(text: str) -> list[str]:
    """Extract inner command strings from unescaped $(...) and `...` outside single quotes."""
    subs: list[str] = []
    i = 0
    n = len(text)
    in_sq = False
    in_dq = False
    while i < n:
        ch = text[i]
        if ch == "\\" and not in_sq and i + 1 < n:
            i += 2
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
            i += 1
            continue
        if ch == '"' and not in_sq:
            in_dq = not in_dq
            i += 1
            continue
        if not in_sq and ch == "#" and not in_dq and (i == 0 or text[i - 1].isspace()):
            break
        if not in_sq and ch == "$" and i + 1 < n and text[i + 1] == "(":
            if i + 2 < n and text[i + 2] == "(":
                i += 3
                continue
            depth = 1
            j = i + 2
            sub_sq = False
            sub_dq = False
            while j < n and depth > 0:
                c2 = text[j]
                if c2 == "\\" and not sub_sq and j + 1 < n:
                    j += 2
                    continue
                if c2 == "'" and not sub_dq:
                    sub_sq = not sub_sq
                elif c2 == '"' and not sub_sq:
                    sub_dq = not sub_dq
                elif not sub_sq and not sub_dq:
                    if c2 == "(":
                        depth += 1
                    elif c2 == ")":
                        depth -= 1
                j += 1
            if depth == 0:
                subs.append(text[i + 2:j - 1])
                i = j
                continue
        if not in_sq and ch == "`":
            j = i + 1
            buf: list[str] = []
            while j < n and text[j] != "`":
                if text[j] == "\\" and j + 1 < n and text[j + 1] in ("`", "$", "\\"):
                    buf.append(text[j + 1])
                    j += 2
                    continue
                buf.append(text[j])
                j += 1
            if j < n and text[j] == "`":
                subs.append("".join(buf))
                i = j + 1
                continue
        i += 1
    return subs


def _shell_line_invokes_gh_pr_merge(command_text: str, _depth: int = 0) -> bool:
    """Split a shell command string into simple commands (including $(...)/`...`) and test each for `gh pr merge`."""
    if _depth > 6:
        return False
    for sub in _extract_command_substitutions(command_text):
        if _shell_line_invokes_gh_pr_merge(sub, _depth + 1):
            return True
    try:
        lex = shlex.shlex(command_text, posix=True, punctuation_chars=";&|()")
        lex.whitespace_split = False
        lex.commenters = "#"
        raw_tokens = list(lex)
    except ValueError:
        no_comment = command_text.split("#", 1)[0]
        raw_tokens = re.findall(r"&&|\|\||[;&|(){}]|\"[^\"]*\"|'[^']*'|[^\s;&|(){}]+", no_comment)

    current: list[str] = []
    for tok in raw_tokens:
        if tok in _SHELL_SEPARATORS:
            if current and _tokens_invoke_gh_pr_merge(current):
                return True
            current = []
        else:
            if tok.startswith("$(") and len(tok) > 2:
                if current and _tokens_invoke_gh_pr_merge(current):
                    return True
                current = [tok[2:]]
            else:
                current.append(tok)
    if current and _tokens_invoke_gh_pr_merge(current):
        return True
    return False


def _extract_const_str(node: ast.AST, str_bindings: dict[str, str]) -> str | None:
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return node.value
    if isinstance(node, ast.Name) and node.id in str_bindings:
        return str_bindings[node.id]
    if isinstance(node, ast.JoinedStr):
        parts: list[str] = []
        for v in node.values:
            if isinstance(v, ast.Constant) and isinstance(v.value, str):
                parts.append(v.value)
            else:
                parts.append("__VAR__")
        return "".join(parts)
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        left = _extract_const_str(node.left, str_bindings)
        right = _extract_const_str(node.right, str_bindings)
        if left is not None and right is not None:
            return left + right
    return None


def _extract_const_seq(node: ast.AST, str_bindings: dict[str, str], seq_bindings: dict[str, list[str]]) -> list[str] | None:
    if isinstance(node, (ast.List, ast.Tuple)):
        out: list[str] = []
        for elt in node.elts:
            s = _extract_const_str(elt, str_bindings)
            out.append(s if s is not None else "__VAR__")
        return out
    if isinstance(node, ast.Name) and node.id in seq_bindings:
        return list(seq_bindings[node.id])
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        left = _extract_const_seq(node.left, str_bindings, seq_bindings)
        right = _extract_const_seq(node.right, str_bindings, seq_bindings)
        if left is not None and right is not None:
            return left + right
    return None


def check_no_direct_gh_pr_merge(
    root: Path,
    changed_shell: dict[str, set[int]],
    changed_py: dict[str, set[int]],
) -> list[str]:
    findings: list[str] = []

    # 1. Shell scripts (diff-ratchet on bin/*.sh and bin/backends/*.sh outside bin/fm-pr-merge.sh).
    for rel, touched_lines in sorted(changed_shell.items()):
        if rel == "bin/fm-pr-merge.sh":
            continue
        p = root / rel
        if not p.is_file():
            continue
        lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
        i = 0
        heredoc_end: str | None = None
        heredoc_strip_tabs = False
        in_quote: str | None = None
        while i < len(lines):
            raw_line = lines[i]
            start_lineno = i + 1
            if heredoc_end is not None:
                chk_line = raw_line.lstrip("\t") if heredoc_strip_tabs else raw_line
                if chk_line.strip() == heredoc_end:
                    heredoc_end = None
                i += 1
                continue
            if in_quote is not None:
                k = 0
                while k < len(raw_line):
                    if in_quote == '"' and raw_line[k] == "\\" and k + 1 < len(raw_line):
                        k += 2
                        continue
                    if raw_line[k] == in_quote:
                        in_quote = None
                        raw_line = raw_line[k + 1:]
                        break
                    k += 1
                if in_quote is not None:
                    i += 1
                    continue

            buf = raw_line
            line_span = {start_lineno}
            while buf.rstrip().endswith("\\") and (i + 1) < len(lines):
                buf = buf.rstrip()[:-1] + " " + lines[i + 1]
                i += 1
                line_span.add(i + 1)
            i += 1

            # Track unclosed quote or heredoc opener on `buf` so subsequent literal body lines are not scanned as commands.
            q_state: str | None = None
            scan_chars: list[str] = []
            k = 0
            while k < len(buf):
                ch = buf[k]
                if q_state is None:
                    if ch == "\\" and k + 1 < len(buf):
                        scan_chars.append(buf[k:k + 2])
                        k += 2
                        continue
                    if ch == "#" and (k == 0 or buf[k - 1].isspace()):
                        break
                    if ch in ("'", '"'):
                        q_state = ch
                    scan_chars.append(ch)
                else:
                    if q_state == '"' and ch == "\\" and k + 1 < len(buf):
                        scan_chars.append(buf[k:k + 2])
                        k += 2
                        continue
                    if ch == q_state:
                        q_state = None
                    scan_chars.append(ch)
                k += 1
            in_quote = q_state
            uncommented = "".join(scan_chars)
            if in_quote is None:
                m_hd = _HEREDOC_START_RE.search(uncommented)
                if m_hd:
                    # Ensure `<<` is not `<<<` here-string.
                    pos = m_hd.start()
                    if not (pos + 2 < len(uncommented) and uncommented[pos:pos + 3] == "<<<"):
                        heredoc_end = m_hd.group(1) or m_hd.group(2) or m_hd.group(3)
                        heredoc_strip_tabs = uncommented[pos:pos + 3] == "<<-"

            if not (line_span & touched_lines):
                continue
            if buf.lstrip().startswith("#"):
                continue
            if _shell_line_invokes_gh_pr_merge(uncommented):
                hit_line = min(line_span & touched_lines)
                findings.append(
                    f"{rel}:{hit_line}: direct 'gh pr merge' / 'gh-axi pr merge' invocation outside bin/fm-pr-merge.sh is forbidden; "
                    f"route all PR merges through bin/fm-pr-merge.sh"
                )

    # 2. Python scripts (diff-ratchet on bin/*.py and ci/*.py).
    for rel, touched_lines in sorted(changed_py.items()):
        p = root / rel
        if not p.is_file():
            continue
        src = p.read_text(encoding="utf-8", errors="replace")
        try:
            tree = ast.parse(src, filename=str(p))
        except SyntaxError as exc:
            findings.append(
                f"{rel}:{exc.lineno or 1}: cannot parse Python AST to check for direct gh pr merge invocations: {exc}"
            )
            continue

        # Collect module/alias bindings for subprocess, os, asyncio.
        mod_aliases: dict[str, str] = {}
        func_aliases: dict[str, str] = {}
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    mod_aliases[alias.asname or alias.name] = alias.name
            elif isinstance(node, ast.ImportFrom) and node.module:
                for alias in node.names:
                    func_aliases[alias.asname or alias.name] = f"{node.module}.{alias.name}"

        subprocess_fns = {
            "subprocess.run", "subprocess.Popen", "subprocess.call",
            "subprocess.check_call", "subprocess.check_output",
            "os.system", "os.popen",
            "os.execv", "os.execve", "os.execvp", "os.execvpe",
            "os.execl", "os.execle", "os.execlp", "os.execlpe",
            "os.spawnv", "os.spawnve", "os.spawnvp", "os.spawnvpe",
            "os.spawnl", "os.spawnle", "os.spawnlp", "os.spawnlpe",
            "asyncio.create_subprocess_exec", "asyncio.create_subprocess_shell",
        }
        execv_fns = {"os.execv", "os.execve", "os.execvp", "os.execvpe"}
        execl_fns = {"os.execl", "os.execle", "os.execlp", "os.execlpe"}
        spawnv_fns = {"os.spawnv", "os.spawnve", "os.spawnvp", "os.spawnvpe"}
        spawnl_fns = {"os.spawnl", "os.spawnle", "os.spawnlp", "os.spawnlpe"}

        def resolve_callee(fn: ast.AST) -> str:
            if isinstance(fn, ast.Name):
                return func_aliases.get(fn.id, fn.id)
            if isinstance(fn, ast.Attribute) and isinstance(fn.value, ast.Name):
                mod = mod_aliases.get(fn.value.id, fn.value.id)
                return f"{mod}.{fn.attr}"
            return ""

        reported_lines: set[int] = set()

        def scan_expr(expr: ast.AST, str_b: dict[str, str], seq_b: dict[str, list[str]], v_lines: dict[str, int]) -> None:
            for sub in ast.iter_child_nodes(expr):
                if isinstance(sub, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                    continue
                scan_expr(sub, str_b, seq_b, v_lines)
            if not isinstance(expr, ast.Call):
                return
            callee = resolve_callee(expr.func)
            if callee not in subprocess_fns:
                return
            start_ln = getattr(expr, "lineno", 0)
            end_ln = getattr(expr, "end_lineno", start_ln) or start_ln
            call_lines = set(range(start_ln, end_ln + 1))
            for a in expr.args[:3]:
                if isinstance(a, ast.Name) and a.id in v_lines:
                    call_lines.add(v_lines[a.id])
            for kw in expr.keywords:
                if kw.arg == "args" and isinstance(kw.value, ast.Name) and kw.value.id in v_lines:
                    call_lines.add(v_lines[kw.value.id])
            if not (call_lines & touched_lines):
                return

            bad = False
            if callee == "asyncio.create_subprocess_exec":
                toks = [(_extract_const_str(a, str_b) or "__VAR__") for a in expr.args]
                bad = _tokens_invoke_gh_pr_merge(toks)
            elif callee in execv_fns and len(expr.args) >= 2:
                seq = _extract_const_seq(expr.args[1], str_b, seq_b)
                if seq is not None:
                    bad = _tokens_invoke_gh_pr_merge(seq)
            elif callee in execl_fns and len(expr.args) >= 2:
                toks = [(_extract_const_str(a, str_b) or "__VAR__") for a in expr.args[1:]]
                bad = _tokens_invoke_gh_pr_merge(toks)
            elif callee in spawnv_fns and len(expr.args) >= 3:
                seq = _extract_const_seq(expr.args[2], str_b, seq_b)
                if seq is not None:
                    bad = _tokens_invoke_gh_pr_merge(seq)
            elif callee in spawnl_fns and len(expr.args) >= 3:
                toks = [(_extract_const_str(a, str_b) or "__VAR__") for a in expr.args[2:]]
                bad = _tokens_invoke_gh_pr_merge(toks)
            elif expr.args:
                arg0 = expr.args[0]
                seq = _extract_const_seq(arg0, str_b, seq_b)
                if seq is not None:
                    bad = _tokens_invoke_gh_pr_merge(seq)
                else:
                    s = _extract_const_str(arg0, str_b)
                    if s is not None and _shell_line_invokes_gh_pr_merge(s):
                        bad = True
            if not bad:
                for kw in expr.keywords:
                    if kw.arg == "args":
                        seq = _extract_const_seq(kw.value, str_b, seq_b)
                        if seq is not None and _tokens_invoke_gh_pr_merge(seq):
                            bad = True
                        else:
                            s = _extract_const_str(kw.value, str_b)
                            if s is not None and _shell_line_invokes_gh_pr_merge(s):
                                bad = True
            if bad and start_ln not in reported_lines:
                reported_lines.add(start_ln)
                findings.append(
                    f"{rel}:{start_ln}: direct 'gh pr merge' / 'gh-axi pr merge' invocation via {callee} outside bin/fm-pr-merge.sh is forbidden; "
                    f"route all PR merges through bin/fm-pr-merge.sh"
                )

        def scan_stmts(
            stmts: list[ast.stmt],
            str_b: dict[str, str],
            seq_b: dict[str, list[str]],
            v_lines: dict[str, int],
        ) -> None:
            for stmt in stmts:
                if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                    for dec in getattr(stmt, "decorator_list", ()):
                        scan_expr(dec, str_b, seq_b, v_lines)
                    scan_stmts(stmt.body, dict(str_b), dict(seq_b), dict(v_lines))
                    continue
                scan_expr(stmt, str_b, seq_b, v_lines)
                target_name: str | None = None
                val_node: ast.AST | None = None
                if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
                    target_name = stmt.targets[0].id
                    val_node = stmt.value
                elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name) and stmt.value is not None:
                    target_name = stmt.target.id
                    val_node = stmt.value
                if target_name is not None and val_node is not None:
                    sval = _extract_const_str(val_node, str_b)
                    if sval is not None:
                        str_b[target_name] = sval
                        seq_b.pop(target_name, None)
                        v_lines[target_name] = stmt.lineno
                    else:
                        lval = _extract_const_seq(val_node, str_b, seq_b)
                        if lval is not None:
                            seq_b[target_name] = lval
                            str_b.pop(target_name, None)
                            v_lines[target_name] = stmt.lineno
                        else:
                            str_b.pop(target_name, None)
                            seq_b.pop(target_name, None)
                            v_lines.pop(target_name, None)
                for attr in ("body", "orelse", "finalbody"):
                    child_stmts = getattr(stmt, attr, None)
                    if isinstance(child_stmts, list) and child_stmts and isinstance(child_stmts[0], ast.stmt):
                        scan_stmts(child_stmts, str_b, seq_b, v_lines)
                if isinstance(stmt, ast.Try):
                    for h in stmt.handlers:
                        scan_stmts(h.body, str_b, seq_b, v_lines)
                elif hasattr(ast, "Match") and isinstance(stmt, ast.Match):
                    for case in stmt.cases:
                        scan_stmts(case.body, str_b, seq_b, v_lines)

        scan_stmts(tree.body, {}, {}, {})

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
    parser.add_argument("--today", default=None, help="Override current date (YYYY-MM-DD) for exception expiry checks")
    args = parser.parse_args(argv)

    try:
        today = datetime.date.fromisoformat(args.today) if args.today else datetime.date.today()
    except ValueError:
        print(f"fm-correct-lint: invalid --today date '{args.today}' (expected YYYY-MM-DD)", file=sys.stderr)
        return 2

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
    findings.extend(check_no_heavy_pr_matrix_workflow(root, today))
    findings.extend(check_no_direct_gh_pr_merge(root, changed_shell, changed_py))

    if findings:
        for item in findings:
            print(f"fm-correct-lint: {item}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
