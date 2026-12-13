#!/usr/bin/env python3
"""Transitive repository dependency and test-consumer scanner for bin/fm-test-run.sh.

Resolves direct test script references and transitive bin/ consumers across:
  - Python packages and scripts (AST import / from-import / spec_from_file_location)
  - Shell scripts and libraries (source / dot / command references)
  - Node ESM modules and TypeScript sources (.mjs / .ts / .js import and script references)

This lets new or refactored internal modules under bin/ (such as bin/fm_*/... packages)
map automatically to their consuming entrypoints and test suites without editing runner code.
"""

from __future__ import annotations

import argparse
import ast
import os
from pathlib import Path, PurePosixPath
import posixpath
import re
import sys


_ESM_SPEC_RE = re.compile(
    r"""(?:(?:\bimport|\bexport)\s+(?:[^'";]*?\s+from\s+)?|\b(?:import|require)\s*\()\s*['"](\.\.?/[^'"]+)['"]"""
)


def _add_dotted_prefixes(refs: set[str], dotted: str) -> None:
    parts = [p for p in dotted.split(".") if p]
    for idx in range(1, len(parts) + 1):
        refs.add(".".join(parts[:idx]))


def _extract_esm_targets(body: str, rel_path: str) -> set[str]:
    parent_posix = PurePosixPath(rel_path).parent.as_posix()
    targets: set[str] = set()
    for match in _ESM_SPEC_RE.finditer(body):
        raw_spec = match.group(1).split("?", 1)[0].split("#", 1)[0]
        if not raw_spec:
            continue
        norm = posixpath.normpath(f"{parent_posix}/{raw_spec}")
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


def _python_module_names(rel_path: str) -> set[str]:
    """Return importable dotted module/package names for a bin/**/*.py file."""
    names: set[str] = set()
    if not rel_path.startswith("bin/") or not rel_path.endswith(".py"):
        return names
    inner = rel_path[len("bin/") : -len(".py")]
    parts = [p for p in inner.split("/") if p]
    if not parts:
        return names
    if parts[-1] == "__init__":
        pkg_parts = parts[:-1]
        if pkg_parts:
            dotted = ".".join(pkg_parts)
            names.add(dotted)
    else:
        dotted = ".".join(parts)
        names.add(dotted)
        if len(parts) >= 2:
            names.add(parts[0])
    return names


def _extract_python_imports(py_file: Path, rel_path: str) -> tuple[set[str], bool]:
    """Extract imported module names and sibling targets; return (refs, ok)."""
    refs: set[str] = set()
    try:
        src = py_file.read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return refs, False
    try:
        tree = ast.parse(src, filename=str(py_file))
    except SyntaxError:
        return refs, False

    pkg_prefix = ""
    if rel_path.startswith("bin/"):
        sub = rel_path[len("bin/") :]
        if "/" in sub:
            pkg_prefix = sub.rsplit("/", 1)[0].replace("/", ".")
            if rel_path.endswith("/__init__.py"):
                parent_pkg = ".".join(pkg_prefix.split(".")[:-1])
                if parent_pkg:
                    _add_dotted_prefixes(refs, parent_pkg)
            else:
                _add_dotted_prefixes(refs, pkg_prefix)

    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                _add_dotted_prefixes(refs, alias.name)
        elif isinstance(node, ast.ImportFrom):
            base_mod = node.module or ""
            if node.level and pkg_prefix:
                anc = pkg_prefix.split(".")
                up = max(0, node.level - 1)
                kept = anc[: max(0, len(anc) - up)]
                base_mod = ".".join([*kept, base_mod]) if base_mod else ".".join(kept)
            if base_mod:
                _add_dotted_prefixes(refs, base_mod)
                for alias in node.names:
                    if alias.name != "*":
                        _add_dotted_prefixes(refs, f"{base_mod}.{alias.name}")
        elif isinstance(node, ast.Constant) and isinstance(node.value, str):
            val = node.value
            if val.endswith((".py", ".sh", ".mjs", ".pl", ".ts", ".js")) and ("fm-" in val or "fm_" in val):
                refs.add(os.path.basename(val))
            elif (val.startswith("fm_") or ".fm_" in val) and all(
                p.isidentifier() for p in val.split(".") if p
            ):
                _add_dotted_prefixes(refs, val)
    return refs, True


def _strip_comments(text: str, ext: str) -> str:
    out: list[str] = []
    for line in text.splitlines():
        stripped = line.lstrip()
        if ext in (".sh", ".py") and stripped.startswith("#"):
            continue
        if ext in (".mjs", ".ts", ".js") and stripped.startswith("//"):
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
            if fn.endswith((".sh", ".py", ".mjs", ".pl", ".ts", ".js")):
                full = Path(dirpath) / fn
                if full.is_file() and not full.is_symlink():
                    rel = full.relative_to(root).as_posix()
                    if rel != "bin/fm-test-run.sh":
                        found.append(rel)
    found.sort()
    return found, walk_ok


def find_consumers(root: Path, target_rel: str) -> tuple[list[str], list[str], bool]:
    """Return (direct_test_basenames, transitive_bin_relpaths, complete) for target_rel."""
    bin_files, walk_ok = _iter_bin_files(root)
    bin_texts: dict[str, str] = {}
    py_imports: dict[str, set[str]] = {}
    esm_targets: dict[str, set[str]] = {}
    complete = walk_ok
    for rel in bin_files:
        fp = root / rel
        ext = fp.suffix
        try:
            raw = fp.read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            complete = False
            continue
        bin_texts[rel] = _strip_comments(raw, ext)
        if ext == ".py":
            imp_set, py_ok = _extract_python_imports(fp, rel)
            py_imports[rel] = imp_set
            if not py_ok:
                complete = False
        elif ext in (".mjs", ".ts", ".js"):
            esm_targets[rel] = _extract_esm_targets(bin_texts[rel], rel)

    needle_re_cache: dict[str, re.Pattern[str]] = {}

    def _needle_rx(token: str) -> re.Pattern[str]:
        rx = needle_re_cache.get(token)
        if rx is None:
            rx = re.compile(rf"(?<![A-Za-z0-9_.-]){re.escape(token)}(?![A-Za-z0-9_.-])")
            needle_re_cache[token] = rx
        return rx

    def _needles_for(rel_p: str) -> tuple[set[str], set[str]]:
        """Return (text_needles, py_module_needles) for rel_p."""
        base = os.path.basename(rel_p)
        t_needles = {rel_p}
        if base != "__init__.py" and (rel_p.count("/") == 1 or base.startswith(("fm-", "fm_"))):
            t_needles.add(base)
        m_needles: set[str] = set()
        if rel_p.startswith("bin/") and rel_p.endswith(".py"):
            inner = rel_p[len("bin/") : -len(".py")]
            parts = [p for p in inner.split("/") if p]
            if parts:
                if parts[-1] == "__init__" and len(parts) >= 2:
                    dotted = ".".join(parts[:-1])
                    m_needles.add(dotted)
                    t_needles.add(dotted)
                elif parts[-1] != "__init__":
                    dotted = ".".join(parts)
                    m_needles.add(dotted)
                    t_needles.add(dotted)
        return t_needles, m_needles

    def _matches(cand: str, cur: str) -> bool:
        """True when cand consumes cur by Python import or by naming its path."""
        t_needles, m_needles = _needles_for(cur)
        if cand.endswith(".py") and m_needles:
            if py_imports.get(cand, set()) & m_needles:
                return True
        if cur in esm_targets.get(cand, ()):
            return True
        body = bin_texts.get(cand, "")
        return any(needle and _needle_rx(needle).search(body) for needle in t_needles)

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
    if frontier:
        # Four reverse bin/ edges are supported completely. The scan is only
        # incomplete when the fourth reached module itself still has an
        # unvisited bin/ consumer, which the fifth edge would have found.
        if any(
            _matches(cand, cur)
            for cur in frontier
            for cand in bin_files
            if cand not in visited_bin
        ):
            complete = False

    # Direct test references (including test helpers sourced by *.test.sh)
    tests_dir = root / "tests"
    direct_tests: set[str] = set()
    if tests_dir.is_dir():
        all_t_needles: set[str] = set()
        all_m_needles: set[str] = set()
        for rel_reached in [target_rel, *transitive_bins]:
            rel_t_needles, rel_m_needles = _needles_for(rel_reached)
            all_t_needles |= rel_t_needles
            all_m_needles |= rel_m_needles
        search_tokens = {tok for tok in (all_t_needles | all_m_needles) if tok}
        py_re_tokens = [
            re.compile(rf"\b(?:from|import)\s+{re.escape(m)}\b")
            for m in sorted(all_m_needles)
            if m
        ]
        helper_hits: set[str] = set()
        test_files: list[Path] = []
        helper_files: list[Path] = []
        for entry in sorted(tests_dir.glob("*.sh")):
            if not entry.is_file():
                continue
            if entry.name.endswith(".test.sh"):
                test_files.append(entry)
            else:
                helper_files.append(entry)

        path_tokens = [
            tok for tok in sorted(search_tokens)
            if "/" in tok or tok.endswith((".py", ".sh", ".mjs", ".pl", ".ts", ".js"))
        ]

        def _file_mentions(fp: Path) -> bool:
            try:
                txt = _strip_comments(fp.read_text(encoding="utf-8", errors="replace"), ".sh")
            except OSError:
                return False
            if any(_needle_rx(tok).search(txt) for tok in path_tokens):
                return True
            return any(rx.search(txt) for rx in py_re_tokens)

        for hf in helper_files:
            # tests/lib.sh is the universal base library every suite sources, so
            # a bin/ path it happens to name must not inherit every consumer of
            # that library; the runner treats lib.sh itself as base-library reach.
            if hf.name == "lib.sh":
                continue
            if _file_mentions(hf):
                helper_hits.add(hf.name)
                if hf.name.endswith(("-helpers.sh", "-fixture.sh")):
                    helper_hits.add(hf.name[:-3])

        for tf in test_files:
            if _file_mentions(tf):
                direct_tests.add(tf.name)
                continue
            if helper_hits:
                try:
                    txt = _strip_comments(tf.read_text(encoding="utf-8", errors="replace"), ".sh")
                except OSError:
                    continue
                if any(h in txt for h in helper_hits):
                    direct_tests.add(tf.name)

    return sorted(direct_tests), sorted(transitive_bins), complete


def scan_health(root: Path) -> bool:
    """Return True when every bin/ source is readable and every .py parses.

    This is the Stage 1 health probe for a curated change: a curated rule owns
    an exact blast radius, so a >4-edge frontier is irrelevant to it, but a
    scanner or parse fault would make any inventory-based safety net unusable.
    """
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
