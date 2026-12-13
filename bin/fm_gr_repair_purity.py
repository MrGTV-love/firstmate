#!/usr/bin/python3 -IB
"""Offline local-only governance and closed read-only purity verifiers for repair-lane."""
WORKFLOW_ALLOWED_TOP_KEYS = frozenset({"name", "run-name", "on", "permissions", "env", "defaults", "concurrency", "jobs"})
WORKFLOW_ALLOWED_TRIGGERS = frozenset({"push", "pull_request", "workflow_dispatch", "schedule"})
WORKFLOW_ALLOWED_JOB_KEYS = frozenset({"name", "runs-on", "needs", "if", "permissions", "timeout-minutes", "env", "defaults", "concurrency", "continue-on-error", "steps"})
WORKFLOW_ALLOWED_RUNNERS = frozenset({"ubuntu-latest", "ubuntu-24.04", "ubuntu-22.04", "macos-latest", "macos-15", "macos-14"})
WORKFLOW_ALLOWED_STEP_KEYS = frozenset({"name", "id", "if", "run", "uses", "with", "env", "shell", "working-directory", "timeout-minutes", "continue-on-error"})
WORKFLOW_ALLOWED_SHELLS = frozenset({"<default>", "bash", "sh", "python"})
WORKFLOW_ENV_KEY_RE = re.compile(r"^(?:PYTHONDONTWRITEBYTECODE|CI|(?:APP|GATE|CHECK)_[A-Z0-9_]+)$")
SAFE_PRINTF_FMT_RE = re.compile(r"^(?:[^%]|%%|%[-+ #0]*(?:[1-9][0-9]*)?(?:\.[0-9]+)?[sdioxXfeEgGcbq])*$")
SAFE_SHELL_READONLY_CMDS = frozenset({
    "echo", "printf", "true", "false", "exit", "return", "test", "[", "grep", "egrep", "fgrep",
    "awk", "sed", "head", "tail", "wc", "cut", "sort", "uniq", "tr", "cat", "diff", "cmp", "stat",
    "ls", "basename", "dirname", "pwd", "id", "uname", "date", "env", "bash", "/bin/bash", "sh", "/bin/sh",
    "python3", "/usr/bin/python3", "git", "/usr/bin/git", "shellcheck", "jq",
})
SAFE_GIT_READONLY_SUBCMDS = frozenset({"diff", "status", "rev-parse", "merge-base", "ls-files", "ls-tree", "cat-file", "log", "show", "rev-list", "for-each-ref", "show-ref", "check-ref-format"})
FORBIDDEN_BINARY_EXTS = (".so", ".pyd", ".dylib", ".dll", ".pyc", ".pyo", ".pth")
FORBIDDEN_PY_FILES = frozenset({"sitecustomize.py", "usercustomize.py"})


def _load_trusted_checkout_shas(home_dir=None):
    shas = set(TRUSTED_OFFICIAL_CHECKOUT_SHAS)
    if home_dir:
        cfg_file = Path(home_dir) / "config" / "trusted-checkout-shas.json"
        if os.path.lexists(str(cfg_file)):
            raw, st = _read_no_follow_bytes(cfg_file)
            if st.st_uid not in (0, os.geteuid()) or (st.st_mode & 0o002) != 0:
                raise ObjectIntegrityError(f"unsafe trusted-checkout-shas.json permissions at {cfg_file}")
            parsed = strict_json_loads(raw.decode("utf-8"))
            if isinstance(parsed, list):
                for s in parsed:
                    if isinstance(s, str) and re.fullmatch(r"[0-9a-f]{40}", s.lower()):
                        shas.add(s.lower())
    return frozenset(shas)


def _is_repo_governed_at_refs(repo_dir, refs):
    _load_extended_stdlib()
    info = _resolve_git_dirs_pure(repo_dir)
    err = _verify_repo_object_integrity(repo_dir, repo_info=info)
    if err:
        raise ObjectIntegrityError(err)
    markers = []
    with _VerifiedObjectStore(info) as vstore:
        for ref in refs:
            if not ref:
                continue
            r_res = _isolated_git_run(repo_dir, "rev-parse", "--verify", f"{ref}^{{commit}}", repo_info=info)
            if r_res.returncode != 0 or not COMMIT_SHA_RE.match(r_res.stdout.strip()):
                raise ObjectIntegrityError(f"cannot resolve governance ref {ref!r}")
            oid = r_res.stdout.strip().lower()
            t_oid, _, _ = vstore.read_commit(oid)
            files, _ = vstore.walk_tree_closure(t_oid, max_entries=MAX_REPO_TREE_ENTRIES, materialize_blobs=False)
            for k in files:
                if (
                    k in ("docs/guards/registry.json", "docs/defaults/registry.json", "bin/fm-guard-readiness.py")
                    or k.startswith(".github/workflows/")
                ):
                    markers.append(f"{ref}:{k}")
                    break
    return bool(markers), markers


def _parse_projects_md_local_only(projects_md_path, canonical_primary):
    if not os.path.lexists(str(projects_md_path)):
        return False, f"projects registry missing: {projects_md_path}"
    try:
        raw, st = _read_no_follow_bytes(projects_md_path)
    except OSError as exc:
        return False, f"projects registry unreadable: {exc}"
    if (st.st_mode & 0o002) != 0:
        return False, f"projects registry {projects_md_path} is world-writable"
    text = raw.decode("utf-8", errors="replace")
    target_real = os.path.realpath(str(canonical_primary))
    for ln in text.splitlines():
        s = ln.strip()
        if not s.startswith("|") or s.startswith("|---") or "|---" in s:
            continue
        cells = [c.strip().strip("`") for c in s.strip("|").split("|")]
        if len(cells) < 2:
            continue
        matched_path = False
        for c in cells:
            if c.startswith("/") and os.path.exists(c) and os.path.realpath(c) == target_real:
                matched_path = True
                break
        if not matched_path:
            continue
        row_joined = " ".join(cells).lower()
        has_remote_url = bool(re.search(r"https?://|git@|ssh://|file://", row_joined))
        if has_remote_url:
            return False, f"project {target_real} has a remote URL in {projects_md_path}"
        if any(c.lower() == "local-only" or "local-only" in c.lower().split() for c in cells):
            return True, None
        return False, f"project {target_real} is not registered as local-only in {projects_md_path}"
    return False, f"project {target_real} is not registered in {projects_md_path}"


def _is_authoritative_local_only(repo_dir, meta_vals, home_dir, remote_ref="", remote_url=""):
    if remote_ref or remote_url:
        return False, "remote push destination (--remote-ref/--remote-url) disqualifies offline local-only repair-lane"
    if not isinstance(meta_vals, dict) or meta_vals.get("mode") != "local-only":
        return False, "authoritative state/<task_id>.meta does not record mode=local-only"
    if not home_dir:
        return False, "supervisor home directory missing for data/projects.md check"
    try:
        info = _resolve_git_dirs_pure(repo_dir)
    except (OSError, ObjectIntegrityError) as exc:
        return False, str(exc)
    if info["remotes"]:
        return False, f"git config defines remote(s): {', '.join(sorted(info['remotes']))}"
    common = info["common_dir"]
    rem_refs_dir = common / "refs" / "remotes"
    if rem_refs_dir.is_dir():
        for _, _, rfiles in os.walk(str(rem_refs_dir), followlinks=False):
            if rfiles:
                return False, "repository has loose refs/remotes/* entries"
    packed = common / "packed-refs"
    if os.path.lexists(str(packed)):
        pb, _ = _read_no_follow_bytes(packed)
        for ln in pb.decode("utf-8", errors="replace").splitlines():
            if " refs/remotes/" in ln:
                return False, "repository has packed refs/remotes/* entries"
    proj_md = Path(home_dir) / "data" / "projects.md"
    ok_reg, reg_err = _parse_projects_md_local_only(proj_md, info["primary_top"])
    if not ok_reg:
        return False, reg_err
    return True, None


def _verify_pure_readonly_python(text, rel_path, tree, vstore, bytecode_suppressed, visited_py=None):
    _load_extended_stdlib()
    if visited_py is None:
        visited_py = set()
    if rel_path in visited_py:
        return None
    visited_py.add(rel_path)
    stdlib_lower = _build_all_stdlib_lower()
    for tp in tree:
        base = PurePosixPath(tp).name.lower()
        if base in FORBIDDEN_PY_FILES or any(base.endswith(ext) for ext in FORBIDDEN_BINARY_EXTS):
            return f"forbidden Python artifact in tree: {tp}"
    parent_dirs = {""}
    cur = PurePosixPath(rel_path).parent
    while str(cur) not in ("", "."):
        parent_dirs.add(str(cur))
        cur = cur.parent
    for tp in tree:
        tp_p = PurePosixPath(tp)
        tp_dir = "" if str(tp_p.parent) == "." else str(tp_p.parent)
        if tp_dir in parent_dirs and tp.endswith(".py"):
            stem = tp_p.stem.lower()
            if stem in stdlib_lower:
                return f"repo file {tp} shadows Python stdlib module {stem!r}"
        elif tp_dir in parent_dirs and tp_p.name.lower() in stdlib_lower:
            return f"repo entry {tp} shadows Python stdlib module {tp_p.name!r}"

    try:
        ptree = ast.parse(text, filename=rel_path)
    except SyntaxError as exc:
        return f"invalid Python syntax in {rel_path}: {exc}"

    forbidden_calls = {"eval", "exec", "compile", "__import__", "setattr", "delattr", "globals", "locals", "vars", "open"}
    allowed_imports = {"sys", "os", "json", "re", "pathlib", "subprocess", "hashlib", "argparse", "collections", "itertools", "functools", "typing", "shlex", "stat"}

    for node in ast.walk(ptree):
        if isinstance(node, (ast.Assign, ast.AugAssign, ast.AnnAssign)):
            targets = node.targets if isinstance(node, ast.Assign) else [node.target]
            for t in targets:
                if isinstance(t, (ast.Attribute, ast.Subscript)):
                    return f"{rel_path}: attribute/subscript write forbidden in pure readonly Python"
        elif isinstance(node, ast.Delete):
            for t in node.targets:
                if isinstance(t, (ast.Attribute, ast.Subscript)):
                    return f"{rel_path}: attribute/subscript delete forbidden in pure readonly Python"
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            mods = [a.name for a in node.names] if isinstance(node, ast.Import) else ([node.module] if node.module else [])
            for mod in mods:
                top = mod.split(".", 1)[0]
                if top == "importlib":
                    return f"{rel_path}: importlib forbidden in pure readonly Python"
                local_cands = [
                    normalize_repo_path(mod.replace(".", "/") + ".py"),
                    normalize_repo_path(mod.replace(".", "/") + "/__init__.py"),
                ]
                local_hit = next((c for c in local_cands if c in tree), None)
                if local_hit:
                    if not bytecode_suppressed:
                        return f"{rel_path}: repo-local import {mod!r} requires bytecode suppression (-B or PYTHONDONTWRITEBYTECODE=1 without -E/-I)"
                    if top.lower() in stdlib_lower:
                        return f"{rel_path}: local import {mod!r} shadows stdlib"
                    lentry = tree[local_hit]
                    if lentry[0] == "120000" or lentry[1] != "blob":
                        return f"{rel_path}: unsafe local import target {local_hit}"
                    _, lbytes = vstore.get(lentry[2])
                    sub_err = _verify_pure_readonly_python(lbytes.decode("utf-8"), local_hit, tree, vstore, bytecode_suppressed, visited_py=visited_py)
                    if sub_err:
                        return sub_err
                elif top not in allowed_imports:
                    return f"{rel_path}: disallowed import {mod!r} in pure readonly Python"
        elif isinstance(node, ast.Call):
            if isinstance(node.func, ast.Name):
                if node.func.id in forbidden_calls:
                    return f"{rel_path}: forbidden call {node.func.id}()"
            elif isinstance(node.func, ast.Attribute):
                attr = node.func.attr
                if attr in ("system", "popen", "remove", "unlink", "rmdir", "mkdir", "makedirs", "rename", "replace", "chmod", "chown", "write_text", "write_bytes", "open", "putenv", "unsetenv", "execv", "execve", "spawnv"):
                    return f"{rel_path}: forbidden mutating call .{attr}()"
                if attr in ("run", "check_output"):
                    if not node.args or not isinstance(node.args[0], (ast.List, ast.Tuple)):
                        return f"{rel_path}: subprocess.{attr} requires literal argv list"
                    argv_lits = []
                    for elt in node.args[0].elts:
                        if not isinstance(elt, ast.Constant) or not isinstance(elt.value, str):
                            return f"{rel_path}: subprocess.{attr} argv must be constant string literals"
                        argv_lits.append(elt.value)
                    for kw in node.keywords:
                        if kw.arg == "shell" and isinstance(kw.value, ast.Constant) and kw.value.value:
                            return f"{rel_path}: subprocess.{attr}(shell=True) forbidden"
                    serr = _verify_pure_readonly_argv(argv_lits, rel_path, tree, vstore, {})
                    if serr:
                        return serr
    return None


def _verify_pure_readonly_argv(argv, source_name, tree, vstore, yaml_env):
    if not argv:
        return None
    cmd = argv[0]
    if cmd == "/usr/bin/env":
        if len(argv) < 2 or argv[1] not in ("bash", "sh", "python3"):
            return f"{source_name}: /usr/bin/env target {argv[1:2]!r} disallowed"
        return _verify_pure_readonly_argv(argv[1:], source_name, tree, vstore, yaml_env)
    if cmd in ("bash", "/bin/bash", "sh", "/bin/sh"):
        idx = 1
        while idx < len(argv) and argv[idx].startswith("-"):
            if argv[idx] == "-c":
                if idx + 1 >= len(argv):
                    return f"{source_name}: {cmd} -c missing body"
                return _verify_pure_readonly_shell(argv[idx + 1], f"{source_name}:-c", tree, vstore, yaml_env)
            if argv[idx] not in ("-e", "-u", "-p", "-eu", "-euo", "pipefail"):
                return f"{source_name}: disallowed shell flag {argv[idx]!r}"
            idx += 1
        if idx < len(argv):
            target = normalize_repo_path(argv[idx])
            if target not in tree or tree[target][0] == "120000":
                return f"{source_name}: shell target {argv[idx]!r} missing or symlink"
            _, b = vstore.get(tree[target][2])
            return _verify_pure_readonly_shell(b.decode("utf-8"), target, tree, vstore, yaml_env)
        return None
    if cmd in ("python3", "/usr/bin/python3"):
        flags = set()
        idx = 1
        while idx < len(argv) and argv[idx].startswith("-"):
            tok = argv[idx]
            if tok == "-c":
                if idx + 1 >= len(argv):
                    return f"{source_name}: python3 -c missing code"
                bc = ("B" in flags) or (("E" not in flags) and ("I" not in flags) and yaml_env.get("PYTHONDONTWRITEBYTECODE") == "1")
                return _verify_pure_readonly_python(argv[idx + 1], f"{source_name}:-c.py", tree, vstore, bc)
            if not re.fullmatch(r"-[IBEs]+", tok):
                return f"{source_name}: disallowed python3 flag {tok!r}"
            flags.update(tok[1:])
            idx += 1
        if idx < len(argv):
            target = normalize_repo_path(argv[idx])
            if target not in tree or tree[target][0] == "120000":
                return f"{source_name}: python3 target {argv[idx]!r} missing or symlink"
            bc = ("B" in flags) or (("E" not in flags) and ("I" not in flags) and yaml_env.get("PYTHONDONTWRITEBYTECODE") == "1")
            _, b = vstore.get(tree[target][2])
            return _verify_pure_readonly_python(b.decode("utf-8"), target, tree, vstore, bc)
        return None
    if cmd in ("git", "/usr/bin/git"):
        idx = 1
        while idx < len(argv) and argv[idx].startswith("-"):
            if argv[idx] in ("--no-replace-objects", "--no-pager"):
                idx += 1
            elif argv[idx] == "-C" and idx + 1 < len(argv):
                idx += 2
            else:
                return f"{source_name}: disallowed git pre-option {argv[idx]!r}"
        if idx >= len(argv) or argv[idx] not in SAFE_GIT_READONLY_SUBCMDS:
            return f"{source_name}: disallowed git subcommand {argv[idx:idx+1]!r}"
        for arg in argv[idx + 1:]:
            if arg.startswith("--output"):
                return f"{source_name}: mutating git option {arg!r} forbidden"
        return None
    if cmd == "printf":
        if len(argv) < 2:
            return f"{source_name}: printf missing format"
        if argv[1].startswith("-"):
            return f"{source_name}: printf options ({argv[1]!r}) forbidden"
        if not SAFE_PRINTF_FMT_RE.fullmatch(argv[1]):
            return f"{source_name}: unsafe printf format {argv[1]!r}"
        return None
    if cmd.startswith("./") or "/" in cmd:
        target = normalize_repo_path(cmd)
        if target in tree and tree[target][0] != "120000":
            _, b = vstore.get(tree[target][2])
            if target.endswith(".py"):
                bc = yaml_env.get("PYTHONDONTWRITEBYTECODE") == "1"
                return _verify_pure_readonly_python(b.decode("utf-8"), target, tree, vstore, bc)
            return _verify_pure_readonly_shell(b.decode("utf-8"), target, tree, vstore, yaml_env)
    if cmd not in SAFE_SHELL_READONLY_CMDS:
        return f"{source_name}: disallowed command {cmd!r} in pure readonly shell"
    return None


def _verify_pure_readonly_shell(text, source_name, tree, vstore, yaml_env):
    for pat, label in (
        (r"\$\(\(", "arithmetic expansion $((...))"),
        (r"\$\[", "arithmetic expansion $[...]"),
        (r"(?:^|[\s;&|])\(\(", "arithmetic compound ((...))"),
        (r"(?:^|[\s;&|])\[\[", "bash [[ ... ]] conditional"),
        (r"\$\{!", "indirect variable expansion ${!...}"),
        (r"\$\{[A-Za-z_][A-Za-z0-9_]*\[", "array subscript expansion ${x[...]}"),
        (r"\$\{[A-Za-z_][A-Za-z0-9_]*[:?+-]", "parameter expansion modifier"),
        (r"`", "backtick command substitution"),
        (r"\$'", "ANSI-C quoting"),
        (r'\$"', "localized string quoting"),
        (r"(?:^|[\s;&|])(?:eval|source|\.|exec|trap|declare|export|local|unset|read|let|command|builtin|alias|cd|pushd|popd)\b", "disallowed shell builtin"),
        (r"(?:^|[\s;&|])printf\s+-v\b", "printf -v assignment"),
        (r"(?<!2)>(?!&2)", "file output redirection"),
    ):
        if re.search(pat, text, re.M):
            return f"{source_name}: forbidden shell construct ({label})"
    for m_sub in re.finditer(r"\$\(([^()]+)\)", text):
        serr = _verify_pure_readonly_shell(m_sub.group(1), f"{source_name}:$(...)", tree, vstore, yaml_env)
        if serr:
            return serr
    const_scalars = {}
    for raw_ln in text.splitlines():
        ln = raw_ln.strip()
        if not ln or ln.startswith("#"):
            continue
        if ln in ("set -e", "set -u", "set -eu", "set -euo pipefail", "set -o pipefail"):
            continue
        m_asgn = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", ln)
        if m_asgn and not m_asgn.group(2).startswith("("):
            vname, vraw = m_asgn.group(1), m_asgn.group(2).strip()
            if (vraw.startswith("'") and vraw.endswith("'")) or (vraw.startswith('"') and vraw.endswith('"')):
                vval = vraw[1:-1]
            else:
                vval = vraw
            if vval.startswith("-"):
                const_scalars[vname] = (vval, False)
            else:
                const_scalars[vname] = (vval, True)
            continue
        in_sq = in_dq = False
        i = 0
        while i < len(ln):
            c = ln[i]
            if in_sq:
                if c == "'":
                    in_sq = False
            elif in_dq:
                if c == "\\" and i + 1 < len(ln):
                    i += 2
                    continue
                if c == '"':
                    in_dq = False
            else:
                if c == "'":
                    in_sq = True
                elif c == '"':
                    in_dq = True
                elif c == "$":
                    return f"{source_name}: unquoted $ expansion forbidden: {ln!r}"
                elif c in "*?[":
                    if not (c == "[" and (i == 0 or ln[i - 1] in " \t;&|") and i + 1 < len(ln) and ln[i + 1] == " "):
                        return f"{source_name}: unquoted glob forbidden: {ln!r}"
            i += 1
        stmts = re.split(r"\s*(?:&&|\|\||;)\s*", ln)
        for st in stmts:
            st = st.strip()
            if not st:
                continue
            try:
                toks = shlex.split(st, posix=True)
            except ValueError as exc:
                return f"{source_name}: shell parse error: {exc}"
            if not toks:
                continue
            if "$" in toks[0]:
                return f"{source_name}: dynamic command name {toks[0]!r} forbidden"
            after_dd = False
            resolved_argv = []
            for tidx, tok in enumerate(toks):
                if tok == "--":
                    after_dd = True
                    resolved_argv.append(tok)
                    continue
                if "$" in tok:
                    m_v = re.fullmatch(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", tok)
                    if m_v:
                        vname = m_v.group(1)
                        if vname in const_scalars:
                            val, non_dash = const_scalars[vname]
                            if not after_dd and not non_dash and toks[0] not in ("echo", "printf", "["):
                                return f"{source_name}: option-injecting variable ${vname}={val!r} before --"
                            resolved_argv.append(val)
                            continue
                    if not after_dd and toks[0] not in ("echo", "printf", "["):
                        return f"{source_name}: unvalidated variable {tok!r} in option-bearing position"
                resolved_argv.append(tok)
            aerr = _verify_pure_readonly_argv(resolved_argv, source_name, tree, vstore, yaml_env)
            if aerr:
                return aerr
    return None


def _verify_closed_workflow_env(env_map, source_name):
    if env_map is None:
        return {}, None
    if not isinstance(env_map, dict):
        return None, f"{source_name}: env must be a mapping"
    out = {}
    for k, v in env_map.items():
        ks = str(k)
        if not WORKFLOW_ENV_KEY_RE.fullmatch(ks):
            return None, f"{source_name}: disallowed YAML env key {ks!r}"
        if v is None or isinstance(v, (dict, list)):
            return None, f"{source_name}: YAML env {ks!r} must be scalar"
        vs = "true" if v is True else ("false" if v is False else str(v))
        if any(ord(ch) < 32 for ch in vs) or vs.lstrip().startswith("() {"):
            return None, f"{source_name}: unsafe YAML env value for {ks!r}"
        if ks == "PYTHONDONTWRITEBYTECODE" and vs != "1":
            return None, f"{source_name}: PYTHONDONTWRITEBYTECODE must be '1'"
        if ks == "CI" and vs not in ("1", "true"):
            return None, f"{source_name}: CI must be '1' or 'true'"
        out[ks] = vs
    return out, None


def _verify_closed_workflow_tree(wf_doc, wf_path, tree, vstore, affected_jobs, committed_required, trusted_shas):
    if not isinstance(wf_doc, dict):
        return f"{wf_path}: workflow must be a mapping"
    extra_top = set(wf_doc.keys()) - WORKFLOW_ALLOWED_TOP_KEYS - {True}
    if extra_top:
        return f"{wf_path}: disallowed workflow keys {sorted(str(k) for k in extra_top)}"
    on_blk = wf_doc.get("on", wf_doc.get(True))
    if isinstance(on_blk, dict):
        extra_tr = set(on_blk.keys()) - WORKFLOW_ALLOWED_TRIGGERS
        if extra_tr:
            return f"{wf_path}: disallowed triggers {sorted(str(k) for k in extra_tr)}"
    elif isinstance(on_blk, list):
        extra_tr = set(on_blk) - WORKFLOW_ALLOWED_TRIGGERS
        if extra_tr:
            return f"{wf_path}: disallowed triggers {sorted(str(k) for k in extra_tr)}"
    elif isinstance(on_blk, str) and on_blk not in WORKFLOW_ALLOWED_TRIGGERS:
        return f"{wf_path}: disallowed trigger {on_blk!r}"
    wf_env, eerr = _verify_closed_workflow_env(wf_doc.get("env"), wf_path)
    if eerr:
        return eerr
    wf_def_run = ((wf_doc.get("defaults") or {}).get("run") or {}) if isinstance(wf_doc.get("defaults"), dict) else {}
    if wf_def_run.get("working-directory") not in (None, "."):
        return f"{wf_path}: disallowed workflow working-directory"
    wf_shell = wf_def_run.get("shell") or "<default>"
    if wf_shell not in WORKFLOW_ALLOWED_SHELLS:
        return f"{wf_path}: disallowed workflow shell {wf_shell!r}"

    jobs = wf_doc.get("jobs") or {}
    if not isinstance(jobs, dict):
        return f"{wf_path}: jobs must be a mapping"
    closure = set(affected_jobs)
    changed = True
    while changed:
        changed = False
        for jid, jcfg in jobs.items():
            if not isinstance(jcfg, dict) or jid in closure:
                continue
            needs = jcfg.get("needs")
            nlist = [needs] if isinstance(needs, str) else (needs if isinstance(needs, list) else [])
            if any(n in closure for n in nlist):
                closure.add(jid)
                changed = True
    for jid in sorted(closure):
        jcfg = jobs.get(jid)
        if jcfg is None:
            continue
        if not isinstance(jcfg, dict):
            return f"{wf_path}: job {jid} must be a mapping"
        jname = str(jcfg.get("name") or jid)
        if jid in committed_required or jname in committed_required:
            return f"{wf_path}: affected job {jid!r} ({jname!r}) is in committed required-checks"
        extra_jk = set(jcfg.keys()) - WORKFLOW_ALLOWED_JOB_KEYS
        if extra_jk:
            return f"{wf_path}: job {jid} has disallowed keys {sorted(str(k) for k in extra_jk)}"
        if jcfg.get("runs-on") not in WORKFLOW_ALLOWED_RUNNERS:
            return f"{wf_path}: job {jid} has disallowed runs-on {jcfg.get('runs-on')!r}"
        j_env, jerr = _verify_closed_workflow_env(jcfg.get("env"), f"{wf_path}:{jid}")
        if jerr:
            return jerr
        merged_j_env = {**wf_env, **j_env}
        j_def_run = ((jcfg.get("defaults") or {}).get("run") or {}) if isinstance(jcfg.get("defaults"), dict) else {}
        if j_def_run.get("working-directory") not in (None, "."):
            return f"{wf_path}:{jid}: disallowed working-directory"
        j_shell = j_def_run.get("shell") or wf_shell
        if j_shell not in WORKFLOW_ALLOWED_SHELLS:
            return f"{wf_path}:{jid}: disallowed shell {j_shell!r}"
        for idx, step in enumerate(jcfg.get("steps") or []):
            if not isinstance(step, dict):
                return f"{wf_path}:{jid}[{idx}]: step must be a mapping"
            extra_sk = set(step.keys()) - WORKFLOW_ALLOWED_STEP_KEYS
            if extra_sk:
                return f"{wf_path}:{jid}[{idx}]: disallowed step keys {sorted(str(k) for k in extra_sk)}"
            if step.get("if") in (False, "false", "False"):
                return f"{wf_path}:{jid}[{idx}]: if: false gate bypass forbidden"
            if step.get("working-directory") not in (None, "."):
                return f"{wf_path}:{jid}[{idx}]: disallowed step working-directory"
            s_env, serr = _verify_closed_workflow_env(step.get("env"), f"{wf_path}:{jid}[{idx}]")
            if serr:
                return serr
            eff_env = {**merged_j_env, **s_env}
            uses = step.get("uses")
            run_s = step.get("run")
            if uses is not None and run_s is not None:
                return f"{wf_path}:{jid}[{idx}]: uses and run are mutually exclusive"
            if uses is not None:
                if not isinstance(uses, str) or not uses.startswith("actions/checkout@"):
                    return f"{wf_path}:{jid}[{idx}]: disallowed uses {uses!r}"
                ref_part = uses.split("@", 1)[1].strip()
                if ref_part not in ("v4", "v5", "v6") and ref_part.lower() not in trusted_shas:
                    return f"{wf_path}:{jid}[{idx}]: untrusted actions/checkout ref {ref_part!r}"
                sw = step.get("with")
                if not isinstance(sw, dict) or not (set(sw.keys()) <= {"persist-credentials", "fetch-depth"}):
                    return f"{wf_path}:{jid}[{idx}]: actions/checkout requires explicit with: {{persist-credentials: false}}"
                if sw.get("persist-credentials") is not False:
                    return f"{wf_path}:{jid}[{idx}]: actions/checkout must set persist-credentials: false"
                if "fetch-depth" in sw:
                    fd = sw["fetch-depth"]
                    if not (isinstance(fd, int) and not isinstance(fd, bool) and fd >= 0):
                        return f"{wf_path}:{jid}[{idx}]: fetch-depth must be non-negative int"
            elif run_s is not None:
                if not isinstance(run_s, str):
                    return f"{wf_path}:{jid}[{idx}]: run must be string"
                eff_shell = step.get("shell") or j_shell
                if eff_shell not in WORKFLOW_ALLOWED_SHELLS:
                    return f"{wf_path}:{jid}[{idx}]: disallowed effective_shell {eff_shell!r}"
                if eff_shell == "python":
                    bc = eff_env.get("PYTHONDONTWRITEBYTECODE") == "1"
                    perr = _verify_pure_readonly_python(run_s, f"{wf_path}:{jid}[{idx}].py", tree, vstore, bc)
                    if perr:
                        return perr
                else:
                    sh_err = _verify_pure_readonly_shell(run_s, f"{wf_path}:{jid}[{idx}]", tree, vstore, eff_env)
                    if sh_err:
                        return sh_err
    return None


def _load_committed_required_checks(tree, vstore):
    req = set()
    entry = tree.get(".github/required-checks.json")
    if entry is None:
        return req, None
    if entry[0] == "120000" or entry[1] != "blob":
        return None, ".github/required-checks.json is symlink or non-blob"
    _, raw = vstore.get(entry[2])
    try:
        parsed = strict_json_loads(raw.decode("utf-8"))
    except (ValueError, UnicodeError) as exc:
        return None, f".github/required-checks.json invalid JSON: {exc}"
    if isinstance(parsed, list):
        req.update(str(x) for x in parsed)
    elif isinstance(parsed, dict):
        for k in ("required", "checks", "contexts"):
            if isinstance(parsed.get(k), list):
                req.update(str(x) for x in parsed[k])
    return req, None

