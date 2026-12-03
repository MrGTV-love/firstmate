#!/usr/bin/env python3
"""Unified in-process Firstmate guard registry, emission, wiring, and retirement auditor.

Validates docs/guards/registry.json, docs/guards/lint-allowlist.json,
docs/guards/retired.json, runtime guard emission sites, and harness hook
registrations in a single in-memory pass.
"""
from __future__ import annotations

import argparse
import ast
from dataclasses import dataclass
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tokenize
from typing import Any, Literal, NamedTuple, Sequence

Mode = Literal["enforce", "report", "new-or-touched"]
FindingKind = Literal["violation", "stale", "missing", "resurrected"]
SourceKind = Literal["semantic", "legacy_site"]


class Finding(NamedTuple):
    rule: str
    subject_id: str
    message: str
    kind: FindingKind = "violation"


class EmissionSite(NamedTuple):
    guard_id: str
    file: str
    line: int
    source_kind: SourceKind
    text: str


@dataclass(frozen=True)
class AuditReport:
    mode: Mode
    ok: bool
    exit_code: int
    guards_count: int
    findings: tuple[Finding, ...]
    allowlisted_count: int
    stale_entries: tuple[Finding, ...]
    emissions_by_guard: dict[str, tuple[EmissionSite, ...]]
    registrations_count: int
    wired_paths_count: int
    wiring_missing_count: int
    registry_missing_count: int
    retired_count: int
    resurrected_count: int
    inventory: dict[str, int] | None = None


_SEMANTIC_ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]*\Z")
_RUNTIME_DIRS = ("bin", "scripts", ".claude", ".codex", ".cursor", ".dsh", ".grok", ".omp", ".opencode", ".pi", ".kimi")
_SKIP_DIRS = frozenset({"tests", "test", "node_modules", "__pycache__", ".git", "fixtures", "dist", "target", ".next", "vendor"})
_WALK_SKIP_DIRS = frozenset({".git", "node_modules", "__pycache__", "dist", "target", ".next", "vendor"})
_RUNTIME_EXTS = frozenset({".sh", ".bash", ".py", ".ts", ".js", ".mjs", ".pl", ".jq", ".yml", ".yaml", ".json", ".toml"})
_BINARY_EXTS = frozenset({".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".pdf", ".woff", ".woff2", ".ttf", ".otf", ".zip", ".tar", ".gz", ".bz2", ".xz", ".mp3", ".mp4", ".mov", ".wasm", ".pyc", ".so", ".dylib"})
_VALID_LAYERS = frozenset({"impossible-by-construction", "machine-check", "runtime-block", "runtime-warn", "runtime-warn-after-write", "prose"})
_VALID_DECISIONS = frozenset({"deny", "warn", "allow"})
_VALID_FAIL_DIRECTIONS = frozenset({"closed", "open"})
_EVENT_DECISIONS = frozenset({"deny", "warn", "allow", "error", "bypass"})
FRICTION_CATEGORIES_REGISTRY = frozenset({"teardown_preservation", "pretool_guard", "merge_delivery", "dispatch_control", "lab_harness"})
_PY_FAST_TOKENS = ("fm-guard:", "fm_refuse", "fm_guard_event", "fm-guard-event.sh", "REFUSED", "GUARDS")
_OTHER_FAST_TOKENS = ("fm-guard:", "fm_refuse", "fmRefuse", "fm_guard_event", "guardEvent", "fm-guard-event.sh", "REFUSED")

_REG_PREFIXES = (".claude/", ".codex/", ".cursor/", ".grok/", ".pi/", ".opencode/", ".omp/", ".kimi/")
_REG_SKIP_RE = re.compile(r"/(?:node_modules|dist|target|\.next|vendor)/|^\.claude/(?:hooks|scripts|commands/hooks/(?:validators|observability))/")
_REG_EXT_RE = re.compile(r"\.(?:json|toml|ya?ml|sh|py|ts|mjs|js)\Z")
_WIRED_TOKEN_RE = re.compile(
    r"(?:\$\{?CLAUDE_PROJECT_DIR\}?/|\$\{?FM_ROOT\}?/|\./)?"
    r"(?:bin|scripts|\.claude/hooks|\.claude/commands|\.codex|\.grok/hooks|\.pi/extensions|\.opencode/plugins|\.omp/extensions)"
    r"/[A-Za-z0-9_./-]+\.(?:sh|bash|py|ts|mjs|js)(?![A-Za-z0-9_.-])"
)
_EXEC_RE = re.compile(
    r'(?:^|[\s"(])(?:bin|scripts|tests|docs|config|state|\.claude|\.codex|\.github|\.tac)/'
    r"|`[^`]+`|(?:^|[\s(])env -u |(?:^|[\s(])git [a-z]|FM_[A-Z_]+="
)
_REMEDY_SPLIT_RE = re.compile(r'[ ()`",;\n]+')
_REMEDY_PATH_PREFIX_RE = re.compile(r"^(?:bin|scripts|tests|docs|config|state|\.claude|\.codex|\.github|\.pi|\.grok|\.omp|\.cursor|\.opencode|\.tac)/")
_WRITER_CALL_RE = re.compile(r"fm_guard_event|fm-guard-event\.sh")

_REFUSED_BRACKET_RE = re.compile(r"REFUSED \[([a-z0-9][a-z0-9-]*)\]:")
_REFUSED_KV_RE = re.compile(r"REFUSED: guard=([a-z0-9][a-z0-9-]*)(?![A-Za-z0-9_%${-])")
_SH_REFUSE_CALL_RE = re.compile(r"(?:^\s*|[;&|({`]\s*|\$\(\s*|\b(?:then|do|else|elif|if|while|until)\s+|!\s*)(?:fm_refuse|fm_refuse_format)\s+")
_SH_EVENT_CALL_RE = re.compile(r'(?:^|[\s"/(])(?P<cmd>fm-guard-event\.sh|fm_guard_event)"?\s+')
_JS_REFUSE_CALL_RE = re.compile(r"(?<!function\s)\b(?:fmRefuse|fm_refuse)\s*\(\s*(['\"`])([a-z0-9][a-z0-9-]*)\1")
_JS_EVENT_CALL_RE = re.compile(r"(?<!function\s)\b(?:fm_guard_event|guardEvent)\s*\(\s*(['\"`])([a-z0-9][a-z0-9-]*)\1")
_JS_WRITER_ARR_RE = re.compile(r"\[(?:[^\]]*?(?:fm-guard-event\.sh|GUARD_EVENT_WRITER))\s*,\s*(['\"`])([a-z0-9][a-z0-9-]*)\1")
_HEREDOC_RE = re.compile(r"<<(-?)[ \t]*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")
_HASH_TAG_RE = re.compile(r"^fm-guard:\s*([a-z0-9][a-z0-9-]*(?:\s*,\s*[a-z0-9][a-z0-9-]*)*)")


def _empty_report(mode: Mode, exit_code: int, message: str) -> AuditReport:
    return AuditReport(mode, False, exit_code, 0, (Finding("R1", "inventory", message),), 0, (), {}, 0, 0, 0, 0, 0, 0, None)


def _git(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    return subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, errors="replace", check=False, env=env)


class _RepoCache:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.is_git_root = False
        self.all_files: list[str] = self._discover_files()
        self.all_files_set: set[str] = set(self.all_files)
        self._texts: dict[str, str | None] = {}
        self._lines: dict[str, list[str]] = {}

    def _discover_files(self) -> list[str]:
        try:
            top = _git(self.root, "rev-parse", "--show-toplevel")
            if top.returncode == 0 and os.path.realpath(top.stdout.strip()) == os.path.realpath(self.root):
                listed = _git(self.root, "ls-files", "-z", "--cached", "--others", "--exclude-standard")
                if listed.returncode == 0:
                    self.is_git_root = True
                    return sorted({rel for rel in listed.stdout.split("\0") if rel and os.path.isfile(self.root / rel)})
        except OSError:
            pass
        walked: list[str] = []
        root_str = str(self.root)
        for here, dirs, files in os.walk(root_str):
            dirs[:] = sorted(d for d in dirs if d not in _WALK_SKIP_DIRS)
            for name in sorted(files):
                full = os.path.join(here, name)
                if os.path.isfile(full):
                    walked.append(os.path.relpath(full, root_str).replace(os.sep, "/"))
        return sorted(set(walked))

    def text(self, rel: str) -> str | None:
        if rel in self._texts:
            return self._texts[rel]
        if os.path.splitext(rel)[1].lower() in _BINARY_EXTS:
            self._texts[rel] = None
            return None
        try:
            raw = (self.root / rel).read_bytes()
        except OSError:
            self._texts[rel] = None
            return None
        if b"\x00" in raw[:4096]:
            self._texts[rel] = None
            return None
        decoded = raw.decode("utf-8", errors="replace")
        self._texts[rel] = decoded
        return decoded

    def lines(self, rel: str) -> list[str]:
        if rel not in self._lines:
            txt = self.text(rel)
            self._lines[rel] = txt.split("\n") if txt is not None else []
        return self._lines[rel]


def _file_kind(rel: str, first_line: str = "") -> str:
    ext = os.path.splitext(rel)[1].lower()
    if ext in (".sh", ".bash", ".pl", ".jq"):
        return "sh"
    if ext == ".py":
        return "py"
    if ext in (".ts", ".js", ".mjs"):
        return "js"
    if ext in (".yml", ".yaml", ".toml"):
        return "cfg"
    if ext == ".json":
        return "json"
    if not ext and first_line.startswith("#!"):
        return "py" if "python" in first_line else ("js" if any(k in first_line for k in ("node", "bun", "deno")) else "sh")
    return "other"


def _is_comment_line(stripped: str, kind: str) -> bool:
    if not stripped:
        return False
    return stripped.startswith(("//", "/*", "*")) if kind == "js" else (stripped.startswith("#") if kind != "json" else False)


def _block_opener(lines: list[str], lineno: int, kind: str) -> str:
    line = lines[lineno - 1]
    indent = len(line) - len(line.lstrip())
    if indent > 0:
        for prev in reversed(lines[: lineno - 1]):
            stripped = prev.strip()
            if stripped and not _is_comment_line(stripped, kind) and len(prev) - len(prev.lstrip()) < indent:
                return " ".join(stripped.split())
    return ""


def _runtime_files(cache: _RepoCache, extra_owners: Sequence[str]) -> list[str]:
    selected: set[str] = set()
    for rel in cache.all_files:
        parts = rel.split("/")
        if parts and parts[0] in _RUNTIME_DIRS and not _SKIP_DIRS.intersection(parts[:-1]):
            ext = os.path.splitext(rel)[1].lower()
            if ext in _RUNTIME_EXTS or (not ext and cache.lines(rel)[:1] and cache.lines(rel)[0].startswith("#!")):
                selected.add(rel)
    for owner in extra_owners:
        if owner in cache.all_files_set or (cache.root / owner).is_file():
            selected.add(owner)
    return sorted(selected)


def _cfg_code_part(line: str) -> str:
    quote = ""
    for idx, ch in enumerate(line):
        if quote:
            if quote == '"' and ch == "\\" and idx + 1 < len(line):
                continue
            if ch == quote and not (quote == '"' and idx > 0 and line[idx - 1] == "\\"):
                quote = ""
        elif ch in "'\"" and (idx == 0 or line[idx - 1] in " \t-:[{,"):
            quote = ch
        elif ch == "#" and (idx == 0 or line[idx - 1] in " \t"):
            return line[:idx]
    return line


def _hash_code_part(line: str, kind: str = "sh") -> str:
    if kind == "cfg":
        return _cfg_code_part(line)
    squote: str | None = None
    stack: list[list[int] | None] = []
    word_start = True
    idx, n = 0, len(line)
    while idx < n:
        ch = line[idx]
        if squote is not None:
            if squote == "$'" and ch == "\\" and idx + 1 < n:
                idx += 2
                continue
            if ch == "'":
                squote = None
                word_start = False
        elif stack and stack[-1] is None:
            if ch == "\\" and idx + 1 < n:
                idx += 2
                continue
            if ch == '"':
                stack.pop()
                word_start = False
            elif ch == "$" and line[idx + 1 : idx + 2] == "(":
                stack.append([1])
                word_start = True
                idx += 2
                continue
        else:
            if ch == "\\" and idx + 1 < n:
                word_start = False
                idx += 2
                continue
            if ch == "$" and line[idx + 1 : idx + 2] == "'":
                squote = "$'"
                word_start = False
                idx += 2
                continue
            if ch == "$" and line[idx + 1 : idx + 2] == "(":
                stack.append([1])
                word_start = True
                idx += 2
                continue
            if ch == "'":
                squote = "'"
                word_start = False
            elif ch == '"':
                stack.append(None)
                word_start = False
            elif ch == "#" and word_start:
                return line[:idx]
            elif stack and ch == "(":
                stack[-1][0] += 1  # type: ignore[index]
                word_start = True
            elif stack and ch == ")":
                stack[-1][0] -= 1  # type: ignore[index]
                if stack[-1][0] == 0:  # type: ignore[index]
                    stack.pop()
                word_start = False
            else:
                word_start = ch in " \t;|&("
        idx += 1
    return line


def _extract_hash_comment_tail(line: str, kind: str = "sh") -> str | None:
    code = _hash_code_part(line, kind)
    if len(code) < len(line):
        return line[len(code) + 1 :].strip()
    return None


def _strip_js_comments_and_extract_tags(lines: list[str]) -> tuple[list[str], list[str], list[tuple[str, int]]]:
    code_lines: list[str] = []
    call_lines: list[str] = []
    tags: list[tuple[str, int]] = []
    in_block = False
    template_stack: list[list[int]] = []
    next_id = 1
    for lineno, raw in enumerate(lines, 1):
        out: list[str] = []
        call: list[tuple[str, int | None]] = []
        quote: str | None = "`" if template_stack and template_stack[-1][1] == 0 else None
        multiline: set[int] = {item[0] for item in template_stack}
        idx, n = 0, len(raw)
        while idx < n:
            if in_block:
                end = raw.find("*/", idx)
                if end < 0:
                    break
                in_block, idx = False, end + 2
                continue
            ch = raw[idx]
            if quote is not None:
                step = 2 if ch == "\\" and idx + 1 < n else 1
                if quote == "`" and ch == "$" and raw[idx + 1 : idx + 2] == "{":
                    out.append("${")
                    call.append(("${", None))
                    template_stack[-1][1] = 1
                    quote = None
                    idx += 2
                    continue
                chunk = raw[idx : idx + step]
                out.append(chunk)
                call.append((chunk, template_stack[-1][0] if quote == "`" else None))
                if step == 1 and ch == quote:
                    if quote == "`":
                        template_stack.pop()
                    quote = None
                idx += step
                continue
            if ch in ("'", '"', "`"):
                quote = ch
                out.append(ch)
                if ch == "`":
                    tid = next_id
                    next_id += 1
                    template_stack.append([tid, 0])
                    call.append((ch, tid))
                else:
                    call.append((ch, None))
            elif ch == "/" and idx + 1 < n and raw[idx + 1] == "*":
                in_block, idx = True, idx + 2
                continue
            elif ch == "/" and idx + 1 < n and raw[idx + 1] == "/":
                body = raw[idx + 2 :].strip()
                m = _HASH_TAG_RE.match(body)
                if m:
                    for part in m.group(1).split(","):
                        gid = part.strip()
                        if _SEMANTIC_ID_RE.match(gid):
                            tags.append((gid, lineno))
                break
            else:
                out.append(ch)
                call.append((ch, None))
                if template_stack and template_stack[-1][1] > 0:
                    if ch == "{":
                        template_stack[-1][1] += 1
                    elif ch == "}":
                        template_stack[-1][1] -= 1
                        if template_stack[-1][1] == 0:
                            quote = "`"
                idx += 1
                continue
            idx += 1
        multiline.update(item[0] for item in template_stack)
        code_lines.append("".join(out))
        call_lines.append("".join(c for c, tid in call if tid is None or tid not in multiline))
    return code_lines, call_lines, tags


def _shell_words(text: str) -> list[tuple[str, bool]]:
    words: list[tuple[str, bool]] = []
    buf: list[str] = []
    started = expanded = False
    quote: str | None = None
    idx, n = 0, len(text)
    while idx < n:
        ch = text[idx]
        idx += 1
        if quote == "'":
            if ch == "'":
                quote = None
            else:
                buf.append(ch)
        elif quote == '"':
            if ch == '"':
                quote = None
            elif ch == "\\" and idx < n and text[idx] in '"\\$`':
                buf.append(text[idx])
                idx += 1
            else:
                expanded = expanded or ch in ("$", "`")
                buf.append(ch)
        elif ch in ("'", '"'):
            quote, started = ch, True
        elif ch == "\\" and idx < n:
            buf.append(text[idx])
            idx, started = idx + 1, True
        elif ch in " \t":
            if started:
                words.append(("".join(buf), expanded))
            buf, started, expanded = [], False, False
        elif ch in ";&|()<>" or (ch == "#" and not started) or (ch == "}" and not started and (idx >= n or text[idx] in " \t;&|)")):
            break
        else:
            expanded = expanded or ch in ("$", "`")
            buf.append(ch)
            started = True
    if started and quote is None:
        words.append(("".join(buf), expanded))
    return words


def _docstring_node_ids(tree: ast.AST) -> set[int]:
    ids: set[int] = set()

    def visit(node: ast.AST) -> None:
        if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            if node.body and isinstance(node.body[0], ast.Expr) and isinstance(node.body[0].value, ast.Constant) and isinstance(node.body[0].value.value, str):
                ids.add(id(node.body[0].value))
        for child in ast.iter_child_nodes(node):
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                visit(child)

    visit(tree)
    return ids


def _scan_python_semantic(rel: str, lines: list[str], source: str) -> list[EmissionSite]:
    if not any(tok in source for tok in _PY_FAST_TOKENS):
        return []
    sites: list[EmissionSite] = []
    seen: set[tuple[str, int]] = set()

    def add(gid: str, lineno: int) -> None:
        if _SEMANTIC_ID_RE.match(gid) and (gid, lineno) not in seen:
            seen.add((gid, lineno))
            sites.append(EmissionSite(gid, rel, lineno, "semantic", lines[lineno - 1].strip()[:200] if 1 <= lineno <= len(lines) else ""))

    try:
        tree = ast.parse(source)
    except SyntaxError:
        tree = None

    if "fm-guard:" in source:
        interior: set[int] = set()
        if tree is not None:
            for node in ast.walk(tree):
                if isinstance(node, (ast.Constant, ast.JoinedStr)) and hasattr(node, "lineno"):
                    if isinstance(node, ast.Constant) and not isinstance(node.value, str):
                        continue
                    end_ln = getattr(node, "end_lineno", node.lineno) or node.lineno
                    if end_ln > node.lineno:
                        interior.update(range(node.lineno + 1, end_ln + 1))
        for lineno, raw in enumerate(lines, 1):
            if "fm-guard:" in raw and lineno not in interior:
                comment = _extract_hash_comment_tail(raw)
                m = _HASH_TAG_RE.match(comment) if comment else None
                if m:
                    for part in m.group(1).split(","):
                        add(part.strip(), lineno)

    if tree is None:
        for lineno, raw in enumerate(lines, 1):
            code = _hash_code_part(raw)
            stripped = code.strip()
            if not stripped:
                continue
            if "REFUSED" in code:
                for rx in (_REFUSED_BRACKET_RE, _REFUSED_KV_RE):
                    for m in rx.finditer(code):
                        add(m.group(1), lineno)
            if "fm_refuse" in code:
                for m in re.finditer(r"(?<!def\s)\bfm_refuse(?:_format)?\s*\(\s*(['\"])([a-z0-9][a-z0-9-]*)\1", code):
                    add(m.group(2), lineno)
        return sites

    doc_ids = _docstring_node_ids(tree)
    bindings: dict[str, ast.AST] = {}
    for stmt in tree.body:
        if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
            bindings[stmt.targets[0].id] = stmt.value
        elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name) and stmt.value is not None:
            bindings[stmt.target.id] = stmt.value
    if "GUARDS" in bindings and isinstance(bindings["GUARDS"], ast.Dict):
        for val_node in bindings["GUARDS"].values:
            if isinstance(val_node, ast.Constant) and isinstance(val_node.value, str):
                add(val_node.value, val_node.lineno)

    def direct_assigns(fn_node: ast.AST) -> dict[str, ast.AST]:
        fmap: dict[str, ast.AST] = {}
        stack: list[ast.AST] = list(getattr(fn_node, "body", ()))
        while stack:
            cur = stack.pop()
            if isinstance(cur, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                continue
            if isinstance(cur, ast.Assign) and len(cur.targets) == 1 and isinstance(cur.targets[0], ast.Name):
                fmap[cur.targets[0].id] = cur.value
            stack.extend(ast.iter_child_nodes(cur))
        return fmap

    def is_writer(node: ast.AST, svars: dict[str, ast.AST], seen_v: frozenset[str] = frozenset()) -> bool:
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            return os.path.basename(node.value) == "fm-guard-event.sh"
        if isinstance(node, ast.Name) and node.id not in seen_v:
            target = svars.get(node.id) or bindings.get(node.id)
            return is_writer(target, svars, seen_v | {node.id}) if target is not None else False
        if isinstance(node, ast.Call):
            if isinstance(node.func, ast.Name) and node.func.id == "str" and node.args:
                return is_writer(node.args[0], svars, seen_v)
            if isinstance(node.func, ast.Attribute) and node.func.attr in ("join", "with_name") and node.args:
                return is_writer(node.args[-1], svars, seen_v)
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            return is_writer(node.right, svars, seen_v)
        return False

    def walk_scope(scope_node: ast.AST, svars: dict[str, ast.AST]) -> None:
        for child in ast.iter_child_nodes(scope_node):
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                walk_scope(child, direct_assigns(child))
                continue
            if isinstance(child, ast.Call):
                callee = child.func.id if isinstance(child.func, ast.Name) else (child.func.attr if isinstance(child.func, ast.Attribute) else None)
                if callee in ("fm_refuse", "fm_refuse_format", "fm_guard_event") and child.args:
                    if isinstance(child.args[0], ast.Constant) and isinstance(child.args[0].value, str):
                        add(child.args[0].value, child.lineno)
                elif (
                    isinstance(child.func, ast.Attribute) and isinstance(child.func.value, ast.Name)
                    and child.func.value.id == "subprocess" and child.func.attr in ("run", "Popen", "call", "check_call", "check_output")
                    and child.args
                ):
                    arg0 = svars.get(child.args[0].id) if isinstance(child.args[0], ast.Name) else child.args[0]
                    if isinstance(arg0, (ast.List, ast.Tuple)) and len(arg0.elts) >= 2:
                        elts = arg0.elts
                        if is_writer(elts[0], svars) and isinstance(elts[1], ast.Constant) and isinstance(elts[1].value, str):
                            add(elts[1].value, child.lineno)
            elif isinstance(child, ast.JoinedStr):
                for idx_p, part in enumerate(child.values):
                    if isinstance(part, ast.Constant) and isinstance(part.value, str) and "REFUSED" in part.value:
                        for m in _REFUSED_BRACKET_RE.finditer(part.value):
                            add(m.group(1), child.lineno)
                        for m in _REFUSED_KV_RE.finditer(part.value):
                            if not (m.end() == len(part.value) and idx_p + 1 < len(child.values)):
                                add(m.group(1), child.lineno)
            elif isinstance(child, ast.Constant) and isinstance(child.value, str) and "REFUSED" in child.value and id(child) not in doc_ids:
                for rx in (_REFUSED_BRACKET_RE, _REFUSED_KV_RE):
                    for m in rx.finditer(child.value):
                        add(m.group(1), child.lineno)
            walk_scope(child, svars)

    walk_scope(tree, {})
    return sites


def _scan_semantic_file(rel: str, lines: list[str], source: str) -> list[EmissionSite]:
    kind = _file_kind(rel, lines[0] if lines else "")
    if kind == "py":
        return _scan_python_semantic(rel, lines, source)
    if not any(tok in source for tok in _OTHER_FAST_TOKENS):
        return []
    sites: list[EmissionSite] = []
    seen: set[tuple[str, int]] = set()

    def add(gid: str, lineno: int) -> None:
        if _SEMANTIC_ID_RE.match(gid) and (gid, lineno) not in seen:
            seen.add((gid, lineno))
            sites.append(EmissionSite(gid, rel, lineno, "semantic", lines[lineno - 1].strip()[:200] if 1 <= lineno <= len(lines) else ""))

    if kind == "js":
        code_lines, call_lines, tags = _strip_js_comments_and_extract_tags(lines)
        for gid, lineno in tags:
            add(gid, lineno)
        has_writer = "fm-guard-event.sh" in source
        joined = "\n".join(call_lines)
        if any(t in joined for t in ("fmRefuse", "fm_refuse")):
            for m in _JS_REFUSE_CALL_RE.finditer(joined):
                add(m.group(2), joined.count("\n", 0, m.start()) + 1)
        if any(t in joined for t in ("fm_guard_event", "guardEvent")):
            for m in _JS_EVENT_CALL_RE.finditer(joined):
                if m.group(0).lstrip().startswith("fm_guard_event") or has_writer:
                    add(m.group(2), joined.count("\n", 0, m.start()) + 1)
        if any(t in joined for t in ("fm-guard-event.sh", "GUARD_EVENT_WRITER")):
            for m in _JS_WRITER_ARR_RE.finditer(joined):
                add(m.group(2), joined.count("\n", 0, m.start()) + 1)
        if "REFUSED" in source:
            for lineno, code in enumerate(code_lines, 1):
                if "REFUSED" in code:
                    for rx in (_REFUSED_BRACKET_RE, _REFUSED_KV_RE):
                        for m in rx.finditer(code):
                            add(m.group(1), lineno)
        return sites

    for lineno, raw in enumerate(lines, 1):
        if not raw:
            continue
        if kind != "json" and "fm-guard:" in raw:
            comment = _extract_hash_comment_tail(raw, kind)
            m = _HASH_TAG_RE.match(comment) if comment else None
            if m:
                for part in m.group(1).split(","):
                    add(part.strip(), lineno)
        if not any(t in raw for t in ("REFUSED", "fm_refuse", "fm-guard-event.sh", "fm_guard_event")):
            continue
        code = raw if kind == "json" else _hash_code_part(raw, kind)
        stripped = code.strip()
        if not stripped or _is_comment_line(stripped, kind):
            continue
        if "REFUSED" in code:
            for rx in (_REFUSED_BRACKET_RE, _REFUSED_KV_RE):
                for m in rx.finditer(code):
                    add(m.group(1), lineno)
        if kind == "sh":
            if "fm_refuse" in code:
                for m in _SH_REFUSE_CALL_RE.finditer(code):
                    words = _shell_words(code[m.end() :])
                    if words and not words[0][1]:
                        add(words[0][0], lineno)
            if "fm-guard-event.sh" in code or "fm_guard_event" in code:
                for m in _SH_EVENT_CALL_RE.finditer(code):
                    if not re.search(r"\b(?:grep|egrep|fgrep|sed|awk)\b", code[: m.start()]):
                        words = _shell_words(code[m.end() :])
                        if len(words) >= 2 and not words[0][1] and (words[1][1] or words[1][0] in _EVENT_DECISIONS):
                            add(words[0][0], lineno)
    return sites


def _parse_path_items(raw: Any, split_plus: bool = False) -> list[tuple[bool, str]]:
    text = raw if isinstance(raw, str) else json.dumps(raw)
    parts = [sub for p in text.split(",") for sub in (p.split("+") if split_plus else [p])]
    items: list[tuple[bool, str]] = []
    for part in parts:
        trimmed = part.strip(" \t")
        if trimmed:
            bad = any(ord(ch) < 32 or ord(ch) == 127 for ch in trimmed)
            items.append((not bad, json.dumps(trimmed) if bad else trimmed))
    return items


def _normalize_wired_token(raw: str) -> str | None:
    if "~/" in raw:
        return None
    for prefix in ("${CLAUDE_PROJECT_DIR}/", "$CLAUDE_PROJECT_DIR/", "${FM_ROOT}/", "$FM_ROOT/", "./"):
        if raw.startswith(prefix):
            return raw[len(prefix) :]
    return raw


def _match_legacy_marker(cache: _RepoCache, rel: str, match_sub: str, within_sub: str | None) -> list[EmissionSite]:
    txt = cache.text(rel)
    if txt is None or match_sub not in txt:
        return []
    lines = cache.lines(rel)
    kind = _file_kind(rel, lines[0] if lines else "")
    hits: list[EmissionSite] = []
    for lineno, raw in enumerate(lines, 1):
        if match_sub not in raw:
            continue
        stripped = raw.strip()
        if stripped and not _is_comment_line(stripped, kind):
            if within_sub is None or within_sub in _block_opener(lines, lineno, kind):
                hits.append(EmissionSite("", rel, lineno, "legacy_site", stripped[:200]))
    return hits


def _guard_module_files(entry: dict[str, Any]) -> list[str]:
    owners = [it for ok_c, it in _parse_path_items(entry.get("owner", ""), split_plus=True) if ok_c]
    emitters = [e for e in entry["emitters"] if isinstance(e, str) and e] if isinstance(entry.get("emitters"), list) else []
    return list(dict.fromkeys(owners + emitters))


def _resolve_legacy_marker(cache: _RepoCache, marker: dict[str, Any], module_files: Sequence[str]) -> list[EmissionSite]:
    hits = _match_legacy_marker(cache, marker["file"], marker["match"], marker.get("within"))
    if not hits:
        for rel in module_files:
            if rel != marker["file"]:
                hits.extend(_match_legacy_marker(cache, rel, marker["match"], marker.get("within")))
    return hits


def _comment_safe_lines(lines: list[str], kind: str) -> list[bool]:
    if kind == "py":
        inside: set[int] = set()
        try:
            for tok in tokenize.generate_tokens(io.StringIO("\n".join(lines) + "\n").readline):
                if tok.end[0] > tok.start[0]:
                    inside.update(range(tok.start[0] + 1, tok.end[0] + 1))
        except (tokenize.TokenError, SyntaxError):
            return [False] * len(lines)
        return [ln not in inside for ln in range(1, len(lines) + 1)]
    if kind not in ("sh", "js"):
        return [False] * len(lines)
    safe: list[bool] = []
    quote: str | None = None
    in_block = False
    pending: list[tuple[str, bool]] = []
    body: tuple[str, bool] | None = None
    for raw in lines:
        if body is not None:
            safe.append(False)
            if (raw.lstrip("\t") if body[1] else raw) == body[0]:
                body = pending.pop(0) if pending else None
            continue
        safe.append(quote is None and not in_block)
        idx, n = 0, len(raw)
        while idx < n:
            ch = raw[idx]
            if in_block:
                end = raw.find("*/", idx)
                if end < 0:
                    break
                in_block, idx = False, end + 2
                continue
            if kind == "sh" and quote != "'" and raw.startswith("<<", idx):
                if raw.startswith("<<<", idx):
                    idx += 3
                    continue
                m = _HEREDOC_RE.match(raw, idx)
                if m:
                    pending.append((m.group(3), bool(m.group(1))))
                    idx = m.end()
                    continue
            if quote is not None:
                if ch == "\\" and (quote != "'" or kind == "js"):
                    idx += 2
                    continue
                if ch == quote:
                    quote = None
            elif ch == "\\":
                idx += 2
                continue
            elif ch in ("'", '"') or (ch == "`" and kind == "js"):
                quote = ch
            elif kind == "js" and raw.startswith("/*", idx):
                in_block, idx = True, idx + 2
                continue
            elif kind == "js" and raw.startswith("//", idx):
                break
            elif kind == "sh" and ch == "#" and (idx == 0 or raw[idx - 1] in " \t;"):
                break
            idx += 1
        if kind == "js" and quote in ("'", '"'):
            quote = None
        if pending:
            body = pending.pop(0)
    return safe


def _emit_touched_event(decision: str, source_ok: bool, base_ref: str) -> None:
    writer = Path(__file__).resolve().parent / "fm-guard-event.sh"
    if not writer.is_file():
        return
    extra = ["--actor", "gate"] if os.environ.get("FM_GUARD_LINT_EVENT_ACTOR") == "gate" else []
    try:
        subprocess.run(
            [str(writer), "guard-lint-touched-registry", decision, "--source-ok", "true" if source_ok else "false", "--base", base_ref, *extra],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
        )
    except OSError:
        pass


def _rel_under_root(root: Path, target: Path) -> str | None:
    try:
        return target.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return None


def audit_guards(
    root: Path,
    *,
    mode: Mode = "enforce",
    base_ref: str = "origin/main",
    counts: bool = False,
    registry_path: Path | None = None,
    allowlist_path: Path | None = None,
    retired_path: Path | None = None,
    extra_registrations: Sequence[str] = (),
    emit_touched_telemetry: bool = True,
) -> AuditReport:
    if mode not in ("enforce", "report", "new-or-touched"):
        return _empty_report(mode, 2, f"unknown mode '{mode}'")
    root_dir = Path(root)
    if not root_dir.is_dir():
        return _empty_report(mode, 2, f"root is not a directory: {root_dir}")
    root_dir = root_dir.resolve()

    reg_file = Path(registry_path) if registry_path is not None else root_dir / "docs/guards/registry.json"
    allow_file = Path(allowlist_path) if allowlist_path is not None else root_dir / "docs/guards/lint-allowlist.json"
    ret_file = Path(retired_path) if retired_path is not None else root_dir / "docs/guards/retired.json"

    if not reg_file.is_file():
        return _empty_report(mode, 1, f"registry not found: {reg_file}")
    try:
        registry_obj = json.loads(reg_file.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        registry_obj = None
    if not isinstance(registry_obj, dict) or not isinstance(registry_obj.get("guards"), list):
        return _empty_report(mode, 1, f"registry is not valid JSON with a guards array: {reg_file}")

    raw_guards: list[Any] = registry_obj["guards"]
    guards: list[dict[str, Any]] = [g for g in raw_guards if isinstance(g, dict)]
    guards_count = len(raw_guards)
    cache = _RepoCache(root_dir)
    violations: list[Finding] = []
    missing_findings: list[Finding] = []
    resurrected_findings: list[Finding] = []
    registry_missing_count = 0

    if len(guards) != guards_count:
        violations.append(Finding("R1", "inventory", "registry guards array contains a non-object entry"))

    raw_reg_schema = registry_obj.get("schema_version", 1)
    if isinstance(raw_reg_schema, bool) or not isinstance(raw_reg_schema, int) or raw_reg_schema < 1:
        violations.append(Finding("R1", "inventory", f"registry schema_version '{raw_reg_schema}' must be a positive integer"))
        reg_schema_version = 1
    else:
        reg_schema_version = raw_reg_schema
    if reg_schema_version >= 2 and "friction_aliases" in registry_obj:
        aliases_raw = registry_obj.get("friction_aliases")
        if not isinstance(aliases_raw, dict):
            violations.append(Finding("R1", "inventory", "friction_aliases must be a JSON object mapping guard id to friction_category"))
        else:
            for alias_id, alias_cat in sorted(aliases_raw.items()):
                if not isinstance(alias_id, str) or not alias_id:
                    violations.append(Finding("R1", "inventory", "friction_aliases contains an empty guard id"))
                elif not isinstance(alias_cat, str) or alias_cat not in FRICTION_CATEGORIES_REGISTRY:
                    violations.append(Finding("R1", alias_id, f"friction_aliases category '{alias_cat}' is not in {sorted(FRICTION_CATEGORIES_REGISTRY)}"))

    spec_rel = registry_obj.get("spec")
    if isinstance(spec_rel, str) and spec_rel and not (root_dir / spec_rel).exists():
        registry_missing_count += 1
        missing_findings.append(Finding("R7", spec_rel, "registration=registry:spec", kind="missing"))

    extra_rt: list[str] = []
    for entry in guards:
        extra_rt.extend(it for ok_c, it in _parse_path_items(entry.get("owner", ""), split_plus=True) if ok_c)
        extra_rt.extend(em for em in (entry.get("emitters") or []) if isinstance(em, str) and em)
        for m in entry.get("sites") if isinstance(entry.get("sites"), list) else ():
            if isinstance(m, dict) and isinstance(m.get("file"), str) and m["file"]:
                extra_rt.append(m["file"])
    runtime_rels = _runtime_files(cache, extra_rt)

    semantic_by_guard: dict[str, list[EmissionSite]] = {}
    all_semantic_sites: list[EmissionSite] = []
    for rel in runtime_rels:
        txt = cache.text(rel)
        if txt is not None:
            for s in _scan_semantic_file(rel, cache.lines(rel), txt):
                semantic_by_guard.setdefault(s.guard_id, []).append(s)
                all_semantic_sites.append(s)

    id_counts: dict[str, int] = {}
    inv_groups: dict[str, list[str]] = {}
    registered_ids: set[str] = set()
    for entry in guards:
        gid_raw = entry.get("id")
        if not isinstance(gid_raw, str) or not gid_raw:
            violations.append(Finding("R1", "inventory", "guard entry has empty or non-string id"))
            continue
        registered_ids.add(gid_raw)
        id_counts[gid_raw] = id_counts.get(gid_raw, 0) + 1
        inv_raw = entry.get("invariant")
        if isinstance(inv_raw, str) and inv_raw:
            norm_inv = re.sub(r"[^a-z0-9]+", " ", inv_raw.lower()).strip()
            if norm_inv:
                inv_groups.setdefault(norm_inv, []).append(gid_raw)

    for gid in sorted(k for k, c in id_counts.items() if c > 1):
        violations.append(Finding("R1", gid, "duplicate guard id"))
    for _, gids in sorted(inv_groups.items()):
        if len(gids) > 1:
            s_ids = sorted(gids)
            for idx, gid in enumerate(s_ids):
                violations.append(Finding("R1", gid, f"invariant shared with: {','.join(s_ids[:idx] + s_ids[idx + 1:])}"))

    emissions_by_guard: dict[str, tuple[EmissionSite, ...]] = {}
    for entry in guards:
        gid = entry.get("id")
        if not isinstance(gid, str) or not gid:
            continue
        layer = entry.get("layer") or ""
        owner_raw = entry.get("owner") if entry.get("owner") is not None else ""
        invariant = entry.get("invariant") or ""
        source_field = entry.get("source") or ""
        trigger = entry.get("trigger") or ""
        remedy = entry.get("remedy") or ""
        fail_dir = entry.get("fail_direction") or ""
        budget = entry.get("budget")
        budget_reason = entry.get("budget_reason") or ""
        telemetry = entry.get("telemetry") or ""
        decision = entry.get("decision") or ""
        precheck_gap = entry.get("precheck_gap") or ""

        if layer not in _VALID_LAYERS:
            violations.append(Finding("R4", gid, f"unknown layer '{layer}'"))
        if not isinstance(invariant, str) or not invariant:
            violations.append(Finding("R1", gid, "invariant is empty"))
        if not isinstance(source_field, str) or not source_field:
            violations.append(Finding("R3", gid, "source is empty"))
        if not isinstance(trigger, str) or not trigger:
            violations.append(Finding("R3", gid, "trigger is empty"))
        if decision not in _VALID_DECISIONS:
            violations.append(Finding("R4", gid, f"decision '{decision}' is not deny, warn, or allow"))

        if reg_schema_version >= 2:
            fcat = entry.get("friction_category")
            if not isinstance(fcat, str) or not fcat:
                violations.append(Finding("R1", gid, "friction_category is not declared (required for schema_version >= 2)"))
            elif fcat not in FRICTION_CATEGORIES_REGISTRY:
                violations.append(Finding("R1", gid, f"friction_category '{fcat}' is not in {sorted(FRICTION_CATEGORIES_REGISTRY)}"))

        if not isinstance(remedy, str) or not remedy:
            violations.append(Finding("R2", gid, "remedy is empty"))
        else:
            if not _EXEC_RE.search(remedy):
                violations.append(Finding("R2", gid, f"remedy has no executable token: {remedy}"))
            for raw_tok in _REMEDY_SPLIT_RE.split(remedy):
                if raw_tok and _REMEDY_PATH_PREFIX_RE.match(raw_tok):
                    tok = raw_tok.rstrip(".,;:")
                    if not tok.startswith(("config/", "state/", "projects/")) and not (root_dir / tok).exists():
                        violations.append(Finding("R2", gid, f"remedy names '{tok}', which does not exist"))

        if entry.get("proxy") is True and (not isinstance(entry.get("proxy_reason"), str) or not entry.get("proxy_reason")):
            violations.append(Finding("R3", gid, "proxy source with no proxy_reason"))

        if fail_dir == "":
            violations.append(Finding("R4", gid, "fail_direction is not declared"))
        elif fail_dir not in _VALID_FAIL_DIRECTIONS:
            violations.append(Finding("R4", gid, f"fail_direction '{fail_dir}' is not closed or open"))

        if budget is None or budget == "":
            violations.append(Finding("R5", gid, "budget is not declared"))
        elif isinstance(budget, bool) or not isinstance(budget, int):
            violations.append(Finding("R5", gid, f"budget '{budget}' is not a number"))
        else:
            if budget > 3 and (not isinstance(budget_reason, str) or not budget_reason):
                violations.append(Finding("R5", gid, f"budget {budget} exceeds 3 with no budget_reason"))
            if budget < 1:
                violations.append(Finding("R5", gid, "budget must be at least 1"))

        if layer == "runtime-warn-after-write" and (not isinstance(precheck_gap, str) or not precheck_gap):
            violations.append(Finding("R6", gid, "post-write guard with no precheck_gap"))

        owner_items = _parse_path_items(owner_raw, split_plus=True)
        valid_owners: list[str] = []
        if not owner_items:
            registry_missing_count += 1
            violations.append(Finding("R7", gid, "owner is empty"))
        else:
            for ok_c, item in owner_items:
                if not ok_c:
                    registry_missing_count += 1
                    violations.append(Finding("R7", gid, f"owner path {item} holds a control character"))
                elif not (root_dir / item).exists():
                    registry_missing_count += 1
                    violations.append(Finding("R7", gid, f"nonexistent owner file {item}"))
                else:
                    valid_owners.append(item)

        test_items = _parse_path_items(entry.get("test") if entry.get("test") is not None else "", split_plus=False)
        if not test_items:
            registry_missing_count += 1
            violations.append(Finding("R7", gid, "test is empty"))
        else:
            for ok_c, item in test_items:
                if not ok_c:
                    registry_missing_count += 1
                    violations.append(Finding("R7", gid, f"test path {item} holds a control character"))
                elif not (root_dir / item).exists():
                    registry_missing_count += 1
                    violations.append(Finding("R7", gid, f"nonexistent test file {item}"))

        if not isinstance(telemetry, str) or not telemetry:
            violations.append(Finding("R8", gid, "telemetry is empty"))
        if entry.get("instrumented") is True:
            if not owner_items:
                violations.append(Finding("R8", gid, "instrumented guard has no owner"))
            else:
                emitters = [e for e in (entry.get("emitters") or []) if isinstance(e, str) and e] if isinstance(entry.get("emitters"), list) else []
                if not any((t := cache.text(c)) is not None and _WRITER_CALL_RE.search(t) for c in valid_owners + emitters):
                    violations.append(Finding("R8", gid, f"instrumented guard never calls the guard event writer in {owner_raw}{' or its emitters' if emitters else ''}"))

        for ex in entry.get("exemptions") if isinstance(entry.get("exemptions"), list) else ():
            if not isinstance(ex, dict):
                violations.append(Finding("R9", gid, "exemption is not an object"))
                continue
            ct = ex.get("case") or ""
            if not (ex.get("derivation") or ""):
                violations.append(Finding("R9", gid, f"exemption '{ct}' has no derivation"))
            if not (ex.get("demotion") or ""):
                violations.append(Finding("R9", gid, f"exemption '{ct}' has no demotion candidate"))

        site_map: dict[tuple[str, int], EmissionSite] = {(s.file, s.line): s for s in semantic_by_guard.get(gid, ())}
        markers = entry.get("sites")
        markers_ok = True
        if markers is not None:
            if not isinstance(markers, list) or not all(
                isinstance(m, dict) and isinstance(m.get("file"), str) and bool(m["file"])
                and isinstance(m.get("match"), str) and bool(m["match"])
                and ("within" not in m or (isinstance(m["within"], str) and bool(m["within"])))
                for m in markers
            ):
                markers_ok = False
                violations.append(Finding("E1", gid, "sites must be a list of {file, match, within?} objects with non-empty strings"))
            else:
                module_files = _guard_module_files(entry)
                for marker in markers:
                    hits = _resolve_legacy_marker(cache, marker, module_files)
                    if not hits:
                        violations.append(Finding("E1", gid, f"site marker '{marker['match']}' in {marker['file']} matches no site"))
                    for h in hits:
                        site_map.setdefault((h.file, h.line), EmissionSite(gid, h.file, h.line, "legacy_site", h.text))

        resolved = tuple(sorted(site_map.values(), key=lambda s: (s.file, s.line, s.source_kind)))
        emissions_by_guard[gid] = resolved
        if layer != "prose" and markers_ok and not resolved:
            violations.append(Finding("E1", gid, f"guard '{gid}' has zero live emission sites in runtime code"))

    for sem_site in all_semantic_sites:
        if sem_site.guard_id not in registered_ids:
            violations.append(Finding("E2", sem_site.guard_id, f"{sem_site.file}:{sem_site.line} emits unregistered semantic guard id '{sem_site.guard_id}'"))

    reg_cands = [r for r in cache.all_files if r.startswith(_REG_PREFIXES) and not _REG_SKIP_RE.search(r) and _REG_EXT_RE.search(r)]
    for extra in extra_registrations:
        if extra and extra not in reg_cands:
            reg_cands.append(extra)
    registrations_count = wired_paths_count = wiring_missing_count = 0
    for reg_rel in reg_cands:
        if not (root_dir / reg_rel).is_file():
            continue
        registrations_count += 1
        reg_txt = cache.text(reg_rel)
        if reg_txt is None:
            continue
        for raw_tok in sorted(set(_WIRED_TOKEN_RE.findall(reg_txt))):
            norm_tok = _normalize_wired_token(raw_tok)
            if norm_tok is not None:
                wired_paths_count += 1
                if not (root_dir / norm_tok).exists():
                    wiring_missing_count += 1
                    missing_findings.append(Finding("W1", norm_tok, f"registration={reg_rel}", kind="missing"))

    retired_entries: list[dict[str, Any]] = []
    if ret_file.is_file():
        try:
            ret_parsed = json.loads(ret_file.read_text(encoding="utf-8"))
            if isinstance(ret_parsed, list):
                retired_entries = [r for r in ret_parsed if isinstance(r, dict)]
            else:
                violations.append(Finding("R1", "inventory", f"retired changelog is not a JSON array: {ret_file}"))
        except (OSError, json.JSONDecodeError):
            violations.append(Finding("R1", "inventory", f"retired changelog is not valid JSON: {ret_file}"))

    retired_rel = _rel_under_root(root_dir, ret_file)
    retired_ids = [r["id"] for r in retired_entries if isinstance(r.get("id"), str) and r["id"]]
    grep_hits: dict[str, list[tuple[str, int, str]]] | None = None
    if cache.is_git_root and retired_ids:
        g_args = ["grep", "--untracked", "-I", "-n", "-F"]
        for rid_i in retired_ids:
            g_args.extend(["-e", rid_i])
        gp = _git(root_dir, *g_args, "--", ".")
        if gp.returncode in (0, 1):
            grep_hits = {rid_i: [] for rid_i in retired_ids}
            for row in gp.stdout.splitlines():
                pts = row.split(":", 2)
                if len(pts) == 3 and pts[1].isdigit():
                    ln_n = int(pts[1])
                    for rid_i in retired_ids:
                        if rid_i in pts[2]:
                            grep_hits[rid_i].append((pts[0], ln_n, pts[2]))

    retired_count = resurrected_count = 0
    for ret_entry in retired_entries:
        rid = ret_entry.get("id") or ""
        if not isinstance(rid, str) or not rid:
            continue
        retired_count += 1
        reason = ret_entry.get("why") or ret_entry.get("reason") or ""
        rtest = ret_entry.get("retirement_test") or ""
        if not reason:
            violations.append(Finding("R1", rid, "retired entry has no reason"))
        if not rtest:
            violations.append(Finding("R1", rid, "retired entry has no retirement test"))
        elif not (root_dir / rtest).exists():
            violations.append(Finding("R7", rid, f"retirement test {rtest} does not exist"))
        if rid in registered_ids:
            violations.append(Finding("R1", rid, "retired guard is still registered"))

        if grep_hits is not None:
            candidates_iter = grep_hits.get(rid, ())
        else:
            candidates_iter = [
                (cr, ln_i, ln_s)
                for cr in cache.all_files
                if cr not in ("docs/guards/retired.json", retired_rel, rtest)
                and not cr.startswith(("data/guard-audit", ".scratch/"))
                and (ct := cache.text(cr)) is not None and rid in ct
                for ln_i, ln_s in enumerate(cache.lines(cr), 1)
                if rid in ln_s
            ]
        for cand_rel, lineno, line in candidates_iter:
            if cand_rel in ("docs/guards/retired.json", retired_rel, rtest) or cand_rel.startswith(("data/guard-audit", ".scratch/")):
                continue
            if rid in (line.replace(rtest, "\x00") if rtest else line):
                resurrected_count += 1
                resurrected_findings.append(Finding("X1", rid, f"{cand_rel}:{lineno}", kind="resurrected"))
                break

    inventory: dict[str, int] | None = None
    if counts:
        aud_raw = registry_obj.get("audited", 0)
        audited = aud_raw if isinstance(aud_raw, int) and not isinstance(aud_raw, bool) else 0
        beyond_ret_n = len(registry_obj.get("beyond_audit_retired") or [])
        beyond_act = registry_obj.get("beyond_audit_active") or []
        excluded_n = len(registry_obj.get("excluded") or [])
        for bid in beyond_act:
            if not isinstance(bid, str) or bid not in registered_ids:
                violations.append(Finding("R1", str(bid), "beyond_audit_active names no registered guard"))
        total = guards_count - len(beyond_act) + len(retired_entries) - beyond_ret_n + excluded_n
        if total != audited:
            violations.append(Finding("R1", "inventory", f"active({guards_count}, {len(beyond_act)} beyond the audit) + retired({len(retired_entries)}, {beyond_ret_n} beyond the audit) + excluded({excluded_n}) = {total}, audited={audited}"))
        inventory = {"active": guards_count, "retired": len(retired_entries), "beyond_audit_retired": beyond_ret_n, "excluded": excluded_n, "audited": audited, "beyond_audit_active": len(beyond_act)}

    allowed_pairs: set[tuple[str, str]] = set()
    allowed_ordered: list[tuple[str, str]] = []
    cur_schema = 1
    if allow_file.is_file():
        try:
            allow_obj = json.loads(allow_file.read_text(encoding="utf-8"))
            if isinstance(allow_obj, dict):
                sv = allow_obj.get("schema_version", 1)
                if isinstance(sv, int) and not isinstance(sv, bool):
                    cur_schema = sv
                for row in allow_obj.get("allowed") or []:
                    if isinstance(row, dict) and isinstance(row.get("id"), str) and isinstance(row.get("rule"), str):
                        pair = (row["id"], row["rule"])
                        allowed_pairs.add(pair)
                        allowed_ordered.append(pair)
        except (OSError, json.JSONDecodeError):
            violations.append(Finding("S5", "allowlist", f"allowlist is not valid JSON: {allow_file}"))

    allowlisted_count = 0
    unallowlisted: list[Finding] = []
    seen_pairs: set[tuple[str, str]] = set()
    for f in violations:
        pair = (f.subject_id, f.rule)
        seen_pairs.add(pair)
        if pair in allowed_pairs:
            allowlisted_count += 1
        else:
            unallowlisted.append(f)

    stale_list = [Finding(ar, ai, "allowlisted violation no longer occurs; remove the entry", kind="stale") for ai, ar in allowed_ordered if ai and (ai, ar) not in seen_pairs]

    if mode in ("report", "enforce"):
        shown = tuple(unallowlisted + missing_findings + resurrected_findings)
        clean = mode == "report" or (not shown and not stale_list)
        return AuditReport(mode, clean, 0 if clean else 1, guards_count, shown, allowlisted_count, tuple(stale_list), emissions_by_guard, registrations_count, wired_paths_count, wiring_missing_count, registry_missing_count, retired_count, resurrected_count, inventory)

    if _git(root_dir, "rev-parse", "--verify", "--quiet", f"{base_ref}^{{commit}}").returncode != 0:
        return AuditReport(mode, False, 2, guards_count, (Finding("R1", "inventory", f"cannot resolve base ref '{base_ref}' for new-or-touched mode"),), allowlisted_count, (), emissions_by_guard, registrations_count, wired_paths_count, wiring_missing_count, registry_missing_count, retired_count, resurrected_count, inventory)

    reg_rel = _rel_under_root(root_dir, reg_file) or "docs/guards/registry.json"
    base_proc = _git(root_dir, "show", f"{base_ref}:{reg_rel}")
    touched_ids: set[str] = set()
    base_reg_schema = 1
    reg_schema_downgraded = False
    reg_schema_upgraded = False
    aliases_changed = False
    schema_invalid_changed = False
    cmp_ok = base_proc.returncode == 0
    if cmp_ok:
        try:
            b_obj = json.loads(base_proc.stdout)
            if not isinstance(b_obj, dict) or not isinstance(b_obj.get("guards"), list):
                cmp_ok = False
            else:
                raw_base_sv = b_obj.get("schema_version", 1)
                if isinstance(raw_base_sv, int) and not isinstance(raw_base_sv, bool):
                    base_reg_schema = raw_base_sv
                if reg_schema_version < base_reg_schema:
                    reg_schema_downgraded = True
                if base_reg_schema < 2 <= reg_schema_version:
                    reg_schema_upgraded = True
                if json.dumps(raw_reg_schema) != json.dumps(raw_base_sv) and (isinstance(raw_reg_schema, bool) or not isinstance(raw_reg_schema, int) or raw_reg_schema < 1):
                    schema_invalid_changed = True
                aliases_changed = json.dumps(["friction_aliases" in b_obj, b_obj.get("friction_aliases")], sort_keys=True) != json.dumps(["friction_aliases" in registry_obj, registry_obj.get("friction_aliases")], sort_keys=True)
                was_map: dict[str, list[str]] = {}
                now_map: dict[str, list[str]] = {}
                for row in b_obj["guards"]:
                    if not isinstance(row, dict) or not isinstance(row.get("id"), str) or not row["id"]:
                        cmp_ok = False
                        break
                    was_map.setdefault(row["id"], []).append(json.dumps(row, sort_keys=True))
                if cmp_ok:
                    for row in raw_guards:
                        if not isinstance(row, dict) or not isinstance(row.get("id"), str) or not row["id"]:
                            cmp_ok = False
                            break
                        now_map.setdefault(row["id"], []).append(json.dumps(row, sort_keys=True))
                if cmp_ok:
                    touched_ids = {gid for gid, rows in now_map.items() if sorted(rows) != sorted(was_map.get(gid, []))}
        except json.JSONDecodeError:
            cmp_ok = False

    def _is_v2_schema_finding(finding: Finding) -> bool:
        return "friction_category" in finding.message or "friction_aliases" in finding.message

    matched_touched = reg_schema_downgraded or schema_invalid_changed or any(
        f.subject_id in touched_ids
        or (aliases_changed and "friction_aliases" in f.message)
        or (reg_schema_upgraded and _is_v2_schema_finding(f))
        for f in unallowlisted
    )
    if emit_touched_telemetry:
        _emit_touched_event("error" if not cmp_ok else ("deny" if matched_touched else "allow"), cmp_ok, base_ref)

    changed_files = set(_git(root_dir, "diff", "--name-only", "-z", "--no-renames", base_ref, "--").stdout.split("\0"))
    changed_files.update(_git(root_dir, "ls-files", "-z", "--others", "--exclude-standard").stdout.split("\0"))
    changed_files.discard("")

    guard_refs: dict[str, set[str]] = {}
    for entry in guards:
        gid = entry.get("id")
        if isinstance(gid, str) and gid:
            refs = set(_guard_module_files(entry))
            refs.update(m["file"] for m in (entry.get("sites") or []) if isinstance(m, dict) and isinstance(m.get("file"), str))
            guard_refs[gid] = refs

    base_removed_cache: set[str] | None = None

    def base_removed() -> set[str]:
        nonlocal base_removed_cache
        if base_removed_cache is not None:
            return base_removed_cache
        now_emitted = {(site.file, site.guard_id) for site in all_semantic_sites}
        now_guard_ids = {site.guard_id for site in all_semantic_sites}
        found: set[str] = set()
        for rel in sorted(changed_files):
            parts = rel.split("/")
            if not parts or parts[0] not in _RUNTIME_DIRS or _SKIP_DIRS.intersection(parts[:-1]):
                continue
            ext = os.path.splitext(rel)[1].lower()
            if ext and ext not in _RUNTIME_EXTS:
                continue
            proc = _git(root_dir, "show", f"{base_ref}:{rel}")
            if proc.returncode != 0 or "\x00" in proc.stdout[:4096]:
                continue
            b_lines = proc.stdout.split("\n")
            if not ext and not (b_lines and b_lines[0].startswith("#!")):
                continue
            for site in _scan_semantic_file(rel, b_lines, proc.stdout):
                if (rel, site.guard_id) not in now_emitted and (site.guard_id not in now_guard_ids or (root_dir / rel).exists()):
                    found.add(site.guard_id)
        base_removed_cache = found
        return found

    scoped: list[Finding] = []
    if not cmp_ok:
        scoped.append(Finding("R1", "guard-lint-touched-registry", f"touched-registry comparison against '{base_ref}' failed; no touched guard is cleared"))
    if reg_schema_downgraded:
        scoped.append(Finding("R1", "inventory", f"registry schema_version downgraded from {base_reg_schema} to {reg_schema_version} against {base_ref}"))
    for f in unallowlisted:
        if (
            f.rule == "E2"
            or f.subject_id in touched_ids
            or (f.rule == "E1" and (bool(guard_refs.get(f.subject_id, set()) & changed_files) or f.subject_id in base_removed()))
            or (aliases_changed and "friction_aliases" in f.message)
            or (reg_schema_upgraded and _is_v2_schema_finding(f))
            or (schema_invalid_changed and "registry schema_version" in f.message)
        ):
            scoped.append(f)

    allow_rel = _rel_under_root(root_dir, allow_file) or "docs/guards/lint-allowlist.json"
    b_allow = _git(root_dir, "show", f"{base_ref}:{allow_rel}")
    if b_allow.returncode == 0:
        try:
            ba_obj = json.loads(b_allow.stdout)
            if isinstance(ba_obj, dict) and isinstance(ba_obj.get("schema_version", 1), int) and ba_obj.get("schema_version", 1) >= 2:
                if cur_schema < 2:
                    scoped.append(Finding("S5", "allowlist", "schema_version dropped below 2, which would unseal the burn-down list"))
                b_pairs = {(r.get("id"), r.get("rule")) for r in (ba_obj.get("allowed") or []) if isinstance(r, dict)}
                for aid, arule in allowed_ordered:
                    if (aid, arule) not in b_pairs:
                        scoped.append(Finding("S5", aid, f"allowlist entry {arule} is not in {base_ref}; the allowlist may only shrink"))
        except json.JSONDecodeError:
            pass

    scoped.extend(missing_findings)
    scoped.extend(resurrected_findings)
    ok_t = cmp_ok and not scoped
    return AuditReport(mode, ok_t, 0 if ok_t else 1, guards_count, tuple(scoped), allowlisted_count, (), emissions_by_guard, registrations_count, wired_paths_count, wiring_missing_count, registry_missing_count, retired_count, resurrected_count, inventory)


def _confined_target_path(root_dir: Path, rel: str) -> Path | None:
    if not rel or Path(rel).is_absolute():
        return None
    parts = Path(rel).parts
    if any(p == ".." for p in parts):
        return None
    cand = root_dir / rel
    if cand.is_symlink():
        return None
    try:
        resolved = cand.resolve(strict=True)
        resolved.relative_to(root_dir)
    except (OSError, ValueError):
        return None
    if resolved == root_dir or not resolved.is_file():
        return None
    return resolved


def tag_legacy_sites(root: Path, *, registry_path: Path | None = None, dry_run: bool = False) -> dict[str, int]:
    root_dir = Path(root).resolve()
    reg_file = Path(registry_path) if registry_path is not None else root_dir / "docs/guards/registry.json"
    registry_obj = json.loads(reg_file.read_text(encoding="utf-8"))
    cache = _RepoCache(root_dir)
    extra_f = [m["file"] for e in registry_obj.get("guards", []) if isinstance(e, dict) for m in (e.get("sites") or []) if isinstance(m, dict) and isinstance(m.get("file"), str)]
    runtime_rels = _runtime_files(cache, extra_f)

    existing_sem: dict[str, list[EmissionSite]] = {}
    for rel in runtime_rels:
        txt = cache.text(rel)
        if txt is not None:
            for s in _scan_semantic_file(rel, cache.lines(rel), txt):
                existing_sem.setdefault(s.guard_id, []).append(s)

    pending: dict[str, dict[int, list[str]]] = {}
    safe_by_file: dict[str, list[bool]] = {}
    guards_migrated = tags_inserted = 0
    for entry in registry_obj.get("guards", []):
        if not isinstance(entry, dict) or "sites" not in entry:
            continue
        gid, markers = entry.get("id"), entry.get("sites")
        if not isinstance(gid, str) or not gid or not isinstance(markers, list):
            continue
        if not markers:
            if existing_sem.get(gid):
                if not dry_run:
                    del entry["sites"]
                guards_migrated += 1
            continue
        module_files = _guard_module_files(entry)
        can_migrate, targets = True, []
        for m in markers:
            if not isinstance(m, dict) or not isinstance(m.get("file"), str) or not m["file"] or not isinstance(m.get("match"), str) or not m["match"]:
                can_migrate = False
                break
            hits = _resolve_legacy_marker(cache, m, module_files)
            if not hits:
                can_migrate = False
                break
            for h in hits:
                if _confined_target_path(root_dir, h.file) is None:
                    can_migrate = False
                    break
                flines = cache.lines(h.file)
                ins = h.line
                while ins > 1 and flines[ins - 2].rstrip().endswith("\\"):
                    ins -= 1
                if h.file not in safe_by_file:
                    safe_by_file[h.file] = _comment_safe_lines(flines, _file_kind(h.file, flines[0] if flines else ""))
                if not safe_by_file[h.file][ins - 1]:
                    can_migrate = False
                    break
                targets.append((h.file, ins))
            if not can_migrate:
                break
        if not can_migrate:
            continue
        for tfile, ins in targets:
            bucket = pending.setdefault(tfile, {}).setdefault(ins, [])
            if gid not in bucket:
                bucket.append(gid)
                tags_inserted += 1
        if not dry_run:
            del entry["sites"]
        guards_migrated += 1

    if not dry_run:
        resolved_writes: list[tuple[str, Path, dict[int, list[str]]]] = []
        for rel, lmap in sorted(pending.items()):
            target = _confined_target_path(root_dir, rel)
            if target is None:
                raise ValueError(f"refusing to write auto-tag outside root: {rel}")
            resolved_writes.append((rel, target, lmap))
        for rel, target, lmap in resolved_writes:
            orig = list(cache.lines(rel))
            prefix = "//" if _file_kind(rel, orig[0] if orig else "") == "js" else "#"
            for ln in sorted(lmap.keys(), reverse=True):
                ref = orig[ln - 1]
                indent = ref[: len(ref) - len(ref.lstrip(" \t"))]
                orig.insert(ln - 1, f"{indent}{prefix} fm-guard: {', '.join(lmap[ln])}")
            target.write_text("\n".join(orig), encoding="utf-8")
        reg_file.write_text(json.dumps(registry_obj, indent=2) + "\n", encoding="utf-8")
    return {"guards_migrated": guards_migrated, "tags_inserted": tags_inserted, "files_modified": len(pending)}


def _report_to_dict(report: AuditReport) -> dict[str, Any]:
    return {
        "mode": report.mode, "ok": report.ok, "exit_code": report.exit_code, "guards_count": report.guards_count,
        "findings": [{"rule": f.rule, "subject_id": f.subject_id, "message": f.message, "kind": f.kind} for f in report.findings],
        "allowlisted_count": report.allowlisted_count,
        "stale_entries": [{"rule": f.rule, "subject_id": f.subject_id, "message": f.message, "kind": f.kind} for f in report.stale_entries],
        "emissions_by_guard": {
            gid: [{"guard_id": s.guard_id, "file": s.file, "line": s.line, "source_kind": s.source_kind, "text": s.text} for s in sites]
            for gid, sites in sorted(report.emissions_by_guard.items())
        },
        "registrations_count": report.registrations_count, "wired_paths_count": report.wired_paths_count,
        "wiring_missing_count": report.wiring_missing_count, "registry_missing_count": report.registry_missing_count,
        "retired_count": report.retired_count, "resurrected_count": report.resurrected_count, "inventory": report.inventory,
    }


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="fm_guard_audit.py", description="Unified Firstmate guard validator.")
    parser.add_argument("--mode", default="enforce", help="report | enforce | new-or-touched (default: enforce)")
    parser.add_argument("--base", default="origin/main", help="Git base ref for new-or-touched mode")
    parser.add_argument("--root", default=None, help="Repository or fixture root directory")
    parser.add_argument("--registry", default=None, help="Override path to registry.json")
    parser.add_argument("--allowlist", default=None, help="Override path to lint-allowlist.json")
    parser.add_argument("--retired", default=None, help="Override path to retired.json")
    parser.add_argument("--registrations", action="append", default=[], help="Extra registration relative path (repeatable)")
    parser.add_argument("--counts", action="store_true", help="Validate audited population balance")
    parser.add_argument("--json", action="store_true", help="Emit deterministic AuditReport JSON")
    parser.add_argument("--auto-tag-sites", action="store_true", help="Insert inline semantic tags at legacy sites")
    parser.add_argument("--dry-run", action="store_true", help="Preview --auto-tag-sites without modifying files")
    try:
        args = parser.parse_args(list(argv) if argv is not None else None)
    except SystemExit as exc:
        return 0 if exc.code == 0 else 2

    if args.dry_run and not args.auto_tag_sites:
        print("error: --dry-run requires --auto-tag-sites", file=sys.stderr)
        return 2
    if args.mode not in ("report", "enforce", "new-or-touched"):
        print(f"error: unknown mode '{args.mode}'", file=sys.stderr)
        return 2
    root_path = Path(args.root) if args.root is not None else Path(__file__).resolve().parent.parent
    if not root_path.is_dir():
        print(f"error: root is not a directory: {root_path}", file=sys.stderr)
        return 2

    reg_ov = Path(args.registry) if args.registry is not None else None
    allow_ov = Path(args.allowlist) if args.allowlist is not None else None
    ret_ov = Path(args.retired) if args.retired is not None else None

    if args.auto_tag_sites:
        res = tag_legacy_sites(root_path, registry_path=reg_ov, dry_run=args.dry_run)
        print(json.dumps(res) if args.json else f"AUTO_TAG_SUMMARY guards_migrated={res['guards_migrated']} tags_inserted={res['tags_inserted']} files_modified={res['files_modified']}")
        return 0

    report = audit_guards(root_path, mode=args.mode, base_ref=args.base, counts=args.counts, registry_path=reg_ov, allowlist_path=allow_ov, retired_path=ret_ov, extra_registrations=args.registrations)
    if report.exit_code == 2:
        print(f"error: {report.findings[0].message if report.findings else 'invalid usage'}", file=sys.stderr)
        return 2
    if report.guards_count == 0 and report.findings and report.findings[0].subject_id == "inventory" and report.findings[0].message.startswith(("registry not found:", "registry is not valid JSON")):
        print(json.dumps(_report_to_dict(report)) if args.json else f"error: {report.findings[0].message}", file=sys.stderr if not args.json else sys.stdout)
        return 1
    if args.mode == "new-or-touched":
        for f in report.findings:
            if f.subject_id == "guard-lint-touched-registry" and "comparison against" in f.message:
                print(f"error: {f.message}", file=sys.stderr)
    if args.json:
        print(json.dumps(_report_to_dict(report)))
        return report.exit_code

    reg_resolved = reg_ov if reg_ov is not None else root_path.resolve() / "docs/guards/registry.json"
    if reg_resolved.is_file():
        try:
            for g in json.loads(reg_resolved.read_text(encoding="utf-8")).get("guards", []):
                if isinstance(g, dict) and isinstance(g.get("exemptions"), list) and g["exemptions"]:
                    print(f"INFO {g.get('id', '')}: exemptions={len(g['exemptions'])}")
        except (OSError, json.JSONDecodeError):
            pass
    if report.inventory is not None:
        inv = report.inventory
        print(f"INFO inventory: active={inv['active']} retired={inv['retired']} beyond_audit={inv['beyond_audit_retired']} excluded={inv['excluded']} audited={inv['audited']} beyond_audit_active={inv['beyond_audit_active']}")

    shown_v = 0
    for f in report.findings:
        if f.kind == "violation":
            shown_v += 1
            print(f"VIOLATION {f.rule} {f.subject_id}: {f.message}")
        elif f.kind == "missing":
            print(f"MISSING {f.subject_id} {f.message}")
        elif f.kind == "resurrected":
            print(f"RESURRECTED {f.subject_id} {f.message}")
    for s in report.stale_entries:
        print(f"STALE {s.rule} {s.subject_id}: {s.message}")
    print(
        f"AUDIT_SUMMARY mode={report.mode} guards={report.guards_count} violations={shown_v + report.allowlisted_count} "
        f"allowlisted={report.allowlisted_count} stale={len(report.stale_entries)} shown={shown_v} "
        f"missing={report.wiring_missing_count + report.registry_missing_count} resurrected={report.resurrected_count}"
    )
    return report.exit_code


if __name__ == "__main__":
    sys.exit(main())
