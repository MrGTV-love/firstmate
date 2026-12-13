#!/usr/bin/env python3
"""Deterministic evidence-manifest.json emitter and Cold Verifier evidence staging helper."""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import sys

SCHEMA = "fm-evidence-manifest.v1"
O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
_CHECKER_MOD = []


def normalize_contract_text(raw_text: str) -> str:
    """Delegate canonical DoD tag normalization to check_contract.py when available."""
    if not _CHECKER_MOD:
        import importlib.util
        checker = Path(__file__).resolve().parent.parent / "skills" / "define-done-and-grading" / "scripts" / "check_contract.py"
        if checker.is_file():
            spec = importlib.util.spec_from_file_location("fm_check_contract", checker)
            mod = importlib.util.module_from_spec(spec)
            sys.modules[spec.name] = mod
            spec.loader.exec_module(mod)
            _CHECKER_MOD.append(mod)
    if _CHECKER_MOD:
        fn = getattr(_CHECKER_MOD[0], "normalize_contract_text", None)
        if callable(fn):
            return fn(raw_text)
    return raw_text


def _read_regular_bytes(path: Path) -> bytes | None:
    if not path or not os.path.lexists(str(path)) or os.path.islink(str(path)):
        return None
    try:
        fd = os.open(str(path), os.O_RDONLY | O_NOFOLLOW)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return None
        with os.fdopen(fd, "rb", closefd=True) as fh:
            fd = -1
            data = fh.read()
        if b"\x00" in data:
            return None
        return data
    except OSError:
        return None
    finally:
        if fd >= 0:
            with contextlib.suppress(OSError):
                os.close(fd)


def _sha256_regular(path: Path) -> tuple[str, str]:
    data = _read_regular_bytes(path)
    if data is None:
        return "", ""
    return str(path), hashlib.sha256(data).hexdigest()


def _clean_git_env() -> dict[str, str]:
    env = os.environ.copy()
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR"):
        env.pop(key, None)
    return env


def resolve_merge_tree(repo_dir: Path, base_sha: str, head_sha: str) -> str:
    env = _clean_git_env()
    if base_sha and head_sha:
        proc = subprocess.run(
            ["git", "-C", str(repo_dir), "merge-tree", "--write-tree", base_sha, head_sha],
            capture_output=True, text=True, check=False, env=env,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            first = proc.stdout.strip().splitlines()[0].strip()
            if re.fullmatch(r"[0-9a-fA-F]{40,64}", first):
                return first
    if head_sha:
        tree_p = subprocess.run(
            ["git", "-C", str(repo_dir), "rev-parse", "--verify", f"{head_sha}^{{tree}}"],
            capture_output=True, text=True, check=False, env=env,
        )
        if tree_p.returncode == 0:
            return tree_p.stdout.strip()
    return ""


def _resolve_contract_path(record_dir: Path, state_dir: Path | None, task_id: str) -> Path | None:
    cand = record_dir / "contract.md"
    if _read_regular_bytes(cand) is not None:
        return cand
    if state_dir and task_id:
        meta_bytes = _read_regular_bytes(state_dir / f"{task_id}.meta")
        if meta_bytes:
            for ln in meta_bytes.decode("utf-8", errors="replace").splitlines():
                if ln.startswith("contract="):
                    raw = ln.split("=", 1)[1].strip()
                    p_str = raw.rpartition("@")[0] if "@" in raw else raw
                    if p_str and _read_regular_bytes(Path(p_str)) is not None:
                        return Path(p_str)
    brief_bytes = _read_regular_bytes(record_dir / "brief.md")
    if brief_bytes:
        m = re.search(r"^contract=(.+)$", brief_bytes.decode("utf-8", errors="replace"), re.MULTILINE)
        if m:
            cp = Path(m.group(1).strip())
            if _read_regular_bytes(cp) is not None:
                return cp
    return None


def _collect_staged_entries(record_dir: Path, extra_contract: Path | None = None) -> list[dict]:
    entries: list[dict] = []
    seen: set[str] = set()
    if not os.path.isdir(str(record_dir)) or os.path.islink(str(record_dir)):
        return entries
    rec_real = os.path.realpath(str(record_dir))
    for cur_root, dirs, files in os.walk(str(record_dir), followlinks=False):
        dirs[:] = sorted(d for d in dirs if not os.path.islink(os.path.join(cur_root, d)) and not d.startswith("."))
        for name in sorted(files):
            if name == "evidence-manifest.json" or name.startswith("."):
                continue
            fp = Path(cur_root) / name
            if os.path.islink(str(fp)):
                continue
            real = os.path.realpath(str(fp))
            if not (real == rec_real or real.startswith(rec_real + os.sep)):
                continue
            data = _read_regular_bytes(fp)
            if data is None:
                continue
            rel = fp.relative_to(record_dir).as_posix()
            seen.add(rel)
            entries.append({"path": rel, "sha256": hashlib.sha256(data).hexdigest()})
    if extra_contract is not None and "contract.md" not in seen:
        data = _read_regular_bytes(extra_contract)
        if data is not None:
            entries.append({"path": str(extra_contract), "sha256": hashlib.sha256(data).hexdigest()})
    entries.sort(key=lambda item: item["path"])
    return entries


def build_manifest(
    *,
    record_dir: Path,
    repo_dir: Path,
    base_sha: str,
    head_sha: str,
    state_dir: Path | None = None,
    task_id: str = "",
    seal_path: Path | None = None,
    fast_guards_rc: int = 0,
    correct_lint_rc: int = 0,
    lint_rc: int = 0,
) -> dict:
    contract_p = _resolve_contract_path(record_dir, state_dir, task_id)
    c_path, c_sha = _sha256_regular(contract_p) if contract_p else ("", "")

    seal_cand = seal_path if seal_path else (state_dir / f"{task_id}.pre-code-seal.json" if (state_dir and task_id) else None)
    s_path, s_sha = _sha256_regular(seal_cand) if seal_cand else ("", "")

    r_path, r_sha = _sha256_regular(record_dir / "readiness.json")

    return {
        "schema": SCHEMA,
        "head_sha": head_sha,
        "base_sha": base_sha,
        "merge_tree": resolve_merge_tree(repo_dir, base_sha, head_sha),
        "contract_path": c_path,
        "contract_sha256": c_sha,
        "pre_code_seal_path": s_path,
        "pre_code_seal_sha256": s_sha,
        "readiness_path": r_path,
        "readiness_sha256": r_sha,
        "fast_guards_rc": int(fast_guards_rc),
        "correct_lint_rc": int(correct_lint_rc),
        "lint_rc": int(lint_rc),
        "staged_files": _collect_staged_entries(record_dir, extra_contract=contract_p),
    }


def invalidate_manifest(record_dir: Path) -> bool:
    """Remove any stale regular non-symlink evidence-manifest.json when guards fail."""
    if not record_dir or not os.path.isdir(str(record_dir)) or os.path.islink(str(record_dir)):
        return False
    dest = Path(record_dir) / "evidence-manifest.json"
    try:
        st = os.lstat(str(dest))
    except FileNotFoundError:
        return False
    except OSError:
        return False
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        return False
    os.unlink(str(dest))
    return True


def write_manifest(record_dir: Path, manifest: dict) -> Path | None:
    if not record_dir or not os.path.isdir(str(record_dir)) or os.path.islink(str(record_dir)):
        return None
    dest = record_dir / "evidence-manifest.json"
    if os.path.islink(str(dest)):
        return None
    payload = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")
    tmp = record_dir / f".evidence-manifest.{os.getpid()}.{secrets.token_hex(4)}.tmp"
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    try:
        os.write(fd, payload)
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(str(tmp), str(dest))
    return dest


def collect_state_evidence(home, task: str, collected: dict[str, bytes]) -> dict[str, bytes]:
    """Attach supervisor state/<task>.pre-code-seal.json into Cold Verifier evidence/ when present."""
    if home is not None and task and "pre-code-seal.json" not in collected:
        seal_data = _read_regular_bytes(Path(home.state) / f"{task}.pre-code-seal.json")
        if seal_data:
            collected["pre-code-seal.json"] = seal_data
    return collected


def _manifest_matches_head(data: bytes, expected_head: str) -> bool:
    if not expected_head:
        return True
    try:
        obj = json.loads(data.decode("utf-8"))
    except (UnicodeError, ValueError):
        return False
    return isinstance(obj, dict) and obj.get("schema") == SCHEMA and obj.get("head_sha") == expected_head


def stage_cold_verifier_evidence(review_dir: Path, home, task: str, expected_head: str = "") -> list[str]:
    """Stage evidence-manifest.json and pre-code-seal.json into review_dir/evidence/ when verified."""
    staged: list[str] = []
    if not task or home is None:
        return staged
    candidates: list[tuple[str, Path]] = [
        ("evidence-manifest.json", Path(home.data) / task / "evidence-manifest.json"),
        ("pre-code-seal.json", Path(home.state) / f"{task}.pre-code-seal.json"),
    ]
    ev_dir = Path(review_dir) / "evidence"
    for name, src in candidates:
        data = _read_regular_bytes(src)
        if not data:
            continue
        if name == "evidence-manifest.json" and not _manifest_matches_head(data, expected_head):
            continue
        ev_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        dest = ev_dir / name
        tmp = ev_dir / f".{name}.{os.getpid()}.{secrets.token_hex(4)}.tmp"
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
        try:
            os.write(fd, data)
        finally:
            os.close(fd)
        os.replace(str(tmp), str(dest))
        staged.append(name)
    return staged


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    p_wr = sub.add_parser("write", help="Write deterministic <record_dir>/evidence-manifest.json.")
    p_wr.add_argument("--record-dir", required=True)
    p_wr.add_argument("--repo-dir", required=True)
    p_wr.add_argument("--base", required=True)
    p_wr.add_argument("--head", required=True)
    p_wr.add_argument("--state-dir", default="")
    p_wr.add_argument("--task-id", default="")
    p_wr.add_argument("--seal-file", default="")
    p_wr.add_argument("--fast-guards-rc", type=int, default=0)
    p_wr.add_argument("--correct-lint-rc", type=int, default=0)
    p_wr.add_argument("--lint-rc", type=int, default=0)
    p_wr.add_argument("--json", action="store_true")

    p_inv = sub.add_parser("invalidate", help="Remove stale regular evidence-manifest.json on failed guards.")
    p_inv.add_argument("--record-dir", required=True)

    args = parser.parse_args(argv)
    if args.command == "invalidate":
        invalidate_manifest(Path(args.record_dir))
        return 0
    if args.command == "write":
        rec_dir = Path(args.record_dir)
        if not os.path.isdir(str(rec_dir)) or os.path.islink(str(rec_dir)):
            return 0
        manifest = build_manifest(
            record_dir=rec_dir,
            repo_dir=Path(args.repo_dir),
            base_sha=args.base,
            head_sha=args.head,
            state_dir=Path(args.state_dir) if args.state_dir else None,
            task_id=args.task_id,
            seal_path=Path(args.seal_file) if args.seal_file else None,
            fast_guards_rc=args.fast_guards_rc,
            correct_lint_rc=args.correct_lint_rc,
            lint_rc=args.lint_rc,
        )
        out = write_manifest(rec_dir, manifest)
        if args.json:
            print(json.dumps({"ok": bool(out), "manifest_path": str(out or ""), "manifest": manifest}, separators=(",", ":")))
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
