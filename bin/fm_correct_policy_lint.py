from __future__ import annotations
"""fm_correct_policy_lint.py - policy lint rules A, B, and C for fm-correct-lint.py."""

import ast, os, re, shlex
from pathlib import Path
from fm_correct_merge_lint import _ENV_ASSIGN_RE, _HEREDOC_START_RE, _SHELL_KEYWORDS, _SHELL_SEPARATORS, _classify_heredoc_consumer, _extract_command_substitutions, _extract_const_seq, _extract_const_str, _strip_quotes
_SKIP_DIRS = frozenset({"__pycache__", ".git", "node_modules"})
_SUBPROC = frozenset({"subprocess.run", "subprocess.Popen", "subprocess.call", "subprocess.check_call", "subprocess.check_output"})
_WRAP_FLAGS = {"env": {"-u", "-C"}, "sudo": {"-u", "-g", "-C", "-h", "-p", "-r", "-t"}, "timeout": {"-k", "-s", "--kill-after", "--signal"}}
_POSIX_CALLS = {**{f"os.{k}": (0, True, False) for k in ("execv", "execve", "execvp", "execvpe")}, **{f"os.{k}": (0, False, k.endswith("e")) for k in ("execl", "execle", "execlp", "execlpe")}, **{f"os.{k}": (1, True, False) for k in ("spawnv", "spawnve", "spawnvp", "spawnvpe")}, **{f"os.{k}": (1, False, k.endswith("e")) for k in ("spawnl", "spawnle", "spawnlp", "spawnlpe")}}
_PAT_NAME_RE = re.compile(r"PROTECTED.*PATTERNS", re.I)
_SH_PAT_RE = re.compile(r"^\s*(?:export\s+|readonly\s+|local\s+)?[A-Za-z0-9_]*PROTECTED[A-Za-z0-9_]*PATTERNS[A-Za-z0-9_]*=(.*)$")
_FLOW_TOK_RE = re.compile(r"'(?:''|[^'])*'|'(?:''|[^'])*$|\"(?:\\.|[^\"\\])*\"|\"(?:\\.|[^\"\\])*$|[\[\]{},]|:(?=\s|$)|(?:[^\[\]{},:]|:(?!\s|$))+")
_IF_TOK_RE = re.compile(r"'(?:''|[^'])*'|'(?:''|[^'])*$|\|\||&&|==|!=|[!(),]|-?\d+(?:\.\d+)?|[A-Za-z_][A-Za-z0-9_-]*(?:\.(?:[A-Za-z_][A-Za-z0-9_-]*|\*))*|\S")

def _bash_argv_invokes_py(args: list[str], depth: int = 0) -> str | None:
    if depth > 6: return None
    j, n = 0, len(args)
    while j < n:
        if not (tok := _strip_quotes(args[j])): j += 1
        elif tok == "--": j += 1; break
        elif tok in ("-c", "--command") or (tok.startswith("-") and not tok.startswith("--") and "c" in tok[1:]):
            return _shell_text_bash_invokes_py(_strip_quotes(args[j + 1]), depth + 1) if j + 1 < n else None
        elif tok in ("--rcfile", "--init-file", "-o", "+o"): j += 2
        elif tok[0] in "-+": j += 1
        else: return tok if tok.lower().endswith(".py") else None
    return _strip_quotes(args[j]) if j < n and _strip_quotes(args[j]).lower().endswith(".py") else None

def _tokens_bash_invokes_py(tokens: list[str], depth: int = 0) -> str | None:
    idx, n = 0, len(tokens)
    while idx < n:
        if not (t := _strip_quotes(tokens[idx])) or t in _SHELL_KEYWORDS or _ENV_ASSIGN_RE.match(t): idx += 1; continue
        base = os.path.basename(t)
        if base in ("command", "exec", "nohup", "time", "builtin"):
            idx += 1
            while idx < n and (opt := _strip_quotes(tokens[idx])).startswith("-"):
                idx += 1
                if base == "command" and ("v" in opt or "V" in opt): return None
                if opt == "--": break
        elif base in _WRAP_FLAGS:
            idx += 1; vf = _WRAP_FLAGS[base]
            while idx < n and (opt := _strip_quotes(tokens[idx])) != "--":
                if base == "env" and (opt == "-S" or (opt.startswith("-S") and len(opt) > 2)):
                    arg = _strip_quotes(tokens[idx + 1]) if opt == "-S" and idx + 1 < n else opt[2:]
                    if (opt != "-S" or idx + 1 < n) and (h := _shell_text_bash_invokes_py(arg, depth + 1)): return h
                    idx += 2 if opt == "-S" else 1
                elif opt in vf: idx += 2
                elif opt.startswith("-") or (base == "env" and _ENV_ASSIGN_RE.match(opt)): idx += 1
                else: break
            if idx < n and _strip_quotes(tokens[idx]) == "--": idx += 1
            if base == "timeout" and idx < n: idx += 1
        elif base == "bash": return _bash_argv_invokes_py(tokens[idx + 1:], depth)
        elif base == "eval": return _shell_text_bash_invokes_py(" ".join(_strip_quotes(x) for x in tokens[idx + 1:]), depth + 1)
        else: break
    return None

def _shell_text_bash_invokes_py(command_text: str, depth: int = 0) -> str | None:
    if depth > 6 or "bash" not in command_text: return None
    for sub in _extract_command_substitutions(command_text):
        if (hit := _shell_text_bash_invokes_py(sub, depth + 1)): return hit
    try:
        lex = shlex.shlex(command_text, posix=True, punctuation_chars=";&|()")
        lex.whitespace, lex.whitespace_split, lex.commenters = " \t\r", False, "#"
        raw_tokens = list(lex)
    except ValueError: raw_tokens = re.findall(r"&&|\|\||[;&|(){}]|\"[^\"]*\"|'[^']*'|[^\s;&|(){}]+", command_text.split("#", 1)[0])
    cur: list[str] = []
    for tok in raw_tokens:
        if tok in _SHELL_SEPARATORS or (tok.startswith("$(") and len(tok) > 2):
            if cur and (hit := _tokens_bash_invokes_py(cur, depth)): return hit
            cur = [] if tok in _SHELL_SEPARATORS else [tok[2:]]
        else: cur.append(tok)
    return _tokens_bash_invokes_py(cur, depth) if cur else None

def _resolve_py_str(nd: ast.AST, sb: dict[str, str]) -> str | None:
    if isinstance(nd, ast.Call) and isinstance(nd.func, ast.Attribute) and nd.func.attr == "join" and isinstance(nd.func.value, ast.Attribute) and isinstance(nd.func.value.value, ast.Name) and nd.func.value.value.id == "os" and nd.func.value.attr == "path" and nd.args:
        return "/".join((_resolve_py_str(a, sb) or "<expr>") for a in nd.args)
    if isinstance(nd, ast.BinOp) and isinstance(nd.op, ast.Div) and (r := _resolve_py_str(nd.right, sb)) is not None: return f"{_resolve_py_str(nd.left, sb) or '<expr>'}/{r}"
    if isinstance(nd, ast.JoinedStr): return "".join(v.value if isinstance(v, ast.Constant) and isinstance(v.value, str) else "<expr>" for v in nd.values)
    return _extract_const_str(nd, sb)

def _resolve_py_seq(nd: ast.AST, sb: dict[str, str], qb: dict[str, list[str]]) -> list[str] | None:
    if isinstance(nd, (ast.List, ast.Tuple)): return [x for e in nd.elts for x in (_resolve_py_seq(e.value, sb, qb) or ["<expr>"] if isinstance(e, ast.Starred) else [_resolve_py_str(e, sb) or "<expr>"])]
    return _extract_const_seq(nd, sb, qb)


def _scan_py_bash_py(rel: str, src: str, findings: list[str], line_offset: int = 0) -> None:
    try: tree = ast.parse(src, filename=rel)
    except SyntaxError as exc: findings.append(f"{rel}:{(exc.lineno or 1) + line_offset}: cannot parse Python AST to check bash->python3 invocations: {exc}"); return
    if "bash" not in src or ".py" not in src: return
    lines, mod_a, fn_a = src.splitlines(), {}, {}
    for nd in ast.walk(tree):
        if isinstance(nd, ast.Import): mod_a.update({a.asname or a.name: a.name for a in nd.names})
        elif isinstance(nd, ast.ImportFrom) and nd.module: fn_a.update({a.asname or a.name: f"{nd.module}.{a.name}" for a in nd.names})
    def check_exe(exe_nd, argv, sb):
        if not argv: return None
        es = _resolve_py_str(exe_nd, sb) if exe_nd is not None else None
        return _bash_argv_invokes_py(argv[1:]) if ((os.path.basename(es) == "bash") if es is not None else (os.path.basename(_strip_quotes(argv[0])) == "bash")) else None
    def scan_call(call: ast.Call, sb, qb):
        s_ln, e_ln = max(1, getattr(call, "lineno", 1)), min(len(lines), getattr(call, "end_lineno", 0) or getattr(call, "lineno", 1))
        if any("# correct-lint: allow-bash-py" in lines[k - 1] for k in range(s_ln, e_ln + 1)): return
        fn = call.func; callee = fn_a.get(fn.id, fn.id) if isinstance(fn, ast.Name) else (f"{mod_a.get(fn.value.id, fn.value.id)}.{fn.attr}" if isinstance(fn, ast.Attribute) and isinstance(fn.value, ast.Name) else "")
        hit, kw = None, {k.arg: k.value for k in call.keywords if k.arg}
        if callee in _SUBPROC and (a_nd := call.args[0] if call.args else kw.get("args")) is not None:
            if isinstance(sh := kw.get("shell"), ast.Constant) and sh.value is True:
                if (cs := _resolve_py_str(a_nd, sb)) is not None: hit = _shell_text_bash_invokes_py(cs)
            else:
                argv = _resolve_py_seq(a_nd, sb, qb) or ([s] if (s := _resolve_py_str(a_nd, sb)) is not None else None)
                hit = check_exe(None if isinstance(kw.get("executable"), ast.Constant) and kw["executable"].value is None else kw.get("executable"), argv, sb)
        elif callee in ("os.system", "os.popen") and (c_nd := call.args[0] if call.args else kw.get("command") or kw.get("cmd")) is not None:
            if (cs := _resolve_py_str(c_nd, sb)) is not None: hit = _shell_text_bash_invokes_py(cs)
        elif (spec := _POSIX_CALLS.get(callee)) and len(call.args) >= spec[0] + (3 if spec[2] else 2):
            ei, is_vec, has_env = spec
            argv = _resolve_py_seq(call.args[ei + 1], sb, qb) if is_vec else [(_resolve_py_str(a, sb) or "<expr>") for a in call.args[ei + 1:(-1 if has_env else None)]]
            hit = check_exe(call.args[ei], argv, sb)
        if hit: findings.append(f"{rel}:{s_ln + line_offset}: bash invokes Python script '{hit}'; invoke python3 directly instead of bash")
    def walk_expr(expr: ast.AST, sb, qb):
        for sub in ast.iter_child_nodes(expr):
            if not isinstance(sub, (ast.stmt, ast.excepthandler)): walk_expr(sub, sb, qb)
        if isinstance(expr, ast.Call): scan_call(expr, sb, qb)
    def walk_stmts(stmts, sb, qb):
        for st in stmts:
            if isinstance(st, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                for dec in getattr(st, "decorator_list", ()): walk_expr(dec, sb, qb)
                walk_stmts(st.body, dict(sb), {k: list(v) for k, v in qb.items()}); continue
            walk_expr(st, sb, qb)
            if (tn := st.targets[0].id if isinstance(st, ast.Assign) and len(st.targets) == 1 and isinstance(st.targets[0], ast.Name) else (st.target.id if isinstance(st, ast.AnnAssign) and isinstance(st.target, ast.Name) and st.value is not None else None)):
                if (sv := _resolve_py_str(st.value, sb)) is not None: sb[tn] = sv; qb.pop(tn, None)
                elif (lv := _resolve_py_seq(st.value, sb, qb)) is not None: qb[tn] = lv; sb.pop(tn, None)
                else: sb.pop(tn, None); qb.pop(tn, None)
            for ch in [getattr(st, a, None) for a in ("body", "orelse", "finalbody")] + [h.body for h in (getattr(st, "handlers", ()) if isinstance(st, ast.Try) else getattr(st, "cases", ()) if hasattr(ast, "Match") and isinstance(st, ast.Match) else ())]:
                if isinstance(ch, list) and ch and isinstance(ch[0], ast.stmt): walk_stmts(ch, sb, qb)
    walk_stmts(tree.body, {}, {})


def _scan_sh_uncommented(text: str, qs: str | None = None) -> tuple[str | None, str]:
    out, pos, n = [], 0, len(text)
    while pos < n:
        ch = text[pos]
        if qs is None:
            if ch == "\\" and pos + 1 < n: out.append(text[pos:pos + 2]); pos += 2; continue
            if ch == "#" and (pos == 0 or text[pos - 1].isspace()): break
            if ch in "'\"": qs = ch
        else:
            if qs == '"' and ch == "\\" and pos + 1 < n: out.append(text[pos:pos + 2]); pos += 2; continue
            if ch == qs: qs = None
        out.append(ch); pos += 1
    return qs, "".join(out)


def _scan_sh_bash_py(rel: str, src: str, findings: list[str]) -> None:
    if "bash" not in src or ".py" not in src: return
    lines, i, hd_end, hd_tabs, hd_mode, hd_py, hd_off = src.splitlines(), 0, None, False, "skip", [], 0
    while i < len(lines):
        raw, start_ln = lines[i], i + 1
        if hd_end is not None:
            chk = raw.lstrip("\t") if hd_tabs else raw
            if chk.strip() == hd_end:
                if hd_mode == "python" and hd_py: _scan_py_bash_py(rel, "\n".join(hd_py), findings, line_offset=hd_off)
                hd_end, hd_py = None, []; i += 1; continue
            if hd_mode == "python": hd_py.append(chk)
            elif hd_mode == "unquoted_data" and "bash" in raw and "# correct-lint: allow-bash-py" not in raw:
                for sub in _extract_command_substitutions(raw):
                    if (hit := _shell_text_bash_invokes_py(sub)): findings.append(f"{rel}:{start_ln}: bash invokes Python script '{hit}'; invoke python3 directly instead of bash"); break
            if hd_mode != "shell": i += 1; continue
        q_open, uncomm_part = _scan_sh_uncommented(raw, None); span, parts, i = [raw], [uncomm_part], i + 1
        while i < len(lines) and (q_open is not None or span[-1].rstrip().endswith("\\")):
            if q_open is None: parts[-1] = parts[-1].rstrip()[:-1] + " "
            q_open, chunk = _scan_sh_uncommented(lines[i], q_open)
            span.append(lines[i]); parts.append("\n" + chunk if q_open is not None or parts[-1].endswith("\n") else chunk); i += 1
        uncomm = "".join(parts)
        if q_open is None and hd_end is None and "<<" in uncomm and (m_hd := _HEREDOC_START_RE.search(uncomm)) and uncomm[m_hd.start():m_hd.start() + 3] != "<<<":
            pos = m_hd.start(); hd_end, hd_tabs = m_hd.group(1) or m_hd.group(2) or m_hd.group(4), uncomm[pos:pos + 3] == "<<-"
            cons = _classify_heredoc_consumer(uncomm[:pos] + " " + uncomm[m_hd.end():])
            hd_mode = cons if cons in ("shell", "python") else ("skip" if (m_hd.group(1) or m_hd.group(2) or m_hd.group(3)) else "unquoted_data")
            if cons == "python": hd_py, hd_off = [], start_ln + len(span) - 1
        if not any("# correct-lint: allow-bash-py" in ln for ln in span) and not span[0].lstrip().startswith("#") and ("bash" in uncomm or "eval" in uncomm):
            if (hit := _shell_text_bash_invokes_py(uncomm)): findings.append(f"{rel}:{start_ln}: bash invokes Python script '{hit}'; invoke python3 directly instead of bash")


def check_no_bash_invoking_py(root: Path) -> list[str]:
    findings: list[str] = []
    for sub in ("bin", "tests"):
        for dp, dns, fns in (os.walk(root / sub) if (root / sub).is_dir() else ()):
            dns[:] = sorted(d for d in dns if d not in _SKIP_DIRS)
            for fn in sorted(fns):
                p = Path(dp) / fn
                if p.is_symlink() or not p.is_file(): continue
                rel, src = p.relative_to(root).as_posix(), p.read_text(encoding="utf-8", errors="replace")
                if p.suffix == ".py": _scan_py_bash_py(rel, src, findings)
                elif p.suffix in (".sh", ".bash") or (not p.suffix and src.splitlines()[:1] and src.splitlines()[0].startswith("#!") and re.search(r"\b(?:ba)?sh\b", src.splitlines()[0])):
                    _scan_sh_bash_py(rel, src, findings)
    return findings


def check_no_duplicate_protected_patterns_or_global_bypass(root: Path) -> list[str]:
    findings: list[str] = []
    for d, g in (("bin", "*.py"), ("bin", "*.sh"), ("bin/backends", "*.sh"), ("ci", "*.py"), ("ci", "*.sh")):
        for p in sorted((root / d).glob(g)) if (root / d).is_dir() else ():
            if p.is_symlink() or not p.is_file(): continue
            rel = p.relative_to(root).as_posix()
            if rel in ("bin/fm-enforcement-plane.py", "bin/fm_correct_policy_lint.py"): continue
            src = p.read_text(encoding="utf-8", errors="replace")
            if "protected" not in src.lower() and "bypass_actors" not in src: continue
            lines = src.splitlines()
            if p.suffix == ".py":
                try: tree = ast.parse(src, filename=rel)
                except SyntaxError as exc: findings.append(f"{rel}:{exc.lineno or 1}: cannot parse Python AST for policy lint: {exc}"); continue
                doc_ids = {id(n.body[0].value) for n in ast.walk(tree) if isinstance(n, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and n.body and isinstance(n.body[0], ast.Expr) and isinstance(n.body[0].value, ast.Constant) and isinstance(n.body[0].value.value, str)}
                for nd in ast.walk(tree):
                    t_names = [t.id for t in nd.targets if isinstance(t, ast.Name)] if isinstance(nd, ast.Assign) else ([nd.target.id] if isinstance(nd, ast.AnnAssign) and isinstance(nd.target, ast.Name) and nd.value is not None else [])
                    if t_names and any(_PAT_NAME_RE.search(nm) for nm in t_names) and any("bin/fm-" in s.value or ".github/" in s.value for s in ast.walk(nd.value) if isinstance(s, ast.Constant) and isinstance(s.value, str)):
                        findings.append(f"{rel}:{nd.lineno}: duplicate protected-path glob list outside bin/fm-enforcement-plane.py; import from bin/fm-enforcement-plane.py instead")
                    if ((isinstance(nd, ast.Attribute) and nd.attr == "bypass_actors") or (isinstance(nd, ast.Constant) and nd.value == "bypass_actors" and id(nd) not in doc_ids)) and "current_user_can_bypass" not in lines[getattr(nd, "lineno", 1) - 1]:
                        findings.append(f"{rel}:{getattr(nd, 'lineno', 1)}: global bypass_actors check is forbidden; check principal-scoped current_user_can_bypass == 'never'")
            else:
                for lineno, line in enumerate(lines, 1):
                    code = line.split("#", 1)[0]
                    if (m := _SH_PAT_RE.match(code)) and ("bin/fm-" in m.group(1) or ".github/" in m.group(1)):
                        findings.append(f"{rel}:{lineno}: duplicate protected-path glob list outside bin/fm-enforcement-plane.py; delegate to bin/fm-enforcement-plane.py")
                    if "bypass_actors" in code and "current_user_can_bypass" not in code:
                        findings.append(f"{rel}:{lineno}: global bypass_actors check is forbidden; check principal-scoped current_user_can_bypass == 'never'")
    return findings


def _yaml_scan(text: str, find_colon: bool = False):
    in_sq = in_dq = False; bal = i = 0; n = len(text)
    while i < n:
        ch = text[i]
        if in_sq:
            if ch == "'" and i + 1 < n and text[i + 1] == "'": i += 2; continue
            if ch == "'": in_sq = False
        elif in_dq:
            if ch == "\\" and i + 1 < n: i += 2; continue
            if ch == '"': in_dq = False
        elif ch in "'\"" and (i == 0 or text[i - 1] in " \t:[{,-"): in_sq, in_dq = (ch == "'"), (ch == '"')
        elif not find_colon and ch == "#" and (i == 0 or text[i - 1] in " \t"): return text[:i], bal, False
        elif find_colon and ch == ":" and (i + 1 == n or text[i + 1] in " \t"): return text[:i].strip(), text[i + 1:].strip(), True
        elif ch in "[{": bal += 1
        elif ch in "]}": bal -= 1
        i += 1
    if in_sq or in_dq: raise ValueError("unclosed quote in YAML line")
    return (None, None, False) if find_colon else (text, bal, True)


def _unquote_yaml(val: str, key_ctx: str = "") -> str:
    s = val.strip()
    if len(s) >= 2 and s[0] == s[-1] == "'": return s[1:-1].replace("''", "'")
    if len(s) >= 2 and s[0] == s[-1] == '"': return s[1:-1].replace('\\"', '"').replace("\\\\", "\\")
    if s and s[0] in "'\"": raise ValueError("unclosed quoted scalar")
    if re.match(r"^(?:&|\*)[A-Za-z0-9_-]*(?:\s|$)", s): raise ValueError(f"unsupported YAML anchor/alias: {s!r}")
    if s.startswith("!!") or (s.startswith("!") and key_ctx != "if" and re.match(r"^![A-Za-z_<>]", s)): raise ValueError(f"unsupported YAML tag: {s!r}")
    return s


def _parse_flow_yaml(text: str):
    toks, pos = [m.group(0).strip() for m in _FLOW_TOK_RE.finditer(text) if m.group(0).strip()], 0
    def p_val():
        nonlocal pos
        if pos >= len(toks): raise ValueError("unexpected end of flow YAML")
        if (t := toks[pos]) in "[{":
            close, is_d, pos, out = ("]" if t == "[" else "}"), (t == "{"), pos + 1, ({} if t == "{" else [])
            while pos < len(toks) and toks[pos] != close:
                if is_d:
                    if toks[pos] in ":,}]": raise ValueError("expected key in flow mapping")
                    k = _unquote_yaml(toks[pos]); pos += 1
                    if pos >= len(toks) or toks[pos] != ":": raise ValueError("expected ':' in flow mapping")
                    pos += 1; v = p_val()
                    if k in out: raise ValueError(f"duplicate YAML mapping key: {k!r}")
                    out[k] = v
                else: out.append(p_val())
                if pos < len(toks) and toks[pos] == ",": pos += 1
                elif pos >= len(toks) or toks[pos] != close: raise ValueError("malformed flow YAML collection")
            if pos >= len(toks): raise ValueError("unclosed flow YAML collection")
            pos += 1; return out
        if t in ":,]}": raise ValueError(f"unexpected flow token {t!r}")
        pos += 1; return _unquote_yaml(t)
    val = p_val()
    if pos != len(toks): raise ValueError(f"trailing flow YAML: {toks[pos:]!r}")
    return val


def _parse_workflow_yaml_stdlib(text: str) -> dict:
    raw_lines, tokens, i = text.splitlines(), [], 0; n = len(raw_lines)
    while i < n:
        raw = raw_lines[i]; lead = len(raw) - len(raw.lstrip(" \t"))
        if "\t" in raw[:lead]: raise ValueError(f"line {i + 1}: tabs forbidden in YAML indentation")
        if not (stripped := _yaml_scan(raw)[0].rstrip()).strip(): i += 1; continue
        if lead == 0 and stripped.strip() in ("---", "..."):
            if stripped.strip() == "..." or tokens: raise ValueError(f"line {i + 1}: multi-document YAML unsupported")
            i += 1; continue
        body = stripped[lead:]; kv = _yaml_scan(body, find_colon=True)
        if body[0] in "[{" or (kv[2] and kv[1] and kv[1][0] in "[{"):
            buf = body
            while _yaml_scan(buf)[1] > 0:
                i += 1
                if i >= n: raise ValueError("unclosed flow YAML collection")
                buf += " " + _yaml_scan(raw_lines[i])[0].strip()
            tokens.append((lead, buf, "flow" if body[0] in "[{" else "line")); i += 1; continue
        if kv[2] and re.match(r"^[|>][0-9+-]*$", kv[1]):
            style, b_ind, b_lines = kv[1][0], None, []; i += 1
            while i < n:
                br = raw_lines[i]
                if not br.strip(): b_lines.append(""); i += 1; continue
                if "\t" in br[: len(br) - len(br.lstrip(" \t"))]: raise ValueError(f"line {i + 1}: tabs forbidden in YAML indentation")
                if (bl := len(br) - len(br.lstrip(" "))) <= lead: break
                b_ind = bl if b_ind is None else b_ind
                b_lines.append(br[b_ind:] if len(br) >= b_ind else ""); i += 1
            tokens.append((lead, f"{kv[0]}: {repr(' '.join(x.strip() for x in b_lines if x.strip()) if style == '>' else chr(10).join(b_lines))}", "block_scalar")); continue
        tokens.append((lead, body, "line")); i += 1
    if not tokens: raise ValueError("empty YAML document")
    p_val = lambda rv, kc, kd: ast.literal_eval(rv) if kd == "block_scalar" else (_parse_flow_yaml(rv) if rv[0] in "[{" else _unquote_yaml(rv, kc))
    def p_block(pos: int):
        ind, content, kind = tokens[pos]
        if kind == "flow": return _parse_flow_yaml(content), pos + 1
        if content == "-" or content.startswith("- "):
            seq = []
            while pos < len(tokens) and tokens[pos][0] == ind and (tokens[pos][1] == "-" or tokens[pos][1].startswith("- ")):
                _, c, k = tokens[pos]; rest = c[1:].strip(); pos += 1
                if not rest: v, pos = p_block(pos) if pos < len(tokens) and tokens[pos][0] > ind else (None, pos); seq.append(v)
                elif rest[0] in "[{": seq.append(_parse_flow_yaml(rest))
                elif (kv := _yaml_scan(rest, find_colon=True))[2]:
                    k2 = _unquote_yaml(kv[0]); item = {k2: p_val(kv[1], k2, k) if kv[1] else None}
                    if pos < len(tokens) and tokens[pos][0] > ind:
                        if not kv[1]: item[k2], pos = p_block(pos)
                        if pos < len(tokens) and tokens[pos][0] > ind and isinstance((more := p_block(pos))[0], dict):
                            if set(more[0]) & set(item): raise ValueError("duplicate YAML mapping key")
                            item.update(more[0]); pos = more[1]
                    seq.append(item)
                else: seq.append(_unquote_yaml(rest))
            return seq, pos
        mp = {}
        while pos < len(tokens) and tokens[pos][0] == ind and not (tokens[pos][1] == "-" or tokens[pos][1].startswith("- ")):
            _, c, k = tokens[pos]; kv = _yaml_scan(c, find_colon=True)
            if not kv[2]: raise ValueError(f"invalid YAML mapping line: {c!r}")
            if (key := _unquote_yaml(kv[0])) in mp: raise ValueError(f"duplicate YAML mapping key: {key!r}")
            pos += 1
            mp[key], pos = (p_block(pos) if pos < len(tokens) and (tokens[pos][0] > ind or (tokens[pos][0] == ind and (tokens[pos][1] == "-" or tokens[pos][1].startswith("- ")))) else (None, pos)) if (not kv[1] and k != "block_scalar") else (p_val(kv[1], key, k), pos)
        return mp, pos
    doc, end_pos = p_block(0)
    if end_pos != len(tokens) or not isinstance(doc, dict): raise ValueError("workflow YAML root must be a single mapping")
    return doc


def _parse_if_ast(expr: str):
    if not (s := expr.strip()[3:-2].strip() if expr.strip().startswith("${{") and expr.strip().endswith("}}") else expr.strip()): raise ValueError("empty if expression")
    toks = []
    for m in _IF_TOK_RE.finditer(s):
        if (t := m.group(0)).startswith("'"):
            if len(t) < 2 or not t.endswith("'"): raise ValueError("unclosed string literal in if expression")
            toks.append(("STR", t[1:-1].replace("''", "'")))
        elif t in ("||", "&&", "==", "!=", "!", "(", ")", ","): toks.append((t, t))
        elif re.fullmatch(r"-?\d+(?:\.\d+)?", t): toks.append(("NUM", t))
        elif re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*(?:\.(?:[A-Za-z_][A-Za-z0-9_-]*|\*))*", t): toks.append(("ID", t))
        else: raise ValueError(f"unexpected token {t!r} in if expression")
    pos = 0
    def nxt(): nonlocal pos; t = toks[pos]; pos += 1; return t
    def p_bin(sub, ops):
        nd = sub()
        while pos < len(toks) and toks[pos][0] in ops: nd = (nxt()[0], nd, sub())
        return nd
    p_or, p_and, p_eq = (lambda: p_bin(p_and, ("||",))), (lambda: p_bin(p_eq, ("&&",))), (lambda: p_bin(p_un, ("==", "!=")))
    p_un = lambda: ("not", p_un()) if pos < len(toks) and toks[pos][0] == "!" and nxt() else p_prim()
    def p_prim():
        nonlocal pos
        if pos >= len(toks): raise ValueError("unexpected end of if expression")
        k, v = nxt()
        if k == "(":
            inner = p_or()
            if pos >= len(toks) or nxt()[0] != ")": raise ValueError("missing ')' in if expression")
            return inner
        if k in ("STR", "NUM"): return ("str", v) if k == "STR" else ("num", float(v))
        if k == "ID":
            if pos < len(toks) and toks[pos][0] == "(":
                pos += 1; args = []
                while pos < len(toks) and toks[pos][0] != ")":
                    args.append(p_or())
                    if pos < len(toks) and toks[pos][0] == ",": pos += 1
                if pos >= len(toks) or nxt()[0] != ")": raise ValueError("missing ')' in function call")
                return ("call", v, tuple(args))
            return ("bool", v == "true") if v in ("true", "false") else ("id", v)
        raise ValueError(f"unexpected token {v!r} in if expression")
    root_nd = p_or()
    if pos != len(toks): raise ValueError(f"trailing token in if expression: {toks[pos:]!r}")
    return root_nd


def _split_top_and(nd) -> list: return (_split_top_and(nd[1]) + _split_top_and(nd[2])) if isinstance(nd, tuple) and nd[0] == "&&" else [nd]
def _match_cosmetic_gate(nd, ev_name: str) -> bool:
    disj: list = []
    def flat_or(c) -> bool:
        if isinstance(c, tuple) and c[0] == "||": return flat_or(c[1]) and flat_or(c[2])
        if isinstance(c, tuple) and c[0] == "&&": return False
        disj.append(c); return True
    if not flat_or(nd): return False
    atoms: set[tuple[str, str]] = set()
    for d in disj:
        if not (isinstance(d, tuple) and d[0] == "!="): return False
        l, r = d[1], d[2]
        if l[0] == "id" and r[0] == "str": atoms.add((l[1], r[1]))
        elif r[0] == "id" and l[0] == "str": atoms.add((r[1], l[1]))
        else: return False
    return atoms in ({("github.event.action", "edited"), ("github.event.changes.base.ref.from", "")}, {("github.event_name", ev_name), ("github.event.action", "edited"), ("github.event.changes.base.ref.from", "")})
def _sibling_err(nd) -> str | None:
    if nd in (("bool", False), ("num", 0.0), ("str", "")): return f"falsy literal {nd[1]!r} in job if: condition"
    stack = [nd]
    while stack:
        if not isinstance(c := stack.pop(), tuple) or not c: continue
        if c[0] == "id" and (c[1] in ("github.event.action", "github.event.changes") or c[1].startswith("github.event.changes.")): return f"disallowed reference '{c[1]}' outside canonical cosmetic-edit gate"
        if c[0] == "call" and c[1] in ("failure", "cancelled"): return f"disallowed status check '{c[1]}()' drops normal PR runs"
        stack.extend(x for x in c[1:] if isinstance(x, tuple))
    return None
def check_no_unguarded_pr_edited_trigger(root: Path) -> list[str]:
    if not (wf_dir := root / ".github/workflows").is_dir(): return []
    findings: list[str] = []
    for p in sorted(list(wf_dir.glob("*.yml")) + list(wf_dir.glob("*.yaml"))):
        if p.is_symlink() or not p.is_file(): continue
        text = p.read_text(encoding="utf-8", errors="replace")
        if not (p.name == "pr-gate.yml" or p.name.startswith("pr-gate") or "ci/pr-gate.py" in text): continue
        rel = p.relative_to(root).as_posix()
        try: doc = _parse_workflow_yaml_stdlib(text)
        except ValueError as exc: findings.append(f"{rel}:1: failed to parse PR workflow YAML: {exc}"); continue
        on_v, edited, ev_types = doc.get("on"), [], {}
        if isinstance(on_v, dict):
            for ev in ("pull_request", "pull_request_target"):
                if ev not in on_v or (cfg := on_v[ev]) is None: continue
                if not isinstance(cfg, dict): findings.append(f"{rel}:1: on.{ev} must be a mapping or null"); continue
                if (tv := cfg.get("types")) is None: continue
                if not isinstance(tv, list) or not all(isinstance(x, str) for x in tv): findings.append(f"{rel}:1: on.{ev}.types must be a list of strings"); continue
                ev_types[ev] = tv
                if "edited" in tv: edited.append(ev)
        elif on_v is not None and not isinstance(on_v, (str, list)): findings.append(f"{rel}:1: workflow 'on' section has unsupported type"); continue
        if not edited: continue
        for ev in edited:
            if (missing := [t for t in ("opened", "synchronize", "reopened") if t not in ev_types.get(ev, [])]): findings.append(f"{rel}:1: on.{ev}.types includes 'edited' but omits ordinary PR event type(s): {', '.join(missing)}")
        if not isinstance((jobs := doc.get("jobs")), dict) or not jobs: findings.append(f"{rel}:1: edited-enabled PR workflow has no jobs mapping"); continue
        for jid, jcfg in jobs.items():
            if not isinstance(jcfg, dict) or not isinstance(jcfg.get("if"), str) or not jcfg["if"].strip(): findings.append(f"{rel}:1: job '{jid}' must define an explicit cosmetic-edit guard if: when 'edited' is enabled"); continue
            try: conjs = _split_top_and(_parse_if_ast(jcfg["if"]))
            except ValueError as exc: findings.append(f"{rel}:1: job '{jid}' has unparseable if: expression: {exc}"); continue
            matched: set[int] = set()
            for ev in edited:
                if not (hits := [k for k, c in enumerate(conjs) if _match_cosmetic_gate(c, ev)]): findings.append(f"{rel}:1: job '{jid}' if: lacks canonical cosmetic-edit guard for '{ev}'")
                matched.update(hits)
            for k, c in enumerate(conjs):
                if k not in matched and (err := _sibling_err(c)): findings.append(f"{rel}:1: job '{jid}' if: {err}")
    return findings
