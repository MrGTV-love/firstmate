#!/usr/bin/env python3
"""Unified in-process Firstmate guard registry, emission, wiring, and retirement auditor.

Validates docs/guards/registry.json, docs/guards/lint-allowlist.json,
docs/guards/retired.json, runtime guard emission sites, and harness hook
registrations in a single in-memory pass.
"""
from __future__ import annotations

import argparse
import ast
from bisect import bisect_right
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
SourceKind = Literal["semantic", "legacy_site", "telemetry"]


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

_REFUSED_BRACKET_RE = re.compile(r"REFUSED \[([a-z0-9][a-z0-9-]*)\]:")
_REFUSED_KV_RE = re.compile(r"REFUSED: guard=([a-z0-9][a-z0-9-]*)(?![A-Za-z0-9_%${-])")
_SH_PREFIX_WORDS = frozenset({"then", "do", "else", "elif", "if", "while", "until", "!", "{", "exec", "command", "env", "time"})
_SH_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?\+?=")
_SH_REFUSE_COMMANDS = frozenset({"fm_refuse", "fm_refuse_format"})
_HEREDOC_INTERPRETER_RE = re.compile(r"^(?:(python)[0-9.]*|(node|bun|deno)|(bash|sh|zsh))\Z")
_TELEMETRY_TEXT_RE = re.compile(r"fm-guard-event\.sh|\bfm_guard_event\b|\bguardEvent\s*\(|\bGUARD_EVENT_WRITER\b")
_JS_REFUSE_CALL_RE = re.compile(r"(?:(\bfunction)\s+)?\b(?:fmRefuse|fm_refuse|fmRefuseFormat|fm_refuse_format)(?:\s*<[^>()]*>)?\s*\(\s*(['\"`])([a-z0-9][a-z0-9-]*)\2")
_JS_EVENT_CALL_RE = re.compile(r"(?:(\bfunction)\s+)?\b(?:fm_guard_event|guardEvent)\s*\(\s*(['\"`])([a-z0-9][a-z0-9-]*)\2")
_JS_WRITER_ARR_RE = re.compile(r"\[(?:[^\]]*?(?:fm-guard-event\.sh|GUARD_EVENT_WRITER))\s*,\s*(['\"`])([a-z0-9][a-z0-9-]*)\1")
_JS_EXEC_NAMES = ("execFile", "execFileSync", "spawn", "spawnSync", "exec", "execSync")
_JS_PROMISIFY_RE = re.compile(r"\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*promisify\(\s*(?:execFile|exec|spawn)\s*\)")
_JS_WRITER_BINDING_RE = re.compile(r"\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=(?:(?!\b(?:const|let|var)\b)[^;]){0,400}?fm-guard-event\.sh")
_JS_REGEX_PREV_KEYWORDS = frozenset({"return", "case", "throw", "typeof", "void", "delete", "in", "of", "instanceof", "new", "yield", "await", "else", "do"})
_JS_REGEX_PREV_PUNCT = frozenset({"", "(", "ctrl)", ",", "=", ":", "[", "!", "&", "|", "?", "{", "}", ";", "~", "^", "+", "-", "*", "%", "<", ">"})
_HASH_TAG_RE = re.compile(r"^fm-guard:\s*([a-z0-9][a-z0-9-]*(?:\s*,\s*[a-z0-9][a-z0-9-]*)*)")
_SH_HELP_FN_NAMES = frozenset({"usage", "show_usage", "print_usage", "show_help", "print_help", "help_text"})
_SH_HELP_PATTERNS = frozenset({"-h", "--help", "help", "-?"})
_SH_HELP_FAST_TOKENS = tuple(_SH_HELP_FN_NAMES | _SH_HELP_PATTERNS)
_SH_CMD_POS_KEYWORDS = frozenset({"then", "do", "else", "elif", "if", "while", "until", "!", "{", "}", "fi", "done", "esac", "time", "coproc"})
_SH_REDIR_OPS = frozenset({">>", ">&", "<&", "<>", ">|", "<", ">", "<<<", "&>", "&>>"})
_SH_STRUCT_OUTER_RE = re.compile(r"""[\\"'`$#<()]""")
_SH_DQUOTE_SPEC_RE = re.compile(r'[\\"$`]')
_SH_SQUOTE_DOLLAR_RE = re.compile(r"[\\']")
_SH_PARAM_SPEC_RE = re.compile(r"""[\\'"$}`]""")
_SH_ARITH_SPEC_RE = re.compile(r"[()]")
_SH_BACKTICK_SPEC_RE = re.compile(r"[\\`]")
_SH_PLAIN_WORD_RE = re.compile(r"""[^ \t\r\\$'"`#<>;&|()]+""")
_JS_USAGE_FN_RE = re.compile(
    r"(?<![\w$])(?:export\s+(?:default\s+)?)?(?:async\s+)?function\s+(?:usage|showUsage|printUsage|showHelp|printHelp|helpText)\b"
)
_JS_USAGE_VAR_RE = re.compile(
    r"(?<![\w$])(?:export\s+)?(?:const|let|var)\s+(?:usage|showUsage|printUsage|showHelp|printHelp|helpText)\b"
)
_JS_TYPE_OBJ_PREV = frozenset({":", "|", "&", "=>", ",", "?", "keyof", "extends", "readonly", "is"})
_JS_EXPR_CONT_PREV = frozenset("=>+-*%&|^!~?:.<")
_JS_EXPR_CONT_NEXT = frozenset("=>+-*%&|^?:.<([`")
_PY_HELP_FN_NAMES = frozenset({"usage", "show_usage", "print_usage", "show_help", "print_help", "help_text"})
_HELP_FLAG_STRINGS = frozenset({"-h", "--help", "--print-help-text", "help"})
_PY_HELP_FAST_TOKENS = tuple(_PY_HELP_FN_NAMES | _HELP_FLAG_STRINGS)
_TEL_FAST_TOKENS = ("fm-guard-event.sh", "fm_guard_event", "guardEvent", "GUARD_EVENT_WRITER", "GUARDS")


def _empty_report(mode: Mode, exit_code: int, message: str) -> AuditReport:
    return AuditReport(mode, False, exit_code, 0, (Finding("R1", "inventory", message),), 0, (), {}, 0, 0, 0, 0, 0, 0, None)


def _git(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    return subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, errors="replace", check=False, env=env)


def _rel_under_root(root: Path, target: Path) -> str | None:
    try:
        return target.resolve().relative_to(root.resolve()).as_posix()
    except (OSError, ValueError):
        return None


def _is_existing_repo_file(root_dir: Path, rel: str) -> bool:
    if not rel or any(ord(ch) < 32 or ord(ch) == 127 for ch in rel):
        return False
    candidate = root_dir / rel
    return _rel_under_root(root_dir, candidate) is not None and candidate.is_file()


class _RepoCache:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.is_git_root = False
        self.tracked_files, self.all_files = self._discover_files()
        self.all_files_set: set[str] = set(self.all_files)
        self._texts: dict[str, str | None] = {}
        self._lines: dict[str, list[str]] = {}
        self._py_ast: dict[str, ast.Module | None] = {}
        self._js_lex: dict[str, tuple[str, list[tuple[str, int, int]], list[bool], bytearray]] = {}
        self._help_info: dict[str, tuple[frozenset[int], dict[int, list[tuple[int, int]]]]] = {}
        self._exec_lines: dict[str, list[str]] = {}
        self._telemetry_lines: dict[str, frozenset[int]] = {}
        self._sh_structure: dict[str, tuple[list[bool], list[tuple[int, int, str]], list[bool]]] = {}

    def _discover_files(self) -> tuple[list[str], list[str]]:
        try:
            top = _git(self.root, "rev-parse", "--show-toplevel")
            if top.returncode == 0 and os.path.realpath(top.stdout.strip()) == os.path.realpath(self.root):
                tracked_p = _git(self.root, "ls-files", "-z", "--cached")
                listed_p = _git(self.root, "ls-files", "-z", "--cached", "--others", "--exclude-standard")
                if tracked_p.returncode == 0 and listed_p.returncode == 0:
                    self.is_git_root = True
                    tracked = sorted({rel for rel in tracked_p.stdout.split("\0") if rel and os.path.isfile(self.root / rel)})
                    all_f = sorted({rel for rel in listed_p.stdout.split("\0") if rel and os.path.isfile(self.root / rel)})
                    return tracked, all_f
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
        deduped = sorted(set(walked))
        return deduped, deduped

    def text(self, rel: str) -> str | None:
        if rel in self._texts:
            return self._texts[rel]
        if os.path.splitext(rel)[1].lower() in _BINARY_EXTS or _rel_under_root(self.root, self.root / rel) is None:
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

    def py_ast(self, rel: str) -> ast.Module | None:
        if rel not in self._py_ast:
            txt = self.text(rel)
            if txt is None:
                self._py_ast[rel] = None
            else:
                try:
                    self._py_ast[rel] = ast.parse(txt)
                except SyntaxError:
                    self._py_ast[rel] = None
        return self._py_ast[rel]

    def js_lex(self, rel: str) -> tuple[str, list[tuple[str, int, int]], list[bool], bytearray]:
        if rel not in self._js_lex:
            self._js_lex[rel] = _lex_js_source(self.text(rel) or "")
        return self._js_lex[rel]

    def sh_structure(self, rel: str) -> tuple[list[bool], list[tuple[int, int, str]], list[bool]]:
        if rel not in self._sh_structure:
            self._sh_structure[rel] = _sh_structure(self.lines(rel))
        return self._sh_structure[rel]

    def exec_lines(self, rel: str) -> list[str]:
        if rel not in self._exec_lines:
            self._exec_lines[rel] = _executable_lines(self, rel)
        return self._exec_lines[rel]

    def telemetry_lines(self, rel: str) -> frozenset[int]:
        if rel not in self._telemetry_lines:
            self._telemetry_lines[rel] = _compute_telemetry_lines(self, rel)
        return self._telemetry_lines[rel]

    def help_info(self, rel: str) -> tuple[frozenset[int], dict[int, list[tuple[int, int]]]]:
        if rel not in self._help_info:
            txt = self.text(rel)
            if txt is None:
                self._help_info[rel] = (frozenset(), {})
            else:
                lns = self.lines(rel)
                kind = _file_kind(rel, lns[0] if lns else "")
                if kind == "py":
                    if not any(t in txt for t in _PY_HELP_FAST_TOKENS):
                        self._help_info[rel] = (frozenset(), {})
                    else:
                        self._help_info[rel] = _compute_help_info(lns, kind, txt, py_tree=self.py_ast(rel))
                elif kind == "sh":
                    if not any(t in txt for t in _SH_HELP_FAST_TOKENS):
                        self._help_info[rel] = (frozenset(), {})
                    else:
                        self._help_info[rel] = _sh_help_info(lns)
                elif kind == "js":
                    if not (_JS_USAGE_FN_RE.search(txt) or _JS_USAGE_VAR_RE.search(txt)):
                        self._help_info[rel] = (frozenset(), {})
                    else:
                        self._help_info[rel] = _js_help_info(txt, self.js_lex(rel))
                else:
                    self._help_info[rel] = (frozenset(), {})
        return self._help_info[rel]

    def help_lines(self, rel: str) -> frozenset[int]:
        return self.help_info(rel)[0]


def _file_kind(rel: str, first_line: str = "") -> str:
    ext = os.path.splitext(rel)[1].lower()
    if ext in (".sh", ".bash"):
        return "sh"
    if ext in (".pl", ".jq"):
        return "pljq"
    if ext == ".py":
        return "py"
    if ext in (".ts", ".js", ".mjs"):
        return "js"
    if ext in (".yml", ".yaml", ".toml"):
        return "cfg"
    if ext == ".json":
        return "json"
    if not ext and first_line.startswith("#!"):
        if "python" in first_line:
            return "py"
        if any(k in first_line for k in ("node", "bun", "deno")):
            return "js"
        if any(k in first_line for k in ("sh", "bash", "zsh")):
            return "sh"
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
        if owner in cache.all_files_set or _is_existing_repo_file(cache.root, owner):
            selected.add(owner)
    return sorted(selected)


def _split_shell_code_and_comment(line: str) -> tuple[str, str | None]:
    quote: str | None = None
    idx, n = 0, len(line)
    while idx < n:
        ch = line[idx]
        if quote == "'":
            if ch == "'":
                quote = None
        elif quote == '"':
            if ch == "\\" and idx + 1 < n:
                idx += 2
                continue
            if ch == '"':
                quote = None
        else:
            if ch == "\\" and idx + 1 < n:
                idx += 2
                continue
            if ch in ("'", '"'):
                quote = ch
            elif ch == "#" and (idx == 0 or line[idx - 1] in " \t;&|()"):
                return line[:idx], line[idx + 1 :].strip()
        idx += 1
    return line, None


def _extract_hash_comment_tail(line: str) -> str | None:
    return _split_shell_code_and_comment(line)[1]


def _ends_with_unescaped_backslash(line: str) -> bool:
    stripped = line.rstrip("\r")
    if not stripped.endswith("\\"):
        return False
    count = 0
    idx = len(stripped) - 1
    while idx >= 0 and stripped[idx] == "\\":
        count += 1
        idx -= 1
    return count % 2 == 1


def _js_slash_starts_regex(last_tok: str) -> bool:
    return last_tok in _JS_REGEX_PREV_PUNCT or last_tok in _JS_REGEX_PREV_KEYWORDS


def _lex_js_source(source: str) -> tuple[str, list[tuple[str, int, int]], list[bool], bytearray]:
    if not source:
        return "", [], [True], bytearray()
    out: list[str] = []
    tags: list[tuple[str, int, int]] = []
    safe_lines: list[bool] = []
    quote: str | None = None
    in_regex_class = False
    in_block = False
    tpl_stack: list[int] = []
    paren_stack: list[bool] = []
    last_tok = ""
    lineno = 1
    line_start = 0
    at_line_start = True
    idx, n = 0, len(source)
    in_str = bytearray(n + 1)

    while idx < n:
        if at_line_start:
            safe_lines.append(quote is None and not in_block and not tpl_stack)
            line_start = idx
            at_line_start = False
        ch = source[idx]
        if not in_block and (quote is not None or (tpl_stack and tpl_stack[-1] == 0)):
            in_str[idx] = 1
            if ch == "\\":
                in_str[idx + 1] = 1
        if in_block:
            if source.startswith("*/", idx):
                out.append("  ")
                in_block = False
                idx += 2
            elif ch == "\n":
                out.append("\n")
                lineno += 1
                at_line_start = True
                idx += 1
            else:
                out.append(" ")
                idx += 1
            continue
        if quote == "/":
            if ch == "\n":
                quote = None
                in_regex_class = False
                out.append("\n")
                lineno += 1
                at_line_start = True
                idx += 1
            elif ch == "\\" and idx + 1 < n and source[idx + 1] != "\n":
                out.append(source[idx : idx + 2])
                idx += 2
            elif ch == "[":
                in_regex_class = True
                out.append(ch)
                idx += 1
            elif ch == "]" and in_regex_class:
                in_regex_class = False
                out.append(ch)
                idx += 1
            elif ch == "/" and not in_regex_class:
                quote = None
                out.append(ch)
                last_tok = "/"
                idx += 1
            else:
                out.append(ch)
                idx += 1
            continue
        if quote in ("'", '"'):
            if ch == "\n":
                quote = None
                out.append("\n")
                lineno += 1
                at_line_start = True
                idx += 1
            elif ch == "\\" and idx + 1 < n:
                out.append(ch)
                if source[idx + 1] == "\n":
                    out.append("\n")
                    lineno += 1
                    at_line_start = True
                else:
                    out.append(source[idx + 1])
                idx += 2
            elif ch == quote:
                quote = None
                out.append(ch)
                last_tok = "str"
                idx += 1
            else:
                out.append(ch)
                idx += 1
            continue
        if tpl_stack and tpl_stack[-1] == 0:
            if ch == "\n":
                out.append("\n")
                lineno += 1
                at_line_start = True
                idx += 1
            elif ch == "\\" and idx + 1 < n:
                out.append(ch)
                if source[idx + 1] == "\n":
                    out.append("\n")
                    lineno += 1
                    at_line_start = True
                else:
                    out.append(source[idx + 1])
                idx += 2
            elif source.startswith("${", idx):
                tpl_stack[-1] = 1
                out.append("${")
                last_tok = "{"
                idx += 2
            elif ch == "`":
                tpl_stack.pop()
                out.append("`")
                last_tok = "str"
                idx += 1
            else:
                out.append(ch)
                idx += 1
            continue

        if ch == "\n":
            out.append("\n")
            lineno += 1
            at_line_start = True
            idx += 1
        elif source.startswith("/*", idx):
            in_block = True
            out.append("  ")
            idx += 2
        elif source.startswith("//", idx):
            nl = source.find("\n", idx + 2)
            end = n if nl < 0 else nl
            body = source[idx + 2 : end].strip()
            m = _HASH_TAG_RE.match(body)
            if m:
                for part in m.group(1).split(","):
                    gid = part.strip()
                    if _SEMANTIC_ID_RE.match(gid):
                        tags.append((gid, lineno, idx - line_start))
            out.append(" " * (end - idx))
            idx = end
        elif ch in ("'", '"'):
            quote = ch
            out.append(ch)
            idx += 1
        elif ch == "`":
            tpl_stack.append(0)
            out.append("`")
            idx += 1
        elif ch == "{" and tpl_stack:
            tpl_stack[-1] += 1
            out.append(ch)
            last_tok = "{"
            idx += 1
        elif ch == "}" and tpl_stack:
            tpl_stack[-1] -= 1
            out.append(ch)
            last_tok = "str" if tpl_stack[-1] == 0 else "}"
            idx += 1
        elif ch == "/" and _js_slash_starts_regex(last_tok):
            quote = "/"
            in_regex_class = False
            out.append(ch)
            idx += 1
        elif ch.isalpha() or ch in ("_", "$"):
            end_id = idx + 1
            while end_id < n and (source[end_id].isalnum() or source[end_id] in ("_", "$")):
                end_id += 1
            ident = source[idx:end_id]
            out.append(ident)
            last_tok = ident
            idx = end_id
        elif ch.isdigit():
            end_num = idx + 1
            while end_num < n and (source[end_num].isalnum() or source[end_num] in ("_", ".")):
                end_num += 1
            out.append(source[idx:end_num])
            last_tok = "num"
            idx = end_num
        elif ch == "(":
            paren_stack.append(last_tok in ("if", "while", "for", "with"))
            out.append(ch)
            last_tok = "("
            idx += 1
        elif ch == ")":
            is_ctrl = paren_stack.pop() if paren_stack else False
            out.append(ch)
            last_tok = "ctrl)" if is_ctrl else ")"
            idx += 1
        else:
            if ch not in " \t\r\f\v":
                last_tok = ch
            out.append(ch)
            idx += 1

    if at_line_start:
        safe_lines.append(quote is None and not in_block and not tpl_stack)
    return "".join(out), tags, safe_lines, in_str


def _is_py_help_flag_test(test: ast.AST) -> bool:
    strs: list[str] = []
    for sub in ast.walk(test):
        if isinstance(sub, ast.Call):
            fn = sub.func.id if isinstance(sub.func, ast.Name) else None
            if fn not in ("len", "getattr"):
                return False
        elif isinstance(sub, ast.Constant) and isinstance(sub.value, str):
            strs.append(sub.value)
    return bool(strs) and all(s in _HELP_FLAG_STRINGS for s in strs)


def _col_in_spans(col: int, spans: Sequence[tuple[int, int]]) -> bool:
    return any(s <= col < e for s, e in spans)


def _mask_help_line(
    line: str,
    lineno: int,
    help_lines: frozenset[int],
    help_spans: dict[int, list[tuple[int, int]]],
    *,
    keep_len: bool = False,
) -> str:
    if lineno in help_lines:
        return " " * len(line) if keep_len else ""
    spans = help_spans.get(lineno)
    if not spans:
        return line
    chars = list(line)
    n = len(chars)
    for start, end in spans:
        lo = max(0, min(start, n))
        hi = max(lo, min(end, n))
        for pos in range(lo, hi):
            chars[pos] = " "
    return "".join(chars)


def _mask_js_help(
    code_src: str,
    help_lines: frozenset[int],
    help_spans: dict[int, list[tuple[int, int]]],
) -> str:
    if not help_lines and not help_spans:
        return code_src
    lns = code_src.split("\n")
    return "\n".join(_mask_help_line(ln, idx, help_lines, help_spans, keep_len=True) for idx, ln in enumerate(lns, 1))


def _sh_help_info(lines: list[str]) -> tuple[frozenset[int], dict[int, list[tuple[int, int]]]]:
    ctx: list[str] = []
    sub_cmd_pos: list[bool] = []
    pending: list[tuple[str, bool, bool, dict[str, Any] | None]] = []
    body: tuple[str, bool, bool, dict[str, Any] | None] | None = None
    joined = False

    cmd_pos = True
    cmd_prefix: str | None = None
    brace_depth = 0
    paren_depth = 0
    in_dbracket = False
    expect_redir_target = False
    fn_stage: tuple[str, str | None, list[tuple[int, int, int]]] | None = None
    case_stack: list[dict[str, Any]] = []
    help_blocks: list[dict[str, Any]] = []
    all_blocks: list[dict[str, Any]] = []
    last_closed_fn_block: tuple[int, dict[str, Any]] | None = None
    non_help_lines: set[int] = set()

    def open_help_block(kind: str, depth: int, init_spans: list[tuple[int, int, int]]) -> dict[str, Any]:
        blk: dict[str, Any] = {"kind": kind, "depth": depth, "spans": list(init_spans), "full_lines": set(), "closed": False}
        help_blocks.append(blk)
        all_blocks.append(blk)
        return blk

    def close_help_block(expected_kind: str, expected_depth: int) -> dict[str, Any] | None:
        while help_blocks:
            top_blk = help_blocks[-1]
            if top_blk["kind"] == expected_kind and top_blk["depth"] == expected_depth:
                help_blocks.pop()
                top_blk["closed"] = True
                return top_blk
            if expected_kind == "case_arm" and top_blk["kind"] in ("fn_brace", "fn_paren"):
                help_blocks.pop()
                continue
            break
        return None

    def record_token_span(ln: int, s: int, e: int, benign_outside: bool = False) -> None:
        if help_blocks:
            help_blocks[-1]["spans"].append((ln, s, e))
        elif not benign_outside:
            non_help_lines.add(ln)

    def process_token(ttype: str, text: str, lineno: int, start: int, end: int, is_bare: bool, is_dynamic: bool) -> None:
        nonlocal cmd_pos, cmd_prefix, brace_depth, paren_depth, in_dbracket, expect_redir_target, fn_stage, last_closed_fn_block

        if expect_redir_target:
            expect_redir_target = False
            if ttype == "WORD":
                if help_blocks:
                    help_blocks[-1]["spans"].append((lineno, start, end))
                elif last_closed_fn_block is not None and last_closed_fn_block[0] == lineno:
                    last_closed_fn_block[1]["spans"].append((lineno, start, end))
                else:
                    non_help_lines.add(lineno)
                return

        if ttype == "REDIR":
            expect_redir_target = True
            if help_blocks:
                help_blocks[-1]["spans"].append((lineno, start, end))
            elif last_closed_fn_block is not None and last_closed_fn_block[0] == lineno:
                last_closed_fn_block[1]["spans"].append((lineno, start, end))
            else:
                non_help_lines.add(lineno)
            return

        last_closed_fn_block = None

        if in_dbracket:
            if ttype != "NEWLINE":
                record_token_span(lineno, start, end)
            if ttype == "WORD" and is_bare and text == "]]":
                in_dbracket = False
                cmd_pos = False
            return

        if case_stack and case_stack[-1]["stage"] in ("word", "in", "pattern"):
            frame = case_stack[-1]
            if ttype == "NEWLINE":
                return
            if frame["stage"] == "word":
                record_token_span(lineno, start, end)
                if ttype == "WORD":
                    frame["stage"] = "in"
                else:
                    case_stack.pop()
                return
            if frame["stage"] == "in":
                record_token_span(lineno, start, end)
                if ttype == "WORD" and is_bare and text == "in":
                    frame["stage"] = "pattern"
                    frame["pat_words"] = []
                    frame["pat_spans"] = []
                    frame["pat_dynamic"] = False
                    cmd_pos = False
                else:
                    case_stack.pop()
                return
            if ttype == "WORD" and is_bare and text == "esac" and not frame["pat_words"] and not frame["pat_spans"]:
                record_token_span(lineno, start, end)
                case_stack.pop()
                cmd_pos = True
                return
            if ttype == "OP" and text == "(" and not frame["pat_words"]:
                frame["pat_spans"].append((lineno, start, end))
                return
            if ttype == "OP" and text == "|":
                frame["pat_spans"].append((lineno, start, end))
                return
            if ttype == "OP" and text == ")":
                frame["pat_spans"].append((lineno, start, end))
                is_help_arm = bool(frame["pat_words"]) and not frame["pat_dynamic"] and all(w in _SH_HELP_PATTERNS for w in frame["pat_words"])
                frame["stage"] = "body"
                frame["in_help_arm"] = is_help_arm
                if is_help_arm:
                    open_help_block("case_arm", len(case_stack), frame["pat_spans"])
                elif help_blocks:
                    help_blocks[-1]["spans"].extend(frame["pat_spans"])
                else:
                    for pln, _, _ in frame["pat_spans"]:
                        non_help_lines.add(pln)
                frame["pat_spans"] = []
                cmd_pos = True
                return
            if ttype == "WORD":
                frame["pat_words"].append(text)
                if is_dynamic:
                    frame["pat_dynamic"] = True
                frame["pat_spans"].append((lineno, start, end))
                return
            if help_blocks:
                help_blocks[-1]["spans"].extend(frame["pat_spans"])
            else:
                for pln, _, _ in frame["pat_spans"]:
                    non_help_lines.add(pln)
            case_stack.pop()

        if case_stack and case_stack[-1]["stage"] == "body":
            frame = case_stack[-1]
            if ttype == "OP" and text in (";;", ";&", ";;&"):
                if frame["in_help_arm"]:
                    if help_blocks:
                        help_blocks[-1]["spans"].append((lineno, start, end))
                    close_help_block("case_arm", len(case_stack))
                    frame["in_help_arm"] = False
                else:
                    record_token_span(lineno, start, end)
                frame["stage"] = "pattern"
                frame["pat_words"] = []
                frame["pat_spans"] = []
                frame["pat_dynamic"] = False
                fn_stage = None
                cmd_pos = False
                return
            if ttype == "WORD" and is_bare and text == "esac" and cmd_pos:
                if frame["in_help_arm"]:
                    close_help_block("case_arm", len(case_stack))
                    frame["in_help_arm"] = False
                case_stack.pop()
                record_token_span(lineno, start, end)
                fn_stage = None
                cmd_pos = True
                return

        if ttype == "NEWLINE":
            if fn_stage is not None and fn_stage[0] not in ("body", "after_kw_name"):
                if help_blocks:
                    help_blocks[-1]["spans"].extend(fn_stage[2])
                else:
                    for fln, _, _ in fn_stage[2]:
                        non_help_lines.add(fln)
                fn_stage = None
            cmd_pos = True
            cmd_prefix = None
            return

        if fn_stage is not None:
            st, fname, fspans = fn_stage
            if st == "kw" and ttype == "WORD" and is_bare:
                fn_stage = ("after_kw_name", text, fspans + [(lineno, start, end)])
                cmd_pos = False
                return
            if st in ("name", "after_kw_name") and ttype == "OP" and text == "(":
                fn_stage = ("lparen", fname, fspans + [(lineno, start, end)])
                cmd_pos = True
                return
            if st == "lparen" and ttype == "OP" and text == ")":
                fn_stage = ("body", fname, fspans + [(lineno, start, end)])
                cmd_pos = True
                return
            if st in ("body", "after_kw_name") and ttype == "WORD" and is_bare and text == "{":
                brace_depth += 1
                hdr = fspans + [(lineno, start, end)]
                if fname in _SH_HELP_FN_NAMES:
                    open_help_block("fn_brace", brace_depth, hdr)
                elif help_blocks:
                    help_blocks[-1]["spans"].extend(hdr)
                else:
                    for fln, _, _ in hdr:
                        non_help_lines.add(fln)
                fn_stage = None
                cmd_pos = True
                return
            if st in ("body", "after_kw_name") and ttype == "OP" and text == "(":
                paren_depth += 1
                hdr = fspans + [(lineno, start, end)]
                if fname in _SH_HELP_FN_NAMES:
                    open_help_block("fn_paren", paren_depth, hdr)
                elif help_blocks:
                    help_blocks[-1]["spans"].extend(hdr)
                else:
                    for fln, _, _ in hdr:
                        non_help_lines.add(fln)
                fn_stage = None
                cmd_pos = True
                return
            if help_blocks:
                help_blocks[-1]["spans"].extend(fspans)
            else:
                for fln, _, _ in fspans:
                    non_help_lines.add(fln)
            fn_stage = None

        if cmd_prefix == "coproc_body":
            cmd_prefix = None
            if ttype == "WORD" and is_bare and text == "{":
                brace_depth += 1
                record_token_span(lineno, start, end)
                cmd_pos = True
                return

        if ttype == "WORD" and is_bare and cmd_pos:
            if cmd_prefix == "time" and text == "-p":
                cmd_prefix = None
                record_token_span(lineno, start, end)
                cmd_pos = True
                return
            prev_prefix = cmd_prefix
            cmd_prefix = None
            if text == "time":
                cmd_prefix = "time"
                record_token_span(lineno, start, end)
                cmd_pos = True
                return
            if text == "coproc":
                cmd_prefix = "coproc"
                record_token_span(lineno, start, end)
                cmd_pos = True
                return
            if prev_prefix == "coproc" and text not in ("{", "}", "[[", "case", "function") and re.match(r"^[A-Za-z_][A-Za-z0-9_]*\Z", text):
                cmd_prefix = "coproc_body"
                record_token_span(lineno, start, end)
                cmd_pos = False
                return
            if text == "function":
                fn_stage = ("kw", None, [(lineno, start, end)])
                cmd_pos = False
                return
            if text in _SH_HELP_FN_NAMES:
                fn_stage = ("name", text, [(lineno, start, end)])
                cmd_pos = False
                return
            if text == "[[":
                in_dbracket = True
                record_token_span(lineno, start, end)
                return
            if text == "case":
                case_stack.append({"stage": "word", "pat_words": [], "pat_spans": [], "pat_dynamic": False, "in_help_arm": False})
                record_token_span(lineno, start, end)
                cmd_pos = False
                return
            if text == "{":
                brace_depth += 1
                record_token_span(lineno, start, end)
                cmd_pos = True
                return
            if text == "}":
                if help_blocks and help_blocks[-1]["kind"] == "fn_brace" and help_blocks[-1]["depth"] == brace_depth:
                    help_blocks[-1]["spans"].append((lineno, start, end))
                    closed = close_help_block("fn_brace", brace_depth)
                    if closed is not None:
                        last_closed_fn_block = (lineno, closed)
                else:
                    record_token_span(lineno, start, end)
                brace_depth = max(0, brace_depth - 1)
                cmd_pos = True
                return
            if text in _SH_CMD_POS_KEYWORDS:
                record_token_span(lineno, start, end)
                cmd_pos = True
                return

        if ttype == "OP":
            cmd_prefix = None
            if text == "(":
                paren_depth += 1
                record_token_span(lineno, start, end)
                cmd_pos = True
                return
            if text == ")":
                if help_blocks and help_blocks[-1]["kind"] == "fn_paren" and help_blocks[-1]["depth"] == paren_depth:
                    help_blocks[-1]["spans"].append((lineno, start, end))
                    closed = close_help_block("fn_paren", paren_depth)
                    if closed is not None:
                        last_closed_fn_block = (lineno, closed)
                else:
                    record_token_span(lineno, start, end)
                paren_depth = max(0, paren_depth - 1)
                cmd_pos = True
                return
            record_token_span(lineno, start, end, benign_outside=(text in (";", "&")))
            cmd_pos = True
            return

        cmd_prefix = None
        record_token_span(lineno, start, end)
        cmd_pos = False

    word_active = False
    word_bare = True
    word_dynamic = False
    word_chars: list[str] = []

    for lineno, raw in enumerate(lines, 1):
        if body is not None:
            if body[3] is not None:
                body[3]["full_lines"].add(lineno)
            else:
                non_help_lines.add(lineno)
            if not joined and (raw.lstrip("\t") if body[1] else raw) == body[0]:
                body = pending.pop(0) if pending else None
                joined = False
            else:
                joined = not body[2] and _ends_with_unescaped_backslash(raw)
            continue

        n = len(raw)
        if not raw.strip() and not ctx:
            if help_blocks:
                help_blocks[-1]["full_lines"].add(lineno)
            continue

        word_start = 0
        line_cont = False
        sub_line_cont = False
        idx = 0

        def flush_word(end_idx: int) -> None:
            nonlocal word_active, word_bare, word_dynamic, word_chars
            if word_active:
                process_token("WORD", "".join(word_chars), lineno, word_start, end_idx, word_bare, word_dynamic)
                word_active = False
                word_bare = True
                word_dynamic = False
                word_chars = []

        while idx < n:
            if ctx:
                top = ctx[-1]
                ch = raw[idx]
                if top == "'":
                    end_q = raw.find("'", idx)
                    if end_q < 0:
                        if len(ctx) == 1:
                            word_chars.append(raw[idx:])
                        idx = n
                        break
                    if len(ctx) == 1:
                        word_chars.append(raw[idx:end_q])
                    ctx.pop()
                    idx = end_q + 1
                    continue
                if top == "$'":
                    m_sp = _SH_SQUOTE_DOLLAR_RE.search(raw, idx)
                    if m_sp is None:
                        if len(ctx) == 1:
                            word_chars.append(raw[idx:])
                        idx = n
                        break
                    hit = m_sp.start()
                    if hit > idx:
                        if len(ctx) == 1:
                            word_chars.append(raw[idx:hit])
                        idx = hit
                        ch = raw[idx]
                    if ch == "\\":
                        if idx + 1 < n and len(ctx) == 1:
                            word_chars.append(raw[idx + 1])
                        idx += 2
                        continue
                    ctx.pop()
                    idx += 1
                    continue
                if top == '"':
                    m_sp = _SH_DQUOTE_SPEC_RE.search(raw, idx)
                    if m_sp is None:
                        if len(ctx) == 1:
                            word_chars.append(raw[idx:])
                        idx = n
                        break
                    hit = m_sp.start()
                    if hit > idx:
                        if len(ctx) == 1:
                            word_chars.append(raw[idx:hit])
                        idx = hit
                        ch = raw[idx]
                    if ch == "\\":
                        if idx + 1 < n:
                            if len(ctx) == 1:
                                word_chars.append(raw[idx + 1] if raw[idx + 1] in '"\\$`' else raw[idx : idx + 2])
                            idx += 2
                        else:
                            idx += 1
                        continue
                    if ch == '"':
                        ctx.pop()
                        idx += 1
                    elif ch == "$":
                        word_dynamic = True
                        if raw.startswith("$((", idx):
                            ctx.append("((")
                            idx += 3
                        elif raw.startswith("$(", idx):
                            ctx.append("$(")
                            sub_cmd_pos.append(True)
                            idx += 2
                        elif raw.startswith("${", idx):
                            ctx.append("${")
                            idx += 2
                        else:
                            if len(ctx) == 1:
                                word_chars.append(ch)
                            idx += 1
                    else:
                        word_dynamic = True
                        ctx.append("`")
                        idx += 1
                    continue
                if top == "${":
                    m_sp = _SH_PARAM_SPEC_RE.search(raw, idx)
                    if m_sp is None:
                        idx = n
                        break
                    idx = m_sp.start()
                    ch = raw[idx]
                    if ch == "\\":
                        idx += 2
                    elif ch == "$":
                        if raw.startswith("${", idx):
                            ctx.append("${")
                            idx += 2
                        elif raw.startswith("$((", idx):
                            ctx.append("((")
                            idx += 3
                        elif raw.startswith("$(", idx):
                            ctx.append("$(")
                            sub_cmd_pos.append(True)
                            idx += 2
                        elif raw.startswith("$'", idx):
                            ctx.append("$'")
                            idx += 2
                        else:
                            idx += 1
                    elif ch == "`":
                        ctx.append("`")
                        idx += 1
                    elif ch == '"':
                        ctx.append('"')
                        idx += 1
                    elif ch == "'" and not (len(ctx) >= 2 and ctx[-2] == '"'):
                        ctx.append("'")
                        idx += 1
                    elif ch == "}":
                        ctx.pop()
                        idx += 1
                    else:
                        idx += 1
                    continue
                if top == "arith_p":
                    m_sp = _SH_ARITH_SPEC_RE.search(raw, idx)
                    if m_sp is None:
                        idx = n
                        break
                    idx = m_sp.start()
                    if raw[idx] == "(":
                        ctx.append("arith_p")
                    else:
                        ctx.pop()
                    idx += 1
                    continue
                if top == "((":
                    m_sp = _SH_ARITH_SPEC_RE.search(raw, idx)
                    if m_sp is None:
                        idx = n
                        break
                    idx = m_sp.start()
                    if raw[idx] == ")" and raw.startswith("))", idx):
                        ctx.pop()
                        idx += 2
                    elif raw[idx] == "(":
                        ctx.append("arith_p")
                        idx += 1
                    else:
                        idx += 1
                    continue
                if top == "`":
                    m_sp = _SH_BACKTICK_SPEC_RE.search(raw, idx)
                    if m_sp is None:
                        idx = n
                        break
                    idx = m_sp.start()
                    if raw[idx] == "\\":
                        idx += 2
                    else:
                        ctx.pop()
                        idx += 1
                    continue
                # top in ("$(", "$(case_word", "$(case_in", "$(case_pat", "$(case_body")
                if ch == "\\":
                    if idx == n - 1 or raw[idx:] == "\\\r":
                        sub_line_cont = True
                        break
                    if top == "$(case_word":
                        ctx[-1] = "$(case_in"
                    idx += 2
                    continue
                if ch == "$":
                    if top == "$(case_word":
                        ctx[-1] = "$(case_in"
                    if raw.startswith("$((", idx):
                        ctx.append("((")
                        idx += 3
                        continue
                    if raw.startswith("$(", idx):
                        ctx.append("$(")
                        sub_cmd_pos.append(True)
                        idx += 2
                        continue
                    if raw.startswith("${", idx):
                        ctx.append("${")
                        idx += 2
                        continue
                    if raw.startswith("$'", idx):
                        ctx.append("$'")
                        idx += 2
                        continue
                    if sub_cmd_pos:
                        sub_cmd_pos[-1] = False
                    idx += 1
                    continue
                if ch in ("'", '"', "`"):
                    if top == "$(case_word":
                        ctx[-1] = "$(case_in"
                    ctx.append(ch)
                    idx += 1
                    continue
                if ch == "#" and (idx == 0 or raw[idx - 1] in " \t;&|()"):
                    break
                if ch == "<":
                    if raw.startswith("<<<", idx):
                        idx += 3
                        continue
                    if raw.startswith("<<", idx):
                        parsed = _parse_sh_heredoc_delim(raw, idx)
                        if parsed is None:
                            return frozenset(), {}
                        delim, strip_tabs, end_hd, hq = parsed
                        pending.append((delim, strip_tabs, hq, help_blocks[-1] if help_blocks else None))
                        idx = end_hd
                        continue
                if top == "$(case_body" and ch == ";" and raw.startswith((";;&", ";;", ";&"), idx):
                    ctx[-1] = "$(case_pat"
                    idx += 3 if raw.startswith(";;&", idx) else 2
                    continue
                if ch == "(":
                    if top == "$(case_pat":
                        idx += 1
                        continue
                    ctx.append("$(")
                    sub_cmd_pos.append(True)
                    idx += 1
                    continue
                if ch == ")":
                    if top == "$(case_pat":
                        ctx[-1] = "$(case_body"
                        if sub_cmd_pos:
                            sub_cmd_pos[-1] = True
                    elif top in ("$(case_word", "$(case_in"):
                        ctx.pop()
                        if ctx and ctx[-1] == "$(":
                            ctx.pop()
                            if sub_cmd_pos:
                                sub_cmd_pos.pop()
                    else:
                        popped = ctx.pop()
                        if popped == "$(" and sub_cmd_pos:
                            sub_cmd_pos.pop()
                    idx += 1
                    continue
                if ch in ";&|":
                    if sub_cmd_pos:
                        sub_cmd_pos[-1] = True
                    idx += 1
                    continue
                if ch in " \t\r":
                    idx += 1
                    continue
                if ch in "<>":
                    idx += 1
                    continue
                end_w = idx + 1
                while end_w < n and raw[end_w] not in " \t\r;|&()<>'\"`$\\":
                    end_w += 1
                w = raw[idx:end_w]
                bare_w = (idx == 0 or raw[idx - 1] in " \t\r;|&()<>") and (end_w >= n or raw[end_w] in " \t\r;|&()<>")
                if top == "$(case_word":
                    ctx[-1] = "$(case_in"
                    if sub_cmd_pos:
                        sub_cmd_pos[-1] = False
                elif top == "$(case_in" and bare_w and w == "in":
                    ctx[-1] = "$(case_pat"
                elif top == "$(case_pat" and bare_w and w == "esac":
                    ctx.pop()
                    if sub_cmd_pos:
                        sub_cmd_pos[-1] = True
                elif top == "$(case_body" and bare_w and w == "esac" and sub_cmd_pos and sub_cmd_pos[-1]:
                    ctx.pop()
                    sub_cmd_pos[-1] = True
                elif top in ("$(", "$(case_body") and bare_w and w == "case" and sub_cmd_pos and sub_cmd_pos[-1]:
                    ctx.append("$(case_word")
                    sub_cmd_pos[-1] = False
                elif sub_cmd_pos:
                    sub_cmd_pos[-1] = bare_w and w in _SH_CMD_POS_KEYWORDS
                idx = end_w
                continue

            ch = raw[idx]
            if ch == " " or ch == "\t" or ch == "\r":
                flush_word(idx)
                idx += 1
                continue
            if ch == "\\":
                if idx == n - 1 or raw[idx:] == "\\\r":
                    if word_active:
                        record_token_span(lineno, word_start, idx)
                    line_cont = True
                    break
                if not word_active:
                    word_active, word_start, word_bare, word_dynamic, word_chars = True, idx, False, False, []
                else:
                    word_bare = False
                word_chars.append(raw[idx + 1])
                idx += 2
                continue
            if ch == "$":
                if raw.startswith("$((", idx):
                    if not word_active:
                        word_active, word_start, word_bare, word_dynamic, word_chars = True, idx, False, True, []
                    else:
                        word_bare, word_dynamic = False, True
                    ctx.append("((")
                    idx += 3
                    continue
                if raw.startswith("$(", idx):
                    if not word_active:
                        word_active, word_start, word_bare, word_dynamic, word_chars = True, idx, False, True, []
                    else:
                        word_bare, word_dynamic = False, True
                    ctx.append("$(")
                    sub_cmd_pos.append(True)
                    idx += 2
                    continue
                if raw.startswith("${", idx):
                    if not word_active:
                        word_active, word_start, word_bare, word_dynamic, word_chars = True, idx, False, True, []
                    else:
                        word_bare, word_dynamic = False, True
                    ctx.append("${")
                    idx += 2
                    continue
                if raw.startswith("$'", idx):
                    if not word_active:
                        word_active, word_start, word_bare, word_dynamic, word_chars = True, idx, False, False, []
                    else:
                        word_bare = False
                    ctx.append("$'")
                    idx += 2
                    continue
            if ch == "(" and not word_active and cmd_pos and raw.startswith("((", idx):
                word_active, word_start, word_bare, word_dynamic, word_chars = True, idx, False, True, []
                ctx.append("((")
                idx += 2
                continue
            if ch == "`":
                if not word_active:
                    word_active, word_start, word_bare, word_dynamic, word_chars = True, idx, False, True, []
                else:
                    word_bare, word_dynamic = False, True
                ctx.append("`")
                idx += 1
                continue
            if ch == "'" or ch == '"':
                if not word_active:
                    word_active, word_start, word_bare, word_dynamic, word_chars = True, idx, False, False, []
                else:
                    word_bare = False
                ctx.append(ch)
                idx += 1
                continue
            if ch == "#" and not word_active:
                tail = raw[idx + 1 :].strip()
                if help_blocks:
                    help_blocks[-1]["spans"].append((lineno, idx, n))
                elif "fm-guard:" in tail:
                    non_help_lines.add(lineno)
                break
            if ch == "<":
                if raw.startswith("<<<", idx):
                    rstart = idx
                    if word_active and word_bare and word_chars and all(c.isdigit() for c in word_chars):
                        rstart = word_start
                        word_active, word_bare, word_dynamic, word_chars = False, True, False, []
                    else:
                        flush_word(idx)
                    process_token("REDIR", "<<<", lineno, rstart, idx + 3, False, False)
                    idx += 3
                    continue
                if raw.startswith("<<", idx):
                    rstart = idx
                    if word_active and word_bare and word_chars and all(c.isdigit() for c in word_chars):
                        rstart = word_start
                        word_active, word_bare, word_dynamic, word_chars = False, True, False, []
                    else:
                        flush_word(idx)
                    parsed = _parse_sh_heredoc_delim(raw, idx)
                    if parsed is None:
                        return frozenset(), {}
                    delim, strip_tabs, end_hd, hq = parsed
                    target_blk = help_blocks[-1] if help_blocks else (last_closed_fn_block[1] if last_closed_fn_block is not None and last_closed_fn_block[0] == lineno else None)
                    if target_blk is not None:
                        target_blk["spans"].append((lineno, rstart, end_hd))
                    else:
                        non_help_lines.add(lineno)
                    pending.append((delim, strip_tabs, hq, target_blk))
                    idx = end_hd
                    continue
                op2 = raw[idx : idx + 2]
                op = op2 if op2 in ("<&", "<>") else ch
                rstart = idx
                if word_active and word_bare and word_chars and all(c.isdigit() for c in word_chars):
                    rstart = word_start
                    word_active, word_bare, word_dynamic, word_chars = False, True, False, []
                else:
                    flush_word(idx)
                process_token("REDIR", op, lineno, rstart, idx + len(op), False, False)
                idx += len(op)
                continue
            if ch == ">":
                op2 = raw[idx : idx + 2]
                op = op2 if op2 in (">>", ">&", ">|") else ch
                rstart = idx
                if word_active and word_bare and word_chars and all(c.isdigit() for c in word_chars):
                    rstart = word_start
                    word_active, word_bare, word_dynamic, word_chars = False, True, False, []
                else:
                    flush_word(idx)
                process_token("REDIR", op, lineno, rstart, idx + len(op), False, False)
                idx += len(op)
                continue
            if ch == "&" and raw.startswith(("&>>", "&>"), idx):
                op = "&>>" if raw.startswith("&>>", idx) else "&>"
                flush_word(idx)
                process_token("REDIR", op, lineno, idx, idx + len(op), False, False)
                idx += len(op)
                continue
            if ch in (";", "&", "|", "(", ")"):
                op3 = raw[idx : idx + 3]
                if op3 == ";;&":
                    flush_word(idx)
                    process_token("OP", op3, lineno, idx, idx + 3, False, False)
                    idx += 3
                    continue
                op2 = raw[idx : idx + 2]
                if op2 in (";;", ";&", "&&", "||", "|&"):
                    flush_word(idx)
                    process_token("OP", op2, lineno, idx, idx + 2, False, False)
                    idx += 2
                    continue
                flush_word(idx)
                process_token("OP", ch, lineno, idx, idx + 1, False, False)
                idx += 1
                continue
            if not word_active:
                word_active, word_start, word_bare, word_dynamic, word_chars = True, idx, True, False, []
            if ch == "$":
                word_dynamic = True
                word_chars.append(ch)
                idx += 1
            elif ch == "#":
                word_chars.append(ch)
                idx += 1
            else:
                m_pw = _SH_PLAIN_WORD_RE.match(raw, idx)
                if m_pw is not None:
                    word_chars.append(raw[idx : m_pw.end()])
                    idx = m_pw.end()
                else:
                    word_chars.append(ch)
                    idx += 1

        if ctx:
            if help_blocks:
                if word_start == 0:
                    help_blocks[-1]["full_lines"].add(lineno)
                else:
                    help_blocks[-1]["spans"].append((lineno, word_start, n))
            else:
                non_help_lines.add(lineno)
            if ctx[-1] in ("$(", "$(case_body") and sub_cmd_pos and not sub_line_cont:
                sub_cmd_pos[-1] = True
            if pending and not sub_line_cont and not _ends_with_unescaped_backslash(raw):
                body = pending.pop(0)
                joined = False
        elif not line_cont:
            flush_word(n)
            process_token("NEWLINE", "\n", lineno, n, n, False, False)
            if pending:
                body = pending.pop(0)
                joined = False

    committed_spans: dict[int, list[tuple[int, int]]] = {}
    committed_full: set[int] = set()
    for blk in all_blocks:
        if not blk["closed"]:
            continue
        committed_full.update(blk["full_lines"])
        for sln, sc, ec in blk["spans"]:
            committed_spans.setdefault(sln, []).append((sc, ec))

    help_only: set[int] = set()
    mixed_spans: dict[int, list[tuple[int, int]]] = {}
    for ln in committed_full | set(committed_spans.keys()):
        if ln not in non_help_lines:
            help_only.add(ln)
        elif ln in committed_spans:
            mixed_spans[ln] = committed_spans[ln]
    return frozenset(help_only), mixed_spans


def _js_help_info(
    source: str,
    lexed: tuple[str, list[tuple[str, int, int]], list[bool], bytearray] | None = None,
) -> tuple[frozenset[int], dict[int, list[tuple[int, int]]]]:
    code_src, tags, _, in_str = lexed if lexed is not None else _lex_js_source(source)
    if not code_src:
        return frozenset(), {}
    code_lns = code_src.split("\n")
    line_starts: list[int] = []
    off = 0
    for ln_txt in code_lns:
        line_starts.append(off)
        off += len(ln_txt) + 1
    n = len(code_src)
    def scan_delim(start_p: int, open_c: str, close_c: str) -> int:
        depth = 0
        cur = start_p
        while cur < n:
            if not in_str[cur]:
                c = code_src[cur]
                if c == open_c:
                    depth += 1
                elif c == close_c and not (close_c == ">" and cur > 0 and code_src[cur - 1] == "="):
                    depth -= 1
                    if depth == 0:
                        return cur + 1
            cur += 1
        return -1

    def skip_ws(cur: int) -> int:
        while cur < n and code_src[cur] in " \t\r\n":
            cur += 1
        return cur

    def skip_type_expr(cur: int, stop_mode: str) -> int:
        prev_tok = ":"
        while cur < n:
            if in_str[cur]:
                cur += 1
                continue
            ch = code_src[cur]
            if ch in " \t\r\n":
                cur += 1
                continue
            if ch == ";":
                return -1
            if ch == "(":
                cur = scan_delim(cur, "(", ")")
                if cur < 0:
                    return -1
                prev_tok = ")"
                continue
            if ch == "[":
                cur = scan_delim(cur, "[", "]")
                if cur < 0:
                    return -1
                prev_tok = "]"
                continue
            if ch == "<":
                cur = scan_delim(cur, "<", ">")
                if cur < 0:
                    return -1
                prev_tok = ">"
                continue
            if ch == "{":
                if stop_mode == "fn" and prev_tok not in _JS_TYPE_OBJ_PREV:
                    return cur
                cur = scan_delim(cur, "{", "}")
                if cur < 0:
                    return -1
                prev_tok = "}"
                continue
            if ch == "=" and code_src.startswith("=>", cur):
                if stop_mode == "arrow":
                    return cur
                prev_tok = "=>"
                cur += 2
                continue
            if stop_mode == "var" and ch == "=" and not code_src.startswith("==", cur):
                return cur
            if ch.isalpha() or ch in ("_", "$"):
                end_i = cur + 1
                while end_i < n and (code_src[end_i].isalnum() or code_src[end_i] in ("_", "$")):
                    end_i += 1
                prev_tok = code_src[cur:end_i]
                cur = end_i
                continue
            prev_tok = ch
            cur += 1
        return -1

    def scan_expr_end(cur: int) -> int:
        depth = 0
        last = "=>"
        while cur < n:
            if in_str[cur]:
                last = '"'
                cur += 1
                continue
            c = code_src[cur]
            if c in "([{":
                depth += 1
            elif c in ")]}":
                if depth == 0:
                    return cur
                depth -= 1
            elif depth == 0:
                if c in ";,":
                    return cur
                if c == "\n":
                    nxt = skip_ws(cur)
                    if last not in _JS_EXPR_CONT_PREV and (nxt >= n or in_str[nxt] or code_src[nxt] not in _JS_EXPR_CONT_NEXT):
                        return cur
            if c not in " \t\r\n":
                last = c
            cur += 1
        return n

    def read_kw(cur: int, kw: str) -> int:
        end_k = cur + len(kw)
        if code_src.startswith(kw, cur) and (end_k >= n or not (code_src[end_k].isalnum() or code_src[end_k] in ("_", "$"))):
            return end_k
        return -1

    cands = sorted(
        [(m.start(), m.end(), False) for m in _JS_USAGE_FN_RE.finditer(code_src)]
        + [(m.start(), m.end(), True) for m in _JS_USAGE_VAR_RE.finditer(code_src)],
        key=lambda item: item[0],
    )
    help_ranges: list[tuple[int, int]] = []
    for pos, end_m, is_var in cands:
        if in_str[pos] or (help_ranges and pos < help_ranges[-1][1]):
            continue
        p = skip_ws(end_m)
        is_arrow = False
        if is_var:
            if p < n and not in_str[p] and code_src[p] == ":":
                p = skip_type_expr(p + 1, "var")
                if p < 0:
                    continue
            if p >= n or in_str[p] or code_src[p] != "=" or code_src.startswith(("==", "=>"), p):
                continue
            p = skip_ws(p + 1)
            after_async = read_kw(p, "async") if p < n and not in_str[p] else -1
            if after_async >= 0:
                p = skip_ws(after_async)
            after_fn = read_kw(p, "function") if p < n and not in_str[p] else -1
            if after_fn >= 0:
                p = skip_ws(after_fn)
                if p < n and not in_str[p] and (code_src[p].isalpha() or code_src[p] in ("_", "$")):
                    while p < n and (code_src[p].isalnum() or code_src[p] in ("_", "$")):
                        p += 1
                    p = skip_ws(p)
            else:
                is_arrow = True
        if p < n and not in_str[p] and code_src[p] == "<":
            p = scan_delim(p, "<", ">")
            if p < 0:
                continue
            p = skip_ws(p)
        if p < n and not in_str[p] and code_src[p] == "(":
            p = scan_delim(p, "(", ")")
            if p < 0:
                continue
        elif is_arrow and p < n and not in_str[p] and (code_src[p].isalpha() or code_src[p] in ("_", "$")):
            while p < n and (code_src[p].isalnum() or code_src[p] in ("_", "$")):
                p += 1
        else:
            continue
        p = skip_ws(p)
        if p < n and not in_str[p] and code_src[p] == ":":
            p = skip_type_expr(p + 1, "arrow" if is_arrow else "fn")
            if p < 0:
                continue
        if is_arrow:
            if p >= n or in_str[p] or not code_src.startswith("=>", p):
                continue
            p = skip_ws(p + 2)
        if p < 0 or p >= n or in_str[p]:
            continue
        if code_src[p] == "{":
            end_pos = scan_delim(p, "{", "}")
        elif is_arrow:
            end_pos = scan_expr_end(p)
        else:
            continue
        if end_pos > 0:
            help_ranges.append((pos, end_pos))

    if not help_ranges:
        return frozenset(), {}
    tags_by_line: dict[int, list[int]] = {}
    for _, tln, tcol in tags:
        tags_by_line.setdefault(tln, []).append(tcol)
    spans_by_line: dict[int, list[tuple[int, int]]] = {}
    for rstart, rend in help_ranges:
        s_idx = bisect_right(line_starts, rstart) - 1
        e_idx = bisect_right(line_starts, rend - 1) - 1
        for li in range(s_idx, e_idx + 1):
            ln_start = line_starts[li]
            ln_len = len(code_lns[li])
            sc = rstart - ln_start if li == s_idx else 0
            ec = rend - ln_start if li == e_idx else ln_len
            spans_by_line.setdefault(li + 1, []).append((sc, ec))

    help_only: set[int] = set()
    mixed_spans: dict[int, list[tuple[int, int]]] = {}
    for ln, spans in spans_by_line.items():
        masked = _mask_help_line(code_lns[ln - 1], ln, frozenset(), {ln: spans}, keep_len=True)
        has_outside_tag = any(not _col_in_spans(tcol, spans) for tcol in tags_by_line.get(ln, ()))
        if not has_outside_tag and not masked.strip(" \t\r;"):
            help_only.add(ln)
        else:
            mixed_spans[ln] = spans
    return frozenset(help_only), mixed_spans


def _compute_help_info(
    lines: list[str],
    kind: str,
    source: str,
    js_lexed: tuple[str, list[tuple[str, int, int]], list[bool], bytearray] | None = None,
    py_tree: ast.Module | None = None,
) -> tuple[frozenset[int], dict[int, list[tuple[int, int]]]]:
    if kind == "py":
        marked: set[int] = set()
        tree = py_tree
        if tree is None:
            try:
                tree = ast.parse(source)
            except SyntaxError:
                return frozenset(), {}
        for node in ast.walk(tree):
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name in _PY_HELP_FN_NAMES:
                marked.update(range(node.lineno, (node.end_lineno or node.lineno) + 1))
            elif isinstance(node, ast.If) and _is_py_help_flag_test(node.test) and node.body:
                start_ln = node.body[0].lineno
                end_ln = node.body[-1].end_lineno or node.body[-1].lineno
                marked.update(range(start_ln, end_ln + 1))
        return frozenset(marked), {}
    if kind == "sh":
        return _sh_help_info(lines)
    if kind == "js":
        return _js_help_info(source, js_lexed)
    return frozenset(), {}


def _compute_help_only_lines(
    lines: list[str],
    kind: str,
    source: str,
    sh_heredoc_lines: frozenset[int] = frozenset(),
) -> frozenset[int]:
    _ = sh_heredoc_lines
    return _compute_help_info(lines, kind, source)[0]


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


def _help_arg_value_nodes(tree: ast.AST) -> list[ast.AST]:
    values: list[ast.AST] = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            callee = node.func.id if isinstance(node.func, ast.Name) else (node.func.attr if isinstance(node.func, ast.Attribute) else None)
            if callee in ("ArgumentParser", "add_argument", "add_parser"):
                for kw in node.keywords:
                    if kw.arg in ("help", "description", "epilog", "usage"):
                        values.append(kw.value)
    return values


def _help_arg_node_ids(tree: ast.AST) -> set[int]:
    return {id(sub) for val in _help_arg_value_nodes(tree) for sub in ast.walk(val)}


def _py_module_bindings(tree: ast.Module) -> dict[str, ast.AST]:
    bindings: dict[str, ast.AST] = {}
    for stmt in tree.body:
        if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
            bindings[stmt.targets[0].id] = stmt.value
        elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name) and stmt.value is not None:
            bindings[stmt.target.id] = stmt.value
    return bindings


def _py_direct_assigns(fn_node: ast.AST) -> dict[str, ast.AST]:
    fmap: dict[str, ast.AST] = {}
    stack: list[ast.AST] = list(getattr(fn_node, "body", ()))
    while stack:
        cur = stack.pop()
        if isinstance(cur, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            continue
        if isinstance(cur, ast.Assign) and len(cur.targets) == 1 and isinstance(cur.targets[0], ast.Name):
            fmap[cur.targets[0].id] = cur.value
        elif isinstance(cur, ast.AnnAssign) and isinstance(cur.target, ast.Name) and cur.value is not None:
            fmap[cur.target.id] = cur.value
        stack.extend(ast.iter_child_nodes(cur))
    return fmap


def _py_is_writer_expr(node: ast.AST, svars: dict[str, ast.AST], bindings: dict[str, ast.AST], seen_v: frozenset[str] = frozenset()) -> bool:
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return os.path.basename(node.value) == "fm-guard-event.sh"
    if isinstance(node, ast.Name) and node.id not in seen_v:
        target = svars.get(node.id) or bindings.get(node.id)
        return _py_is_writer_expr(target, svars, bindings, seen_v | {node.id}) if target is not None else False
    if isinstance(node, ast.Call):
        if isinstance(node.func, ast.Name) and node.func.id == "str" and node.args:
            return _py_is_writer_expr(node.args[0], svars, bindings, seen_v)
        if isinstance(node.func, ast.Attribute) and node.func.attr in ("join", "with_name") and node.args:
            return _py_is_writer_expr(node.args[-1], svars, bindings, seen_v)
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
        return _py_is_writer_expr(node.right, svars, bindings, seen_v)
    return False


def _scan_python_semantic(
    rel: str,
    lines: list[str],
    source: str,
    help_lines: frozenset[int],
    py_tree: ast.Module | None = None,
    has_py_tree: bool = False,
) -> list[EmissionSite]:
    if not any(tok in source for tok in _PY_FAST_TOKENS):
        return []
    sites: list[EmissionSite] = []
    seen: set[tuple[str, int, str]] = set()

    def add(gid: str, lineno: int, kind: SourceKind = "semantic") -> None:
        if _SEMANTIC_ID_RE.match(gid) and lineno not in help_lines and (gid, lineno, kind) not in seen:
            seen.add((gid, lineno, kind))
            sites.append(EmissionSite(gid, rel, lineno, kind, lines[lineno - 1].strip()[:200] if 1 <= lineno <= len(lines) else ""))

    if has_py_tree:
        tree = py_tree
    else:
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
            if "fm-guard:" in raw and lineno not in interior and lineno not in help_lines:
                comment = _extract_hash_comment_tail(raw)
                m = _HASH_TAG_RE.match(comment) if comment else None
                if m:
                    for part in m.group(1).split(","):
                        add(part.strip(), lineno)

    if tree is None:
        nl_offsets = [i for i, ch in enumerate(source) if ch == "\n"]
        code_lines = [("" if raw.lstrip().startswith("#") else _split_shell_code_and_comment(raw)[0]) for raw in lines]
        code_src = "\n".join(code_lines)
        for m in re.finditer(r"(?<!def\s)\bfm_refuse(?:_format)?\s*\(\s*(?:[^()]*?\bguard_id\s*=\s*)?(['\"])([a-z0-9][a-z0-9-]*)\1", code_src):
            add(m.group(2), bisect_right(nl_offsets, m.start()) + 1)
        for rx in (_REFUSED_BRACKET_RE, _REFUSED_KV_RE):
            for m in rx.finditer(code_src):
                ln = bisect_right(nl_offsets, m.start()) + 1
                if ln not in help_lines:
                    add(m.group(1), ln)
        return sites

    doc_ids = _docstring_node_ids(tree)
    if any(k in source for k in ("ArgumentParser", "add_argument", "add_parser")):
        doc_ids |= _help_arg_node_ids(tree)
    bindings = _py_module_bindings(tree)
    if "GUARDS" in bindings and isinstance(bindings["GUARDS"], ast.Dict):
        for val_node in bindings["GUARDS"].values:
            if isinstance(val_node, ast.Constant) and isinstance(val_node.value, str):
                add(val_node.value, val_node.lineno, "telemetry")

    def walk_scope(scope_node: ast.AST, svars: dict[str, ast.AST]) -> None:
        for child in ast.iter_child_nodes(scope_node):
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                walk_scope(child, {**svars, **_py_direct_assigns(child)})
                continue
            if isinstance(child, ast.Call):
                callee = child.func.id if isinstance(child.func, ast.Name) else (child.func.attr if isinstance(child.func, ast.Attribute) else None)
                if callee in ("fm_refuse", "fm_refuse_format", "fm_guard_event"):
                    id_node = child.args[0] if child.args else next((kw.value for kw in child.keywords if kw.arg == "guard_id"), None)
                    if isinstance(id_node, ast.Constant) and isinstance(id_node.value, str):
                        add(id_node.value, child.lineno, "telemetry" if callee == "fm_guard_event" else "semantic")
                elif (
                    isinstance(child.func, ast.Attribute) and isinstance(child.func.value, ast.Name)
                    and child.func.value.id == "subprocess" and child.func.attr in ("run", "Popen", "call", "check_call", "check_output")
                    and child.args
                ):
                    arg0 = svars.get(child.args[0].id) if isinstance(child.args[0], ast.Name) else child.args[0]
                    if isinstance(arg0, (ast.List, ast.Tuple)) and len(arg0.elts) >= 2:
                        elts = arg0.elts
                        if _py_is_writer_expr(elts[0], svars, bindings) and isinstance(elts[1], ast.Constant) and isinstance(elts[1].value, str):
                            add(elts[1].value, child.lineno, "telemetry")
            elif isinstance(child, ast.JoinedStr):
                for idx_p, part in enumerate(child.values):
                    if not isinstance(part, ast.Constant):
                        walk_scope(part, svars)
                    elif isinstance(part.value, str) and "REFUSED" in part.value and id(child) not in doc_ids and child.lineno not in help_lines:
                        for m in _REFUSED_BRACKET_RE.finditer(part.value):
                            add(m.group(1), child.lineno)
                        for m in _REFUSED_KV_RE.finditer(part.value):
                            if not (m.end() == len(part.value) and idx_p + 1 < len(child.values)):
                                add(m.group(1), child.lineno)
                continue
            elif isinstance(child, ast.Constant) and isinstance(child.value, str) and "REFUSED" in child.value and id(child) not in doc_ids and child.lineno not in help_lines:
                for rx in (_REFUSED_BRACKET_RE, _REFUSED_KV_RE):
                    for m in rx.finditer(child.value):
                        add(m.group(1), child.lineno)
            walk_scope(child, svars)

    walk_scope(tree, {})
    return sites


def _sh_logical_code_lines(lines: list[str], skip: frozenset[int] = frozenset()) -> list[tuple[int, int, str]]:
    logical: list[tuple[int, int, str]] = []
    idx, n = 0, len(lines)
    while idx < n:
        start_ln = idx + 1
        code = "" if start_ln in skip else _split_shell_code_and_comment(lines[idx])[0]
        if not code.strip():
            idx += 1
            continue
        parts = [code]
        while _ends_with_unescaped_backslash(parts[-1]) and idx + 1 < n and idx + 2 not in skip:
            parts[-1] = parts[-1].rstrip("\r")[:-1]
            idx += 1
            parts.append(_split_shell_code_and_comment(lines[idx])[0])
        logical.append((start_ln, idx + 1, "".join(parts)))
        idx += 1
    return logical


def _sh_span_end(text: str, idx: int, inner: list[str]) -> int:
    n = len(text)
    ch = text[idx]
    if ch == "'":
        end_q = text.find("'", idx + 1)
        return n if end_q < 0 else end_q + 1
    if ch == "`":
        pos = idx + 1
        while pos < n and text[pos] != "`":
            pos += 2 if text[pos] == "\\" else 1
        inner.append(text[idx + 1 : pos])
        return min(pos + 1, n)
    if ch == '"':
        pos = idx + 1
        while pos < n and text[pos] != '"':
            if text[pos] == "\\":
                pos += 2
            elif text[pos] == "`" or text.startswith(("$(", "${"), pos):
                pos = _sh_span_end(text, pos, inner)
            else:
                pos += 1
        return min(pos + 1, n)
    closer = ")" if text[idx + 1] == "(" else "}"
    pos = idx + 2
    depth = 1
    while pos < n:
        cur = text[pos]
        if cur == "\\":
            pos += 2
        elif cur in "'\"`" or text.startswith(("$(", "${"), pos):
            pos = _sh_span_end(text, pos, inner)
        elif closer == ")" and cur == "(":
            depth += 1
            pos += 1
        elif cur == closer:
            depth -= 1
            pos += 1
            if depth == 0:
                break
        else:
            pos += 1
    if closer == ")":
        inner.append(text[idx + 2 : pos - 1 if depth == 0 else pos])
    return min(pos, n)


def _sh_simple_commands(text: str) -> list[list[str]]:
    cmds: list[list[str]] = []
    words: list[str] = []
    buf: list[str] = []
    inner: list[str] = []
    idx, n = 0, len(text)
    while idx <= n:
        ch = text[idx] if idx < n else "\n"
        if ch == "\\" and idx + 1 < n:
            buf.append(text[idx : idx + 2])
            idx += 2
        elif ch in "'\"`" or text.startswith(("$(", "${"), idx):
            end = _sh_span_end(text, idx, inner)
            buf.append(text[idx:end])
            idx = end
        elif ch in " \t\r\n;|&()":
            if buf:
                words.append("".join(buf))
                buf = []
            if ch not in " \t\r" and words:
                cmds.append(words)
                words = []
            idx += 1
        else:
            buf.append(ch)
            idx += 1
    stripped: list[list[str]] = [cmd for sub in inner for cmd in _sh_simple_commands(sub)]
    for cmd in cmds:
        pos = 0
        while pos < len(cmd) and (cmd[pos] in _SH_PREFIX_WORDS or _SH_ASSIGN_RE.match(cmd[pos])):
            pos += 1
        if pos < len(cmd):
            stripped.append(cmd[pos:])
    return stripped


def _sh_is_writer_word(word: str) -> bool:
    bare = word.replace('"', "").replace("'", "")
    return bare in ("fm_guard_event", "fm-guard-event.sh") or bare.endswith("/fm-guard-event.sh")


def _sh_literal_arg(word: str) -> str | None:
    cooked = _shell_words(word)
    return cooked[0][0] if len(cooked) == 1 and not cooked[0][1] else None


def _js_writer_exec_res(code_src: str, in_str: bytearray) -> tuple[re.Pattern[str], str]:
    writer_names = ["fm-guard-event\\.sh", *(rf"\b{re.escape(m.group(1))}\b" for m in _JS_WRITER_BINDING_RE.finditer(code_src) if not in_str[m.start()])]
    exec_names = [*_JS_EXEC_NAMES, *(m.group(1) for m in _JS_PROMISIFY_RE.finditer(code_src) if not in_str[m.start()])]
    exec_re = re.compile(r"(?:(\bfunction)\s+)?(?<![\w$])(?:" + "|".join(re.escape(name) for name in exec_names) + r")\s*\(")
    return exec_re, "|".join(writer_names)


def _scan_js_semantic(
    code_src: str,
    tags: list[tuple[str, int, int]],
    in_str: bytearray,
    help_lines: frozenset[int],
    add: Any,
    help_spans: dict[int, list[tuple[int, int]]] | None = None,
) -> None:
    spans_map = help_spans or {}
    for gid, lineno, col in tags:
        if lineno not in help_lines and not _col_in_spans(col, spans_map.get(lineno, ())):
            add(gid, lineno)
    scan_src = _mask_js_help(code_src, help_lines, spans_map)
    if not any(t in scan_src for t in ("fmRefuse", "fm_refuse", "fm_guard_event", "guardEvent", "REFUSED", "fm-guard-event.sh", "GUARD_EVENT_WRITER")):
        return
    nl_offsets = [i for i, ch in enumerate(scan_src) if ch == "\n"]
    has_writer = "fm-guard-event.sh" in scan_src
    for m in _JS_REFUSE_CALL_RE.finditer(scan_src):
        if not m.group(1) and not in_str[m.start()]:
            add(m.group(3), bisect_right(nl_offsets, m.start()) + 1)
    for m in _JS_EVENT_CALL_RE.finditer(scan_src):
        if not m.group(1) and not in_str[m.start()] and (m.group(0).lstrip().startswith("fm_guard_event") or has_writer):
            add(m.group(3), bisect_right(nl_offsets, m.start()) + 1, "telemetry")
    for m in _JS_WRITER_ARR_RE.finditer(scan_src):
        if not in_str[m.start()]:
            add(m.group(2), bisect_right(nl_offsets, m.start()) + 1, "telemetry")
    if has_writer:
        exec_re, writer_pat = _js_writer_exec_res(scan_src, in_str)
        writer_id_re = re.compile(r"(?:" + writer_pat + r")[^,\[\]]*,\s*\[?\s*(['\"`])([a-z0-9][a-z0-9-]*)\1")
        for m in exec_re.finditer(scan_src):
            if not m.group(1) and not in_str[m.start()]:
                for id_m in writer_id_re.finditer(_js_call_args(scan_src, m.end() - 1)):
                    add(id_m.group(2), bisect_right(nl_offsets, m.start()) + 1, "telemetry")
    if "REFUSED" in scan_src:
        for rx in (_REFUSED_BRACKET_RE, _REFUSED_KV_RE):
            for m in rx.finditer(scan_src):
                ln = bisect_right(nl_offsets, m.start()) + 1
                if ln not in help_lines:
                    add(m.group(1), ln)


def _scan_semantic_file(cache: _RepoCache, rel: str, lines: list[str], source: str) -> list[EmissionSite]:
    kind = _file_kind(rel, lines[0] if lines else "")
    if kind == "py":
        if not any(tok in source for tok in _PY_FAST_TOKENS):
            return []
        return _scan_python_semantic(rel, lines, source, cache.help_lines(rel), py_tree=cache.py_ast(rel), has_py_tree=True)
    if not any(tok in source for tok in _OTHER_FAST_TOKENS):
        return []
    help_lines, help_spans = cache.help_info(rel)
    sites: list[EmissionSite] = []
    seen: set[tuple[str, int, str]] = set()

    def add(gid: str, lineno: int, kind: SourceKind = "semantic") -> None:
        if _SEMANTIC_ID_RE.match(gid) and lineno not in help_lines and (gid, lineno, kind) not in seen:
            seen.add((gid, lineno, kind))
            sites.append(EmissionSite(gid, rel, lineno, kind, lines[lineno - 1].strip()[:200] if 1 <= lineno <= len(lines) else ""))

    if kind == "js":
        code_src, tags, _, in_str = cache.js_lex(rel)
        _scan_js_semantic(code_src, tags, in_str, help_lines, add, help_spans)
        return sites

    data_lines: set[int] = set()
    foreign_lines: set[int] = set()
    quoted_lines = frozenset(ln for ln, q in enumerate(cache.sh_structure(rel)[2], 1) if q) if kind == "sh" else frozenset()
    for start_ln, end_ln, body_kind in cache.sh_structure(rel)[1] if kind == "sh" else ():
        if body_kind == "sh":
            continue
        body = lines[start_ln - 1 : end_ln - 1]
        if body_kind == "data":
            data_lines.update(range(start_ln, end_ln))
            continue
        foreign_lines.update(range(start_ln, end_ln))
        if body_kind == "py":
            for s in _scan_python_semantic(rel, body, "\n".join(body), frozenset()):
                add(s.guard_id, s.line + start_ln - 1, s.source_kind)
        else:
            code_src, tags, _, in_str = _lex_js_source("\n".join(body))
            _scan_js_semantic(code_src, tags, in_str, frozenset(), lambda gid, ln, k="semantic", off=start_ln - 1: add(gid, ln + off, k))

    scan_lines = [_mask_help_line(raw, i, help_lines, help_spans) for i, raw in enumerate(lines, 1)]
    for lineno, raw in enumerate(scan_lines, 1):
        if not raw or lineno in foreign_lines:
            continue
        in_data = lineno in data_lines
        if kind != "json" and not in_data and "fm-guard:" in raw and lineno not in help_lines and lineno not in quoted_lines:
            comment = _extract_hash_comment_tail(raw)
            m = _HASH_TAG_RE.match(comment) if comment else None
            if m:
                for part in m.group(1).split(","):
                    add(part.strip(), lineno)
        if "REFUSED" not in raw or lineno in help_lines:
            continue
        stripped = raw.strip()
        if not stripped or (not in_data and _is_comment_line(stripped, kind)):
            continue
        code_part = raw if kind == "json" or in_data else _split_shell_code_and_comment(raw)[0]
        for rx in (_REFUSED_BRACKET_RE, _REFUSED_KV_RE):
            for m in rx.finditer(code_part):
                add(m.group(1), lineno)

    if kind in ("sh", "pljq") and any(t in source for t in ("fm_refuse", "fm-guard-event.sh", "fm_guard_event")):
        for start_ln, _, logical in _sh_logical_code_lines(scan_lines, frozenset(data_lines | foreign_lines | quoted_lines)):
            if "fm_refuse" not in logical and "fm-guard-event.sh" not in logical and "fm_guard_event" not in logical:
                continue
            for cmd in _sh_simple_commands(logical):
                gid = _sh_literal_arg(cmd[1]) if len(cmd) >= 2 else None
                if gid is None:
                    continue
                if cmd[0] in _SH_REFUSE_COMMANDS:
                    add(gid, start_ln)
                elif _sh_is_writer_word(cmd[0]) and len(cmd) >= 3:
                    decision = _shell_words(cmd[2])
                    if decision and (decision[0][1] or decision[0][0] in _EVENT_DECISIONS):
                        add(gid, start_ln, "telemetry")
    return sites


def _js_call_args(code_src: str, open_idx: int) -> str:
    depth, pos, n = 0, open_idx, len(code_src)
    quote: str | None = None
    while pos < n:
        ch = code_src[pos]
        if quote is not None:
            if ch == "\\":
                pos += 1
            elif ch == quote:
                quote = None
        elif ch in "'\"`":
            quote = ch
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                break
        pos += 1
    return code_src[open_idx + 1 : pos]


def _file_calls_event_writer(cache: _RepoCache, rel: str) -> bool:
    if not _is_existing_repo_file(cache.root, rel):
        return False
    source = cache.text(rel)
    if source is None or ("fm-guard-event.sh" not in source and "fm_guard_event" not in source):
        return False
    lines = cache.lines(rel)
    kind = _file_kind(rel, lines[0] if lines else "")
    help_lines, help_spans = cache.help_info(rel)

    if kind == "py":
        tree = cache.py_ast(rel)
        if tree is None:
            return False
        bindings = _py_module_bindings(tree)

        def has_call(scope_node: ast.AST, svars: dict[str, ast.AST]) -> bool:
            for child in ast.iter_child_nodes(scope_node):
                if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    if child.name not in _PY_HELP_FN_NAMES and has_call(child, {**svars, **_py_direct_assigns(child)}):
                        return True
                    continue
                if isinstance(child, ast.Call) and getattr(child, "lineno", 0) not in help_lines:
                    callee = child.func.id if isinstance(child.func, ast.Name) else (child.func.attr if isinstance(child.func, ast.Attribute) else None)
                    if callee == "fm_guard_event":
                        return True
                    if (
                        isinstance(child.func, ast.Attribute) and isinstance(child.func.value, ast.Name)
                        and child.func.value.id == "subprocess" and child.func.attr in ("run", "Popen", "call", "check_call", "check_output")
                        and child.args
                    ):
                        arg0 = svars.get(child.args[0].id) if isinstance(child.args[0], ast.Name) else child.args[0]
                        if isinstance(arg0, (ast.List, ast.Tuple)) and arg0.elts and _py_is_writer_expr(arg0.elts[0], svars, bindings):
                            return True
                        if _py_is_writer_expr(arg0, svars, bindings):
                            return True
                if has_call(child, svars):
                    return True
            return False

        return has_call(tree, {})

    if kind == "js":
        code_src, _, _, in_str = cache.js_lex(rel)
        scan_src = _mask_js_help(code_src, help_lines, help_spans)
        for m in re.finditer(r"(?:(\bfunction)\s+)?\bfm_guard_event\s*\(", scan_src):
            if not m.group(1) and not in_str[m.start()]:
                return True
        exec_re, writer_pat = _js_writer_exec_res(scan_src, in_str)
        writer_re = re.compile(writer_pat)
        return any(not m.group(1) and not in_str[m.start()] and writer_re.search(_js_call_args(scan_src, m.end() - 1)) for m in exec_re.finditer(scan_src))

    if kind in ("sh", "pljq"):
        safe_lns = cache.sh_structure(rel)[0] if kind == "sh" else [True] * len(lines)
        scan_lines = [_mask_help_line(raw, i, help_lines, help_spans) for i, raw in enumerate(lines, 1)]
        for start_ln, _, logical in _sh_logical_code_lines(scan_lines):
            if start_ln in help_lines or (1 <= start_ln <= len(safe_lns) and not safe_lns[start_ln - 1]):
                continue
            if "fm-guard-event.sh" not in logical and "fm_guard_event" not in logical:
                continue
            if any(_sh_is_writer_word(cmd[0]) and len(cmd) >= 2 for cmd in _sh_simple_commands(logical)):
                return True
        return False

    return False


def _parse_path_items(raw: Any, split_plus: bool = False) -> list[tuple[bool, str]]:
    if raw is None or raw == "":
        return []
    if not isinstance(raw, str):
        return [(False, json.dumps(raw))]
    parts = [sub for p in raw.split(",") for sub in (p.split("+") if split_plus else [p])]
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


def _executable_lines(cache: _RepoCache, rel: str) -> list[str]:
    lines = cache.lines(rel)
    kind = _file_kind(rel, lines[0] if lines else "")
    if kind == "js":
        code = cache.js_lex(rel)[0].split("\n")
    elif kind == "json":
        code = list(lines)
    else:
        code = [_split_shell_code_and_comment(raw)[0] for raw in lines]
        if kind == "py":
            try:
                source = cache.text(rel) or ""
                tree = cache.py_ast(rel)
                if tree is None:
                    raise SyntaxError("unparseable")
                code = list(lines)
                for tok in tokenize.generate_tokens(io.StringIO(source).readline):
                    if tok.type == tokenize.COMMENT and 1 <= tok.start[0] <= len(code):
                        code[tok.start[0] - 1] = code[tok.start[0] - 1][: tok.start[1]]
                doc_ids = _docstring_node_ids(tree)
                for node in ast.walk(tree):
                    if id(node) in doc_ids:
                        for ln in range(node.lineno, (node.end_lineno or node.lineno) + 1):
                            code[ln - 1] = ""
                if any(k in source for k in ("ArgumentParser", "add_argument", "add_parser")):
                    help_spans = sorted(
                        (
                            (v.lineno, v.col_offset, v.end_lineno or v.lineno, v.end_col_offset)
                            for v in _help_arg_value_nodes(tree)
                            if hasattr(v, "lineno") and hasattr(v, "col_offset")
                        ),
                        key=lambda sp: (sp[0], sp[1]),
                        reverse=True,
                    )
                else:
                    help_spans = []
                for s_ln, s_col, e_ln, e_col in help_spans:
                    if not (1 <= s_ln <= len(code) and 1 <= e_ln <= len(code)):
                        continue
                    if s_ln == e_ln:
                        raw_b = code[s_ln - 1].encode("utf-8")
                        hi = len(raw_b) if e_col is None else min(e_col, len(raw_b))
                        lo = min(s_col, hi)
                        code[s_ln - 1] = (raw_b[:lo] + b" " * (hi - lo) + raw_b[hi:]).decode("utf-8", errors="replace")
                    else:
                        raw_s = code[s_ln - 1].encode("utf-8")
                        code[s_ln - 1] = raw_s[: min(s_col, len(raw_s))].decode("utf-8", errors="replace")
                        for mid_ln in range(s_ln + 1, e_ln):
                            code[mid_ln - 1] = ""
                        raw_e = code[e_ln - 1].encode("utf-8")
                        hi = len(raw_e) if e_col is None else min(e_col, len(raw_e))
                        code[e_ln - 1] = (b" " * hi + raw_e[hi:]).decode("utf-8", errors="replace")
            except (SyntaxError, tokenize.TokenError):
                pass
    help_lines, help_spans = cache.help_info(rel)
    return [_mask_help_line(text, i, help_lines, help_spans) for i, text in enumerate(code, 1)]


def _compute_telemetry_lines(cache: _RepoCache, rel: str) -> frozenset[int]:
    source = cache.text(rel) or ""
    if not any(tok in source for tok in _TEL_FAST_TOKENS):
        return frozenset()
    lines = cache.lines(rel)
    kind = _file_kind(rel, lines[0] if lines else "")
    exec_lns = cache.exec_lines(rel)
    tel: set[int] = {ln for ln, text in enumerate(exec_lns, 1) if _TELEMETRY_TEXT_RE.search(text)}
    if kind in ("sh", "pljq"):
        for start_ln, end_ln, logical in _sh_logical_code_lines(exec_lns):
            if _TELEMETRY_TEXT_RE.search(logical):
                tel.update(range(start_ln, end_ln + 1))
    elif kind == "py":
        tree = cache.py_ast(rel)
        if tree is not None:
            bindings = _py_module_bindings(tree)
            if "GUARDS" in bindings and isinstance(bindings["GUARDS"], ast.Dict):
                for val_node in bindings["GUARDS"].values:
                    if isinstance(val_node, ast.Constant) and isinstance(val_node.value, str):
                        tel.update(range(val_node.lineno, (val_node.end_lineno or val_node.lineno) + 1))

            def walk_tel(scope_node: ast.AST, svars: dict[str, ast.AST]) -> None:
                for child in ast.iter_child_nodes(scope_node):
                    if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                        walk_tel(child, {**svars, **_py_direct_assigns(child)})
                        continue
                    if isinstance(child, ast.Call):
                        callee = child.func.id if isinstance(child.func, ast.Name) else (child.func.attr if isinstance(child.func, ast.Attribute) else None)
                        if callee == "fm_guard_event":
                            tel.update(range(child.lineno, (child.end_lineno or child.lineno) + 1))
                        elif (
                            isinstance(child.func, ast.Attribute) and isinstance(child.func.value, ast.Name)
                            and child.func.value.id == "subprocess" and child.func.attr in ("run", "Popen", "call", "check_call", "check_output")
                            and child.args
                        ):
                            arg0 = svars.get(child.args[0].id) if isinstance(child.args[0], ast.Name) else child.args[0]
                            if (isinstance(arg0, (ast.List, ast.Tuple)) and arg0.elts and _py_is_writer_expr(arg0.elts[0], svars, bindings)) or _py_is_writer_expr(arg0, svars, bindings):
                                tel.update(range(child.lineno, (child.end_lineno or child.lineno) + 1))
                    walk_tel(child, svars)

            walk_tel(tree, {})
    elif kind == "js":
        code_src, _, _, in_str = cache.js_lex(rel)
        help_lines, help_spans = cache.help_info(rel)
        scan_src = _mask_js_help(code_src, help_lines, help_spans)
        nl_offsets = [i for i, ch in enumerate(scan_src) if ch == "\n"]
        has_writer = "fm-guard-event.sh" in scan_src

        def add_span(start_off: int, end_off: int) -> None:
            s_ln = bisect_right(nl_offsets, start_off) + 1
            e_ln = bisect_right(nl_offsets, max(start_off, end_off - 1)) + 1
            tel.update(range(s_ln, e_ln + 1))

        for m in _JS_EVENT_CALL_RE.finditer(scan_src):
            if not m.group(1) and not in_str[m.start()] and (m.group(0).lstrip().startswith("fm_guard_event") or has_writer):
                open_p = scan_src.find("(", m.start())
                args = _js_call_args(scan_src, open_p) if open_p >= 0 else ""
                add_span(m.start(), (open_p + len(args) + 2) if open_p >= 0 else m.end())
        for m in _JS_WRITER_ARR_RE.finditer(scan_src):
            if not in_str[m.start()]:
                add_span(m.start(), m.end())
        if has_writer:
            exec_re, writer_pat = _js_writer_exec_res(scan_src, in_str)
            writer_re = re.compile(writer_pat)
            for m in exec_re.finditer(scan_src):
                if not m.group(1) and not in_str[m.start()]:
                    args = _js_call_args(scan_src, m.end() - 1)
                    if writer_re.search(args):
                        add_span(m.start(), m.end() + len(args) + 1)
    return frozenset(tel)


def _match_legacy_marker(cache: _RepoCache, rel: str, match_sub: str, within_sub: str | None) -> list[EmissionSite]:
    if not _is_existing_repo_file(cache.root, rel):
        return []
    txt = cache.text(rel)
    if txt is None or match_sub not in txt:
        return []
    lines = cache.lines(rel)
    kind = _file_kind(rel, lines[0] if lines else "")
    help_lines = cache.help_lines(rel)
    tel_lines = cache.telemetry_lines(rel)
    hits: list[EmissionSite] = []
    for lineno, code in enumerate(cache.exec_lines(rel), 1):
        if lineno in help_lines or match_sub not in code:
            continue
        if within_sub is None or within_sub in _block_opener(lines, lineno, kind):
            skind: SourceKind = "telemetry" if lineno in tel_lines else "legacy_site"
            hits.append(EmissionSite("", rel, lineno, skind, lines[lineno - 1].strip()[:200]))
    return hits


def _is_site_marker(m: Any) -> bool:
    return (
        isinstance(m, dict) and isinstance(m.get("file"), str) and bool(m["file"])
        and isinstance(m.get("match"), str) and bool(m["match"])
        and ("within" not in m or (isinstance(m["within"], str) and bool(m["within"])))
    )


def _guard_module_files(entry: dict[str, Any]) -> list[str]:
    owners = [it for ok_c, it in _parse_path_items(entry.get("owner", ""), split_plus=True) if ok_c]
    emitters = [e for e in entry["emitters"] if isinstance(e, str) and e] if isinstance(entry.get("emitters"), list) else []
    return list(dict.fromkeys(owners + emitters))


def _resolve_legacy_marker(cache: _RepoCache, marker: dict[str, Any], entry: dict[str, Any]) -> list[EmissionSite]:
    if _rel_under_root(cache.root, cache.root / marker["file"]) is None:
        return []
    hits = _match_legacy_marker(cache, marker["file"], marker["match"], marker.get("within"))
    if not hits:
        declared = {
            _rel_under_root(cache.root, cache.root / m["file"])
            for m in entry.get("sites") or ()
            if isinstance(m, dict) and isinstance(m.get("file"), str)
        }
        for rel in _guard_module_files(entry):
            if _rel_under_root(cache.root, cache.root / rel) not in declared:
                hits.extend(_match_legacy_marker(cache, rel, marker["match"], marker.get("within")))
    return hits


def _parse_sh_heredoc_delim(raw: str, idx: int) -> tuple[str, bool, int, bool] | None:
    n = len(raw)
    pos = idx + 2
    strip_tabs = False
    quoted = False
    if pos < n and raw[pos] == "-":
        strip_tabs = True
        pos += 1
    while pos < n and raw[pos] in " \t":
        pos += 1
    if pos >= n or raw[pos] in "|&;()<>#":
        return None
    buf: list[str] = []
    while pos < n and raw[pos] not in " \t|&;()<>":
        ch = raw[pos]
        if ch == "'":
            end_q = raw.find("'", pos + 1)
            if end_q < 0:
                return None
            quoted = True
            buf.append(raw[pos + 1 : end_q])
            pos = end_q + 1
        elif ch == '"':
            quoted = True
            pos += 1
            closed = False
            while pos < n:
                if raw[pos] == "\\":
                    if pos + 1 >= n:
                        return None
                    if raw[pos + 1] in '"\\$`':
                        buf.append(raw[pos + 1])
                    else:
                        buf.append(raw[pos : pos + 2])
                    pos += 2
                elif raw[pos] == '"':
                    pos += 1
                    closed = True
                    break
                else:
                    buf.append(raw[pos])
                    pos += 1
            if not closed:
                return None
        elif ch == "\\":
            if pos + 1 >= n:
                return None
            quoted = True
            buf.append(raw[pos + 1])
            pos += 2
        else:
            buf.append(ch)
            pos += 1
    delim = "".join(buf)
    return (delim, strip_tabs, pos, quoted) if delim else None


def _sh_heredoc_body_kind(opener_head: str) -> str:
    cmds = _sh_simple_commands(opener_head)
    if cmds:
        m = _HEREDOC_INTERPRETER_RE.match(os.path.basename(cmds[-1][0].replace('"', "").replace("'", "")))
        if m:
            return "py" if m.group(1) else ("js" if m.group(2) else "sh")
    return "data"


def _sh_structure(lines: list[str]) -> tuple[list[bool], list[tuple[int, int, str]], list[bool]]:
    safe: list[bool] = []
    quoted: list[bool] = []
    regions: list[tuple[int, int, str]] = []
    ctx: list[str] = []
    pending: list[tuple[str, bool, bool, str]] = []
    body: tuple[str, bool, bool, str] | None = None
    body_start = 0
    joined = False

    for lineno, raw in enumerate(lines, 1):
        if body is not None:
            safe.append(False)
            quoted.append(False)
            if not joined and (raw.lstrip("\t") if body[1] else raw) == body[0]:
                regions.append((body_start, lineno, body[3]))
                body = pending.pop(0) if pending else None
                body_start = lineno + 1
            else:
                joined = not body[2] and _ends_with_unescaped_backslash(raw)
            continue
        safe.append(not ctx and not pending)
        quoted.append(bool(ctx) and ctx[-1] not in ("$(", "`"))
        subs: list[tuple[int, int]] = []
        idx, n = 0, len(raw)
        while idx < n:
            top = ctx[-1] if ctx else None
            if top == "'":
                end_q = raw.find("'", idx)
                if end_q < 0:
                    break
                ctx.pop()
                idx = end_q + 1
                continue
            if top == "$'":
                m_sp = _SH_SQUOTE_DOLLAR_RE.search(raw, idx)
                if m_sp is None:
                    break
                idx = m_sp.start()
                if raw[idx] == "\\":
                    idx += 2
                    continue
                ctx.pop()
                idx += 1
                continue
            if top == '"':
                m_sp = _SH_DQUOTE_SPEC_RE.search(raw, idx)
                if m_sp is None:
                    break
                idx = m_sp.start()
                ch = raw[idx]
                if ch == "\\":
                    idx += 2
                    continue
                if ch == '"':
                    ctx.pop()
                    idx += 1
                elif ch == "$":
                    if raw.startswith("$((", idx):
                        ctx.append("((")
                        idx += 3
                    elif raw.startswith("$(", idx):
                        ctx.append("$(")
                        idx += 2
                        subs = [e for e in subs if e[0] < len(ctx)] + [(len(ctx), idx)]
                    elif raw.startswith("${", idx):
                        ctx.append("${")
                        idx += 2
                    else:
                        idx += 1
                else:
                    ctx.append("`")
                    idx += 1
                    subs = [e for e in subs if e[0] < len(ctx)] + [(len(ctx), idx)]
                continue
            if top == "${":
                m_sp = _SH_PARAM_SPEC_RE.search(raw, idx)
                if m_sp is None:
                    break
                idx = m_sp.start()
                ch = raw[idx]
                if ch == "\\":
                    idx += 2
                elif ch in ("'", '"'):
                    ctx.append(ch)
                    idx += 1
                elif ch == "}":
                    ctx.pop()
                    idx += 1
                else:
                    idx += 1
                continue
            if top == "((":
                m_sp = _SH_ARITH_SPEC_RE.search(raw, idx)
                if m_sp is None:
                    break
                idx = m_sp.start()
                if raw.startswith("))", idx):
                    ctx.pop()
                    idx += 2
                elif raw.startswith("((", idx):
                    ctx.append("((")
                    idx += 2
                else:
                    idx += 1
                continue

            m_sp = _SH_STRUCT_OUTER_RE.search(raw, idx)
            if m_sp is None:
                break
            idx = m_sp.start()
            ch = raw[idx]
            if ch == "\\":
                idx += 2
                continue
            if top == "`" and ch == "`":
                ctx.pop()
                idx += 1
                continue
            if top == "$(" and ch == ")":
                ctx.pop()
                idx += 1
                continue
            if top == "$(" and ch == "(":
                ctx.append("$(")
                idx += 1
                continue
            if ch == "$":
                if raw.startswith("$((", idx):
                    ctx.append("((")
                    idx += 3
                    continue
                if raw.startswith("$(", idx):
                    ctx.append("$(")
                    idx += 2
                    subs = [e for e in subs if e[0] < len(ctx)] + [(len(ctx), idx)]
                    continue
                if raw.startswith("${", idx):
                    ctx.append("${")
                    idx += 2
                    continue
                if raw.startswith("$'", idx):
                    ctx.append("$'")
                    idx += 2
                    continue
                idx += 1
                continue
            if ch == "(" and raw.startswith("((", idx) and (idx == 0 or raw[idx - 1] in " \t;&|("):
                ctx.append("((")
                idx += 2
                continue
            if ch == "`":
                ctx.append("`")
                idx += 1
                subs = [e for e in subs if e[0] < len(ctx)] + [(len(ctx), idx)]
                continue
            if ch in ("'", '"'):
                ctx.append(ch)
                idx += 1
                continue
            if ch == "#" and (idx == 0 or raw[idx - 1] in " \t;&|()"):
                break
            if ch == "<":
                if raw.startswith("<<<", idx):
                    idx += 3
                    continue
                if raw.startswith("<<", idx):
                    parsed = _parse_sh_heredoc_delim(raw, idx)
                    if parsed is None:
                        return [False] * len(lines), [], [False] * len(lines)
                    while subs and (subs[-1][0] > len(ctx) or ctx[subs[-1][0] - 1] not in ("$(", "`")):
                        subs.pop()
                    pending.append((parsed[0], parsed[1], parsed[3], _sh_heredoc_body_kind(raw[subs[-1][1] if subs else 0 : idx])))
                    idx = parsed[2]
                    continue
            idx += 1
        if pending and not _ends_with_unescaped_backslash(raw):
            body = pending.pop(0)
            body_start = lineno + 1
            joined = False
    if body is not None:
        regions.append((body_start, len(lines) + 1, body[3]))
    return safe, regions, quoted


def _comment_safe_lines(cache: _RepoCache, rel: str, lines: list[str], kind: str) -> list[bool]:
    if kind == "py":
        inside: set[int] = set()
        try:
            for tok in tokenize.generate_tokens(io.StringIO("\n".join(lines) + "\n").readline):
                if tok.end[0] > tok.start[0]:
                    inside.update(range(tok.start[0] + 1, tok.end[0] + 1))
        except (tokenize.TokenError, SyntaxError):
            return [False] * len(lines)
        return [ln not in inside for ln in range(1, len(lines) + 1)]
    if kind == "js":
        return cache.js_lex(rel)[2]
    if kind == "sh":
        return cache.sh_structure(rel)[0]
    return [False] * len(lines)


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

    if "spec" in registry_obj and registry_obj["spec"] is not None:
        spec_rel = registry_obj["spec"]
        if not isinstance(spec_rel, str):
            registry_missing_count += 1
            missing_findings.append(Finding("R7", json.dumps(spec_rel), "registration=registry:spec", kind="missing"))
        elif spec_rel and not _is_existing_repo_file(root_dir, spec_rel):
            registry_missing_count += 1
            missing_findings.append(Finding("R7", spec_rel, "registration=registry:spec", kind="missing"))

    extra_rt: list[str] = []
    for entry in guards:
        extra_rt.extend(it for ok_c, it in _parse_path_items(entry.get("owner", ""), split_plus=True) if ok_c)
        if isinstance(entry.get("emitters"), list):
            extra_rt.extend(em for em in entry["emitters"] if isinstance(em, str) and em)
        for m in entry.get("sites") if isinstance(entry.get("sites"), list) else ():
            if isinstance(m, dict) and isinstance(m.get("file"), str) and m["file"]:
                extra_rt.append(m["file"])
    runtime_rels = _runtime_files(cache, extra_rt)

    semantic_by_guard: dict[str, list[EmissionSite]] = {}
    all_semantic_sites: list[EmissionSite] = []
    for rel in runtime_rels:
        txt = cache.text(rel)
        if txt is not None:
            for s in _scan_semantic_file(cache, rel, cache.lines(rel), txt):
                all_semantic_sites.append(s)
                if s.source_kind == "semantic":
                    semantic_by_guard.setdefault(s.guard_id, []).append(s)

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
        layer_raw = entry.get("layer")
        layer = layer_raw if isinstance(layer_raw, str) else ""
        owner_raw = entry.get("owner") if entry.get("owner") is not None else ""
        invariant_raw = entry.get("invariant")
        source_raw = entry.get("source")
        trigger_raw = entry.get("trigger")
        remedy_raw = entry.get("remedy")
        fail_dir_raw = entry.get("fail_direction")
        budget = entry.get("budget")
        budget_reason = entry.get("budget_reason")
        telemetry_raw = entry.get("telemetry")
        decision_raw = entry.get("decision")
        precheck_gap_raw = entry.get("precheck_gap")

        if not isinstance(layer_raw, str) or layer not in _VALID_LAYERS:
            violations.append(Finding("R4", gid, f"unknown layer '{layer_raw if layer_raw is not None else ''}'"))
        if not isinstance(invariant_raw, str) or not invariant_raw.strip():
            violations.append(Finding("R1", gid, "invariant is empty"))
        if not isinstance(source_raw, str) or not source_raw.strip():
            violations.append(Finding("R3", gid, "source is empty"))
        if not isinstance(trigger_raw, str) or not trigger_raw.strip():
            violations.append(Finding("R3", gid, "trigger is empty"))
        if not isinstance(decision_raw, str) or decision_raw not in _VALID_DECISIONS:
            violations.append(Finding("R4", gid, f"decision '{decision_raw if decision_raw is not None else ''}' is not deny, warn, or allow"))

        if not isinstance(remedy_raw, str) or not remedy_raw.strip():
            violations.append(Finding("R2", gid, "remedy is empty"))
        else:
            if not _EXEC_RE.search(remedy_raw):
                violations.append(Finding("R2", gid, f"remedy has no executable token: {remedy_raw}"))
            for raw_tok in _REMEDY_SPLIT_RE.split(remedy_raw):
                if raw_tok and _REMEDY_PATH_PREFIX_RE.match(raw_tok):
                    tok = raw_tok.rstrip(".,;:")
                    if not tok.startswith(("config/", "state/", "projects/")) and not _is_existing_repo_file(root_dir, tok):
                        violations.append(Finding("R2", gid, f"remedy names '{tok}', which does not exist"))

        proxy_val = entry.get("proxy", False)
        if not isinstance(proxy_val, bool):
            violations.append(Finding("R3", gid, f"proxy '{proxy_val}' is not a boolean"))
        elif proxy_val is True and (not isinstance(entry.get("proxy_reason"), str) or not entry["proxy_reason"].strip()):
            violations.append(Finding("R3", gid, "proxy source with no proxy_reason"))

        if fail_dir_raw is None or fail_dir_raw == "":
            violations.append(Finding("R4", gid, "fail_direction is not declared"))
        elif not isinstance(fail_dir_raw, str) or fail_dir_raw not in _VALID_FAIL_DIRECTIONS:
            violations.append(Finding("R4", gid, f"fail_direction '{fail_dir_raw}' is not closed or open"))

        if budget is None or budget == "":
            violations.append(Finding("R5", gid, "budget is not declared"))
        elif isinstance(budget, bool) or not isinstance(budget, int):
            violations.append(Finding("R5", gid, f"budget '{budget}' is not a number"))
        else:
            if budget > 3 and (not isinstance(budget_reason, str) or not budget_reason.strip()):
                violations.append(Finding("R5", gid, f"budget {budget} exceeds 3 with no budget_reason"))
            if budget < 1:
                violations.append(Finding("R5", gid, "budget must be at least 1"))

        if layer == "runtime-warn-after-write" and (not isinstance(precheck_gap_raw, str) or not precheck_gap_raw.strip()):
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
                    violations.append(Finding("R7", gid, f"owner path {item} holds a control character or non-string value"))
                elif not _is_existing_repo_file(root_dir, item):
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
                    violations.append(Finding("R7", gid, f"test path {item} holds a control character or non-string value"))
                elif not _is_existing_repo_file(root_dir, item):
                    registry_missing_count += 1
                    violations.append(Finding("R7", gid, f"nonexistent test file {item}"))

        if not isinstance(telemetry_raw, str) or not telemetry_raw.strip():
            violations.append(Finding("R8", gid, "telemetry is empty"))
        inst_val = entry.get("instrumented", False)
        if not isinstance(inst_val, bool):
            violations.append(Finding("R8", gid, f"instrumented '{inst_val}' is not a boolean"))
        elif inst_val is True:
            if not owner_items:
                violations.append(Finding("R8", gid, "instrumented guard has no owner"))
            else:
                emitters_raw = entry.get("emitters")
                if emitters_raw is not None and not isinstance(emitters_raw, list):
                    violations.append(Finding("R8", gid, "emitters is not a list"))
                    emitters: list[str] = []
                else:
                    emitters = [e for e in (emitters_raw or []) if isinstance(e, str) and e]
                if not any(_file_calls_event_writer(cache, c) for c in valid_owners + emitters):
                    owner_disp = owner_raw if isinstance(owner_raw, str) else json.dumps(owner_raw)
                    violations.append(Finding("R8", gid, f"instrumented guard never calls the guard event writer in {owner_disp}{' or its emitters' if emitters else ''}"))

        exemptions_raw = entry.get("exemptions")
        if exemptions_raw is not None and not isinstance(exemptions_raw, list):
            violations.append(Finding("R9", gid, "exemptions is not a list"))
        else:
            for ex in exemptions_raw or ():
                if not isinstance(ex, dict):
                    violations.append(Finding("R9", gid, "exemption is not an object"))
                    continue
                ct_raw = ex.get("case")
                ct = ct_raw if isinstance(ct_raw, str) else json.dumps(ct_raw)
                if not isinstance(ex.get("derivation"), str) or not ex["derivation"].strip():
                    violations.append(Finding("R9", gid, f"exemption '{ct}' has no derivation"))
                if not isinstance(ex.get("demotion"), str) or not ex["demotion"].strip():
                    violations.append(Finding("R9", gid, f"exemption '{ct}' has no demotion candidate"))

        site_map: dict[tuple[str, int], EmissionSite] = {(s.file, s.line): s for s in semantic_by_guard.get(gid, ())}
        markers = entry.get("sites")
        markers_ok = True
        if markers is not None:
            if not isinstance(markers, list) or not all(_is_site_marker(m) for m in markers):
                markers_ok = False
                violations.append(Finding("E1", gid, "sites must be a list of {file, match, within?} objects with non-empty strings"))
            else:
                for marker in markers:
                    if _rel_under_root(root_dir, root_dir / marker["file"]) is None:
                        violations.append(Finding("E1", gid, f"site marker file '{marker['file']}' is outside the repository"))
                        continue
                    hits = _resolve_legacy_marker(cache, marker, entry)
                    if not hits:
                        violations.append(Finding("E1", gid, f"site marker '{marker['match']}' in {marker['file']} matches no site"))
                    for h in hits:
                        if h.source_kind != "telemetry":
                            site_map.setdefault((h.file, h.line), EmissionSite(gid, h.file, h.line, "legacy_site", h.text))

        resolved = tuple(sorted(site_map.values(), key=lambda s: (s.file, s.line, s.source_kind)))
        emissions_by_guard[gid] = resolved
        if layer in _VALID_LAYERS and layer != "prose" and markers_ok and not resolved:
            violations.append(Finding("E1", gid, f"guard '{gid}' has zero live emission sites in runtime code"))

    for sem_site in all_semantic_sites:
        if sem_site.guard_id not in registered_ids:
            violations.append(Finding("E2", sem_site.guard_id, f"{sem_site.file}:{sem_site.line} emits unregistered semantic guard id '{sem_site.guard_id}'"))

    reg_cands = [r for r in cache.tracked_files if r.startswith(_REG_PREFIXES) and not _REG_SKIP_RE.search(r) and _REG_EXT_RE.search(r)]
    for extra in extra_registrations:
        if not isinstance(extra, str) or not extra.strip():
            continue
        norm_extra = _rel_under_root(root_dir, Path(extra)) if Path(extra).is_absolute() else (extra[2:] if extra.startswith("./") and len(extra) > 2 else extra)
        if norm_extra and norm_extra not in reg_cands:
            reg_cands.append(norm_extra)
    registrations_count = wired_paths_count = wiring_missing_count = 0
    for reg_rel in reg_cands:
        if not _is_existing_repo_file(root_dir, reg_rel):
            continue
        registrations_count += 1
        reg_txt = cache.text(reg_rel)
        if reg_txt is None:
            continue
        for raw_tok in sorted(set(_WIRED_TOKEN_RE.findall(reg_txt))):
            norm_tok = _normalize_wired_token(raw_tok)
            if norm_tok is not None:
                wired_paths_count += 1
                if not _is_existing_repo_file(root_dir, norm_tok):
                    wiring_missing_count += 1
                    missing_findings.append(Finding("W1", norm_tok, f"registration={reg_rel}", kind="missing"))

    retired_entries: list[dict[str, Any]] = []
    if ret_file.is_file():
        try:
            ret_parsed = json.loads(ret_file.read_text(encoding="utf-8"))
            if isinstance(ret_parsed, list):
                retired_entries = [r for r in ret_parsed if isinstance(r, dict)]
                if len(retired_entries) != len(ret_parsed):
                    violations.append(Finding("R1", "inventory", "retired changelog contains a non-object entry"))
            else:
                violations.append(Finding("R1", "inventory", f"retired changelog is not a JSON array: {ret_file}"))
        except (OSError, json.JSONDecodeError):
            violations.append(Finding("R1", "inventory", f"retired changelog is not valid JSON: {ret_file}"))

    retired_rel = _rel_under_root(root_dir, ret_file)
    retired_ids = [r["id"] for r in retired_entries if isinstance(r.get("id"), str) and r["id"]]
    grep_hits: dict[str, list[tuple[str, int, str]]] | None = None
    if cache.is_git_root and retired_ids:
        g_args = ["grep", "--untracked", "-I", "-n", "-z", "-F"]
        for rid_i in retired_ids:
            g_args.extend(["-e", rid_i])
        gp = _git(root_dir, *g_args, "--", ".")
        if gp.returncode in (0, 1):
            grep_hits = {rid_i: [] for rid_i in retired_ids}
            for row in gp.stdout.split("\n"):
                pts = row.split("\0", 2)
                if len(pts) == 3 and pts[1].isdigit():
                    ln_n = int(pts[1])
                    for rid_i in retired_ids:
                        if rid_i in pts[2]:
                            grep_hits[rid_i].append((pts[0], ln_n, pts[2]))

    retired_count = resurrected_count = 0
    for ret_entry in retired_entries:
        rid_raw = ret_entry.get("id")
        if not isinstance(rid_raw, str) or not rid_raw:
            violations.append(Finding("R1", "inventory", "retired entry has empty or non-string id"))
            continue
        rid = rid_raw
        retired_count += 1
        reason_raw = ret_entry.get("why") if ret_entry.get("why") is not None else ret_entry.get("reason")
        rtest_raw = ret_entry.get("retirement_test")
        if not isinstance(reason_raw, str) or not reason_raw.strip():
            violations.append(Finding("R1", rid, "retired entry has no reason"))
        rtest = rtest_raw if isinstance(rtest_raw, str) else ""
        if not isinstance(rtest_raw, str) or not rtest_raw.strip():
            violations.append(Finding("R1", rid, "retired entry has no retirement test"))
        elif not _is_existing_repo_file(root_dir, rtest):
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
        if not isinstance(aud_raw, int) or isinstance(aud_raw, bool):
            violations.append(Finding("R1", "inventory", f"audited '{aud_raw}' is not an integer"))
            audited = 0
        else:
            audited = aud_raw
        beyond_ret_raw = registry_obj.get("beyond_audit_retired")
        if beyond_ret_raw is not None and not isinstance(beyond_ret_raw, list):
            violations.append(Finding("R1", "inventory", "beyond_audit_retired is not a list"))
            beyond_ret_n = 0
        else:
            beyond_ret_n = len(beyond_ret_raw or [])
        beyond_act_raw = registry_obj.get("beyond_audit_active")
        if beyond_act_raw is not None and not isinstance(beyond_act_raw, list):
            violations.append(Finding("R1", "inventory", "beyond_audit_active is not a list"))
            beyond_act: list[Any] = []
        else:
            beyond_act = beyond_act_raw or []
        excluded_raw = registry_obj.get("excluded")
        if excluded_raw is not None and not isinstance(excluded_raw, list):
            violations.append(Finding("R1", "inventory", "excluded is not a list"))
            excluded_n = 0
        else:
            excluded_n = len(excluded_raw or [])
        for bid in beyond_act:
            if not isinstance(bid, str) or bid not in registered_ids:
                violations.append(Finding("R1", bid if isinstance(bid, str) and bid else "inventory", "beyond_audit_active names no registered guard"))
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
            if not isinstance(allow_obj, dict) or not isinstance(allow_obj.get("allowed"), list):
                violations.append(Finding("S5", "allowlist", f"allowlist is not an object with an allowed array: {allow_file}"))
            else:
                sv = allow_obj.get("schema_version", 1)
                if isinstance(sv, int) and not isinstance(sv, bool):
                    cur_schema = sv
                for row in allow_obj["allowed"]:
                    if isinstance(row, dict) and isinstance(row.get("id"), str) and isinstance(row.get("rule"), str):
                        pair = (row["id"], row["rule"])
                        allowed_pairs.add(pair)
                        allowed_ordered.append(pair)
                    else:
                        violations.append(Finding("S5", "allowlist", "allowlist contains a malformed entry"))
        except (OSError, json.JSONDecodeError):
            violations.append(Finding("S5", "allowlist", f"allowlist is not valid JSON: {allow_file}"))

    allowlisted_count = 0
    unallowlisted: list[Finding] = []
    seen_pairs: set[tuple[str, str]] = set()
    for f in violations:
        pair = (f.subject_id, f.rule)
        seen_pairs.add(pair)
        if pair in allowed_pairs and f.rule != "S5":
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
    cmp_ok = base_proc.returncode == 0
    if cmp_ok:
        try:
            b_obj = json.loads(base_proc.stdout)
            if not isinstance(b_obj, dict) or not isinstance(b_obj.get("guards"), list):
                cmp_ok = False
            else:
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

    matched_touched = any(f.subject_id in touched_ids for f in unallowlisted)
    if emit_touched_telemetry:
        _emit_touched_event("error" if not cmp_ok else ("deny" if matched_touched else "allow"), cmp_ok, base_ref)

    changed_files = set(_git(root_dir, "diff", "--name-only", "-z", base_ref, "--").stdout.split("\0"))
    changed_files.update(_git(root_dir, "ls-files", "-z", "--others", "--exclude-standard").stdout.split("\0"))
    changed_files.discard("")
    runtime_changed = any(c in runtime_rels or c.startswith(tuple(f"{d}/" for d in _RUNTIME_DIRS)) for c in changed_files)

    guard_refs: dict[str, set[str]] = {}
    for entry in guards:
        gid = entry.get("id")
        if isinstance(gid, str) and gid:
            refs = set(_guard_module_files(entry))
            if isinstance(entry.get("sites"), list):
                refs.update(m["file"] for m in entry["sites"] if isinstance(m, dict) and isinstance(m.get("file"), str))
            refs.update(s.file for s in emissions_by_guard.get(gid, ()))
            guard_refs[gid] = refs

    scoped: list[Finding] = []
    if not cmp_ok:
        scoped.append(Finding("R1", "guard-lint-touched-registry", f"touched-registry comparison against '{base_ref}' failed; no touched guard is cleared"))
    for f in unallowlisted:
        # fm-guard: guard-lint-touched-registry
        if f.rule in ("E2", "S5") or f.subject_id in touched_ids or (f.rule == "E1" and (runtime_changed or bool(guard_refs.get(f.subject_id, set()) & changed_files))):
            scoped.append(f)

    allow_rel = _rel_under_root(root_dir, allow_file) or "docs/guards/lint-allowlist.json"
    b_allow = _git(root_dir, "show", f"{base_ref}:{allow_rel}")
    if b_allow.returncode == 0:
        try:
            ba_obj = json.loads(b_allow.stdout)
            if isinstance(ba_obj, dict) and isinstance(ba_obj.get("schema_version", 1), int) and not isinstance(ba_obj.get("schema_version", 1), bool) and ba_obj.get("schema_version", 1) >= 2:
                if cur_schema < 2:
                    scoped.append(Finding("S5", "allowlist", "schema_version dropped below 2, which would unseal the burn-down list"))
                b_pairs = {
                    (r["id"], r["rule"])
                    for r in (ba_obj.get("allowed") if isinstance(ba_obj.get("allowed"), list) else ())
                    if isinstance(r, dict) and isinstance(r.get("id"), str) and isinstance(r.get("rule"), str)
                }
                for aid, arule in allowed_ordered:
                    if (aid, arule) not in b_pairs:
                        scoped.append(Finding("S5", aid, f"allowlist entry {arule} is not in {base_ref}; the allowlist may only shrink"))
        except json.JSONDecodeError:
            pass

    scoped.extend(missing_findings)
    scoped.extend(resurrected_findings)
    ok_t = cmp_ok and not scoped
    return AuditReport(mode, ok_t, 0 if ok_t else 1, guards_count, tuple(scoped), allowlisted_count, (), emissions_by_guard, registrations_count, wired_paths_count, wiring_missing_count, registry_missing_count, retired_count, resurrected_count, inventory)


def tag_legacy_sites(root: Path, *, registry_path: Path | None = None, dry_run: bool = False) -> dict[str, int]:
    root_dir = Path(root).resolve()
    reg_file = Path(registry_path) if registry_path is not None else root_dir / "docs/guards/registry.json"
    registry_obj = json.loads(reg_file.read_text(encoding="utf-8"))
    cache = _RepoCache(root_dir)
    extra_f: list[str] = []
    for e in registry_obj.get("guards", []):
        if isinstance(e, dict):
            extra_f.extend(_guard_module_files(e))
            if isinstance(e.get("sites"), list):
                extra_f.extend(m["file"] for m in e["sites"] if isinstance(m, dict) and isinstance(m.get("file"), str) and m["file"])
    runtime_rels = _runtime_files(cache, extra_f)

    existing_sem: dict[str, list[EmissionSite]] = {}
    for rel in runtime_rels:
        txt = cache.text(rel)
        if txt is not None:
            for s in _scan_semantic_file(cache, rel, cache.lines(rel), txt):
                if s.source_kind == "semantic":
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
        if len(markers) > 1 or existing_sem.get(gid):
            continue
        can_migrate, targets = True, []
        for m in markers:
            if not _is_site_marker(m):
                can_migrate = False
                break
            hits = _resolve_legacy_marker(cache, m, entry)
            if not hits or any(h.source_kind == "telemetry" for h in hits):
                can_migrate = False
                break
            for h in hits:
                flines = cache.lines(h.file)
                ins = h.line
                while ins > 1 and _ends_with_unescaped_backslash(flines[ins - 2]):
                    ins -= 1
                if h.file not in safe_by_file:
                    safe_by_file[h.file] = _comment_safe_lines(cache, h.file, flines, _file_kind(h.file, flines[0] if flines else ""))
                if (ins == 1 and flines and flines[0].startswith("#!")) or not (1 <= ins <= len(safe_by_file[h.file]) and safe_by_file[h.file][ins - 1]):
                    can_migrate = False
                    break
                targets.append((_rel_under_root(root_dir, root_dir / h.file) or h.file, ins))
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
        for rel, lmap in sorted(pending.items()):
            first = cache.lines(rel)[:1]
            prefix = "//" if _file_kind(rel, first[0] if first else "") == "js" else "#"
            orig = (root_dir / rel).read_bytes().split(b"\n")
            for ln in sorted(lmap.keys(), reverse=True):
                ref = orig[ln - 1]
                indent = ref[: len(ref) - len(ref.lstrip(b" \t"))]
                orig.insert(ln - 1, indent + f"{prefix} fm-guard: {', '.join(lmap[ln])}".encode("utf-8"))
            (root_dir / rel).write_bytes(b"\n".join(orig))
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
