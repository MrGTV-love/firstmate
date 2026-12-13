#!/usr/bin/env python3
"""fm-correct-lint.py - block recurring quality, boundary, and coupling mistakes.

Enforces recurring mistake classes found in Firstmate PR reviews, with error
messages that name the exact fix:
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
  6-7. Parser-over-regex (diff-ratchet): sed/awk/grep in bin/*.sh, bin/backends/*.sh matching a JSON
     "key": (shell-json-key) or given a literal .json/.yaml/.yml/.toml operand (shell-data-file); re.compile/
     search/match/findall/fullmatch/finditer/sub in bin/*.py, ci/*.py with a literal JSON key (python-json-key),
     HTML tag (python-html-tag), or Python syntax (python-syntax) pattern. A reasoned real comment on the finding
     line, start line, or comment-only line above allows one site; a marker without a non-empty reason= is a
     finding (allow-regex-parse): # correct-lint: allow-regex-parse reason=<why>
     Best-effort tripwire: aliased or dynamic patterns, tools behind variables, eval, or rg, heredoc-embedded
     scripts, and other globs are disclosed misses.

Usage:
  fm-correct-lint.py [--root DIR] [--base REF] [--today YYYY-MM-DD] [-h|--help]

Exit: 0 clean; 1 violation; 2 usage or git error.
"""
from __future__ import annotations

import argparse
import ast
import codecs
import datetime
import io
import itertools
import os
import re
import subprocess
import sys
import tokenize
from pathlib import Path
from types import SimpleNamespace
from typing import NamedTuple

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
# Parser-over-regex checks (6 and 7).
# WS_RUN_RE spans regex text matching only whitespace: blanks, escapes, all-blank [...] or groups, quantified (BRE or ERE).
REGEX_QUANT = r"(?:\\?[*+?]|\\?\{[0-9,]*\\?\})*"
WS_CHAR = r"\\?[ \t]|\\(?:[stnrfvh]|x(?:20|0[9A-Da-d]))"
WS_ATOM = rf"(?:{WS_CHAR}|\[(?:{WS_CHAR}|\[:(?:space|blank):\])+\]){REGEX_QUANT}"
WS_RUN_RE = re.compile(rf"(?:{WS_ATOM}|\((?:\?:)?{WS_ATOM}(?:\|?{WS_ATOM})*\){REGEX_QUANT})*")
HTML_OPEN_RE = re.compile(r"(?<!\?P)(?<!\\g)(?<!\(\?)<(?P<slash>\\?/[?*]?)?"
                          r"(?P<name>[A-Za-z][A-Za-z0-9-]*|\[(?:a-z|A-Z)|\\w)")
HTML_CLOSE_RE = re.compile(r"(?:\\[^>]|\[[^\]>]*\]|\(\?P<\w+>|[^<>\[\\])*(?:\[\^[^\]>]*)?(?<![-=])\\?>")  # or [^>]
HTML_ATTR_RE = re.compile(rf"[^<>\s\\]*{WS_ATOM}[\w:-]+(?:{WS_ATOM})?=")
# A left operand before `<`: a word character or a class of them (cpu<, \w+<, [a-z]+<), not an escape such as \b or \s.
COMPARE_LHS_RE = re.compile(r"(?:(?<!\\)\w|\\[wd]|\[(?:\\[wd]|[\w.-])+\])(?:[*+?]|\{[\d,]*\})?\)?$")
# Elements whose bare opener (<div) is markup; names that are also ordinary words (time, data) need more evidence.
HTML_ELEMENTS = frozenset("""a abbr article aside audio b blockquote body br button canvas div dl em fieldset figure footer
    form h1 h2 h3 h4 h5 h6 head header hr html i iframe img input label li link meta nav noscript ol option p pre script
    section select span strong style svg table tbody td textarea tfoot th thead title tr ul video""".split())
SHELL_OPS = ("&&", "||", ";;", "|&", ">>", "<<<", "<<-", "<<", "&>", ">&", "<&", "|", "&", ";", "(", ")", "<", ">")
SHELL_SEPS = frozenset({"\n", "&&", "||", ";;", "|&", "|", "&", ";", "(", ")"})
SHELL_PREFIXES = frozenset("! { if then do else elif while until time command exec nohup env sudo xargs".split())
AWKS = frozenset({"awk", "gawk", "mawk", "nawk"})
REGEX_TOOLS = AWKS | {"sed", "gsed", "grep", "egrep", "fgrep", "ggrep"}
AWK_EXPR_KEYWORDS = frozenset({"print", "printf", "return", "exit", "else", "do", "case"})
DATA_EXTS = (".json", ".yaml", ".yml", ".toml")
RE_FUNCS = frozenset({"compile", "search", "match", "findall", "fullmatch", "finditer", "sub"})
HEREDOC_DELIM_RE = re.compile(r"[ \t]*([^ \t\n;|&<>()]*)")
ALLOW_MARK_RE = re.compile(r"correct-lint:\s*allow-regex-parse\b")
ALLOW_OK_RE = re.compile(r"correct-lint:\s*allow-regex-parse\s+reason=\S")
REGEX_REMEDIES = {"shell-json-key": "extract JSON fields with jq or python3 -c 'import json'",
                  "shell-data-file": "read JSON/YAML/TOML with jq or python3 -c 'import json' (yaml, tomllib)",
                  "python-json-key": "parse with json (yaml.safe_load or tomllib for YAML/TOML)",
                  "python-html-tag": "parse markup with html.parser", "python-syntax": "parse Python with ast.parse"}


def git_changed_lines(root: Path, base_ref: str, rel_paths: list[str]) -> dict[str, set[int]]:
    """Return {rel_path: set(1-based added/modified line numbers)} vs base_ref + working tree.

    Pinned diff options keep user config from hiding a line; an unreadable file maps to an empty set."""
    if not rel_paths:
        return {}
    git = ["git", "-c", "core.quotepath=off", "-C", str(root)]

    def run(*args: str) -> subprocess.CompletedProcess:
        return subprocess.run([*git, *args], capture_output=True, encoding="utf-8", errors="surrogateescape")

    def ls_files(*flags: str) -> list[str]:
        proc = run("ls-files", "-z", *flags, "--", *rel_paths)
        return [r for r in proc.stdout.split("\0") if r and (root / r).is_file()] if proc.returncode == 0 else []

    untracked = ls_files("--others", "--exclude-standard")
    changed: dict[str, set[int]] = {r: set() for r in ls_files() + untracked if not os.access(root / r, os.R_OK)}
    proc = run("diff", "-U0", "--no-color", "--text", "--no-ext-diff", "--no-textconv", "--src-prefix=a/",
               "--dst-prefix=b/", base_ref, "--", *rel_paths, *(f":(exclude,literal){r}" for r in changed))
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr.strip() or f"git diff failed (rc={proc.returncode})")
    current_file, in_header = None, False
    for line in proc.stdout.split("\n"):
        if line.startswith("diff --git "):
            current_file, in_header = None, True
        elif in_header and line.startswith("+++ "):
            path = line[4:]
            if len(path) > 1 and path[0] == path[-1] == '"':  # C-quoted; git's escapes are a subset of Python's
                path = codecs.escape_decode(path[1:-1].encode("utf-8", "surrogateescape"))[0].decode("utf-8", "surrogateescape")
            current_file = path[2:] if path.startswith("b/") else None
        elif line.startswith("@@ "):
            in_header = False
            m = re.search(r"\+(\d+)(?:,(\d+))?", line)
            count = int(m.group(2)) if m and m.group(2) is not None else 1
            if current_file and m and count > 0:
                changed.setdefault(current_file, set()).update(range(int(m.group(1)), int(m.group(1)) + count))
    for rel in (r for r in untracked if r not in changed):
        changed[rel] = set(range(1, len((root / rel).read_text(encoding="utf-8", errors="replace").splitlines()) + 1))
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


class Word(NamedTuple):
    """A shell word with quotes removed; char_lines[i] is the source line of text[i]."""
    text: str
    line: int
    is_op: bool
    char_lines: tuple[int, ...]


def json_key_pattern(text: str) -> tuple[int, int] | None:
    """Span from a quoted single-line key's opening quote through the colon after it, or None."""
    q = text.find('"')
    while q != -1 and (close := text.find('"', q + 1)) != -1:
        body = text[q + 1:close - (text[close - 1] == "\\")]  # a trailing backslash allows \"key\"
        j = WS_RUN_RE.match(text, close + 1 + (text[close + 1:close + 2] == ")")).end()  # ("key") is a closed group
        if body and "\n" not in body and body[0] not in " \t" and body[-1] not in " \t" and text[j:j + 2].lstrip("\\")[:1] == ":":
            return (q, j)
        q = close
    return None


def html_tag_pattern(text: str) -> tuple[int, int] | None:
    """Span of a tag opener with evidence of markup: a slash, a later `>`, an attribute, a name class, or a known element.
    A `<` after a left operand compares (cpu<limit) unless a slash or its own `>` closes a tag."""
    for m in HTML_OPEN_RE.finditer(text):
        lt, end, close = m.start(), m.end(), HTML_CLOSE_RE.match(text, m.end())
        compares = COMPARE_LHS_RE.search(text, max(0, lt - 40), lt)
        if m["slash"] or close and (not compares or close.end() == end + 1 or not text[close.end() - 2].isalnum()) or (
                not compares and (not m["name"][0].isalpha() or m["name"].lower() in HTML_ELEMENTS or HTML_ATTR_RE.match(text, end))):
            return (lt, end - 1)
    return None


def python_syntax_pattern(text: str) -> tuple[int, int] | None:
    """Span of def/class/import at a word start then whitespace (after any `)` or `|alt`), or isinstance(."""
    for kw in ("def", "class", "import", "isinstance"):
        for k in (k for k in range(len(text)) if text.startswith(kw, k)):
            prev, e = text[k - 1:k], k + len(kw)
            if (prev.isalnum() or prev == "_") and text[k - 2:k - 1] != "\\":  # \b and friends count as a boundary
                continue
            while kw != "isinstance" and text[e:e + 1] in (")", "|"):
                alt, e = text[e] == "|", e + 1
                while alt and (text[e:e + 1].isalnum() or text[e:e + 1] == "_"):
                    e += 1
            opener = next((o for o in ("(", "\\(") if text.startswith(o, e)), "")
            end = e + len(opener) if kw == "isinstance" else WS_RUN_RE.match(text, e).end()
            if end > e:
                return (k, end - 1)
    return None


def awk_literals(prog: str, unterminated: list[int] | None = None) -> list[tuple[str, list[int]]]:
    """Return (content, offsets into prog) for each string literal (unescaped) and regex literal; as in awk's grammar,
    '/' divides only after an operand-ending token (a name other than an expression keyword, a number, a literal,
    ']', '++', '--', or a ')' not closing an if/while/for header), and an unescaped newline ends the statement."""
    out: list[tuple[str, list[int]]] = []
    i, n, operand, word, parens = 0, len(prog), False, "", []
    while i < n:
        c = prog[i]
        if (c == "\\" and prog[i + 1:i + 2] == "\n") or (c.isspace() and c != "\n"):
            i += 2 if c == "\\" else 1
            continue
        elif c == "\n":
            operand, i = False, i + 1
        elif c == "#":
            i = prog.find("\n", i) if "\n" in prog[i:] else n
        elif c == '"' or (c == "/" and not operand):
            start, i, content, offs, class_at = i, i + 1, [], [], -1  # class_at: first member of a bracket expression
            while i < n and prog[i] != "\n" and (prog[i] != c or class_at != -1):
                width = 1
                if prog[i] == "\\" and i + 1 < n:
                    width = 2
                    if c == '"' and prog[i + 1] in '"\\/\n':
                        if prog[i + 1] != "\n":
                            content.append(prog[i + 1])
                            offs.append(i + 1)
                        i += 2
                        continue
                elif c == "/" and class_at == -1 and prog[i] == "[":
                    width = 2 if prog[i + 1:i + 2] == "^" else 1
                    class_at = i + width
                elif class_at != -1 and prog[i:i + 2] == "[:" and prog.find(":]", i) != -1:
                    width = prog.find(":]", i) + 2 - i
                elif prog[i] == "]" and class_at != -1 and i != class_at:
                    class_at = -1
                content.extend(prog[i:i + width])
                offs.extend(range(i, i + width))
                i += width
            if unterminated is not None and prog[i:i + 1] != c:
                unterminated.append(start)
            i += int(prog[i:i + 1] == c)
            out.append(("".join(content), offs))
            operand = True
        elif c.isalnum() or c in "_.":
            start = i
            while i < n and (prog[i].isalnum() or prog[i] in "_."):
                i += 1
            word = prog[start:i]
            operand = word not in AWK_EXPR_KEYWORDS
            continue
        elif prog[i:i + 2] in ("++", "--"):
            operand, i = True, i + 2
        else:
            if c == "(":
                parens.append(word in ("if", "while", "for"))
            # A ')' closing an if/while/for header starts a statement, so a '/' after it opens a regex.
            operand = c == "]" or (c == ")" and not (parens and parens.pop()))
            i += 1
        word = ""
    return out


def awk_json_key(prog: str) -> tuple[int, int] | None:
    """Span (offsets into prog) of the first JSON-key shape inside an awk string or regex literal."""
    for content, offs in awk_literals(prog):
        span = json_key_pattern(content)
        if span is not None:
            return (offs[span[0]], offs[span[1]])
    return None


def shell_commands(src: str) -> tuple[list[list[Word]], dict[int, str]]:
    """Lex a shell file into token streams and {line: comment}, never raising: each $(...), $((...)), and backtick
    body is its own stream (also inside double quotes), '#' comments only at a word start, heredoc bodies skipped."""
    streams: list[list[Word]] = []
    comments: dict[int, str] = {}
    heredocs: list[tuple[str, bool]] = []  # (delimiter, strip leading tabs) awaiting the next newline
    src = src if src.endswith("\n") else src + "\n"  # so every find("\n") below succeeds
    i, n, line = 0, len(src), 1

    def frame(kind: str) -> SimpleNamespace:  # modes: this frame's open quotes, "sq" or "dq"
        return SimpleNamespace(kind=kind, words=[], chars=[], lines=[], start=0, quoted=False, depth=0, modes=[])

    def add(f: SimpleNamespace, chars: str) -> None:
        f.start = f.start or line
        f.chars.extend(chars)
        f.lines.extend([line] * len(chars))

    def flush(f: SimpleNamespace) -> None:
        if f.chars or f.quoted:
            f.words.append(Word("".join(f.chars), f.start, False, tuple(f.lines)))
        f.chars, f.lines, f.start, f.quoted = [], [], 0, False

    frames = [frame("")]
    while i < n:
        c, f = src[i], frames[-1]
        m = f.modes[-1] if f.modes else ""
        if m == "sq":
            if c == "'":
                f.modes.pop()
            else:
                add(f, c)
        elif c == "\\" and i + 1 < n:  # \-newline continues; inside double quotes only \" \\ \$ \` escape
            if src[i + 1] != "\n":
                add(f, src[i:i + 2] if m == "dq" and src[i + 1] not in '"\\$`' else src[i + 1])
            line, i = line + (src[i + 1] == "\n"), i + 2
            continue
        elif m == "dq" and c == '"':
            f.modes.pop()
        elif (c == "`" and f.kind == "`") or (c == ")" and not m and f.kind[:2] == "$(" and not f.depth
                                              and src.startswith(")" * (len(f.kind) - 1), i)):
            flush(f)
            streams.append(frames.pop().words)
            i += max(0, len(f.kind) - 2)  # "$((" closes on "))"
        elif c == "`" or src.startswith("$(", i):  # in "$((" arithmetic, << is a shift, not a heredoc
            kind = c if c == "`" else src[i:i + 3] if src.startswith("$((", i) else "$("
            add(f, "_")
            frames.append(frame(kind))
            i += len(kind)
            continue
        elif m == "dq":
            add(f, c)
        elif c in "'\"":
            f.quoted, f.start = True, f.start or line
            f.modes.append("sq" if c == "'" else "dq")
        elif c == "#" and not f.chars and not f.quoted:
            end = src.find("\n", i)
            comments[line], i = src[i:end], end
            continue
        elif c in " \t":
            flush(f)
        elif c == "\n":
            flush(f)
            f.words.append(Word("\n", line, True, (line,)))
            for delim, strip in heredocs:  # skip each pending heredoc body through its delimiter line
                while i + 1 < n:
                    end = src.find("\n", i + 1)
                    body, i, line = src[i + 1:end], end, line + 1
                    if (body.lstrip("\t") if strip else body) == delim:
                        break
            heredocs = []
        elif c in "&|;()<>":
            tok = next(o for o in SHELL_OPS if src.startswith(o, i))
            flush(f)
            f.depth = f.depth + 1 if tok == "(" else max(0, f.depth - (tok == ")"))
            f.words.append(Word(tok, line, True, (line,) * len(tok)))
            i += len(tok)
            if tok in ("<<", "<<-") and f.kind != "$((":
                mt = HEREDOC_DELIM_RE.match(src, i)
                delim, i = mt.group(1).replace("'", "").replace('"', "").replace("\\", ""), mt.end()
                heredocs.extend([(delim, tok == "<<-")] if delim else [])
                f.words.append(Word(delim, line, False, (line,) * len(delim)))  # the redirection's target word
            continue
        else:
            add(f, c)
        line += c == "\n"
        i += 1
    for f in reversed(frames):
        flush(f)
        streams.append(f.words)
    return streams, comments


def regex_parse_allowance(comments: dict[int, str], lines: list[str], finding_line: int, start_line: int) -> bool:
    """True when a real comment on the finding line, start line, or comment-only line above holds a reasoned marker."""
    above = start_line - 1 if start_line - 1 in comments and lines[start_line - 2].lstrip().startswith("#") else 0
    return any(ALLOW_OK_RE.search(comments.get(ln, "")) for ln in (finding_line, start_line, above))


def _malformed_allows(rel: str, comments: dict[int, str], touched: set[int]) -> list[str]:
    """Findings for touched comments whose allow-regex-parse marker lacks a non-empty reason=."""
    return [f"{rel}:{ln}: allow-regex-parse: {text.strip()[:60]}; allow-regex-parse needs reason=<why>, as in "
            "# correct-lint: allow-regex-parse reason=<why>" for ln, text in sorted(comments.items())
            if ln in touched and ALLOW_MARK_RE.search(text) and not ALLOW_OK_RE.search(text)]


def _regex_finding(rel: str, line: int, cls: str, match: str) -> str:
    return (f"{rel}:{line}: {cls}: {' '.join(match.split())[:60]}; {REGEX_REMEDIES[cls]} instead of a regex, "
            "or add # correct-lint: allow-regex-parse reason=<why>")


def check_shell_regex_parse(root: Path, changed_shell: dict[str, set[int]]) -> list[str]:
    findings: list[str] = []
    for rel, touched in sorted(changed_shell.items()):
        if not (root / rel).is_file():
            continue
        src = (root / rel).read_text(encoding="utf-8", errors="replace")
        streams, comments = shell_commands(src)
        findings.extend(_malformed_allows(rel, comments, touched))
        for seg in (list(g) for s in streams for sep, g in itertools.groupby(s, lambda w: w.is_op and w.text in SHELL_SEPS)
                    if not sep):
            idx = 0  # skip redirections with their targets, NAME=value assignments, and prefix words
            while idx < len(seg) and (seg[idx].is_op or seg[idx].text in SHELL_PREFIXES or "=" in seg[idx].text
                                      and seg[idx].text.partition("=")[0].replace("_", "a").isalnum()):
                idx += 2 if seg[idx].is_op else 1
            tool = seg[idx].text.rsplit("/", 1)[-1] if idx < len(seg) else ""
            if tool not in REGEX_TOOLS:
                continue
            cmd, skip, program_seen, takes_arg = seg[idx], False, False, False
            for w in seg[idx + 1:]:
                if w.is_op or skip:  # output redirect and heredoc targets are not operands; a '<' input is
                    skip = w.is_op and w.text != "<"
                    continue
                # awk's program is its first operand that is not an option or the argument of -F, -v, or -f.
                is_program = tool in AWKS and not program_seen and not takes_arg and (w.text == "-" or w.text[:1] != "-")
                if tool in AWKS and not program_seen:
                    program_seen = is_program or (not takes_arg and w.text == "-f")
                    takes_arg = not takes_arg and w.text in ("-F", "-v", "-f")
                span, cls = awk_json_key(w.text) if is_program else json_key_pattern(w.text), "shell-json-key"
                if span is None and not w.text.startswith("-") and "$" not in w.text.rsplit("/", 1)[-1] and (
                        w.text.lower().endswith(DATA_EXTS)):
                    span, cls = (0, len(w.text) - 1), "shell-data-file"
                if span is None or (touched.isdisjoint(w.char_lines[span[0]:span[1] + 1]) and cmd.line not in touched):
                    continue
                if not regex_parse_allowance(comments, src.split("\n"), w.char_lines[span[0]], cmd.line):
                    findings.append(_regex_finding(rel, w.char_lines[span[0]], cls, w.text[span[0]:span[1] + 1]))
    return findings


def check_python_regex_parse(root: Path, changed_py: dict[str, set[int]]) -> list[str]:
    findings: list[str] = []
    classes = (("python-json-key", json_key_pattern), ("python-html-tag", html_tag_pattern),
               ("python-syntax", python_syntax_pattern))
    for rel, touched in sorted(changed_py.items()):
        if not (root / rel).is_file():
            continue
        src = (root / rel).read_text(encoding="utf-8", errors="replace")
        try:
            tree = ast.parse(src)
            tokens = tokenize.generate_tokens(io.StringIO(src).readline)
            comments = {t.start[0]: t.string for t in tokens if t.type == tokenize.COMMENT}
        except (SyntaxError, ValueError, tokenize.TokenError) as exc:
            findings.append(f"{rel}:{getattr(exc, 'lineno', None) or 1}: cannot parse Python to check regex parsing "
                            f"({type(exc).__name__}: {exc}); fix the file so ast.parse accepts it")
            continue
        findings.extend(_malformed_allows(rel, comments, touched))
        for node in ast.walk(tree):
            fn = getattr(node, "func", None)
            if not (isinstance(node, ast.Call) and isinstance(fn, ast.Attribute) and isinstance(fn.value, ast.Name)
                    and fn.value.id == "re" and fn.attr in RE_FUNCS):
                continue
            pat = node.args[0] if node.args else next((k.value for k in node.keywords if k.arg == "pattern"), None)
            if not (isinstance(pat, ast.Constant) and isinstance(pat.value, (str, bytes))):
                continue
            if touched.isdisjoint(range(node.lineno, (node.end_lineno or node.lineno) + 1)):
                continue
            text = pat.value.decode("latin-1") if isinstance(pat.value, bytes) else pat.value
            for cls, classify in classes:
                span = classify(text)
                if span is not None and not regex_parse_allowance(comments, src.split("\n"), pat.lineno, node.lineno):
                    findings.append(_regex_finding(rel, pat.lineno, cls, text[span[0]:span[1] + 1]))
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
    for changed in (changed_shell, changed_py):  # fail closed: an unreadable touched file cannot be proven clean
        for rel in [r for r in changed if (root / r).is_file() and not os.access(root / r, os.R_OK)]:
            del changed[rel]
            findings.append(f"{rel}:1: cannot read this touched file, so no check can prove it clean; make it readable")
    findings.extend(check_bash32_empty_array(root, changed_shell))
    findings.extend(check_strict_int_json(root, changed_py))
    findings.extend(check_shell_regex_parse(root, changed_shell))
    findings.extend(check_python_regex_parse(root, changed_py))
    findings.extend(check_protected_classes_alignment(root))
    findings.extend(check_review_runner_no_shell_tools(root))
    findings.extend(check_no_heavy_pr_matrix_workflow(root, today))

    if findings:
        for item in findings:
            print(f"fm-correct-lint: {item}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
