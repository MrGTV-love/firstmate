from __future__ import annotations
"""fm_correct_merge_lint.py - direct gh/gh-axi pr merge detection for fm-correct-lint.py.

Extracted from bin/fm-correct-lint.py with zero behavioral changes.
"""

import ast
import os
import re
import shlex
from pathlib import Path

_GH_VALUE_FLAGS = frozenset({
    "-R", "--repo", "-H", "--hostname", "-q", "--jq", "-t", "--template",
    "-F", "-f", "-X", "--method", "--header", "--input",
    "-b", "--body", "--body-file", "--subject", "--match-head-commit",
    "--author-email", "--title", "--base", "--head",
})
_SHELL_SEPARATORS = frozenset({";", "&&", "||", "|", "&", "\n", "(", ")", "{", "}"})
_SHELL_KEYWORDS = frozenset({"if", "then", "elif", "else", "do", "while", "until", "!", "{"})
_ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
_HEREDOC_START_RE = re.compile(r"""<<-?\s*(?:'([^']+)'|"([^"]+)"|(\\?)([A-Za-z0-9_.-]+))""")
_SHELL_HEREDOC_INTERPS = frozenset({"sh", "bash", "dash", "zsh", "ksh", "ash", "eval", "source", "."})


def _classify_heredoc_consumer(command_text: str) -> str:
    """Return 'shell', 'python', or 'data' for the command pipeline consuming a heredoc."""
    try:
        lex = shlex.shlex(command_text, posix=True, punctuation_chars=";&|()")
        lex.whitespace = " \t\r"
        lex.whitespace_split = False
        lex.commenters = "#"
        raw_tokens = list(lex)
    except ValueError:
        raw_tokens = re.findall(r"&&|\|\||[;&|(){}]|\"[^\"]*\"|'[^']*'|[^\s;&|(){}]+", command_text.split("#", 1)[0])
    segments: list[list[str]] = []
    cur: list[str] = []
    for tok in raw_tokens:
        if tok in _SHELL_SEPARATORS:
            if cur:
                segments.append(cur)
                cur = []
        else:
            cur.append(tok)
    if cur:
        segments.append(cur)
    kind = "data"
    for seg in segments:
        idx, n = 0, len(seg)
        while idx < n:
            t = _strip_quotes(seg[idx])
            if not t or t in _SHELL_KEYWORDS or _ENV_ASSIGN_RE.match(t):
                idx += 1
                continue
            base = os.path.basename(t)
            if base in ("command", "exec", "nohup", "time", "builtin"):
                idx += 1
                while idx < n and seg[idx].startswith("-"):
                    opt = _strip_quotes(seg[idx])
                    idx += 1
                    if opt == "--" or ("v" in opt.lower() and base == "command"):
                        break
                continue
            if base in ("env", "sudo", "timeout"):
                idx += 1
                while idx < n and (_strip_quotes(seg[idx]).startswith("-") or _ENV_ASSIGN_RE.match(_strip_quotes(seg[idx]))):
                    opt = _strip_quotes(seg[idx])
                    idx += 2 if opt in ("-u", "-C", "-S", "-g", "-h", "-p", "-r", "-t", "-k", "-s", "--kill-after", "--signal") else 1
                if base == "timeout" and idx < n:
                    idx += 1
                continue
            if base in _SHELL_HEREDOC_INTERPS:
                return "shell"
            if base == "python" or base.startswith("python3"):
                kind = "python"
            break
    return kind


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
        lex.whitespace = " \t\r"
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
        if left is not None or right is not None:
            return (left if left is not None else "__VAR__") + (right if right is not None else "__VAR__")
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Mod):
        left = _extract_const_str(node.left, str_bindings)
        if left is not None:
            return left
    return None


def _extract_const_seq(node: ast.AST, str_bindings: dict[str, str], seq_bindings: dict[str, list[str]]) -> list[str] | None:
    if isinstance(node, (ast.List, ast.Tuple)):
        out: list[str] = []
        for elt in node.elts:
            if isinstance(elt, ast.Starred):
                sub = _extract_const_seq(elt.value, str_bindings, seq_bindings)
                out.extend(sub if sub is not None else ["__VAR__"])
            else:
                s = _extract_const_str(elt, str_bindings)
                out.append(s if s is not None else "__VAR__")
        return out
    if isinstance(node, ast.Name) and node.id in seq_bindings:
        return list(seq_bindings[node.id])
    if isinstance(node, ast.Subscript) and isinstance(node.slice, ast.Slice):
        if node.slice.lower is None and node.slice.upper is None and node.slice.step is None:
            base_seq = _extract_const_seq(node.value, str_bindings, seq_bindings)
            if base_seq is not None:
                return list(base_seq)
    if isinstance(node, ast.Call):
        if isinstance(node.func, ast.Name) and node.func.id in ("list", "tuple") and len(node.args) == 1:
            base_seq = _extract_const_seq(node.args[0], str_bindings, seq_bindings)
            if base_seq is not None:
                return list(base_seq)
        if isinstance(node.func, ast.Attribute) and node.func.attr == "copy" and not node.args:
            base_seq = _extract_const_seq(node.func.value, str_bindings, seq_bindings)
            if base_seq is not None:
                return list(base_seq)
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        left = _extract_const_seq(node.left, str_bindings, seq_bindings)
        right = _extract_const_seq(node.right, str_bindings, seq_bindings)
        if left is not None or right is not None:
            return (left if left is not None else ["__VAR__"]) + (right if right is not None else ["__VAR__"])
    return None


def _scan_python_ast_for_direct_merge(
    rel: str,
    src: str,
    touched_lines: set[int],
    findings: list[str],
    line_offset: int = 0,
) -> None:
    try:
        tree = ast.parse(src, filename=rel)
    except (SyntaxError, ValueError) as exc:  # a NUL byte is a ValueError before Python 3.12, and never has a line
        lineno = getattr(exc, "lineno", None)
        err_ln = (lineno or 1) + line_offset
        if line_offset == 0 or lineno is None or err_ln in touched_lines:
            findings.append(
                f"{rel}:{err_ln}: cannot parse Python AST to check for direct gh pr merge invocations: {exc}"
            )
        return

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

    def span_lines(node: ast.AST) -> set[int]:
        s_ln = getattr(node, "lineno", 0)
        if not s_ln:
            return set()
        e_ln = getattr(node, "end_lineno", 0) or s_ln
        return set(range(s_ln + line_offset, e_ln + line_offset + 1))

    def expr_lines_with_refs(node: ast.AST, v_l: dict[str, set[int]]) -> set[int]:
        lns = span_lines(node)
        for sub_n in ast.walk(node):
            if isinstance(sub_n, ast.Name) and sub_n.id in v_l:
                lns |= v_l[sub_n.id]
        return lns

    def scan_expr(expr: ast.AST, str_b: dict[str, str], seq_b: dict[str, list[str]], v_lines: dict[str, set[int]]) -> None:
        for sub in ast.iter_child_nodes(expr):
            if isinstance(sub, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                continue
            scan_expr(sub, str_b, seq_b, v_lines)
        if not isinstance(expr, ast.Call):
            return
        callee = resolve_callee(expr.func)
        if callee not in subprocess_fns:
            return
        start_ln = getattr(expr, "lineno", 0) + line_offset
        call_lines = expr_lines_with_refs(expr, v_lines)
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

    def scan_stmts(stmts: list[ast.stmt], str_b: dict[str, str], seq_b: dict[str, list[str]], v_lines: dict[str, set[int]]) -> None:
        for stmt in stmts:
            if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                for dec in getattr(stmt, "decorator_list", ()):
                    scan_expr(dec, str_b, seq_b, v_lines)
                scan_stmts(stmt.body, dict(str_b), dict(seq_b), {k: set(v) for k, v in v_lines.items()})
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
                new_lns = span_lines(stmt) | expr_lines_with_refs(val_node, v_lines)
                sval = _extract_const_str(val_node, str_b)
                if sval is not None:
                    str_b[target_name] = sval
                    seq_b.pop(target_name, None)
                    v_lines[target_name] = new_lns
                else:
                    lval = _extract_const_seq(val_node, str_b, seq_b)
                    if lval is not None:
                        seq_b[target_name] = lval
                        str_b.pop(target_name, None)
                        v_lines[target_name] = new_lns
                    else:
                        str_b.pop(target_name, None)
                        seq_b.pop(target_name, None)
                        v_lines.pop(target_name, None)
            elif (
                isinstance(stmt, ast.Assign)
                and len(stmt.targets) == 1
                and isinstance(stmt.targets[0], ast.Subscript)
                and isinstance(stmt.targets[0].value, ast.Name)
                and stmt.targets[0].value.id in seq_b
            ):
                tname = stmt.targets[0].value.id
                sl = stmt.targets[0].slice
                lst = list(seq_b[tname])
                mut_lns = set(v_lines.get(tname, set())) | span_lines(stmt) | expr_lines_with_refs(stmt.value, v_lines)
                idx_val: int | None = None
                if isinstance(sl, ast.Constant) and isinstance(sl.value, int) and not isinstance(sl.value, bool):
                    idx_val = sl.value
                elif (
                    isinstance(sl, ast.UnaryOp)
                    and isinstance(sl.op, ast.USub)
                    and isinstance(sl.operand, ast.Constant)
                    and isinstance(sl.operand.value, int)
                    and not isinstance(sl.operand.value, bool)
                ):
                    idx_val = -sl.operand.value
                if idx_val is not None and -len(lst) <= idx_val < len(lst):
                    lst[idx_val] = _extract_const_str(stmt.value, str_b) or "__VAR__"
                    seq_b[tname] = lst
                    v_lines[tname] = mut_lns
                elif isinstance(sl, ast.Slice) and sl.step is None:
                    rseq = _extract_const_seq(stmt.value, str_b, seq_b)
                    lo_ok = sl.lower is None or (isinstance(sl.lower, ast.Constant) and isinstance(sl.lower.value, int) and not isinstance(sl.lower.value, bool))
                    hi_ok = sl.upper is None or (isinstance(sl.upper, ast.Constant) and isinstance(sl.upper.value, int) and not isinstance(sl.upper.value, bool))
                    if rseq is not None and lo_ok and hi_ok:
                        lo_i = sl.lower.value if isinstance(sl.lower, ast.Constant) else None
                        hi_i = sl.upper.value if isinstance(sl.upper, ast.Constant) else None
                        lst[lo_i:hi_i] = rseq
                        seq_b[tname] = lst
                        v_lines[tname] = mut_lns
            elif isinstance(stmt, ast.AugAssign) and isinstance(stmt.target, ast.Name) and isinstance(stmt.op, ast.Add):
                tname = stmt.target.id
                mut_lns = set(v_lines.get(tname, set())) | span_lines(stmt) | expr_lines_with_refs(stmt.value, v_lines)
                if tname in seq_b:
                    rseq = _extract_const_seq(stmt.value, str_b, seq_b)
                    seq_b[tname] = seq_b[tname] + (rseq if rseq is not None else ["__VAR__"])
                    v_lines[tname] = mut_lns
                elif tname in str_b:
                    rstr = _extract_const_str(stmt.value, str_b)
                    str_b[tname] = str_b[tname] + (rstr if rstr is not None else " __VAR__")
                    v_lines[tname] = mut_lns
            elif (
                isinstance(stmt, ast.Expr)
                and isinstance(stmt.value, ast.Call)
                and isinstance(stmt.value.func, ast.Attribute)
                and isinstance(stmt.value.func.value, ast.Name)
            ):
                tname = stmt.value.func.value.id
                mname = stmt.value.func.attr
                cargs = stmt.value.args
                if tname in seq_b:
                    mut_lns = set(v_lines.get(tname, set())) | expr_lines_with_refs(stmt, v_lines)
                    if mname == "append" and len(cargs) == 1:
                        s_elt = _extract_const_str(cargs[0], str_b)
                        seq_b[tname] = seq_b[tname] + [s_elt if s_elt is not None else "__VAR__"]
                        v_lines[tname] = mut_lns
                    elif mname == "extend" and len(cargs) == 1:
                        rseq = _extract_const_seq(cargs[0], str_b, seq_b)
                        seq_b[tname] = seq_b[tname] + (rseq if rseq is not None else ["__VAR__"])
                        v_lines[tname] = mut_lns
                    elif mname == "insert" and len(cargs) == 2:
                        s_elt = _extract_const_str(cargs[1], str_b) or "__VAR__"
                        idx_arg = cargs[0]
                        lst = list(seq_b[tname])
                        if isinstance(idx_arg, ast.Constant) and isinstance(idx_arg.value, int) and not isinstance(idx_arg.value, bool):
                            lst.insert(idx_arg.value, s_elt)
                        elif (
                            isinstance(idx_arg, ast.UnaryOp)
                            and isinstance(idx_arg.op, ast.USub)
                            and isinstance(idx_arg.operand, ast.Constant)
                            and isinstance(idx_arg.operand.value, int)
                            and not isinstance(idx_arg.operand.value, bool)
                        ):
                            lst.insert(-idx_arg.operand.value, s_elt)
                        else:
                            lst.append(s_elt)
                        seq_b[tname] = lst
                        v_lines[tname] = mut_lns
                    elif mname == "clear" and not cargs:
                        seq_b[tname] = []
                        v_lines[tname] = mut_lns
                    elif mname == "pop" and not cargs and seq_b[tname]:
                        seq_b[tname] = seq_b[tname][:-1]
                        v_lines[tname] = mut_lns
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
        heredoc_mode = "skip"
        heredoc_py_lines: list[str] = []
        heredoc_py_offset = 0
        while i < len(lines):
            raw_line = lines[i]
            start_lineno = i + 1
            if heredoc_end is not None:
                chk_line = raw_line.lstrip("\t") if heredoc_strip_tabs else raw_line
                if chk_line.strip() == heredoc_end:
                    if heredoc_mode == "python" and heredoc_py_lines:
                        _scan_python_ast_for_direct_merge(
                            rel, "\n".join(heredoc_py_lines), touched_lines, findings, line_offset=heredoc_py_offset
                        )
                    heredoc_end = None
                    heredoc_py_lines = []
                    i += 1
                    continue
                if heredoc_mode == "python":
                    heredoc_py_lines.append(chk_line)
                    i += 1
                    continue
                if heredoc_mode == "unquoted_data":
                    if start_lineno in touched_lines:
                        for sub in _extract_command_substitutions(raw_line):
                            if _shell_line_invokes_gh_pr_merge(sub):
                                findings.append(
                                    f"{rel}:{start_lineno}: direct 'gh pr merge' / 'gh-axi pr merge' invocation outside bin/fm-pr-merge.sh is forbidden; "
                                    f"route all PR merges through bin/fm-pr-merge.sh"
                                )
                                break
                    i += 1
                    continue
                if heredoc_mode == "skip":
                    i += 1
                    continue
                # heredoc_mode == "shell": fall through and scan body line as shell command!

            def _scan_uncommented(text: str) -> tuple[str | None, str]:
                qs: str | None = None
                out_ch: list[str] = []
                pos_k = 0
                while pos_k < len(text):
                    c_k = text[pos_k]
                    if qs is None:
                        if c_k == "\\" and pos_k + 1 < len(text):
                            out_ch.append(text[pos_k:pos_k + 2])
                            pos_k += 2
                            continue
                        if c_k == "#" and (pos_k == 0 or text[pos_k - 1].isspace()):
                            break
                        if c_k in ("'", '"'):
                            qs = c_k
                        out_ch.append(c_k)
                    else:
                        if qs == '"' and c_k == "\\" and pos_k + 1 < len(text):
                            out_ch.append(text[pos_k:pos_k + 2])
                            pos_k += 2
                            continue
                        if c_k == qs:
                            qs = None
                        out_ch.append(c_k)
                    pos_k += 1
                return qs, "".join(out_ch)

            buf = raw_line
            line_span = {start_lineno}
            i += 1
            while i < len(lines):
                q_open, _ = _scan_uncommented(buf)
                if q_open is not None:
                    buf = buf + "\n" + lines[i]
                    line_span.add(i + 1)
                    i += 1
                elif buf.rstrip().endswith("\\"):
                    buf = buf.rstrip()[:-1] + " " + lines[i]
                    line_span.add(i + 1)
                    i += 1
                else:
                    break

            q_state, uncommented = _scan_uncommented(buf)
            if q_state is None and heredoc_end is None:
                m_hd = _HEREDOC_START_RE.search(uncommented)
                if m_hd:
                    # Ensure `<<` is not `<<<` here-string.
                    pos = m_hd.start()
                    if not (pos + 2 < len(uncommented) and uncommented[pos:pos + 3] == "<<<"):
                        heredoc_end = m_hd.group(1) or m_hd.group(2) or m_hd.group(4)
                        heredoc_strip_tabs = uncommented[pos:pos + 3] == "<<-"
                        is_quoted_hd = bool(m_hd.group(1) or m_hd.group(2) or m_hd.group(3))
                        consumer = _classify_heredoc_consumer(uncommented[:pos] + " " + uncommented[m_hd.end():])
                        if consumer == "shell":
                            heredoc_mode = "shell"
                        elif consumer == "python":
                            heredoc_mode = "python"
                            heredoc_py_lines = []
                            heredoc_py_offset = max(line_span)
                        elif not is_quoted_hd:
                            heredoc_mode = "unquoted_data"
                        else:
                            heredoc_mode = "skip"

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
        _scan_python_ast_for_direct_merge(rel, src, touched_lines, findings, line_offset=0)

    return findings
