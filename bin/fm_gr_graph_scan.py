#!/usr/bin/python3 -IB
"""Workflow, composite action, shell, and Python AST execution-graph scanner."""
def _is_hook_manifest_path(norm_path):
    if norm_path in HOOK_MANIFEST_EXACT:
        return True
    return any(p.match(norm_path) for p in HOOK_MANIFEST_RE)


def _strip_script_comments(text, parent_norm):
    low = parent_norm.lower()
    if low.endswith((".sh", ".bash", ".py", ".yaml", ".yml", ".toml", ".conf")):
        return "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))
    if low.endswith((".mjs", ".js", ".ts")):
        return "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("//"))
    return text


def _join_repo_rel(parent_norm, rel_tok):
    _load_extended_stdlib()
    parent_dir = str(PurePosixPath(parent_norm).parent)
    tok = rel_tok.replace("\\", "/")
    if tok.startswith(("./", "../")):
        joined = f"{parent_dir}/{tok}" if parent_dir not in ("", ".") else tok
    else:
        joined = tok
    parts = []
    for seg in joined.split("/"):
        if seg in ("", "."):
            continue
        if seg == "..":
            if parts:
                parts.pop()
            else:
                return ""
        else:
            parts.append(seg)
    return normalize_repo_path("/".join(parts)) if parts else ""


def _extract_script_tokens(text, parent_norm, include_tests=True):
    _load_extended_stdlib()
    text = _strip_script_comments(text, parent_norm)
    cleaned_lines = []
    for ln in text.splitlines():
        if "fm-test-run.sh" in ln:
            ln = re.sub(r"\btests/[A-Za-z0-9_./-]+\.(?:test\.sh|sh|py)\b", "", ln)
        cleaned_lines.append(ln)
    text = "\n".join(cleaned_lines)
    out = set()
    parent_dir = str(PurePosixPath(parent_norm).parent)
    for m in re.finditer(r"(?:\$\{?(?:ROOT|FM_ROOT|SCRIPT_DIR|BIN|FM_HOME|CLAUDE_PROJECT_DIR|GITHUB_WORKSPACE)[^/\"'\s]*\}?/)?(bin/[A-Za-z0-9_./-]+\.(?:sh|bash|py|mjs|js|ts|pl))", text):
        out.add(normalize_repo_path(m.group(1)))
    for m in re.finditer(r"(?:\$\{?(?:SCRIPT_DIR|BIN)\}?|dirname[^)]*\))[)\"'\s]*/([A-Za-z0-9_.-]+\.(?:sh|bash|py|mjs|js|ts|pl))", text):
        cand = f"{parent_dir}/{m.group(1)}" if parent_dir != "." else m.group(1)
        out.add(normalize_repo_path(cand))
    for m in re.finditer(r"(?:^|[\s\"'=(,;])(\.(?:/|\.\./)[A-Za-z0-9_./-]+\.(?:sh|bash|py|mjs|js|ts|pl))", text):
        cand = _join_repo_rel(parent_norm, m.group(1))
        if cand:
            out.add(cand)
    for m in re.finditer(r"(?:^|[\s\"'=(,;])([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+\.(?:sh|bash|py|mjs|js|ts|pl))", text):
        cand = normalize_repo_path(m.group(1))
        if include_tests or not cand.startswith(("tests/", "ci/tests/")):
            out.add(cand)
    return out


def _collect_json_strings(obj, out):
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, list):
        for item in obj:
            _collect_json_strings(item, out)
    elif isinstance(obj, dict):
        for v in obj.values():
            _collect_json_strings(v, out)


SAFE_RUN_LITERAL_RE = re.compile(r"^[A-Za-z0-9_./:-]+$")
SAFE_CI_SCALAR_EXPRS = frozenset({
    "github.repository", "github.sha", "github.workspace", "github.ref",
    "github.run_id", "github.run_attempt", "runner.os", "runner.arch", "runner.temp",
})
SAFE_SEG_GUARD_RE = re.compile(r"\[\^A-Za-z0-9_.-|\^\[A-Za-z0-9_\]\[A-Za-z0-9\._-\]\*\$|\[A-Za-z0-9_\]")


ROW3_STOP_ENTRYPOINTS = frozenset({
    "bin/fm-session-start.sh",
    "bin/fm-bootstrap.sh",
    "bin/fm-watch.sh",
    "bin/fm-spawn.sh",
    "bin/fm-supervision-host.sh",
    "bin/fm-wake-drain.sh",
    "bin/fm-control.sh",
    "bin/fm-teardown.sh",
})


def _strip_non_shell_heredocs(text):
    if "<<" not in text:
        return text
    out = []
    end_delim = None
    for ln in text.splitlines():
        if end_delim is not None:
            if ln.strip() == end_delim:
                end_delim = None
                out.append(ln)
            continue
        out.append(ln)
        m = re.search(r"""(?:perl|python3?|awk|cat)\b[^\n]*<<-?\s*['"]?([A-Za-z0-9_]+)['"]?""", ln)
        if m:
            end_delim = m.group(1)
    return "\n".join(out)


def _extract_inline_bodies(text):
    bodies = []
    for m in re.finditer(r"""(?:^|[\s;&|])(?:(?:/usr/bin/|/bin/)?(?:python3?|bash|sh|node|perl))\b[^\n]*?(?:-[a-zA-Z]*[ce])\s+('(?:[^']*)'|"(?:[^"\\]|\\.)*")""", text):
        raw_q = m.group(1)
        code = raw_q[1:-1]
        if raw_q[0] == '"':
            code = code.replace('\\"', '"').replace("\\\\", "\\")
        kind = "py" if "python" in m.group(0) else ("sh" if ("bash" in m.group(0) or " sh " in f" {m.group(0)} ") else "other")
        bodies.append((kind, code))
    if "<<" in text:
        end_delim = None
        cur_kind = None
        buf = []
        for ln in text.splitlines():
            if end_delim is not None:
                if ln.strip() == end_delim:
                    bodies.append((cur_kind, "\n".join(buf)))
                    end_delim = None
                    cur_kind = None
                    buf = []
                else:
                    buf.append(ln)
                continue
            m = re.search(r"""(?:(?:/usr/bin/|/bin/)?(python3?|bash|sh))\b[^\n]*<<-?\s*['"]?([A-Za-z0-9_]+)['"]?""", ln)
            if m:
                cur_kind = "py" if m.group(1).startswith("python") else "sh"
                end_delim = m.group(2)
                buf = []
    return bodies


def _expand_single_level_globs(text, parent_norm, tree):
    if parent_norm in TEST_CATALOG_FILES or parent_norm.startswith("bin/fm-lint"):
        return set()
    found = set()
    for raw_ln in text.splitlines():
        ln = raw_ln.strip()
        if not ln or ln.startswith("#"):
            continue
        if re.search(r"\b(?:git\b[^\n]*\b(?:diff|ls-files|log|show|status)|find|shellcheck|fm-lint)\b", ln):
            continue
        for m in re.finditer(r"""(?:^|[\s"'=(])(\.?/?[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*)/\*([A-Za-z0-9_.-]*)""", ln):
            raw_dir = m.group(1)
            suffix = m.group(2).lower()
            norm_dir = _join_repo_rel(parent_norm, raw_dir) if raw_dir.startswith("./") else normalize_repo_path(raw_dir)
            if norm_dir in ("tests", "ci/tests", "docs", "skills"):
                continue
            prefix = norm_dir.rstrip("/") + "/"
            for tp in tree:
                if tp.startswith(prefix) and "/" not in tp[len(prefix):]:
                    if not suffix or tp.endswith(suffix):
                        found.add(tp)
    return found


def _validate_shell_var_guards(text, env_data_vars):
    guarded = set()
    reassigned = set()
    lines = text.splitlines()
    for idx, raw_ln in enumerate(lines):
        ln = raw_ln.strip()
        if not ln or ln.startswith("#"):
            continue
        m_asgn = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=", ln)
        if m_asgn:
            v = m_asgn.group(1)
            if v in guarded:
                reassigned.add(v)
                guarded.discard(v)
        m_case = re.match(r'^case\s+"?\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?"?\s+in\b', ln)
        if m_case:
            var = m_case.group(1)
            block_lines = [ln]
            j = idx + 1
            while j < len(lines) and "esac" not in block_lines[-1]:
                block_lines.append(lines[j].strip())
                j += 1
            block = "\n".join(block_lines)
            has_term = bool(re.search(r"\b(?:exit|return)\s+[1-9][0-9]*\b", block))
            allows_dotdot = bool(re.search(r"\.\.", block) and not re.search(r"\*\.\.\*", block))
            rejects_bad = bool(
                re.search(r"\*\[[!^]A-Za-z0-9._-\]\*|\*\[[!^]A-Za-z0-9_-\]\*|\*/\*", block)
                or re.search(r"^\s*\[A-Za-z0-9_\]", block, re.M)
            )
            neg_classes = re.findall(r"\[[!^]([^\]]*)\]", block)
            bad_char_class_dot = bool(neg_classes and "." in neg_classes[0] and "*..*" not in block)
            if has_term and rejects_bad and not allows_dotdot and var not in reassigned:
                if "*..*" in block or not bad_char_class_dot:
                    guarded.add(var)
        m_rx = re.search(r"""\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?.*?(?:=~|fullmatch).*?\^\[A-Za-z0-9_\]\[A-Za-z0-9\._-\]\*\$""", ln)
        if m_rx and re.search(r"\b(?:exit|return)\s+[1-9][0-9]*\b", ln):
            var = m_rx.group(1)
            if var not in reassigned and ".." not in ln:
                guarded.add(var)
    return guarded


def _check_eval_generator_source(gen_text, gen_norm):
    stripped = _strip_script_comments(gen_text, gen_norm)
    if re.search(r"""export\s+[A-Za-z_][A-Za-z0-9_]*=\$\(""", stripped):
        return f"eval generator {gen_norm} emits executable command substitution"
    if re.search(r"""printf\s+["'](?:export\s+)?%s='%s'""", stripped):
        return f"eval generator {gen_norm} emits unescaped single-quoted value"
    has_quoting = bool(
        "shlex.quote" in stripped
        or "%q" in stripped
        or r"'\''" in stripped
        or r"'\\''" in stripped
        or r"'\\\\''" in stripped
    )
    if not has_quoting:
        return f"eval generator {gen_norm} does not demonstrably shell-escape emitted values"
    return None


def _is_benign_bash32_eval_idiom(expr):
    e = expr.strip()
    if e.startswith("{"):
        return True
    if re.match(r'^"exec\s+', e):
        return True
    if re.match(r'^"set\s+--', e):
        return True
    if re.match(r'^"[A-Za-z_][A-Za-z0-9_]*=\\?\$\{', e):
        return True
    if re.match(r'^"\\"\$@\\"\s+\$', e):
        return True
    return False


TEST_CATALOG_FILES = frozenset({
    "bin/fm-test-run.sh",
    "bin/fm-lint.sh",
    "bin/fm-lint-cache.pl",
    "bin/fm-test-isolation-proof.sh",
    "tests/fm-test-run-helpers.sh",
    "tests/fm-test-run-splits.test.sh",
    "ci/pr-gate.py",
})


def _extract_py_ast_targets(text, parent_norm, tree, strict_dynamic=True):
    if ast is None:
        _load_extended_stdlib()
    targets = set()
    try:
        ptree = ast.parse(text, filename=parent_norm)
    except SyntaxError:
        return targets, None
    parent_dir = str(PurePosixPath(parent_norm).parent)
    inc_tests = parent_norm not in TEST_CATALOG_FILES and not parent_norm.startswith(("tests/", "ci/tests/"))
    interps = {"bash", "sh", "/bin/bash", "/bin/sh", "python", "python3", "/usr/bin/python3"}

    def _add_path_literal(val):
        if not isinstance(val, str):
            return
        for tok in _extract_script_tokens(val, parent_norm, include_tests=True):
            if tok in tree:
                targets.add(tok)

    var_bindings = {}
    list_bindings = {}
    poisoned_vars = set()

    def _resolve_strs(node, depth=0):
        if depth > 12 or node is None:
            return None
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            return {node.value}
        if isinstance(node, ast.Name):
            if node.id in poisoned_vars or node.id not in var_bindings:
                return None
            return set(var_bindings[node.id])
        if isinstance(node, ast.Attribute):
            if isinstance(node.value, ast.Name) and node.value.id == "sys" and node.attr == "executable":
                return {"python3"}
            return None
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            rhs = _resolve_strs(node.right, depth + 1)
            if not rhs:
                return None
            lhs = _resolve_strs(node.left, depth + 1)
            if lhs:
                return {f"{l}/{r}" for l in lhs for r in rhs}
            if isinstance(node.left, ast.Name) and node.left.id in ("BIN", "SCRIPT_DIR"):
                return {f"bin/{r}" for r in rhs}
            return set(rhs)
        if isinstance(node, ast.Call):
            fn = node.func.attr if isinstance(node.func, ast.Attribute) else (node.func.id if isinstance(node.func, ast.Name) else "")
            if fn in ("str", "Path", "PurePosixPath") and len(node.args) == 1:
                return _resolve_strs(node.args[0], depth + 1)
            if fn == "which" and node.args:
                return _resolve_strs(node.args[0], depth + 1)
            if fn == "join" and len(node.args) >= 2 and isinstance(node.func, ast.Attribute):
                parts = [_resolve_strs(a, depth + 1) for a in node.args]
                if all(parts):
                    acc = parts[0]
                    for pset in parts[1:]:
                        acc = {f"{a}/{b}" for a in acc for b in pset}
                    return acc
            return None
        if isinstance(node, ast.IfExp):
            b = _resolve_strs(node.body, depth + 1)
            o = _resolve_strs(node.orelse, depth + 1)
            if b and o:
                return b | o
            return b or o
        if isinstance(node, ast.BoolOp) and isinstance(node.op, ast.Or):
            acc = set()
            for v in node.values:
                rv = _resolve_strs(v, depth + 1)
                if rv:
                    acc.update(rv)
            return acc or None
        return None

    for stmt in ast.walk(ptree):
        t_names = []
        val_node = None
        if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
            t_names = [stmt.targets[0].id]
            val_node = stmt.value
        elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name) and stmt.value is not None:
            t_names = [stmt.target.id]
            val_node = stmt.value
        for tname in t_names:
            if tname in poisoned_vars:
                continue
            if isinstance(val_node, (ast.List, ast.Tuple)):
                if tname in list_bindings or tname in var_bindings:
                    poisoned_vars.add(tname)
                    var_bindings.pop(tname, None)
                    list_bindings.pop(tname, None)
                else:
                    list_bindings[tname] = val_node.elts
            else:
                rvals = _resolve_strs(val_node)
                if rvals:
                    var_bindings.setdefault(tname, set()).update(rvals)
                else:
                    poisoned_vars.add(tname)
                    var_bindings.pop(tname, None)
                    list_bindings.pop(tname, None)

    for node in ast.walk(ptree):
        if isinstance(node, ast.Constant) and isinstance(node.value, str) and inc_tests:
            sval = node.value.strip()
            if "/" in sval and sval.endswith((".sh", ".py", ".mjs", ".js", ".ts")) and "\n" not in sval and " " not in sval:
                _add_path_literal(sval)
        elif isinstance(node, ast.Call):
            fname = ""
            if isinstance(node.func, ast.Attribute):
                fname = node.func.attr
            elif isinstance(node.func, ast.Name):
                fname = node.func.id
            if fname in ("run", "check_output", "check_call", "Popen", "call", "system"):
                if node.args:
                    arg0 = node.args[0]
                    elts = None
                    if isinstance(arg0, (ast.List, ast.Tuple)) and arg0.elts:
                        elts = arg0.elts
                    elif isinstance(arg0, ast.Name) and arg0.id not in poisoned_vars and arg0.id in list_bindings:
                        elts = list_bindings[arg0.id]
                    if elts:
                        resolved_per_elt = [_resolve_strs(elt) for elt in elts]
                        before = len(targets)
                        for rset in resolved_per_elt:
                            if rset:
                                for ci in rset:
                                    _add_path_literal(ci)
                        if strict_dynamic:
                            res0 = resolved_per_elt[0]
                            if not res0:
                                return None, f"{parent_norm} invokes dynamic subprocess target"
                            if res0 & interps:
                                idx = 1
                                while idx < len(elts):
                                    ri = resolved_per_elt[idx]
                                    if ri and all(s.startswith("-") and s not in ("-c", "-n", "-m", "--version") for s in ri):
                                        idx += 1
                                        continue
                                    break
                                if idx < len(elts):
                                    r_arg = resolved_per_elt[idx]
                                    if not r_arg and len(targets) == before:
                                        return None, f"{parent_norm} invokes dynamic subprocess target"
                    else:
                        r0 = _resolve_strs(arg0)
                        if r0:
                            for ci in r0:
                                _add_path_literal(ci)
                        elif strict_dynamic:
                            return None, f"{parent_norm} invokes dynamic subprocess target"
            elif fname == "spec_from_file_location" and len(node.args) >= 2:
                r1 = _resolve_strs(node.args[1])
                if r1:
                    for jp in r1:
                        cand = f"{parent_dir}/{jp}" if "/" not in jp and parent_dir != "." else jp
                        _add_path_literal(cand)
        elif isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            if isinstance(node.right, ast.Constant) and isinstance(node.right.value, str):
                rv = node.right.value
                if rv.endswith((".sh", ".py", ".mjs", ".js", ".ts", ".json", ".yml", ".yaml")):
                    if "/" in rv:
                        _add_path_literal(rv)
                    elif isinstance(node.left, ast.Name) and node.left.id in ("BIN", "SCRIPT_DIR"):
                        _add_path_literal(f"bin/{rv}")
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            if isinstance(node, ast.ImportFrom) and node.module:
                mod_rel = node.module.replace(".", "/") + ".py"
                pkg_rel = node.module.replace(".", "/") + "/__init__.py"
                for cand in (mod_rel, pkg_rel):
                    np = normalize_repo_path(cand)
                    if np in tree:
                        targets.add(np)
            elif isinstance(node, ast.Import):
                for alias in node.names:
                    mod_rel = alias.name.replace(".", "/") + ".py"
                    pkg_rel = alias.name.replace(".", "/") + "/__init__.py"
                    for cand in (mod_rel, pkg_rel):
                        np = normalize_repo_path(cand)
                        if np in tree:
                            targets.add(np)
    return targets, None


def _analyze_script_body(text, parent_norm, tree, store, ref, env_data_vars=(), strict_dynamic=True):
    if parent_norm.endswith(".py"):
        targets, err = _extract_py_ast_targets(text, parent_norm, tree, strict_dynamic=strict_dynamic)
        if err:
            return None, None, err
        return targets, set(), None

    targets = set()
    eval_generators = set()
    stripped = _strip_script_comments(text, parent_norm)
    shell_only = _strip_non_shell_heredocs(stripped)
    inc_tests = parent_norm not in TEST_CATALOG_FILES
    targets.update(_extract_script_tokens(shell_only, parent_norm, include_tests=inc_tests))
    targets.update(_expand_single_level_globs(shell_only, parent_norm, tree))

    guarded_vars = _validate_shell_var_guards(shell_only, env_data_vars)

    for m_eval in re.finditer(r"""(?:^|[\s;&|])eval\s+([^\n;&|]+)""", shell_only):
        expr = m_eval.group(1).strip()
        if _is_benign_bash32_eval_idiom(expr):
            continue
        m_sub = re.match(r'^"?\$\((.+)\)"?$', expr)
        if not m_sub:
            if strict_dynamic:
                return None, None, f"{parent_norm} uses unanchored dynamic eval: {expr!r}"
            continue
        inner = m_sub.group(1).strip()
        gen_toks = _extract_script_tokens(inner, parent_norm, include_tests=inc_tests)
        if not gen_toks:
            if strict_dynamic and not re.search(r"python3?.*-.*<<", inner):
                return None, None, f"{parent_norm} eval command substitution names no concrete generator script: {inner!r}"
            continue
        for gt in gen_toks:
            targets.add(gt)
            eval_generators.add(gt)

    for m_tpl in re.finditer(r"""(?:^|[\s;&|("'])(?:(?:bash|sh|/bin/bash|/bin/sh|python3?|/usr/bin/python3)\s+)?("?)(\.?/?[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*)/\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?([A-Za-z0-9_.-]*)\1""", shell_only):
        _, raw_dir, var_name, suffix = m_tpl.group(1), m_tpl.group(2), m_tpl.group(3), m_tpl.group(4)
        if var_name in ("ROOT", "FM_ROOT", "SCRIPT_DIR", "BIN", "FM_HOME", "GITHUB_WORKSPACE", "TMPDIR", "PWD"):
            continue
        norm_dir = _join_repo_rel(parent_norm, raw_dir) if raw_dir.startswith("./") else normalize_repo_path(raw_dir)
        if var_name not in guarded_vars:
            if strict_dynamic and (var_name in env_data_vars or any(tp.startswith(norm_dir + "/") for tp in tree)):
                return None, None, f"{parent_norm} expands unvalidated variable ${var_name} into path template {raw_dir}/${var_name}{suffix}"
        else:
            prefix = norm_dir.rstrip("/") + "/"
            suf_low = suffix.lower()
            for tp in tree:
                if tp.startswith(prefix) and "/" not in tp[len(prefix):]:
                    if not suf_low or tp.endswith(suf_low):
                        targets.add(tp)

    if strict_dynamic:
        for raw_ln in shell_only.splitlines():
            ln = raw_ln.strip()
            if not ln or ln.startswith("#"):
                continue
            m_dyn_interp = re.match(r"""^(?:bash|sh|/bin/bash|/bin/sh|python3?|/usr/bin/python3)\s+["']?\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?["']?(?:\s|$)""", ln)
            if m_dyn_interp:
                v = m_dyn_interp.group(1)
                if v in env_data_vars or not re.search(rf"""\b{re.escape(v)}=["']?[A-Za-z0-9_./-]+\.(?:sh|py)["']?""", shell_only):
                    return None, None, f"{parent_norm} executes unanchored dynamic variable ${v}"

    for kind, body in _extract_inline_bodies(text):
        sub_norm = f"{parent_norm}.inline.{'py' if kind == 'py' else 'sh'}"
        sub_t, sub_ev, sub_err = _analyze_script_body(body, sub_norm, tree, store, ref, env_data_vars=env_data_vars, strict_dynamic=strict_dynamic)
        if sub_err:
            return None, None, sub_err
        targets.update(sub_t)
        eval_generators.update(sub_ev)

    return targets, eval_generators, None


def _check_run_github_expressions(run_text, wf_path, with_bindings, input_defaults, is_external_trigger, audited_sha_outputs):
    resolved_text = run_text
    for m in re.finditer(r"\$\{\{\s*(.*?)\s*\}\}", run_text, re.S):
        expr = m.group(1).strip()
        if expr in SAFE_CI_SCALAR_EXPRS:
            continue
        if re.fullmatch(r"matrix\.[A-Za-z_][A-Za-z0-9_.-]*", expr):
            continue
        if expr in audited_sha_outputs:
            continue
        m_in = re.fullmatch(r"inputs\.([A-Za-z0-9_-]+)", expr)
        if m_in:
            iname = m_in.group(1)
            if is_external_trigger:
                return None, f"{wf_path}: untrusted external ${{{{ {expr} }}}} interpolated directly into run: block"
            vals = set()
            if iname in with_bindings:
                vals.update(with_bindings[iname])
            elif iname in input_defaults:
                vals.add(input_defaults[iname])
            if not vals:
                return None, f"{wf_path}: unresolved ${{{{ {expr} }}}} interpolated directly into run: block"
            for val in vals:
                if not isinstance(val, str) or not SAFE_RUN_LITERAL_RE.fullmatch(val):
                    return None, f"{wf_path}: unsafe caller with: value {val!r} for ${{{{ {expr} }}}} in run: block"
            if len(vals) == 1:
                resolved_text = resolved_text.replace(m.group(0), next(iter(vals)))
            else:
                resolved_text = resolved_text.replace(m.group(0), " ".join(sorted(vals)))
            continue
        return None, f"{wf_path}: untrusted GitHub expression ${{{{ {expr} }}}} interpolated directly into run: block"
    return resolved_text, None


def _check_yaml_env_hostile(env_map, source_name):
    if not isinstance(env_map, dict):
        return None
    for k, v in env_map.items():
        ks = str(k)
        if ks.startswith("BASH_FUNC_") or ks.endswith("%%") or ks.endswith("()"):
            return f"{source_name}: forbidden BASH_FUNC environment key {ks!r}"
        if isinstance(v, str) and v.lstrip().startswith("() {"):
            return f"{source_name}: forbidden shell-function value for env key {ks!r}"
    return None


def _collect_audited_sha_outputs(steps):
    out = set()
    if not isinstance(steps, list):
        return out
    for step in steps:
        if not isinstance(step, dict):
            continue
        sid = step.get("id")
        run_s = step.get("run")
        if isinstance(sid, str) and sid.strip() and isinstance(run_s, str):
            if "GITHUB_OUTPUT" in run_s and ("rev-parse" in run_s or "merge-base" in run_s):
                for m in re.finditer(r"([A-Za-z0-9_]*sha[A-Za-z0-9_]*)=", run_s, re.I):
                    out.add(f"steps.{sid.strip()}.outputs.{m.group(1)}")
    return out


def _walk_workflow_or_action(repo_dir, ref, tree, store, norm_path, with_bindings, visited_calls, row1, row2, eval_gens):
    call_key = (norm_path, tuple(sorted((k, tuple(sorted(v))) for k, v in with_bindings.items())))
    if call_key in visited_calls:
        return None
    visited_calls.add(call_key)
    entry = tree.get(norm_path)
    if entry is None:
        return f"{ref}:{norm_path} referenced by workflow/action does not exist"
    raw, berr = _read_blob_from_entry(repo_dir, ref, entry, store=store)
    if berr:
        return berr
    try:
        doc = _parse_yaml_strict(raw.decode("utf-8"), f"{ref}:{norm_path}")
    except (UnicodeError, YamlParseError) as exc:
        return f"{ref}:{norm_path} invalid YAML: {exc}"
    if not isinstance(doc, dict):
        return f"{ref}:{norm_path} YAML root must be a mapping"
    row1.add(norm_path)

    is_action = norm_path.endswith(("/action.yml", "/action.yaml")) or norm_path in ("action.yml", "action.yaml")
    env_err = _check_yaml_env_hostile(doc.get("env"), f"{ref}:{norm_path}")
    if env_err:
        return env_err

    on_block = doc.get("on")
    if on_block is None and True in doc:
        on_block = doc[True]
    input_defaults = {}
    is_external = False
    if is_action:
        in_map = doc.get("inputs")
        if isinstance(in_map, dict):
            for iname, icfg in in_map.items():
                if isinstance(icfg, dict) and isinstance(icfg.get("default"), str):
                    input_defaults[str(iname)] = icfg["default"]
    else:
        if isinstance(on_block, dict):
            if "workflow_dispatch" in on_block:
                wd = on_block.get("workflow_dispatch")
                if isinstance(wd, dict) and isinstance(wd.get("inputs"), dict):
                    is_external = True
                    for iname, icfg in wd["inputs"].items():
                        if isinstance(icfg, dict) and isinstance(icfg.get("default"), str):
                            input_defaults[str(iname)] = icfg["default"]
            if "workflow_call" in on_block:
                wc = on_block.get("workflow_call")
                if isinstance(wc, dict) and isinstance(wc.get("inputs"), dict):
                    if not with_bindings:
                        is_external = True
                    for iname, icfg in wc["inputs"].items():
                        if isinstance(icfg, dict) and isinstance(icfg.get("default"), str):
                            input_defaults[str(iname)] = icfg["default"]

    def process_steps(steps, parent_env):
        if not isinstance(steps, list):
            return None
        audited_outputs = _collect_audited_sha_outputs(steps)
        for step in steps:
            if not isinstance(step, dict):
                continue
            s_env = step.get("env")
            eerr = _check_yaml_env_hostile(s_env, f"{ref}:{norm_path}")
            if eerr:
                return eerr
            merged_env = dict(parent_env)
            if isinstance(s_env, dict):
                merged_env.update(s_env)
            env_data_vars = {
                str(ek) for ek, ev in merged_env.items()
                if isinstance(ev, str) and "${{" in ev
            }
            uses = step.get("uses")
            if isinstance(uses, str) and uses.strip().startswith("./"):
                use_target = normalize_repo_path(uses.strip())
                if use_target in tree:
                    child_path = use_target
                elif f"{use_target}/action.yml" in tree:
                    child_path = f"{use_target}/action.yml"
                elif f"{use_target}/action.yaml" in tree:
                    child_path = f"{use_target}/action.yaml"
                else:
                    return f"{ref}:{norm_path}: local uses target {uses!r} missing action.yml"
                child_with = {}
                sw = step.get("with")
                if isinstance(sw, dict):
                    for wk, wv in sw.items():
                        if isinstance(wv, str):
                            m_in = re.fullmatch(r"\$\{\{\s*inputs\.([A-Za-z0-9_-]+)\s*\}\}", wv.strip())
                            if m_in:
                                iname = m_in.group(1)
                                if iname in with_bindings:
                                    child_with[str(wk)] = set(with_bindings[iname])
                                elif not is_external and iname in input_defaults:
                                    child_with[str(wk)] = {input_defaults[iname]}
                                else:
                                    child_with[str(wk)] = {wv}
                            else:
                                child_with[str(wk)] = {wv}
                        elif wv is not None:
                            child_with[str(wk)] = {str(wv)}
                cerr = _walk_workflow_or_action(repo_dir, ref, tree, store, child_path, child_with, visited_calls, row1, row2, eval_gens)
                if cerr:
                    return cerr
            run_s = step.get("run")
            if isinstance(run_s, str):
                res_run, rerr = _check_run_github_expressions(
                    run_s, f"{ref}:{norm_path}", with_bindings, input_defaults, is_external, audited_outputs
                )
                if rerr:
                    return rerr
                targets, ev_gens, aerr = _analyze_script_body(res_run, norm_path, tree, store, ref, env_data_vars=env_data_vars)
                if aerr:
                    return aerr
                for t in targets:
                    if t in tree:
                        row1.add(t)
                        if re.search(r"(^|/)(eval|evals|benchmark|benchmarks|scorer|scorers)(/|_|-|\.)", t):
                            row2.add(t)
                eval_gens.update(ev_gens)
        return None

    root_env = doc.get("env") if isinstance(doc.get("env"), dict) else {}
    if is_action:
        runs = doc.get("runs")
        if isinstance(runs, dict) and isinstance(runs.get("steps"), list):
            return process_steps(runs["steps"], root_env)
        return None

    jobs = doc.get("jobs")
    if isinstance(jobs, dict):
        for _, job in jobs.items():
            if not isinstance(job, dict):
                continue
            j_strat = job.get("strategy")
            if isinstance(j_strat, dict) and isinstance(j_strat.get("matrix"), dict):
                def _scan_matrix_taint(val):
                    if isinstance(val, str):
                        for mm in re.finditer(r"\$\{\{\s*(.*?)\s*\}\}", val, re.S):
                            mexpr = mm.group(1).strip()
                            if re.search(r"\b(inputs|github\.event)\.", mexpr):
                                return f"{ref}:{norm_path}: untrusted ${{{{ {mexpr} }}}} in strategy.matrix"
                    elif isinstance(val, list):
                        for item in val:
                            terr = _scan_matrix_taint(item)
                            if terr:
                                return terr
                    elif isinstance(val, dict):
                        for item in val.values():
                            terr = _scan_matrix_taint(item)
                            if terr:
                                return terr
                    return None
                merr = _scan_matrix_taint(j_strat["matrix"])
                if merr:
                    return merr
            j_env = job.get("env")
            eerr = _check_yaml_env_hostile(j_env, f"{ref}:{norm_path}")
            if eerr:
                return eerr
            merged_env = dict(root_env)
            if isinstance(j_env, dict):
                merged_env.update(j_env)
            j_uses = job.get("uses")
            if isinstance(j_uses, str) and j_uses.strip().startswith("./"):
                callee = normalize_repo_path(j_uses.strip())
                child_with = {}
                jw = job.get("with")
                if isinstance(jw, dict):
                    for wk, wv in jw.items():
                        if isinstance(wv, str):
                            m_in = re.fullmatch(r"\$\{\{\s*inputs\.([A-Za-z0-9_-]+)\s*\}\}", wv.strip())
                            if m_in and m_in.group(1) in with_bindings:
                                child_with[str(wk)] = set(with_bindings[m_in.group(1)])
                            else:
                                child_with[str(wk)] = {wv}
                        elif wv is not None:
                            child_with[str(wk)] = {str(wv)}
                cerr = _walk_workflow_or_action(repo_dir, ref, tree, store, callee, child_with, visited_calls, row1, row2, eval_gens)
                if cerr:
                    return cerr
            serr = process_steps(job.get("steps"), merged_env)
            if serr:
                return serr
    return None

