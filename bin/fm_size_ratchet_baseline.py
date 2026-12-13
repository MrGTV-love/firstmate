#!/usr/bin/env python3
"""Self-contained size-ratchet classifier, raw-byte line counter, and baseline raise-check.

Zero intra-repo imports: merge_base:bin/fm_size_ratchet_baseline.py executes from an
isolated temp directory during raise-check, and bin/fm-size-ratchet.py imports
these shared helpers so classification, counting, and baseline rules cannot drift.

Compatibility: the `raise-check --repo DIR --base REF [--head REF]` CLI and exit codes
(0=pass, 1=refused/corrupt, 2=usage/git error) must stay backwards-compatible because
older merge_base checkouts execute their committed copy in isolated temp directories.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import unicodedata
from pathlib import Path, PurePosixPath
from typing import Any, Callable, Dict, Iterable, List, Optional, Tuple

BASELINE_REL = "docs/guards/size-ratchet.baseline.json"
BASELINE_SCHEMA = "firstmate-size-ratchet-baseline.v1"
DEFAULT_POLICY: Dict[str, int] = {
    "cap_prod": 800,
    "cap_test": 1000,
    "legacy_growth_budget": 40,
}

EXCLUDED_DIR_PREFIXES = ("tests/fixtures/", "tests/manifests/")
EXCLUDED_EXTS = (".json", ".tsv", ".csv", ".toml", ".yaml", ".yml", ".md", ".txt")
EXCLUDED_PATTERNS = (
    "*_fixtures.*",
    "*_cases.*",
    "*_fixture.*",
    "*.fixture.*",
    "*.cases.*",
    "*_generated.*",
)
GEN_HEADER_RE = re.compile(
    r"^(?:do not edit\b[.,:;!\-\s]+)?(?:"
    r"@generated\b"
    r"|(?:code|file)\s+(?:(?:is|was|has been)\s+)?(?:automatically\s+|auto-?)?generated\b"
    r"|this\s+(?:file|code|module|script)\s+(?:is|was|has been)\s+(?:automatically\s+|auto-?)?generated\b"
    r"|this\s+is\s+(?:an?\s+)?(?:automatically\s+|auto-?)?generated\b"
    r"|(?:automatically\s+|auto-?)generated\b"
    r"|generated\s+(?:by|from)\b"
    r"|do not edit\b.*\bgenerated\b"
    r")",
    re.IGNORECASE,
)


def clean_git_env() -> Dict[str, str]:
    strip_exact = {
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_CONFIG",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
        "GIT_CONFIG_GLOBAL",
        "GIT_CONFIG_NOSYSTEM",
        "GIT_CONFIG_SYSTEM",
    }
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in strip_exact and not k.startswith(("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"))
    }
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = os.devnull
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    return env


def git_run_bytes(repo_dir: Path, *args: str) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(
            ["git", "-C", str(repo_dir), *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
            env=clean_git_env(),
        )
    except OSError as exc:
        return subprocess.CompletedProcess(
            ["git", *args], 127, stdout=b"", stderr=str(exc).encode("utf-8", errors="replace")
        )


def git_run_text(repo_dir: Path, *args: str) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(
            ["git", "-C", str(repo_dir), *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
            env=clean_git_env(),
        )
    except OSError as exc:
        return subprocess.CompletedProcess(["git", *args], 127, stdout="", stderr=str(exc))


def read_regular_file(path: Path) -> bytes:
    """Open regular non-symlink file with O_NOFOLLOW|O_NONBLOCK and return raw bytes."""
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(str(path), flags)
    except OSError as exc:
        raise OSError(f"{path}: cannot open regular non-symlink file ({exc.strerror or exc})") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise OSError(f"{path}: not a regular file")
        with os.fdopen(fd, "rb") as handle:
            fd = -1
            return handle.read()
    finally:
        if fd >= 0:
            os.close(fd)


def normalize_repo_path(raw_path: str) -> str:
    if not isinstance(raw_path, str) or "\x00" in raw_path:
        raise ValueError(f"invalid repository path {raw_path!r}")
    norm = unicodedata.normalize("NFC", raw_path.replace("\\", "/"))
    if norm.startswith("./"):
        norm = norm[2:]
    if not norm or norm.startswith("/") or ".." in norm.split("/"):
        raise ValueError(f"unsafe repository path {raw_path!r}")
    return norm


def classify_governed_path(rel_path: str) -> Optional[Tuple[str, int]]:
    """Exclusion-first classification into ('prod', 800), ('test', 1000), or None."""
    norm = normalize_repo_path(rel_path)
    low = norm.lower()
    if any(low.startswith(pref) for pref in EXCLUDED_DIR_PREFIXES):
        return None
    name_low = PurePosixPath(low).name
    if name_low == "license" or any(low.endswith(ext) for ext in EXCLUDED_EXTS):
        return None
    if any(fnmatch.fnmatchcase(name_low, pat) for pat in EXCLUDED_PATTERNS):
        return None
    if low.startswith("ci/tests/"):
        return ("test", DEFAULT_POLICY["cap_test"])
    if low.startswith("tests/") and "/" not in low[len("tests/") :] and low.endswith(".test.sh"):
        return ("test", DEFAULT_POLICY["cap_test"])
    if low.startswith(("bin/", "ci/")):
        return ("prod", DEFAULT_POLICY["cap_prod"])
    return None


def is_generated_header(rel_path: str, raw_bytes: bytes) -> bool:
    """Return True only for an unbroken opening comment header containing a generator notice."""
    del rel_path
    head = raw_bytes[:4096]
    if b"\x00" in head:
        return False
    text = head.decode("utf-8", errors="ignore")
    if text.startswith("\ufeff"):
        text = text[1:]
    lines = text.splitlines()
    idx = 1 if (lines and lines[0].startswith("#!")) else 0
    comments: List[str] = []
    in_block = False
    limit = min(len(lines), 12)
    while idx < limit:
        stripped = lines[idx].strip()
        idx += 1
        if not stripped:
            continue
        if in_block:
            comments.append(stripped)
            if "*/" in stripped:
                in_block = False
            continue
        if stripped.startswith(("#", "//")):
            comments.append(stripped)
            continue
        if stripped.startswith("/*"):
            comments.append(stripped)
            if "*/" not in stripped:
                in_block = True
            continue
        break
    for line in comments:
        body = line
        if body.startswith("/*"):
            body = body[2:]
        elif body.startswith("//"):
            body = body[2:]
        elif body.startswith("#"):
            body = body.lstrip("#")
        elif body.startswith("*"):
            body = body.lstrip("*")
        if body.endswith("*/"):
            body = body[:-2]
        if GEN_HEADER_RE.search(body.strip()):
            return True
    return False


def count_physical_lines(data: bytes) -> int:
    """Count physical lines directly on raw bytes (never skips NUL or non-UTF-8 bytes)."""
    if not data:
        return 0
    return data.count(b"\n") + (0 if data.endswith(b"\n") else 1)


def _reject_nonstandard_constant(token: str) -> Any:
    raise ValueError(f"non-standard JSON constant {token!r} is forbidden")


def _reject_duplicate_keys(pairs: List[Tuple[str, Any]]) -> Dict[str, Any]:
    obj: Dict[str, Any] = {}
    for key, val in pairs:
        if key in obj:
            raise ValueError(f"duplicate JSON key {key!r}")
        obj[key] = val
    return obj


def _strict_pos_int(val: Any) -> Optional[int]:
    if isinstance(val, int) and not isinstance(val, bool) and val > 0:
        return val
    return None


def parse_baseline(raw_bytes: bytes, origin: str = BASELINE_REL) -> Dict[str, Any]:
    """Strictly parse and validate size-ratchet baseline JSON bytes."""
    try:
        text = raw_bytes.decode("utf-8")
        doc = json.loads(
            text,
            object_pairs_hook=_reject_duplicate_keys,
            parse_constant=_reject_nonstandard_constant,
        )
    except (UnicodeError, ValueError) as exc:
        raise ValueError(f"{origin}: malformed or non-RFC-8259 baseline JSON: {exc}") from exc

    if not isinstance(doc, dict):
        raise ValueError(f"{origin}: baseline top-level JSON must be an object")
    expected_top = {"schema", "policy", "files"}
    extra_top = set(doc.keys()) - expected_top
    missing_top = expected_top - set(doc.keys())
    if extra_top or missing_top:
        raise ValueError(
            f"{origin}: baseline top-level keys must be {sorted(expected_top)} "
            f"(missing={sorted(missing_top)}, extra={sorted(extra_top)})"
        )
    schema = doc.get("schema")
    if not isinstance(schema, str) or schema != BASELINE_SCHEMA:
        raise ValueError(f"{origin}: baseline schema must be {BASELINE_SCHEMA!r}, got {schema!r}")

    raw_pol = doc.get("policy")
    if not isinstance(raw_pol, dict) or set(raw_pol.keys()) != set(DEFAULT_POLICY.keys()):
        raise ValueError(f"{origin}: baseline policy must declare exact keys {sorted(DEFAULT_POLICY.keys())}")
    policy: Dict[str, int] = {}
    for key in DEFAULT_POLICY:
        ival = _strict_pos_int(raw_pol.get(key))
        if ival is None:
            raise ValueError(f"{origin}: baseline policy.{key} must be a positive integer")
        policy[key] = ival

    raw_files = doc.get("files")
    if not isinstance(raw_files, dict):
        raise ValueError(f"{origin}: baseline files must be an object")
    files: Dict[str, int] = {}
    for fpath, fval in raw_files.items():
        norm = normalize_repo_path(fpath)
        if norm != fpath or norm in files:
            raise ValueError(f"{origin}: baseline contains non-canonical or duplicate file key {fpath!r}")
        ival = _strict_pos_int(fval)
        if ival is None:
            raise ValueError(f"{origin}: baseline files[{fpath!r}] must be a positive integer")
        files[fpath] = ival

    return {"schema": schema, "policy": policy, "files": files}


def scan_tree_governed(repo_dir: Path, ref: str) -> Dict[str, Tuple[str, int, int]]:
    """Inspect all regular governed blobs at git ref with exact line counts."""
    ls_proc = git_run_bytes(repo_dir, "ls-tree", "-r", "-z", ref)
    if ls_proc.returncode != 0:
        err = ls_proc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"git ls-tree failed for {ref}: {err}")

    candidates: List[Tuple[str, str, str, int]] = []
    for rec in ls_proc.stdout.split(b"\x00"):
        if not rec:
            continue
        meta_b, path_b = rec.split(b"\t", 1)
        mode, otype, sha = meta_b.decode("ascii").split(" ")
        path = path_b.decode("utf-8", errors="surrogateescape")
        if otype != "blob":
            continue
        cls = classify_governed_path(path)
        if cls is None:
            continue
        if mode == "120000":
            raise ValueError(f"SIZE_RATCHET REFUSED: governed path {path!r} at {ref} is a symlink (mode 120000)")
        tier, cap = cls
        candidates.append((path, sha, tier, cap))

    if not candidates:
        return {}

    batch_in = "\n".join(sha for _, sha, _, _ in candidates).encode("ascii") + b"\n"
    try:
        cat = subprocess.run(
            ["git", "-C", str(repo_dir), "cat-file", "--batch"],
            input=batch_in,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
            env=clean_git_env(),
        )
    except OSError as exc:
        raise RuntimeError(f"git cat-file --batch failed: {exc}") from exc
    if cat.returncode != 0:
        err = cat.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"git cat-file --batch failed: {err}")

    buf = cat.stdout
    pos = 0
    result: Dict[str, Tuple[str, int, int]] = {}
    for path, sha, tier, cap in candidates:
        nl = buf.find(b"\n", pos)
        if nl < 0:
            raise RuntimeError(f"malformed git cat-file --batch output at {sha}")
        hdr = buf[pos:nl].decode("ascii", errors="replace")
        if hdr.endswith(" missing"):
            raise RuntimeError(f"missing git blob {sha} for {path}")
        size = int(hdr.rsplit(" ", 1)[1])
        pos = nl + 1
        blob = buf[pos : pos + size]
        pos += size + 1
        if is_generated_header(path, blob):
            continue
        result[path] = (tier, count_physical_lines(blob), cap)
    return result


def raise_problems(
    head: Optional[Dict[str, Any]],
    base: Optional[Dict[str, Any]],
    merge_base_governed: Optional[Dict[str, Tuple[str, int, int]]],
    expected_policy: Dict[str, int],
) -> List[str]:
    """Validate HEAD baseline against base baseline (existing-base or initial-bootstrap)."""
    problems: List[str] = []
    if head is None:
        if base is not None:
            problems.append(
                f"SIZE_RATCHET REFUSED: {BASELINE_REL} is missing or deleted at target; "
                "baseline modifications require explicit owner/reviewer approval"
            )
        return problems

    if head.get("policy") != expected_policy:
        problems.append(
            f"SIZE_RATCHET REFUSED: {BASELINE_REL} policy {head.get('policy')} does not match "
            f"required policy {expected_policy}; policy loosening requires explicit owner/reviewer approval"
        )

    head_files = head.get("files", {})
    if base is not None:
        base_files = base.get("files", {})
        for path in sorted(head_files):
            hval = head_files[path]
            if path not in base_files:
                problems.append(
                    f"SIZE_RATCHET REFUSED: {BASELINE_REL} added unapproved row '{path}'={hval}; "
                    "adding baseline rows requires explicit owner/reviewer approval"
                )
            elif hval > base_files[path]:
                problems.append(
                    f"SIZE_RATCHET REFUSED: {BASELINE_REL} raised '{path}' from {base_files[path]} to {hval}; "
                    "baseline raises require explicit owner/reviewer approval"
                )
        return problems

    if merge_base_governed is None:
        problems.append(
            f"SIZE_RATCHET REFUSED: initial bootstrap validation requires merge-base governed file snapshot"
        )
        return problems

    expected_over = {
        path: lines
        for path, (_tier, lines, cap) in merge_base_governed.items()
        if lines > cap
    }
    for path in sorted(head_files):
        hval = head_files[path]
        if path not in expected_over:
            if path in merge_base_governed:
                _tier, mb_lines, cap = merge_base_governed[path]
                problems.append(
                    f"SIZE_RATCHET REFUSED: initial {BASELINE_REL} includes at-or-below-cap file '{path}' "
                    f"({mb_lines} <= {cap}); only pre-existing over-cap files may be baselined"
                )
            else:
                problems.append(
                    f"SIZE_RATCHET REFUSED: initial {BASELINE_REL} includes '{path}'={hval}, which is absent "
                    "or non-governed at merge-base; new branch files cannot be baselined"
                )
        elif hval != expected_over[path]:
            problems.append(
                f"SIZE_RATCHET REFUSED: initial {BASELINE_REL} row '{path}'={hval} mismatches exact "
                f"merge-base count {expected_over[path]}; baseline inflation requires owner/reviewer approval"
            )
    for path in sorted(expected_over):
        if path not in head_files:
            problems.append(
                f"SIZE_RATCHET REFUSED: initial {BASELINE_REL} omits pre-existing over-cap governed file "
                f"'{path}' ({expected_over[path]} lines)"
            )
    return problems


def refresh_baseline(
    head: Dict[str, Any],
    measure_head_fn: Callable[[str], Optional[Tuple[str, int, int]]],
) -> Dict[str, Any]:
    """Return a strictly downward-refreshed baseline dictionary preserving schema and policy."""
    new_files: Dict[str, int] = {}
    for path in sorted(head["files"]):
        old_row = head["files"][path]
        measured = measure_head_fn(path)
        if measured is None:
            continue
        _tier, lines, cap = measured
        if lines <= cap:
            continue
        new_files[path] = min(old_row, lines)
    return {
        "schema": head["schema"],
        "policy": dict(head["policy"]),
        "files": new_files,
    }


def atomic_write_baseline(path: Path, doc: Dict[str, Any]) -> None:
    """Atomically write baseline JSON, refusing symlink targets or symlink parent dirs."""
    parent = path.parent
    parent.mkdir(parents=True, exist_ok=True)
    if os.path.islink(str(parent)):
        raise OSError(f"{parent}: baseline parent directory must not be a symlink")
    if os.path.lexists(str(path)) and os.path.islink(str(path)):
        raise OSError(f"{path}: baseline target must not be a symlink")
    payload = (json.dumps(doc, indent=2) + "\n").encode("utf-8")
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    try:
        with os.fdopen(fd, "wb") as handle:
            fd = -1
            handle.write(payload)
        os.replace(str(tmp), str(path))
    finally:
        if fd >= 0:
            os.close(fd)
        if os.path.lexists(str(tmp)):
            try:
                os.unlink(str(tmp))
            except OSError:
                pass


def _read_git_blob_strict(repo_dir: Path, ref: str, rel_path: str) -> Optional[bytes]:
    ls = git_run_bytes(repo_dir, "ls-tree", "-z", ref, "--", rel_path)
    if ls.returncode != 0:
        err = ls.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"git ls-tree failed for {ref}:{rel_path}: {err}")
    recs = [r for r in ls.stdout.split(b"\x00") if r]
    if not recs:
        return None
    meta_b, _ = recs[0].split(b"\t", 1)
    mode, otype, sha = meta_b.decode("ascii").split(" ")
    if mode == "120000" or otype != "blob":
        raise ValueError(f"SIZE_RATCHET REFUSED: {rel_path} at {ref} must be a regular file, not mode {mode}")
    cat = git_run_bytes(repo_dir, "cat-file", "-p", sha)
    if cat.returncode != 0:
        raise RuntimeError(f"git cat-file failed for {sha}")
    return cat.stdout


def cmd_raise_check(args: argparse.Namespace) -> int:
    repo = Path(args.repo)
    if not repo.is_dir():
        print(f"fm_size_ratchet_baseline: repo directory does not exist: {repo}", file=sys.stderr)
        return 2

    head_ref = args.head or "HEAD"
    mb_proc = git_run_text(repo, "merge-base", args.base, head_ref)
    if mb_proc.returncode != 0 or not mb_proc.stdout.strip():
        msg = mb_proc.stderr.strip() or f"no merge-base between {args.base!r} and {head_ref!r}"
        print(f"fm_size_ratchet_baseline: {msg}", file=sys.stderr)
        return 2
    merge_base = mb_proc.stdout.strip()

    try:
        base_raw = _read_git_blob_strict(repo, merge_base, BASELINE_REL)
        base_doc = parse_baseline(base_raw, f"{merge_base[:12]}:{BASELINE_REL}") if base_raw is not None else None
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 1
    except RuntimeError as exc:
        print(f"fm_size_ratchet_baseline: {exc}", file=sys.stderr)
        return 2

    try:
        if args.head:
            head_raw = _read_git_blob_strict(repo, args.head, BASELINE_REL)
            head_origin = f"{args.head}:{BASELINE_REL}"
        else:
            bpath = repo / BASELINE_REL
            head_origin = BASELINE_REL
            head_raw = read_regular_file(bpath) if os.path.lexists(str(bpath)) else None
        head_doc = parse_baseline(head_raw, head_origin) if head_raw is not None else None
    except (OSError, ValueError) as exc:
        print(f"SIZE_RATCHET REFUSED: {exc}", file=sys.stderr)
        return 1
    except RuntimeError as exc:
        print(f"fm_size_ratchet_baseline: {exc}", file=sys.stderr)
        return 2

    mb_gov: Optional[Dict[str, Tuple[str, int, int]]] = None
    if base_doc is None and head_doc is not None:
        try:
            mb_gov = scan_tree_governed(repo, merge_base)
        except ValueError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        except RuntimeError as exc:
            print(f"fm_size_ratchet_baseline: {exc}", file=sys.stderr)
            return 2

    probs = raise_problems(head_doc, base_doc, mb_gov, DEFAULT_POLICY)
    for prob in probs:
        print(prob, file=sys.stderr)
    return 1 if probs else 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Size-ratchet baseline tamper validator.")
    sub = parser.add_subparsers(dest="cmd", required=True)
    rc = sub.add_parser("raise-check", help="Validate baseline changes against merge-base.")
    rc.add_argument("--repo", default=".", help="Repository root directory")
    rc.add_argument("--base", required=True, help="Base git ref or commit SHA")
    rc.add_argument("--head", default="", help="Optional target git ref (defaults to working tree)")
    return parser


def main(argv: Optional[Iterable[str]] = None) -> int:
    parser = build_parser()
    try:
        args = parser.parse_args(list(argv) if argv is not None else None)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) and not isinstance(exc.code, bool) else 2
    if args.cmd == "raise-check":
        return cmd_raise_check(args)
    return 2


if __name__ == "__main__":
    sys.exit(main())
