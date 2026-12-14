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
  6. Direct gh pr merge / gh-axi pr merge guard (diff-ratchet): refuses direct
     merge CLI calls outside bin/fm-pr-merge.sh.
  7. PR Gate FM_LINUX_FULL_RUNNER guard (always-on): refuses
     FM_LINUX_FULL_RUNNER anywhere in parsed YAML scalars or keys of
     .github/workflows/pr-gate.yml or .github/workflows/pr-gate.yaml so PR Gate
     routes trusted same-repo Linux jobs to literal 'fm-linux' instead of
     starving the Lima pool via repo-wide FM_LINUX_FULL_RUNNER.

Usage:
  fm-correct-lint.py [--root DIR] [--base REF] [--today YYYY-MM-DD] [-h|--help]

Exit: 0 clean; 1 violation; 2 usage or git error.
"""
from __future__ import annotations

import argparse
import ast
import datetime
import errno
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
from pathlib import Path

_SCRIPT_DIR = str(Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
from fm_correct_merge_lint import check_no_direct_gh_pr_merge as _check_no_direct_gh_pr_merge_impl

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


def check_no_direct_gh_pr_merge(
    root: Path,
    changed_shell: dict[str, set[int]],
    changed_py: dict[str, set[int]],
) -> list[str]:
    return _check_no_direct_gh_pr_merge_impl(root, changed_shell, changed_py)


_PR_GATE_RUBY_VALIDATOR = r"""
require "psych"
require "json"

class BudgetError < StandardError; end
class ValidationError < StandardError; end

class WorkflowValidator < Psych::Handler
  attr_reader :hits

  def initialize
    @events = 0
    @depth = 0
    @start_line = 1
    @defined_anchors = {}
    @active_anchors = {}
    @anchor_stack = []
    @hits = []
  end

  def event_location(start_line, _sc, _el, _ec)
    @start_line = start_line + 1
  end

  def bump!
    @events += 1
    raise BudgetError, "exceeds 50000 YAML events" if @events > 50_000
  end

  def start_stream(_encoding); bump!; end
  def end_stream; bump!; end

  def start_document(_version, _tag_directives, _implicit)
    bump!
    @defined_anchors.clear
    @active_anchors.clear
    @anchor_stack.clear
  end

  def end_document(_implicit); bump!; end

  def open_container(anchor, tag)
    bump!
    raise ValidationError, "explicit YAML tag #{tag} is not permitted" if tag && !tag.empty?
    @depth += 1
    raise BudgetError, "exceeds 128 YAML syntactic nesting depth" if @depth > 128
    if anchor && !anchor.empty?
      raise ValidationError, "recursive YAML anchor redefinition &#{anchor}" if @active_anchors[anchor]
      @active_anchors[anchor] = true
      @anchor_stack.push(anchor)
    else
      @anchor_stack.push(nil)
    end
  end

  def close_container
    bump!
    @depth -= 1
    a = @anchor_stack.pop
    if a
      @active_anchors.delete(a)
      @defined_anchors[a] = true
    end
  end

  def start_mapping(anchor, tag, _implicit, _style); open_container(anchor, tag); end
  def end_mapping; close_container; end
  def start_sequence(anchor, tag, _implicit, _style); open_container(anchor, tag); end
  def end_sequence; close_container; end

  def scalar(value, anchor, tag, _plain, _quoted, _style)
    bump!
    raise ValidationError, "explicit YAML tag #{tag} is not permitted" if tag && !tag.empty?
    if anchor && !anchor.empty?
      raise ValidationError, "recursive YAML anchor redefinition &#{anchor}" if @active_anchors[anchor]
      @defined_anchors[anchor] = true
    end
    @hits.push([@start_line, value]) if value.include?("FM_LINUX_FULL_RUNNER")
  end

  def alias(anchor)
    bump!
    raise ValidationError, "recursive YAML alias cycle *#{anchor}" if @active_anchors[anchor]
    raise ValidationError, "undefined YAML alias *#{anchor}" unless @defined_anchors[anchor]
  end
end

batch = JSON.parse(STDIN.binmode.read.force_encoding("UTF-8"))
results = batch.map do |item|
  fname = item.fetch("name")
  src = item.fetch("text")
  begin
    v = WorkflowValidator.new
    Psych::Parser.new(v).parse(src)
    { "name" => fname, "ok" => true, "hits" => v.hits }
  rescue Psych::Exception, BudgetError, ValidationError, SystemStackError, NoMemoryError, StandardError => e
    { "name" => fname, "ok" => false, "error" => e.message.to_s }
  end
end
STDOUT.write(JSON.generate({ "results" => results }))
"""


def _safe_close_fd(fd: int | None) -> None:
    if fd is not None:
        try:
            os.close(fd)
        except OSError:
            pass


def _reap_timed_out_process_group(proc: subprocess.Popen[bytes]) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        if stream is not None:
            try:
                stream.close()
            except OSError:
                pass
    try:
        proc.kill()
    except OSError:
        pass
    proc.wait()


def check_pr_gate_no_full_runner_var(root: Path) -> list[str]:
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    cloexec = getattr(os, "O_CLOEXEC", 0)
    nonblock = getattr(os, "O_NONBLOCK", 0)
    dir_flags = os.O_RDONLY | os.O_DIRECTORY | nofollow | cloexec
    sub_dir_flags = dir_flags | nonblock
    file_flags = os.O_RDONLY | nofollow | nonblock | cloexec
    byte_span = 4 * 1024 * 1024

    root_fd: int | None = None
    dot_github_fd: int | None = None
    workflows_fd: int | None = None
    custody_findings: list[str] = []
    captured_files: list[tuple[str, str]] = []

    try:
        try:
            root_fd = os.open(str(root), dir_flags)
        except OSError as exc:
            return [f".github/workflows/pr-gate.yml: cannot open workflow directory safely: {exc}"]
        try:
            dot_github_fd = os.open(".github", sub_dir_flags, dir_fd=root_fd)
        except OSError as exc:
            if exc.errno == errno.ENOENT:
                return []
            return [f".github/workflows/pr-gate.yml: cannot open workflow directory safely: {exc}"]
        try:
            workflows_fd = os.open("workflows", sub_dir_flags, dir_fd=dot_github_fd)
        except OSError as exc:
            if exc.errno == errno.ENOENT:
                return []
            return [f".github/workflows/pr-gate.yml: cannot open workflow directory safely: {exc}"]

        for fname in ("pr-gate.yml", "pr-gate.yaml"):
            try:
                fd = os.open(fname, file_flags, dir_fd=workflows_fd)
            except OSError as exc:
                if exc.errno == errno.ENOENT:
                    continue
                custody_findings.append(f".github/workflows/{fname}: cannot open workflow file safely: {exc}")
                continue

            chunks: list[bytes] = []
            oversize = False
            not_regular = False
            read_err: OSError | None = None
            try:
                st = os.fstat(fd)
                if not stat.S_ISREG(st.st_mode):
                    not_regular = True
                else:
                    total = 0
                    oversize = st.st_size > byte_span
                    while not oversize:
                        chunk = os.read(fd, 65536)
                        if not chunk:
                            break
                        chunks.append(chunk)
                        total += len(chunk)
                        if total > byte_span:
                            oversize = True
            except OSError as exc:
                read_err = exc
            finally:
                _safe_close_fd(fd)

            if read_err is not None:
                custody_findings.append(f".github/workflows/{fname}: cannot read workflow file safely: {read_err}")
                continue
            if not_regular:
                custody_findings.append(f".github/workflows/{fname}: workflow path is not a regular file")
                continue
            if oversize:
                custody_findings.append(f".github/workflows/{fname}: exceeds 4194304-byte workflow size limit")
                continue

            raw_bytes = b"".join(chunks)
            if b"\x00" in raw_bytes:
                custody_findings.append(f".github/workflows/{fname}: contains NUL byte in workflow YAML")
                continue
            try:
                text = raw_bytes.decode("utf-8")
            except UnicodeDecodeError as exc:
                custody_findings.append(f".github/workflows/{fname}: invalid UTF-8 in workflow YAML: {exc}")
                continue
            captured_files.append((fname, text))
    finally:
        _safe_close_fd(workflows_fd)
        _safe_close_fd(dot_github_fd)
        _safe_close_fd(root_fd)

    if not captured_files:
        return custody_findings

    ruby_bin = shutil.which("ruby")
    if not ruby_bin:
        return custody_findings + [
            f".github/workflows/{fname}: cannot parse workflow YAML safely: ruby executable not found"
            for fname, _ in captured_files
        ]

    payload = json.dumps([{"name": n, "text": t} for n, t in captured_files]).encode("utf-8")
    try:
        proc = subprocess.Popen(
            [ruby_bin, "-rpsych", "-rjson", "-e", _PR_GATE_RUBY_VALIDATOR],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
    except OSError as exc:
        return custody_findings + [
            f".github/workflows/{fname}: cannot parse workflow YAML safely: {exc}"
            for fname, _ in captured_files
        ]

    try:
        # measured: value=3.0 date=2026-12-13 host=Mac-Studio margin=7 samples=35 max=0.3855 stopped=0 runaway=hung-ruby-yaml-parser
        out_bytes, err_bytes = proc.communicate(input=payload, timeout=3.0)
    except subprocess.TimeoutExpired:
        _reap_timed_out_process_group(proc)
        return custody_findings + [
            f".github/workflows/{fname}: cannot parse workflow YAML safely: ruby parser timed out"
            for fname, _ in captured_files
        ]

    if proc.returncode != 0:
        err_msg = err_bytes.decode("utf-8", errors="replace").strip() or f"ruby exited {proc.returncode}"
        return custody_findings + [
            f".github/workflows/{fname}: cannot parse workflow YAML safely: {err_msg}"
            for fname, _ in captured_files
        ]

    try:
        parsed = json.loads(out_bytes.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as exc:
        return custody_findings + [
            f".github/workflows/{fname}: cannot parse workflow YAML safely: invalid parser JSON ({exc})"
            for fname, _ in captured_files
        ]

    results = parsed.get("results") if isinstance(parsed, dict) else None
    if not isinstance(results, list) or len(results) != len(captured_files):
        return custody_findings + [
            f".github/workflows/{fname}: cannot parse workflow YAML safely: malformed parser results payload"
            for fname, _ in captured_files
        ]

    findings = list(custody_findings)
    for (fname, _), entry in zip(captured_files, results):
        if not isinstance(entry, dict) or entry.get("name") != fname or not isinstance(entry.get("ok"), bool):
            findings.append(
                f".github/workflows/{fname}: cannot parse workflow YAML safely: mismatched parser result entry"
            )
            continue
        if not entry["ok"]:
            detail = entry.get("error") if isinstance(entry.get("error"), str) and entry.get("error") else "invalid YAML"
            findings.append(f".github/workflows/{fname}: cannot parse workflow YAML safely: {detail}")
            continue
        hits = entry.get("hits")
        if not isinstance(hits, list):
            findings.append(f".github/workflows/{fname}: cannot parse workflow YAML safely: invalid hits list")
            continue
        for hit in hits:
            if (
                not isinstance(hit, list)
                or len(hit) != 2
                or not (isinstance(hit[0], int) and not isinstance(hit[0], bool) and hit[0] >= 1)
                or not isinstance(hit[1], str)
            ):
                findings.append(f".github/workflows/{fname}: cannot parse workflow YAML safely: malformed hit tuple")
                break
            findings.append(
                f".github/workflows/{fname}:{hit[0]}: references FM_LINUX_FULL_RUNNER, which diverts 24-wide "
                "ci.yml matrices onto Lima slots when set repo-wide; route trusted same-repo Linux jobs to "
                "literal 'fm-linux' (github.event_name != 'pull_request' || "
                "github.event.pull_request.head.repo.full_name == github.repository) or 'ubuntu-latest'"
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
    findings.extend(check_pr_gate_no_full_runner_var(root))

    if findings:
        for item in findings:
            print(f"fm-correct-lint: {item}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
