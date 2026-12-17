#!/usr/bin/env python3
"""Structural transitive dependency and test-consumer graph for bin/fm-test-run.sh.

Resolves cross-file edges relative to each caller's directory (`caller_dir`) and
repository root across:
  - Python packages and scripts (AST Import / ImportFrom / package-initializer hierarchy
    and structural path/module literals)
  - Shell and Perl scripts (repo-relative `bin/...` paths, directory-relative
    `$(dirname ...)/...`, `${...}/...`, `./...`, `../...`, and `source`/`.` operands
    resolved against `caller_dir`, plus top-level `bin/<cmd>` executables)
  - ESM / TypeScript / JavaScript modules (relative specifiers with extensionless,
    `.js` -> `.ts`, `.mjs` -> `.mts`/`.ts`, `.cjs` -> `.cts`, and `/index.*` resolution)
"""

from __future__ import annotations

import argparse
import ast
import os
from pathlib import Path, PurePosixPath
import posixpath
import re
import sys

_SCRIPT_EXTS = (".sh", ".py", ".mjs", ".pl", ".ts", ".js", ".mts", ".cts", ".cjs")
_EXT_ALT = "sh|py|mjs|pl|ts|js|mts|cts|cjs"

_ESM_SPEC_RE = re.compile(
    r"""(?:(?:\bimport|\bexport)\s+(?:[^'";]*?\s+from\s+)?|\b(?:import|require)\s*\()\s*['"](\.\.?/[^'"]+)['"]"""
)
_REPO_BIN_PATH_RE = re.compile(
    rf"(?<![A-Za-z0-9_.-])(bin/[A-Za-z0-9_./-]+\.(?:{_EXT_ALT}))(?![A-Za-z0-9_.-])"
)
_DIRNAME_REL_RE = re.compile(
    rf"""\$\(\s*(?:cd\s+[^)\n]*?dirname|\bdirname)\b[^)\n]*\)/([A-Za-z0-9_./-]+\.(?:{_EXT_ALT}))(?![A-Za-z0-9_.-])"""
)
_BRACED_BASH_SOURCE_RE = re.compile(
    rf"""\$\{{[A-Za-z_][A-Za-z0-9_]*\[0\]%/\*\}}/([A-Za-z0-9_./-]+\.(?:{_EXT_ALT}))(?![A-Za-z0-9_.-])"""
)
_VAR_REL_RE = re.compile(
    rf"""\$\{{?([A-Za-z_][A-Za-z0-9_]*)(?:%\/\*|:-[^}}/\n]*)?\}}?/([A-Za-z0-9_./-]+\.(?:{_EXT_ALT}))(?![A-Za-z0-9_.-])"""
)
_DOT_REL_RE = re.compile(
    rf"(?<![A-Za-z0-9_./-])(\.\.?/[A-Za-z0-9_./-]+\.(?:{_EXT_ALT}))(?![A-Za-z0-9_.-])"
)
_SOURCE_CMD_RE = re.compile(
    rf"""(?:^|[;|&()\s])(?:source|\.|bash|sh|python3?|node|perl|exec)\s+['"]?([A-Za-z0-9_./-]+\.(?:{_EXT_ALT}))['"]?(?![A-Za-z0-9_.-])""",
    re.MULTILINE,
)
_BARE_CMD_TOKEN_RE = re.compile(
    rf"(?<![A-Za-z0-9_./-])([A-Za-z0-9_.-]+\.(?:{_EXT_ALT}))(?![A-Za-z0-9_.-])"
)

_ROOT_VARS = frozenset({"ROOT", "FM_ROOT", "SROOT", "REPO", "REPO_ROOT", "TOPLEVEL", "FM_HOME"})


def _add_dotted_prefixes(refs: set[str], dotted: str) -> None:
    parts = [p for p in dotted.split(".") if p]
    for idx in range(1, len(parts) + 1):
        refs.add(".".join(parts[:idx]))


def _norm_rel(base_dir: str, rel_sub: str) -> str:
    joined = f"{base_dir}/{rel_sub}" if base_dir and base_dir != "." else rel_sub
    return posixpath.normpath(joined)


def _extract_esm_targets(body: str, rel_path: str) -> set[str]:
    parent_posix = PurePosixPath(rel_path).parent.as_posix()
    targets: set[str] = set()
    for match in _ESM_SPEC_RE.finditer(body):
        raw_spec = match.group(1).split("?", 1)[0].split("#", 1)[0]
        if not raw_spec:
            continue
        norm = _norm_rel(parent_posix, raw_spec)
        targets.add(norm)
        stem, ext = posixpath.splitext(norm)
        if not ext:
            for cand_ext in (".ts", ".js", ".mjs"):
                targets.add(f"{norm}{cand_ext}")
                targets.add(f"{norm}/index{cand_ext}")
        elif ext == ".js":
            targets.add(f"{stem}.ts")
        elif ext == ".mjs":
            targets.add(f"{stem}.mts")
            targets.add(f"{stem}.ts")
        elif ext == ".cjs":
            targets.add(f"{stem}.cts")
    return targets


def _extract_structural_script_refs(body: str, caller_rel: str) -> tuple[set[str], set[str]]:
    """Resolve repo-relative and caller_dir-relative script paths plus bare top-level command tokens."""
    caller_dir = PurePosixPath(caller_rel).parent.as_posix()
    resolved_paths: set[str] = set()

    for m in _REPO_BIN_PATH_RE.finditer(body):
        resolved_paths.add(posixpath.normpath(m.group(1)))

    for rx in (_DIRNAME_REL_RE, _BRACED_BASH_SOURCE_RE, _DOT_REL_RE):
        for m in rx.finditer(body):
            resolved_paths.add(_norm_rel(caller_dir, m.group(1)))

    for m in _VAR_REL_RE.finditer(body):
        var_name, sub = m.group(1), m.group(2)
        if sub.startswith("bin/"):
            resolved_paths.add(posixpath.normpath(sub))
        elif var_name in _ROOT_VARS:
            resolved_paths.add(posixpath.normpath(sub))
        else:
            # Directory variables ($SCRIPT_DIR, $SELF_DIR, $FM_BACKEND_LIB_DIR, etc.)
            # resolve relative to caller_dir, and for *_LIB_DIR / *BIN* variables that
            # point at top-level bin/, also resolve top-level bin/<sub> when <sub>
            # is either multi-segment (backends/foo.sh) or a top-level bin/<file>.
            resolved_paths.add(_norm_rel(caller_dir, sub))
            top_cand = _norm_rel("bin", sub)
            if "/" in sub or top_cand.count("/") == 1:
                resolved_paths.add(top_cand)

    for m in _SOURCE_CMD_RE.finditer(body):
        sub = m.group(1)
        if sub.startswith("bin/"):
            resolved_paths.add(posixpath.normpath(sub))
        else:
            resolved_paths.add(_norm_rel(caller_dir, sub))

    cmd_tokens = {m.group(1) for m in _BARE_CMD_TOKEN_RE.finditer(body)}
    return resolved_paths, cmd_tokens


def _dunder_file_up_steps(node: ast.AST) -> int | None:
    """Return exact directory steps upward from __file__ (0 == file itself, 1 == caller_dir, ...), or None if not statically exact."""
    if isinstance(node, ast.Name) and node.id == "__file__":
        return 0
    if isinstance(node, ast.Attribute) and node.attr == "parent":
        base_steps = _dunder_file_up_steps(node.value)
        return (base_steps + 1) if base_steps is not None else None
    if isinstance(node, ast.Subscript):
        if isinstance(node.value, ast.Attribute) and node.value.attr == "parents":
            base_steps = _dunder_file_up_steps(node.value.value)
            idx_node = node.slice
            if (
                base_steps is not None
                and isinstance(idx_node, ast.Constant)
                and isinstance(idx_node.value, int)
                and not isinstance(idx_node.value, bool)
                and idx_node.value >= 0
            ):
                return base_steps + idx_node.value + 1
        return None
    if isinstance(node, ast.Call):
        fn_name = ""
        receiver: ast.AST | None = None
        if isinstance(node.func, ast.Name):
            fn_name = node.func.id
        elif isinstance(node.func, ast.Attribute):
            fn_name = node.func.attr
            receiver = node.func.value
        if fn_name in ("Path", "PurePosixPath", "abspath", "realpath") and len(node.args) == 1 and not node.keywords:
            return _dunder_file_up_steps(node.args[0])
        if fn_name == "resolve" and receiver is not None and not node.args:
            return _dunder_file_up_steps(receiver)
        if fn_name == "dirname" and len(node.args) == 1 and not node.keywords:
            base_steps = _dunder_file_up_steps(node.args[0])
            return (base_steps + 1) if base_steps is not None else None
    return None


def _resolve_dunder_anchor_dir(node: ast.AST, rel_path: str) -> str | None:
    """Resolve an exact repo-relative directory string from a __file__ anchor expression, or None if unknown/above root."""
    steps = _dunder_file_up_steps(node)
    if steps is None or steps < 1:
        return None
    parts = PurePosixPath(rel_path).parts
    # len(parts) == 2 for "bin/foo.py": steps=1 -> "bin", steps=2 -> ".", steps>=3 -> above repo root (None)
    if steps > len(parts):
        return None
    remaining = parts[: len(parts) - steps]
    return "/".join(remaining) if remaining else "."


def _unfold_path_expr(
    node: ast.AST,
    rel_path: str,
) -> tuple[str | None, list[str], list[ast.Constant]] | None:
    """Fold Path('/') / os.path.join / .joinpath / f-string path expressions."""
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
        if isinstance(node.right, ast.Constant) and isinstance(node.right.value, str):
            seg = node.right.value.strip().strip("/")
            if not seg:
                return None
            left_fold = _unfold_path_expr(node.left, rel_path)
            if left_fold is not None:
                anc_dir, segs, consts = left_fold
                return anc_dir, [*segs, seg], [*consts, node.right]
            return _resolve_dunder_anchor_dir(node.left, rel_path), [seg], [node.right]
    elif isinstance(node, ast.Call):
        fn_name = ""
        receiver: ast.AST | None = None
        if isinstance(node.func, ast.Name):
            fn_name = node.func.id
        elif isinstance(node.func, ast.Attribute):
            fn_name = node.func.attr
            receiver = node.func.value
        if fn_name in ("join", "joinpath", "Path", "PurePosixPath") and node.args:
            segs: list[str] = []
            consts: list[ast.Constant] = []
            anc_dir: str | None = (
                _resolve_dunder_anchor_dir(receiver, rel_path)
                if receiver is not None and fn_name == "joinpath"
                else None
            )
            start_idx = 0
            if fn_name != "joinpath" and not (isinstance(node.args[0], ast.Constant) and isinstance(node.args[0].value, str)):
                anc_dir = _resolve_dunder_anchor_dir(node.args[0], rel_path)
                start_idx = 1
            for arg in node.args[start_idx:]:
                if isinstance(arg, ast.Constant) and isinstance(arg.value, str) and arg.value.strip("/"):
                    segs.append(arg.value.strip().strip("/"))
                    consts.append(arg)
                else:
                    return None
            if segs:
                return anc_dir, segs, consts
    elif isinstance(node, ast.JoinedStr) and node.values:
        tail_consts: list[ast.Constant] = []
        tail_parts: list[str] = []
        for part in reversed(node.values):
            if isinstance(part, ast.Constant) and isinstance(part.value, str):
                tail_consts.append(part)
                tail_parts.append(part.value)
            else:
                break
        if tail_parts:
            joined_tail = "".join(reversed(tail_parts)).lstrip("/")
            if joined_tail:
                prefix_nodes = node.values[: len(node.values) - len(tail_parts)]
                anc_dir = None
                if len(prefix_nodes) == 1 and isinstance(prefix_nodes[0], ast.FormattedValue):
                    anc_dir = _resolve_dunder_anchor_dir(prefix_nodes[0].value, rel_path)
                return anc_dir, [joined_tail], tail_consts
    return None


def _extract_python_edges(
    py_file: Path, rel_path: str
) -> tuple[set[str], set[str], set[str], set[str], bool]:
    """Return (py_module_refs, resolved_script_paths, top_cmd_tokens, unanchored_fm_basenames, ok)."""
    mod_refs: set[str] = set()
    script_paths: set[str] = set()
    cmd_tokens: set[str] = set()
    unanchored_fm: set[str] = set()
    try:
        src = py_file.read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return mod_refs, script_paths, cmd_tokens, unanchored_fm, False
    try:
        tree = ast.parse(src, filename=str(py_file))
    except SyntaxError:
        return mod_refs, script_paths, cmd_tokens, unanchored_fm, False

    caller_dir = PurePosixPath(rel_path).parent.as_posix()
    pkg_prefix = ""
    if rel_path.startswith("bin/"):
        sub = rel_path[len("bin/") :]
        if "/" in sub:
            pkg_prefix = sub.rsplit("/", 1)[0].replace("/", ".")
            if rel_path.endswith("/__init__.py"):
                parent_pkg = ".".join(pkg_prefix.split(".")[:-1])
                if parent_pkg:
                    _add_dotted_prefixes(mod_refs, parent_pkg)
            else:
                _add_dotted_prefixes(mod_refs, pkg_prefix)

    parent_map: dict[int, ast.AST] = {}
    for pnode in ast.walk(tree):
        for child in ast.iter_child_nodes(pnode):
            parent_map[id(child)] = pnode

    consumed_consts: set[int] = set()
    for node in ast.walk(tree):
        p = parent_map.get(id(node))
        if p is not None and _unfold_path_expr(p, rel_path) is not None:
            continue
        folded = _unfold_path_expr(node, rel_path)
        if folded is None:
            continue
        anc_dir, segs, consts = folded
        rel_tail = posixpath.normpath("/".join(segs))
        if not rel_tail.endswith(_SCRIPT_EXTS):
            continue
        if rel_tail.startswith("bin/"):
            for c in consts:
                consumed_consts.add(id(c))
            script_paths.add(rel_tail)
        elif anc_dir is not None:
            for c in consts:
                consumed_consts.add(id(c))
            script_paths.add(_norm_rel(anc_dir, rel_tail))
        elif "/" in rel_tail:
            for c in consts:
                consumed_consts.add(id(c))
            script_paths.add(_norm_rel(caller_dir, rel_tail))
            script_paths.add(_norm_rel("bin", rel_tail))
            cmd_tokens.add(posixpath.basename(rel_tail))
        else:
            cmd_tokens.add(rel_tail)
            if rel_tail.startswith(("fm-", "fm_")):
                unanchored_fm.add(rel_tail)

    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                _add_dotted_prefixes(mod_refs, alias.name)
        elif isinstance(node, ast.ImportFrom):
            base_mod = node.module or ""
            if node.level and pkg_prefix:
                anc_parts = pkg_prefix.split(".")
                up = max(0, node.level - 1)
                kept = anc_parts[: max(0, len(anc_parts) - up)]
                base_mod = ".".join([*kept, base_mod]) if base_mod else ".".join(kept)
            if base_mod:
                _add_dotted_prefixes(mod_refs, base_mod)
                for alias in node.names:
                    if alias.name != "*":
                        _add_dotted_prefixes(mod_refs, f"{base_mod}.{alias.name}")
        elif isinstance(node, ast.Constant) and isinstance(node.value, str) and id(node) not in consumed_consts:
            val = node.value.strip()
            if not val:
                continue
            for m in _REPO_BIN_PATH_RE.finditer(val):
                script_paths.add(posixpath.normpath(m.group(1)))
            if val.endswith(_SCRIPT_EXTS):
                if val.startswith("bin/"):
                    script_paths.add(posixpath.normpath(val))
                elif val.startswith(("./", "../")):
                    script_paths.add(_norm_rel(caller_dir, val))
                elif "/" in val:
                    cleaned = val.lstrip("/")
                    if cleaned.startswith("bin/"):
                        script_paths.add(posixpath.normpath(cleaned))
                    else:
                        if not val.startswith("/"):
                            script_paths.add(_norm_rel(caller_dir, cleaned))
                            script_paths.add(_norm_rel("bin", cleaned))
                        cmd_tokens.add(posixpath.basename(cleaned))
                else:
                    script_paths.add(_norm_rel(caller_dir, val))
                    cmd_tokens.add(val)
                    if val.startswith(("fm-", "fm_")):
                        unanchored_fm.add(val)
            elif (val.startswith("fm_") or ".fm_" in val) and all(
                p.isidentifier() for p in val.split(".") if p
            ):
                _add_dotted_prefixes(mod_refs, val)
    return mod_refs, script_paths, cmd_tokens, unanchored_fm, True


def _strip_comments(text: str, ext: str) -> str:
    out: list[str] = []
    for line in text.splitlines():
        stripped = line.lstrip()
        if ext in (".sh", ".py", ".pl") and stripped.startswith("#"):
            continue
        if ext in (".mjs", ".ts", ".js", ".mts", ".cts", ".cjs") and stripped.startswith("//"):
            continue
        out.append(line)
    return "\n".join(out)


def _iter_bin_files(root: Path) -> tuple[list[str], bool]:
    bin_dir = root / "bin"
    if not bin_dir.is_dir():
        return [], True
    found: list[str] = []
    walk_ok = True

    def _on_err(_exc: OSError) -> None:
        nonlocal walk_ok
        walk_ok = False

    for dirpath, dirnames, filenames in os.walk(bin_dir, followlinks=False, onerror=_on_err):
        dirnames[:] = [d for d in dirnames if d != "__pycache__" and not d.startswith(".")]
        for fn in filenames:
            if fn.endswith(_SCRIPT_EXTS):
                full = Path(dirpath) / fn
                if full.is_file() and not full.is_symlink():
                    rel = full.relative_to(root).as_posix()
                    if rel != "bin/fm-test-run.sh":
                        found.append(rel)
    found.sort()
    return found, walk_ok


def _target_py_module(rel_p: str) -> str:
    if not (rel_p.startswith("bin/") and rel_p.endswith(".py")):
        return ""
    inner = rel_p[len("bin/") : -len(".py")]
    parts = [p for p in inner.split("/") if p]
    if not parts:
        return ""
    if parts[-1] == "__init__":
        return ".".join(parts[:-1]) if len(parts) >= 2 else ""
    return ".".join(parts)


def find_consumers(root: Path, target_rel: str) -> tuple[list[str], list[str], bool]:
    """Return (direct_test_basenames, transitive_bin_relpaths, complete) for target_rel."""
    bin_files, walk_ok = _iter_bin_files(root)
    py_mods: dict[str, set[str]] = {}
    resolved_paths_by_file: dict[str, set[str]] = {}
    cmd_tokens_by_file: dict[str, set[str]] = {}
    unanchored_fm_by_file: dict[str, set[str]] = {}
    complete = walk_ok

    by_basename: dict[str, set[str]] = {}
    for rel in [*bin_files, target_rel]:
        if rel.startswith("bin/"):
            by_basename.setdefault(posixpath.basename(rel), set()).add(rel)

    for rel in bin_files:
        fp = root / rel
        ext = fp.suffix
        if ext == ".py":
            m_refs, s_paths, c_toks, u_fm, py_ok = _extract_python_edges(fp, rel)
            py_mods[rel] = m_refs
            resolved_paths_by_file[rel] = s_paths
            cmd_tokens_by_file[rel] = c_toks
            unanchored_fm_by_file[rel] = u_fm
            if not py_ok:
                complete = False
            continue
        try:
            raw = fp.read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            complete = False
            continue
        body = _strip_comments(raw, ext)
        s_paths, c_toks = _extract_structural_script_refs(body, rel)
        if ext in (".mjs", ".ts", ".js", ".mts", ".cts", ".cjs"):
            s_paths |= _extract_esm_targets(body, rel)
        resolved_paths_by_file[rel] = s_paths
        cmd_tokens_by_file[rel] = c_toks

    ambiguous_unanchored = False

    def _matches(cand: str, cur: str) -> bool:
        """True when cand structurally imports, sources, or executes cur."""
        nonlocal ambiguous_unanchored
        if cur in resolved_paths_by_file.get(cand, ()):
            return True
        base = posixpath.basename(cur)
        # Only top-level bin/<script> commands live on PATH and may be invoked
        # by bare command token without a directory qualifier.
        if cur.count("/") == 1:
            if base != "__init__.py" and base in cmd_tokens_by_file.get(cand, ()):
                return True
        if cand.endswith(".py"):
            cur_mod = _target_py_module(cur)
            if cur_mod and cur_mod in py_mods.get(cand, ()):
                return True
            if base in unanchored_fm_by_file.get(cand, ()):
                same_base = by_basename.get(base, set())
                if len(same_base) <= 1:
                    return True
                ambiguous_unanchored = True
                return True
        return False

    visited_bin: set[str] = {target_rel}
    frontier: list[str] = [target_rel]
    transitive_bins: list[str] = []

    for _hop in range(4):
        next_frontier: list[str] = []
        for cur in frontier:
            for cand in bin_files:
                if cand in visited_bin or not _matches(cand, cur):
                    continue
                visited_bin.add(cand)
                transitive_bins.append(cand)
                next_frontier.append(cand)
        if not next_frontier:
            frontier = []
            break
        frontier = next_frontier
    if ambiguous_unanchored:
        complete = False
    if frontier:
        if any(
            _matches(cand, cur)
            for cur in frontier
            for cand in bin_files
            if cand not in visited_bin
        ):
            complete = False

    tests_dir = root / "tests"
    direct_tests: set[str] = set()
    if tests_dir.is_dir():
        reached_set = {target_rel, *transitive_bins}
        top_level_cmds = {
            posixpath.basename(r)
            for r in reached_set
            if (r.count("/") == 1 and posixpath.basename(r) != "__init__.py")
            or (
                posixpath.basename(r).startswith(("fm-", "fm_"))
                and len(by_basename.get(posixpath.basename(r), set())) <= 1
            )
        }
        ambig_test_cmds = {
            posixpath.basename(r)
            for r in reached_set
            if r.count("/") > 1
            and posixpath.basename(r).startswith(("fm-", "fm_"))
            and len(by_basename.get(posixpath.basename(r), set())) > 1
        }
        reached_mods = {m for m in (_target_py_module(r) for r in reached_set) if m}
        py_re_tokens = [
            re.compile(rf"\b(?:from|import)\s+{re.escape(m)}\b")
            for m in sorted(reached_mods)
        ]

        test_files: list[Path] = []
        helper_files: list[Path] = []
        for entry in sorted(tests_dir.glob("*.sh")):
            if not entry.is_file():
                continue
            if entry.name.endswith(".test.sh"):
                test_files.append(entry)
            else:
                helper_files.append(entry)

        def _test_mentions_reached(fp: Path) -> bool:
            nonlocal complete
            try:
                txt = _strip_comments(fp.read_text(encoding="utf-8", errors="replace"), ".sh")
            except OSError:
                return False
            rel_fp = f"tests/{fp.name}"
            s_paths, c_toks = _extract_structural_script_refs(txt, rel_fp)
            if s_paths & reached_set:
                return True
            if c_toks & top_level_cmds:
                return True
            if c_toks & ambig_test_cmds:
                complete = False
                return True
            return any(rx.search(txt) for rx in py_re_tokens)

        helper_rxs: list[re.Pattern[str]] = []
        for hf in helper_files:
            if hf.name == "lib.sh":
                continue
            if _test_mentions_reached(hf):
                helper_rxs.append(re.compile(rf"(?<![A-Za-z0-9_.-]){re.escape(hf.name)}(?![A-Za-z0-9_.-])"))
                if hf.name.endswith(("-helpers.sh", "-fixture.sh")):
                    stem = hf.name[:-3]
                    helper_rxs.append(re.compile(rf"(?<![A-Za-z0-9_.-]){re.escape(stem)}(?![A-Za-z0-9_.-])"))

        for tf in test_files:
            if _test_mentions_reached(tf):
                direct_tests.add(tf.name)
                continue
            if helper_rxs:
                try:
                    txt = _strip_comments(tf.read_text(encoding="utf-8", errors="replace"), ".sh")
                except OSError:
                    continue
                if any(rx.search(txt) for rx in helper_rxs):
                    direct_tests.add(tf.name)

    return sorted(direct_tests), sorted(transitive_bins), complete


def scan_health(root: Path) -> bool:
    """Return True when every bin/ source is readable and every .py parses."""
    bin_files, ok = _iter_bin_files(root)
    for rel in bin_files:
        fp = root / rel
        try:
            raw = fp.read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            ok = False
            continue
        if fp.suffix == ".py":
            try:
                ast.parse(raw, filename=str(fp))
            except SyntaxError:
                ok = False
    return ok


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="fm_repo_inventory.py")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_con = sub.add_parser("consumers")
    p_con.add_argument("--root", required=True)
    p_con.add_argument("--path", required=True)
    p_health = sub.add_parser("check-health")
    p_health.add_argument("--root", required=True)
    args = parser.parse_args(argv)

    if args.cmd == "check-health":
        return 0 if scan_health(Path(args.root).resolve()) else 1

    if args.cmd == "consumers":
        tests, bins, complete = find_consumers(Path(args.root).resolve(), args.path)
        try:
            for t in tests:
                print(f"test\t{t}")
            for b in bins:
                print(f"bin\t{b}")
            if not complete:
                print("incomplete\t1")
        except BrokenPipeError:
            return 0
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
