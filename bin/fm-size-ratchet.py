#!/usr/bin/env python3
"""Deterministic mechanical file-size ratchet checker, snapshotter, and refresher.

Usage:
  fm-size-ratchet.py check [--root DIR] [--base REF] [--head REF]
  fm-size-ratchet.py snapshot-baseline [--root DIR] [--base REF] [--ref REF] [--out PATH]
  fm-size-ratchet.py refresh-baseline [--root DIR] [--out PATH]

Exit codes:
  0  passed (warnings may be emitted within cumulative +40 legacy buffer)
  1  blocked on size ceiling, baseline corruption/tamper, or governed symlink/unreadable file
  2  usage or git/ref error
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from fm_size_ratchet_baseline import (  # noqa: E402
    BASELINE_REL,
    BASELINE_SCHEMA,
    DEFAULT_POLICY,
    atomic_write_baseline,
    classify_governed_path,
    count_physical_lines,
    git_run_bytes,
    git_run_text,
    is_generated_header,
    normalize_repo_path,
    parse_baseline,
    read_regular_file,
    refresh_baseline,
    scan_tree_governed,
)


def evaluate_file_size(
    rel_path: str,
    _tier: str,
    cap: int,
    lines: int,
    head_files: Dict[str, int],
    base_files: Dict[str, int],
    merge_base_lines: Optional[int],
    budget: int = DEFAULT_POLICY["legacy_growth_budget"],
) -> Tuple[str, str]:
    """Evaluate one governed regular file against baseline and clean-sheet rules.

    Returns (status, message) where status is 'ok', 'shrink', 'warn', or 'block'.
    """
    if rel_path in head_files:
        row = head_files[rel_path]
        ceiling = row + budget
        if lines < row:
            return (
                "shrink",
                f"SIZE_RATCHET shrink: {rel_path}: {lines} lines (down from baselined {row}, -{row - lines} lines).",
            )
        if lines <= row:
            return ("ok", "")
        if lines <= ceiling:
            over = lines - row
            rem = ceiling - lines
            return (
                "warn",
                f"SIZE_RATCHET WARNING: {rel_path}: {lines} lines exceeds baseline {row} by +{over} "
                f"({rem} lines remaining in +{budget} cumulative legacy buffer before ceiling {ceiling}); "
                f"schedule a split into focused helper modules before exceeding {ceiling}.",
            )
        return (
            "block",
            f"SIZE_RATCHET REFUSED: {rel_path}: {lines} lines exceeds legacy ceiling {ceiling} "
            f"(baseline {row} + {budget} cumulative cap); split into focused helper modules under {ceiling} "
            "or obtain explicit owner/reviewer approval.",
        )

    # Dropped from HEAD baseline after shrinking <= cap enforces clean-sheet <= cap immediately.
    if rel_path not in base_files and merge_base_lines is not None and merge_base_lines > cap:
        if lines < merge_base_lines:
            return (
                "shrink",
                f"SIZE_RATCHET shrink: {rel_path}: {lines} lines (unbaselined legacy shrunk from {merge_base_lines}).",
            )
        if lines <= merge_base_lines:
            return ("ok", "")
        return (
            "block",
            f"SIZE_RATCHET REFUSED: {rel_path}: {lines} lines grew above unbaselined merge-base size "
            f"{merge_base_lines} (clean-sheet cap {cap}); split into focused helper modules instead of growing legacy files.",
        )

    if lines <= cap:
        return ("ok", "")
    return (
        "block",
        f"SIZE_RATCHET REFUSED: {rel_path}: {lines} lines exceeds clean-sheet ceiling {cap}; "
        f"split into focused helper modules at or below {cap} lines.",
    )


def _resolve_root(raw_root: str) -> Path:
    if raw_root:
        root = Path(raw_root)
        if not root.is_dir():
            raise ValueError(f"root directory does not exist: {raw_root}")
        return root.resolve()
    return SCRIPT_DIR.parent


def _resolve_base_and_merge_base(repo: Path, explicit_base: str) -> Tuple[str, str]:
    base_ref = explicit_base
    if not base_ref:
        for cand in ("origin/main", "main"):
            chk = git_run_text(repo, "rev-parse", "--verify", "-q", f"{cand}^{{commit}}")
            if chk.returncode == 0 and chk.stdout.strip():
                base_ref = cand
                break
        if not base_ref:
            raise ValueError("neither origin/main nor main resolves; pass --base <git-ref>")
    mb = git_run_text(repo, "merge-base", base_ref, "HEAD")
    if mb.returncode != 0 or not mb.stdout.strip():
        msg = mb.stderr.strip() or f"no merge-base between {base_ref!r} and HEAD"
        raise ValueError(msg)
    return base_ref, mb.stdout.strip()


def _git_z_paths(repo: Path, *args: str) -> List[str]:
    proc = git_run_bytes(repo, *args)
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"git {' '.join(args)} failed: {err}")
    return [tok.decode("utf-8", errors="surrogateescape") for tok in proc.stdout.split(b"\x00") if tok]


def _collect_changed_paths(repo: Path, merge_base: str, head_ref: str) -> List[str]:
    changed = set(_git_z_paths(repo, "diff", "--name-only", "-z", "--no-renames", merge_base, head_ref or "HEAD"))
    if not head_ref:
        for args in (
            ("diff", "--name-only", "-z", "--no-renames", "HEAD"),
            ("diff", "--cached", "--name-only", "-z", "--no-renames"),
            ("ls-files", "-z", "--others", "--exclude-standard"),
        ):
            changed.update(_git_z_paths(repo, *args))
    return sorted(changed)


def _read_tree_entry(repo: Path, ref: str, rel_path: str) -> Optional[Tuple[str, str, bytes]]:
    ls = git_run_bytes(repo, "ls-tree", "-z", ref, "--", rel_path)
    if ls.returncode != 0:
        err = ls.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"git ls-tree failed for {ref}:{rel_path}: {err}")
    recs = [r for r in ls.stdout.split(b"\x00") if r]
    if not recs:
        return None
    meta_b, _ = recs[0].split(b"\t", 1)
    mode, otype, sha = meta_b.decode("ascii").split(" ")
    if otype != "blob":
        return (mode, otype, b"")
    cat = git_run_bytes(repo, "cat-file", "-p", sha)
    if cat.returncode != 0:
        raise RuntimeError(f"git cat-file failed for {sha}")
    return (mode, otype, cat.stdout)


def _load_baseline_at_ref(repo: Path, ref: str) -> Optional[Dict[str, Any]]:
    entry = _read_tree_entry(repo, ref, BASELINE_REL)
    if entry is None:
        return None
    mode, otype, data = entry
    if mode == "120000" or otype != "blob":
        raise ValueError(f"SIZE_RATCHET REFUSED: {BASELINE_REL} at {ref} must be a regular file, not mode {mode}")
    return parse_baseline(data, f"{ref[:12]}:{BASELINE_REL}")


def cmd_check(args: argparse.Namespace) -> int:
    try:
        repo = _resolve_root(args.root)
        _, merge_base = _resolve_base_and_merge_base(repo, args.base)
    except ValueError as exc:
        print(f"fm-size-ratchet: {exc}", file=sys.stderr)
        return 2

    try:
        base_doc = _load_baseline_at_ref(repo, merge_base)
        if args.head:
            head_doc = _load_baseline_at_ref(repo, args.head)
            head_origin = f"{args.head}:{BASELINE_REL}"
        else:
            bpath = repo / BASELINE_REL
            head_origin = BASELINE_REL
            head_doc = parse_baseline(read_regular_file(bpath), head_origin) if os.path.lexists(str(bpath)) else None
        if head_doc is not None and head_doc["policy"] != DEFAULT_POLICY:
            raise ValueError(
                f"SIZE_RATCHET REFUSED: {head_origin} policy {head_doc['policy']} does not match "
                f"checker policy {DEFAULT_POLICY}"
            )
    except (OSError, ValueError) as exc:
        print(str(exc), file=sys.stderr)
        return 1
    except RuntimeError as exc:
        print(f"fm-size-ratchet: {exc}", file=sys.stderr)
        return 2

    head_files = head_doc["files"] if head_doc is not None else {}
    base_files = base_doc["files"] if base_doc is not None else {}

    try:
        changed = set(_collect_changed_paths(repo, merge_base, args.head))
    except RuntimeError as exc:
        print(f"fm-size-ratchet: {exc}", file=sys.stderr)
        return 2

    # When baseline changed (e.g. downward refresh or row drop), verify affected files too.
    if BASELINE_REL in changed:
        for bpath_key, brow in base_files.items():
            if bpath_key not in head_files or head_files[bpath_key] != brow:
                changed.add(bpath_key)

    checked = 0
    warnings = 0
    blocked = 0
    for rel in sorted(changed):
        try:
            norm = normalize_repo_path(rel)
            cls = classify_governed_path(norm)
        except ValueError as exc:
            print(f"SIZE_RATCHET REFUSED: {exc}", file=sys.stderr)
            blocked += 1
            continue
        if cls is None:
            continue
        tier, cap = cls

        try:
            raw_bytes: Optional[bytes] = None
            if args.head:
                ent = _read_tree_entry(repo, args.head, norm)
                if ent is None:
                    continue
                mode, otype, raw_bytes = ent
                if mode == "120000":
                    raise ValueError(f"SIZE_RATCHET REFUSED: governed path {norm!r} is a symlink (mode 120000)")
                if otype != "blob":
                    continue
            else:
                target = repo / norm
                if not os.path.lexists(str(target)):
                    continue
                if os.path.islink(str(target)):
                    raise ValueError(f"SIZE_RATCHET REFUSED: governed path {norm!r} is a symlink")
                idx_ent = _read_tree_entry(repo, "HEAD", norm)
                if idx_ent is not None:
                    if idx_ent[0] == "120000":
                        raise ValueError(f"SIZE_RATCHET REFUSED: governed path {norm!r} is tracked as symlink 120000")
                    if idx_ent[1] != "blob":
                        continue
                raw_bytes = read_regular_file(target)
        except (OSError, ValueError) as exc:
            print(f"SIZE_RATCHET REFUSED: {norm}: {exc}", file=sys.stderr)
            blocked += 1
            continue
        except RuntimeError as exc:
            print(f"fm-size-ratchet: {exc}", file=sys.stderr)
            return 2

        assert raw_bytes is not None
        if is_generated_header(norm, raw_bytes):
            continue

        checked += 1
        lines = count_physical_lines(raw_bytes)
        try:
            mb_ent = _read_tree_entry(repo, merge_base, norm)
        except RuntimeError as exc:
            print(f"fm-size-ratchet: {exc}", file=sys.stderr)
            return 2
        mb_lines: Optional[int] = None
        if mb_ent is not None and mb_ent[1] == "blob" and mb_ent[0] != "120000":
            if not is_generated_header(norm, mb_ent[2]):
                mb_lines = count_physical_lines(mb_ent[2])

        status, msg = evaluate_file_size(
            norm, tier, cap, lines, head_files, base_files, mb_lines, DEFAULT_POLICY["legacy_growth_budget"]
        )
        if status == "block":
            blocked += 1
            print(msg, file=sys.stderr)
        elif status == "warn":
            warnings += 1
            print(msg, file=sys.stderr)
        elif status == "shrink":
            print(msg)

    print(f"SIZE_RATCHET_SUMMARY checked={checked} warnings={warnings} blocked={blocked}")
    return 1 if blocked > 0 else 0


def cmd_snapshot_baseline(args: argparse.Namespace) -> int:
    try:
        repo = _resolve_root(args.root)
    except ValueError as exc:
        print(f"fm-size-ratchet: {exc}", file=sys.stderr)
        return 2

    target_ref = args.ref or "HEAD"
    if args.base:
        try:
            _, target_ref = _resolve_base_and_merge_base(repo, args.base)
        except ValueError as exc:
            print(f"fm-size-ratchet: {exc}", file=sys.stderr)
            return 2
    else:
        chk = git_run_text(repo, "rev-parse", "--verify", f"{target_ref}^{{commit}}")
        if chk.returncode != 0:
            print(f"fm-size-ratchet: invalid ref {target_ref!r}", file=sys.stderr)
            return 2

    try:
        governed = scan_tree_governed(repo, target_ref)
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 1
    except RuntimeError as exc:
        print(f"fm-size-ratchet: {exc}", file=sys.stderr)
        return 2

    files = {p: lines for p, (_tier, lines, cap) in sorted(governed.items()) if lines > cap}
    doc = {
        "schema": BASELINE_SCHEMA,
        "policy": dict(DEFAULT_POLICY),
        "files": files,
    }
    out_path = Path(args.out) if args.out else (repo / BASELINE_REL)
    try:
        atomic_write_baseline(out_path, doc)
    except OSError as exc:
        print(f"SIZE_RATCHET REFUSED: {exc}", file=sys.stderr)
        return 1
    print(f"SIZE_RATCHET_BASELINE_SNAPSHOT rows={len(files)} out={out_path}")
    return 0


def cmd_refresh_baseline(args: argparse.Namespace) -> int:
    try:
        repo = _resolve_root(args.root)
    except ValueError as exc:
        print(f"fm-size-ratchet: {exc}", file=sys.stderr)
        return 2

    bpath = repo / BASELINE_REL
    out_path = Path(args.out) if args.out else bpath
    try:
        head_doc = parse_baseline(read_regular_file(bpath), BASELINE_REL)
        if head_doc["policy"] != DEFAULT_POLICY:
            raise ValueError(
                f"SIZE_RATCHET REFUSED: {BASELINE_REL} policy {head_doc['policy']} mismatches {DEFAULT_POLICY}"
            )
    except (OSError, ValueError) as exc:
        print(f"SIZE_RATCHET REFUSED: {exc}", file=sys.stderr)
        return 1

    def _measure_head(rel: str) -> Optional[Tuple[str, int, int]]:
        cls = classify_governed_path(rel)
        if cls is None:
            return None
        tier, cap = cls
        fpath = repo / rel
        if not os.path.lexists(str(fpath)):
            return None
        if os.path.islink(str(fpath)):
            raise ValueError(f"SIZE_RATCHET REFUSED: governed file {rel!r} is a symlink")
        raw = read_regular_file(fpath)
        if is_generated_header(rel, raw):
            return None
        return (tier, count_physical_lines(raw), cap)

    try:
        updated = refresh_baseline(head_doc, _measure_head)
        atomic_write_baseline(out_path, updated)
    except (OSError, ValueError) as exc:
        print(str(exc), file=sys.stderr)
        return 1

    print(f"SIZE_RATCHET_BASELINE_REFRESHED before={len(head_doc['files'])} after={len(updated['files'])}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Mechanical file-size ratchet checker.")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_check = sub.add_parser("check", help="Check changed governed files against ceilings and baseline.")
    p_check.add_argument("--root", default="", help="Repository root directory")
    p_check.add_argument("--base", default="", help="Base git ref (defaults to origin/main or main)")
    p_check.add_argument("--head", default="", help="Optional target git ref (defaults to working tree)")

    p_snap = sub.add_parser("snapshot-baseline", help="Write exact > cap baseline snapshot at base/ref.")
    p_snap.add_argument("--root", default="", help="Repository root directory")
    p_snap.add_argument("--base", default="", help="Base ref to resolve merge-base against HEAD")
    p_snap.add_argument("--ref", default="", help="Exact git ref to snapshot")
    p_snap.add_argument("--out", default="", help="Optional output baseline path")

    p_ref = sub.add_parser("refresh-baseline", help="Downward-only refresh of committed baseline rows.")
    p_ref.add_argument("--root", default="", help="Repository root directory")
    p_ref.add_argument("--out", default="", help="Optional output baseline path")
    return parser


def main(argv: Optional[Iterable[str]] = None) -> int:
    parser = build_parser()
    try:
        args = parser.parse_args(list(argv) if argv is not None else None)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) and not isinstance(exc.code, bool) else 2
    if args.cmd == "check":
        return cmd_check(args)
    if args.cmd == "snapshot-baseline":
        return cmd_snapshot_baseline(args)
    if args.cmd == "refresh-baseline":
        return cmd_refresh_baseline(args)
    return 2


if __name__ == "__main__":
    sys.exit(main())
