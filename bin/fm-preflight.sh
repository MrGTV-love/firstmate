#!/usr/bin/env bash
# fm-preflight.sh - fast working-tree static preflight and code-closure Merkle receipt engine.
#
# Usage:
#   bin/fm-preflight.sh [check] [--base <git-ref>] [--root <dir>] [--json] [-h|--help]
#   bin/fm-preflight.sh closure-hash [--base <git-ref>] [--root <dir>] [--record-dir <dir>] [--json]
#   bin/fm-preflight.sh record-receipt --record-dir <dir> --name <label> [--base <git-ref>] [--root <dir>] -- <cmd...>
#   bin/fm-preflight.sh verify-head --record-dir <dir> [--require <label>...] [--base <git-ref>] [--root <dir>] [--json]
#
# Runs working-tree static checks (touched guard-registry schema + S1/S2/S3 site-marker
# validation, bash -n, size-ratchet, sweep/defaults/correct lints, and fixed-waits)
# before committing or running test suites, and decouples code/lint Merkle closure
# digests from commit_sha so non-code metadata/registry commits seal exact-HEAD
# receipts in seconds without re-running unaffected heavy suites.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DEFAULT_ROOT="$(cd "$SELF_DIR/.." && pwd -P)"
export FM_PREFLIGHT_DEFAULT_ROOT="$DEFAULT_ROOT"

exec python3 -B -I - "$@" <<'PY'
from __future__ import annotations

import concurrent.futures, contextlib, errno, hashlib, importlib.util, io, json, os, re, stat, subprocess, sys, tempfile
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Set, Tuple

LABEL_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
LINT_POLICY_FILES = {".shellcheckrc", "bin/fm-lint.sh", "bin/fm-lint-cache.pl", "bin/fm-lint-workflows.sh", "bin/fm-tools-lib.sh", "bin/fm-tools.tsv", "bin/fm-test-fixed-waits.py", "bin/fm-duration.py"}


class PreflightError(Exception):
    def __init__(self, message: str, code: int = 1) -> None:
        super().__init__(message)
        self.code = code


def usage() -> str:
    return (
        "Usage:\n"
        "  bin/fm-preflight.sh [check] [--base <git-ref>] [--root <dir>] [--json]\n"
        "  bin/fm-preflight.sh closure-hash [--base <git-ref>] [--root <dir>] [--record-dir <dir>] [--json]\n"
        "  bin/fm-preflight.sh record-receipt --record-dir <dir> --name <label> [--base <git-ref>] [--root <dir>] -- <cmd...>\n"
        "  bin/fm-preflight.sh verify-head --record-dir <dir> [--require <label>...] [--base <git-ref>] [--root <dir>] [--json]\n"
    )


def git_run(root: str, *args: str, text: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", root, *args], capture_output=True, text=text)


def resolve_root(raw_root: Optional[str]) -> str:
    cand = os.path.abspath(raw_root or os.environ.get("FM_PREFLIGHT_DEFAULT_ROOT", "."))
    if not os.path.isdir(cand):
        raise PreflightError(f"fm-preflight: root directory does not exist: {cand}", 2)
    if os.path.exists(os.path.join(cand, ".git")):
        return os.path.realpath(cand)
    top = git_run(cand, "rev-parse", "--show-toplevel")
    if top.returncode != 0 or not top.stdout.strip():
        raise PreflightError(f"fm-preflight: not a git work tree: {cand}", 2)
    return os.path.realpath(cand)


def resolve_base(root: str, explicit_base: str) -> Tuple[str, str]:
    base_ref = explicit_base
    if not base_ref:
        for cand in ("origin/main", "main", "origin/master", "master"):
            if git_run(root, "rev-parse", "--verify", "-q", f"{cand}^{{commit}}").returncode == 0:
                base_ref = cand
                break
    if not base_ref:
        raise PreflightError("fm-preflight: cannot resolve base ref; pass --base <git-ref>", 2)
    mb = git_run(root, "merge-base", base_ref, "HEAD")
    if mb.returncode != 0 or not mb.stdout.strip():
        raise PreflightError(f"fm-preflight: no merge-base between '{base_ref}' and HEAD", 2)
    return base_ref, mb.stdout.strip()


def validate_record_dir(root: str, record_dir: str) -> Tuple[str, Optional[str]]:
    if not record_dir:
        raise PreflightError("fm-preflight: --record-dir is required", 2)
    abs_rec = os.path.abspath(record_dir)
    real_parent = os.path.realpath(os.path.dirname(abs_rec)) if os.path.exists(os.path.dirname(abs_rec)) else os.path.abspath(os.path.dirname(abs_rec))
    canon_rec = os.path.join(real_parent, os.path.basename(abs_rec))
    try:
        rel = os.path.relpath(canon_rec, root)
    except ValueError:
        return canon_rec, None
    if rel == "." or (not rel.startswith(".." + os.sep) and rel != ".."):
        rel_norm = rel.replace(os.sep, "/")
        probe = rel_norm.rstrip("/") + "/"
        chk = git_run(root, "check-ignore", "-q", probe)
        if chk.returncode != 0:
            chk2 = git_run(root, "check-ignore", "-q", rel_norm)
            if chk2.returncode != 0:
                raise PreflightError(
                    f"fm-preflight: in-tree --record-dir '{rel_norm}' must be gitignored or placed outside --root",
                    2,
                )
        return canon_rec, rel_norm
    return canon_rec, None


def is_excluded_from_code_closure(rel: str) -> bool:
    if rel in ("docs/scripts.md",):
        return True
    if rel.startswith(("docs/guards/", "docs/defaults/", "docs/verification/")):
        return True
    if rel.startswith("docs/") and rel.endswith(".md"):
        if rel.startswith("docs/supervision-protocols/"):
            return False
        if rel in ("docs/review-rubric.md", "docs/cold-verifier-constitution.md"):
            return False
        return True
    return False


def is_lint_input_path(rel: str) -> bool:
    return rel in LINT_POLICY_FILES or not is_excluded_from_code_closure(rel)


def hash_worktree_entry(root: str, rel: str) -> str:
    full = os.path.join(root, rel)
    try:
        lst = os.lstat(full)
    except FileNotFoundError:
        return "deleted"
    except OSError as exc:
        raise PreflightError(f"fm-preflight: cannot stat '{rel}': {exc}", 1)
    if stat.S_ISLNK(lst.st_mode):
        target = os.readlink(full)
        h = hashlib.sha256(target.encode("utf-8", "surrogateescape")).hexdigest()
        return f"120000:{h}"
    if not stat.S_ISREG(lst.st_mode):
        # FM_DECISION_D6_NONREG_REFUSE
        raise PreflightError(f"fm-preflight: unsupported non-regular file in worktree: {rel}", 1)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(full, flags)
    except OSError as exc:
        raise PreflightError(f"fm-preflight: cannot safely open '{rel}': {exc}", 1)
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode):
            raise PreflightError(f"fm-preflight: descriptor for '{rel}' is not a regular file", 1)
        hasher = hashlib.sha256()
        while True:
            try:
                chunk = os.read(fd, 65536)
            except OSError as exc:
                if exc.errno in (errno.EAGAIN, errno.EINTR):
                    continue
                raise PreflightError(f"fm-preflight: read error on '{rel}': {exc}", 1)
            if not chunk:
                break
            hasher.update(chunk)
        exec_bit = "100755" if (fst.st_mode & 0o111) else "100644"
        return f"{exec_bit}:{hasher.hexdigest()}"
    finally:
        os.close(fd)


def git_unignored_subset(root: str, rel_paths: Sequence[str]) -> Set[str]:
    if not rel_paths:
        return set()
    proc = subprocess.run(
        ["git", "-C", root, "check-ignore", "-z", "--stdin"],
        input=b"\0".join(p.encode("utf-8", "surrogateescape") for p in rel_paths) + b"\0",
        capture_output=True,
    )
    ignored = {raw.decode("utf-8", "surrogateescape") for raw in proc.stdout.split(b"\x00") if raw}
    return {p for p in rel_paths if p not in ignored}


def find_worktree_special_files(root: str, known_paths: Set[str]) -> Set[str]:
    known_dirs: Set[str] = {""}
    for p in known_paths:
        idx = p.find("/")
        while idx != -1:
            known_dirs.add(p[:idx])
            idx = p.find("/", idx + 1)
    frontier: List[str] = [""]
    special_candidates: List[str] = []
    while frontier:
        unknown_dirs: List[str] = []
        next_frontier: List[str] = []
        for rel_dir in frontier:
            abs_dir = root if not rel_dir else os.path.join(root, rel_dir)
            try:
                it = os.scandir(abs_dir)
            except OSError:
                continue
            with it:
                for entry in it:
                    if entry.name == ".git":
                        continue
                    rel = entry.name if not rel_dir else f"{rel_dir}/{entry.name}"
                    try:
                        st_mode = entry.stat(follow_symlinks=False).st_mode
                    except OSError:
                        continue
                    if stat.S_ISLNK(st_mode) or stat.S_ISREG(st_mode):
                        continue
                    if stat.S_ISDIR(st_mode):
                        if rel in known_dirs:
                            next_frontier.append(rel)
                        else:
                            unknown_dirs.append(rel)
                    else:
                        special_candidates.append(rel)
        if unknown_dirs:
            next_frontier.extend(sorted(git_unignored_subset(root, unknown_dirs)))
        frontier = next_frontier
    return git_unignored_subset(root, special_candidates)


def list_worktree_paths(root: str, merge_base: str, excluded_rel_prefix: Optional[str]) -> Tuple[List[str], Set[str], Dict[str, str]]:
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as ex:
        f_staged = ex.submit(git_run, root, "ls-files", "--stage", "-z", text=False)
        f_st = ex.submit(git_run, root, "status", "--porcelain=v1", "-z", "--untracked-files=all", text=False)
        f_mb = ex.submit(git_run, root, "diff", "--name-only", "--no-renames", "-z", merge_base, "--", text=False)
        staged, st, mb_diff = f_staged.result(), f_st.result(), f_mb.result()
    if staged.returncode != 0:
        raise PreflightError("fm-preflight: git ls-files --stage failed", 1)
    index_entries: Dict[str, str] = {}
    all_paths: Set[str] = set()
    for rec in staged.stdout.split(b"\x00"):
        if not rec or b"\t" not in rec:
            continue
        meta, raw_p = rec.split(b"\t", 1)
        parts = meta.decode("utf-8", "replace").split()
        p = raw_p.decode("utf-8", "surrogateescape")
        all_paths.add(p)
        if len(parts) >= 3 and parts[2] == "0":
            index_entries[p] = f"idx:{parts[0]}:{parts[1]}"
    changed: Set[str] = set()
    wt_dirty: Set[str] = set()
    if st.returncode == 0:
        items = st.stdout.split(b"\x00")
        idx = 0
        while idx < len(items):
            item = items[idx]
            idx += 1
            if len(item) < 4:
                continue
            xy = item[:2].decode("utf-8", "replace")
            p = item[3:].decode("utf-8", "surrogateescape")
            changed.add(p); wt_dirty.add(p); all_paths.add(p)
            if "R" in xy or "C" in xy:
                if idx < len(items) and items[idx]:
                    orig = items[idx].decode("utf-8", "surrogateescape")
                    changed.add(orig); wt_dirty.add(orig); all_paths.add(orig)
                idx += 1
    if mb_diff.returncode == 0:
        for raw in mb_diff.stdout.split(b"\x00"):
            if raw:
                p = raw.decode("utf-8", "surrogateescape")
                changed.add(p); all_paths.add(p)
    for rel in find_worktree_special_files(root, all_paths):
        all_paths.add(rel); changed.add(rel); wt_dirty.add(rel)
    for dp in wt_dirty:
        index_entries.pop(dp, None)
    if excluded_rel_prefix:
        pfx = excluded_rel_prefix.rstrip("/")
        all_paths = {p for p in all_paths if p != pfx and not p.startswith(pfx + "/")}
        changed = {p for p in changed if p != pfx and not p.startswith(pfx + "/")}
    return sorted(all_paths), changed, index_entries


def compute_closures(root: str, merge_base: str, excluded_rel_prefix: Optional[str] = None) -> Tuple[str, str, Set[str]]:
    all_paths, changed, clean_index = list_worktree_paths(root, merge_base, excluded_rel_prefix)
    code_h = hashlib.sha256(f"fm-code-closure-v1\0{merge_base}\0".encode("utf-8"))
    lint_h = hashlib.sha256(f"fm-lint-closure-v1\0{merge_base}\0".encode("utf-8"))
    lint_paths = sorted(
        p for p in all_paths
        if p in LINT_POLICY_FILES or (p in changed and is_lint_input_path(p))
    )
    entry_cache: Dict[str, str] = {}
    for rel in all_paths:
        if is_excluded_from_code_closure(rel):
            continue
        if rel not in changed and rel in clean_index:
            digest = clean_index[rel]
        else:
            digest = hash_worktree_entry(root, rel)
        entry_cache[rel] = digest
        code_h.update(rel.encode("utf-8", "surrogateescape") + b"\0" + digest.encode("utf-8") + b"\0")
    for rel in lint_paths:
        digest = entry_cache.get(rel)
        if digest is None:
            digest = clean_index[rel] if (rel not in changed and rel in clean_index) else hash_worktree_entry(root, rel)
        lint_h.update(rel.encode("utf-8", "surrogateescape") + b"\0" + digest.encode("utf-8") + b"\0")
    return code_h.hexdigest(), lint_h.hexdigest(), changed


def atomic_write_json(target: str, payload: dict) -> None:
    parent = os.path.dirname(target)
    os.makedirs(parent, mode=0o700, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".tmp.", dir=parent)
    try:
        data = (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
        os.write(fd, data)
        os.close(fd)
        fd = -1
        os.replace(tmp_path, target)
    except Exception:
        if fd >= 0:
            os.close(fd)
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def _load_guard_reg_mod(root: str):
    for base in (root, os.environ.get("FM_PREFLIGHT_DEFAULT_ROOT", root)):
        cand = os.path.join(base, "bin", "fm_guard_registry.py")
        if os.path.isfile(cand):
            spec = importlib.util.spec_from_file_location("fm_guard_registry", cand)
            if spec and spec.loader:
                mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod); return mod
    raise RuntimeError("bin/fm_guard_registry.py not found")


def touched_guard_ids(root: str, merge_base: str, reg: dict, reg_mod) -> Tuple[List[str], Set[str]]:
    def _group(doc: dict) -> Dict[str, List[str]]:
        baa, out = set(doc.get("beyond_audit_active") or []), {}
        for g in doc.get("guards") or []:
            if isinstance(g, dict) and isinstance(g.get("id"), str):
                norm = reg_mod._canonicalize_guard_entry(g, baa)
                out.setdefault(norm["id"], []).append(json.dumps(norm, sort_keys=True))
        return out
    base_reg = reg_mod.load_guard_registry_git(root, merge_base, allow_missing=True, allow_monolith_duplicates=True)
    base_guards = [g for g in (base_reg.get("guards") or []) if isinstance(g, dict)] if isinstance(base_reg, dict) else []
    now_by_id, was_by_id = _group(reg), (_group(base_reg) if isinstance(base_reg, dict) else {})
    touched = [gid for gid in sorted(set(now_by_id) | set(was_by_id)) if sorted(now_by_id.get(gid, [])) != sorted(was_by_id.get(gid, []))]
    tset, site_files = set(touched), set()
    for g in list(reg.get("guards", [])) + base_guards:
        if isinstance(g, dict) and g.get("id") in tset:
            for m in g.get("sites") or []:
                if isinstance(m, dict) and isinstance(m.get("file"), str) and m["file"]:
                    site_files.add(m["file"])
    return touched, site_files


def check_retired_tool_refs(root: str, changed: Set[str]) -> List[str]:
    tsv = os.path.join(root, "bin", "fm-tools.tsv")
    if not changed or not os.path.isfile(tsv):
        return []
    retired = [ln.split("\t")[1].strip() for ln in Path(tsv).read_text(encoding="utf-8", errors="replace").splitlines() if ln.startswith("retired\t") and len(ln.split("\t")) >= 2]
    if not retired:
        return []
    errs: List[str] = []
    for rel in sorted(changed):
        if rel == "bin/fm-tools.tsv" or rel.startswith("docs/verification/"):
            continue
        full = os.path.join(root, rel)
        if not os.path.isfile(full) or os.path.islink(full):
            continue
        txt = Path(full).read_text(encoding="utf-8", errors="replace")
        for rpath in retired:
            bname = os.path.basename(rpath)
            if bname and bname in txt:
                errs.append(f"retired tool reference '{bname}' ({rpath}) in {rel}")
    return errs


def check_working_tree_ratchet(root: str, merge_base: str, changed: Set[str]) -> List[str]:
    ratchet_py = os.path.join(root, "bin", "fm-size-ratchet.py")
    baseline_py = os.path.join(root, "bin", "fm_size_ratchet_baseline.py")
    if not (os.path.isfile(ratchet_py) and os.path.isfile(baseline_py)):
        return []
    problems: List[str] = []
    if "bin/fm_size_ratchet_baseline.py" in changed:
        res = subprocess.run(
            [sys.executable, ratchet_py, "check", "--root", root, "--base", merge_base],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            msg = (res.stdout + "\n" + res.stderr).strip()
            problems.append(msg or "SIZE_RATCHET check failed on HEAD")
    # Evaluate changed working-tree files directly in-process in milliseconds!
    sys.path.insert(0, os.path.join(root, "bin"))
    try:
        import fm_size_ratchet_baseline as srb  # type: ignore

        head_base: Dict[str, int] = {}
        bpath = os.path.join(root, srb.BASELINE_REL)
        if os.path.isfile(bpath):
            head_base = srb.parse_baseline(Path(bpath).read_bytes()).get("files", {})
        for rel in sorted(changed):
            full = os.path.join(root, rel)
            if os.path.islink(full) or not os.path.isfile(full):
                continue
            cls = srb.classify_governed_path(rel)
            if not cls:
                continue
            tier, cap = cls
            raw = Path(full).read_bytes()
            if srb.is_generated_header(rel, raw):
                continue
            lines = srb.count_physical_lines(raw)
            if rel in head_base:
                limit = head_base[rel] + srb.DEFAULT_POLICY["legacy_growth_budget"]
                if lines > limit:
                    problems.append(f"SIZE_RATCHET: working-tree {rel}: {lines} lines exceeds ceiling {limit}")
            else:
                mb_show = git_run(root, "show", f"{merge_base}:{rel}", text=False)
                mb_lines = srb.count_physical_lines(mb_show.stdout) if mb_show.returncode == 0 else None
                eff_cap = max(cap, mb_lines) if mb_lines is not None else cap
                if lines > eff_cap:
                    problems.append(f"SIZE_RATCHET: working-tree {rel}: {lines} lines exceeds {tier} cap {eff_cap}")
    except Exception as exc:
        problems.append(f"SIZE_RATCHET working-tree evaluation error: {exc}")
    return problems


VALID_GUARD_LAYERS = {"impossible-by-construction", "machine-check", "runtime-block", "runtime-warn", "runtime-warn-after-write", "prose"}
EXEC_RES = (re.compile(r'(^|[ \t"(])(bin|scripts|tests|docs|config|state|\.claude|\.codex|\.github|\.tac)/'), re.compile(r"`[^`\r\n]+`"), re.compile(r"(^|[ \t(])env -u "), re.compile(r"(^|[ \t(])git [a-z]"), re.compile(r"FM_[A-Z_]+="))
REMEDY_TOK_RE = re.compile(r"^(bin|scripts|tests|docs|config|state|\.claude|\.codex|\.github|\.pi|\.grok|\.omp|\.cursor|\.opencode|\.tac)/")
WRITER_RE = re.compile(r"fm_guard_event|fm-guard-event\.sh")


def validate_touched_guards_r1_r9(root: str, reg: dict, touched_ids: Sequence[str]) -> List[str]:
    tset, errs, retired_ids, id_counts, inv_groups = set(touched_ids), [], set(), {}, {}
    ret_path = os.path.join(root, "docs", "guards", "retired.json")
    if os.path.isfile(ret_path):
        try:
            rrows = json.loads(Path(ret_path).read_text(encoding="utf-8-sig"))
            for row in (rrows.values() if isinstance(rrows, dict) else rrows if isinstance(rrows, list) else []):
                if isinstance(row, dict) and isinstance(row.get("id"), str):
                    retired_ids.add(row["id"])
        except Exception as exc:
            errs.append(f"retired.json invalid: {exc}")
    for entry in reg.get("guards", []):
        if not isinstance(entry, dict) or not isinstance(entry.get("id"), str) or not entry["id"]:
            continue
        gid = entry["id"]
        id_counts[gid] = id_counts.get(gid, 0) + 1
        ninv = re.sub(r"[^a-z0-9]+", " ", str(entry.get("invariant") or "").lower()).strip()
        inv_groups.setdefault(ninv, []).append(gid)
    for gid in sorted(tset):
        if id_counts.get(gid, 0) > 1:
            errs.append(f"VIOLATION R1 {gid}: duplicate guard id")
    for ids in inv_groups.values():
        if len(ids) > 1:
            sids = sorted(ids)
            for idx, gid in enumerate(sids):
                if gid in tset:
                    others = ",".join(sids[:idx] + sids[idx + 1 :])
                    errs.append(f"VIOLATION R1 {gid}: invariant shared with: {others}")
    for entry in reg.get("guards", []):
        if not isinstance(entry, dict) or entry.get("id") not in tset:
            continue
        gid = str(entry["id"])
        if gid in retired_ids:
            errs.append(f"VIOLATION R1 {gid}: retired guard is still registered")
        if entry.get("layer") not in VALID_GUARD_LAYERS:
            errs.append(f"VIOLATION R4 {gid}: unknown layer '{entry.get('layer')}'")
        if not entry.get("invariant"):
            errs.append(f"VIOLATION R1 {gid}: invariant is empty")
        if not entry.get("source") or not entry.get("trigger"):
            errs.append(f"VIOLATION R3 {gid}: source or trigger is empty")
        if (entry.get("proxy") is True or str(entry.get("proxy")).lower() == "true") and not entry.get("proxy_reason"):
            errs.append(f"VIOLATION R3 {gid}: proxy source with no proxy_reason")
        if entry.get("decision") not in ("deny", "warn", "allow"):
            errs.append(f"VIOLATION R4 {gid}: invalid decision '{entry.get('decision')}'")
        if entry.get("fail_direction") not in ("closed", "open"):
            errs.append(f"VIOLATION R4 {gid}: invalid fail_direction '{entry.get('fail_direction')}'")
        rem = str(entry.get("remedy") or "")
        if not rem or not any(p.search(ln) for ln in rem.split("\n") for p in EXEC_RES):
            errs.append(f"VIOLATION R2 {gid}: remedy missing executable token")
        for tok in re.split(r'[\s()`",;]+', rem):
            tok = tok.rstrip(".,;:")
            if tok and REMEDY_TOK_RE.match(tok) and not tok.startswith(("config/", "state/", "projects/")) and not os.path.exists(os.path.join(root, tok)):
                errs.append(f"VIOLATION R2 {gid}: remedy names missing '{tok}'")
        braw = entry.get("budget")
        bstr = "" if (braw is None or braw is False) else ("true" if braw is True else str(braw).rstrip("\n"))
        if not re.match(r"^[0-9]+$", bstr) or int(bstr) < 1 or (int(bstr) > 3 and not entry.get("budget_reason")):
            errs.append(f"VIOLATION R5 {gid}: invalid budget '{braw}'")
        if entry.get("layer") == "runtime-warn-after-write" and not entry.get("precheck_gap"):
            errs.append(f"VIOLATION R6 {gid}: post-write guard with no precheck_gap")
        owner = str(entry.get("owner") or "")
        if not owner:
            errs.append(f"VIOLATION R7 {gid}: owner is empty")
        for part in re.split(r"[,+]", owner):
            f = part.replace(" ", "").replace("\t", "")
            if f and not os.path.exists(os.path.join(root, f)):
                errs.append(f"VIOLATION R7 {gid}: nonexistent owner file {f}")
        titems = [p.strip(" \t") for p in str(entry.get("test") or "").split(",") if p.strip(" \t")]
        if not titems or any(any(ord(c) < 32 or ord(c) == 127 for c in t) or not os.path.exists(os.path.join(root, t)) for t in titems):
            errs.append(f"VIOLATION R7 {gid}: missing or nonexistent test file")
        if not entry.get("telemetry"):
            errs.append(f"VIOLATION R8 {gid}: telemetry is empty")
        if entry.get("instrumented") is True or str(entry.get("instrumented")).lower() == "true":
            em = [tok for item in (entry.get("emitters") or []) if isinstance(item, str) for tok in item.split()]
            cands = [owner] + em if owner else em
            if not owner or not any(os.path.isfile(os.path.join(root, c)) and WRITER_RE.search(Path(os.path.join(root, c)).read_text(encoding="utf-8", errors="replace")) for c in cands):
                errs.append(f"VIOLATION R8 {gid}: instrumented guard never calls the guard event writer")
        for ex in (entry.get("exemptions").values() if isinstance(entry.get("exemptions"), dict) else (entry.get("exemptions") or [])):
            if not isinstance(ex, dict) or not ex.get("case") or not ex.get("derivation") or not ex.get("demotion"):
                errs.append(f"VIOLATION R9 {gid}: incomplete exemption")
    return errs


def check_guard_sites_and_registry(root: str, merge_base: str, changed: Set[str]) -> List[str]:
    reg_json, reg_dir = os.path.join(root, "docs", "guards", "registry.json"), os.path.join(root, "docs", "guards", "registry")
    sites_py, guard_lint_sh = os.path.join(root, "bin", "fm-guard-sites.py"), os.path.join(root, "bin", "fm-guard-lint.sh")
    if not os.path.isfile(sites_py) or not (os.path.lexists(reg_json) or os.path.lexists(reg_dir)):
        return []
    sites_problems: List[str] = []
    try:
        reg_mod = _load_guard_reg_mod(root)
        reg = reg_mod.load_guard_registry(root, allow_monolith_duplicates=True)
        touched_ids, touched_site_files = touched_guard_ids(root, merge_base, reg, reg_mod)
    except Exception as exc:
        return [f"guard registry invalid: {exc}"]
    if touched_ids:
        sites_problems.extend(validate_touched_guards_r1_r9(root, reg, touched_ids))
    scan_candidates = sorted(p for p in (changed | touched_site_files) if os.path.isfile(os.path.join(root, p)) and not p.startswith("tests/"))
    with tempfile.TemporaryDirectory(prefix="fm-preflight-") as tmpd:
        only_f, frag_f = os.path.join(tmpd, "only.txt"), os.path.join(tmpd, "fragile.txt")
        Path(only_f).write_text("\n".join(scan_candidates) + ("\n" if scan_candidates else ""), encoding="utf-8")
        Path(frag_f).write_text("\n".join(touched_ids) + ("\n" if touched_ids else ""), encoding="utf-8")
        sres = subprocess.run([sys.executable, sites_py, "--root", root, "--only-files", only_f, "--touched-since", merge_base, "--check-fragile-guards", frag_f], capture_output=True, text=True)
        if sres.returncode != 0:
            sites_problems.append(f"fm-guard-sites.py failed (exit {sres.returncode}): {sres.stderr.strip()}")
        else:
            sdoc = json.loads(sres.stdout)
            allow_s1: Set[str] = set()
            allow_path = os.path.join(root, "docs", "guards", "lint-allowlist.json")
            if os.path.isfile(allow_path):
                try:
                    for row in json.loads(Path(allow_path).read_text(encoding="utf-8")).get("allowed") or []:
                        if isinstance(row, dict) and row.get("rule") == "S1" and isinstance(row.get("id"), str):
                            allow_s1.add(row["id"])
                except ValueError:
                    pass
            for site in sdoc.get("sites", []):
                if site.get("entry") is None and (site.get("touched") or site.get("key", "") not in allow_s1):
                    sites_problems.append(f"VIOLATION S1 {site.get('key', '')}: {site.get('file')}:{site.get('line')} [{site.get('sig')}] unmapped site")
            for err in sdoc.get("errors", []):
                sites_problems.append(f"VIOLATION {err.get('rule')} {err.get('id')}: {err.get('message')}")
            if ("docs/guards/lint-allowlist.json" in changed or "docs/guards/retired.json" in changed) and os.path.isfile(guard_lint_sh):
                gl = subprocess.run(["bash", guard_lint_sh, "--root", root, "--mode", "new-or-touched", "--base", merge_base], capture_output=True, text=True)
                if gl.returncode != 0:
                    sites_problems.append((gl.stdout + "\n" + gl.stderr).strip())
    # FM_DECISION_D5_PREFLIGHT_SITES
    return sites_problems


def check_bash_syntax(root: str, changed: Set[str]) -> List[str]:
    errs: List[str] = []
    for rel in sorted(p for p in changed if p.endswith(".sh") and os.path.isfile(os.path.join(root, p)) and not os.path.islink(os.path.join(root, p))):
        bn = subprocess.run(["bash", "-n", os.path.join(root, rel)], capture_output=True, text=True)
        if bn.returncode != 0:
            errs.append(f"bash -n syntax failure ({rel}):\n{bn.stderr.strip()}")
    return errs


def run_inproc_py_linters(tasks: Sequence[Tuple[str, str, List[str]]]) -> List[str]:
    errs: List[str] = []
    for mod_name, sp, argv in tasks:
        spec = importlib.util.spec_from_file_location(mod_name, sp)
        if spec is None or spec.loader is None:
            r = subprocess.run([sys.executable, sp, *argv], capture_output=True, text=True)
            if r.returncode != 0:
                errs.append(f"{os.path.basename(sp)} failed:\n{(r.stdout + r.stderr).strip()}")
            continue
        mod, buf_out, buf_err = importlib.util.module_from_spec(spec), io.StringIO(), io.StringIO()
        rc = 0
        with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
            try:
                spec.loader.exec_module(mod)
                rc = int(mod.main(argv) or 0)
            except SystemExit as exc:
                rc = exc.code if isinstance(exc.code, int) else (1 if exc.code else 0)
        if rc != 0:
            errs.append(f"{os.path.basename(sp)} failed:\n{(buf_out.getvalue() + buf_err.getvalue()).strip()}")
    return errs


def run_preflight_checks(root: str, base_ref: str, merge_base: str) -> Tuple[bool, str, str, List[str]]:
    code_sha, lint_sha, changed = compute_closures(root, merge_base)
    problems: List[str] = []
    non_guard_reg_changed = any(not p.startswith("docs/guards/") for p in changed)
    changed_tests = sorted(os.path.join(root, p) for p in changed if p.startswith("tests/") and os.path.isfile(os.path.join(root, p)))
    py_tasks: List[Tuple[str, str, List[str]]] = []
    if non_guard_reg_changed:
        for mname, script, extra in (("fm_sweep_lint", "fm-sweep-config-lint.py", ["--root", root]), ("fm_defaults_lint", "fm-defaults-lint.py", ["--root", root, "--base", merge_base]), ("fm_correct_lint", "fm-correct-lint.py", ["--root", root, "--base", merge_base])):
            sp = os.path.join(root, "bin", script)
            if os.path.isfile(sp):
                py_tasks.append((mname, sp, extra))
    fw_py = os.path.join(root, "bin", "fm-test-fixed-waits.py")
    if changed_tests and os.path.isfile(fw_py):
        py_tasks.append(("fm_fixed_waits", fw_py, ["check", *changed_tests]))
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
        futs = [ex.submit(check_guard_sites_and_registry, root, merge_base, changed), ex.submit(check_bash_syntax, root, changed)]
        if changed:
            futs.append(ex.submit(check_working_tree_ratchet, root, merge_base, changed))
            futs.append(ex.submit(check_retired_tool_refs, root, changed))
        if py_tasks:
            futs.append(ex.submit(run_inproc_py_linters, py_tasks))
        for fut in futs:
            problems.extend(fut.result())
    return len(problems) == 0, code_sha, lint_sha, problems


def cmd_check(args: List[str]) -> int:
    raw_root, base_arg, as_json, i = None, "", False, 0
    while i < len(args):
        a = args[i]
        if a == "--root" and i + 1 < len(args):
            raw_root = args[i + 1]; i += 2
        elif a == "--base" and i + 1 < len(args):
            base_arg = args[i + 1]; i += 2
        elif a == "--json":
            as_json = True; i += 1
        elif a in ("-h", "--help"):
            sys.stdout.write(usage()); return 0
        else:
            raise PreflightError(f"fm-preflight: unknown check argument '{a}'", 2)
    root = resolve_root(raw_root)
    base_ref, merge_base = resolve_base(root, base_arg)
    ok, code_sha, lint_sha, problems = run_preflight_checks(root, base_ref, merge_base)
    if as_json:
        sys.stdout.write(json.dumps({"ok": ok, "base_ref": base_ref, "base_sha": merge_base, "code_closure_sha256": code_sha, "lint_closure_sha256": lint_sha, "problems": problems}) + "\n")
    elif ok:
        sys.stdout.write(f"PREFLIGHT_OK base={merge_base} code_closure={code_sha} lint_closure={lint_sha}\n")
    else:
        for p in problems:
            sys.stderr.write(f"PREFLIGHT_FAIL: {p}\n")
    return 0 if ok else 1


def cmd_closure_hash(args: List[str]) -> int:
    raw_root, base_arg, rec_arg, as_json, i = None, "", "", False, 0
    while i < len(args):
        a = args[i]
        if a == "--root" and i + 1 < len(args):
            raw_root = args[i + 1]; i += 2
        elif a == "--base" and i + 1 < len(args):
            base_arg = args[i + 1]; i += 2
        elif a == "--record-dir" and i + 1 < len(args):
            rec_arg = args[i + 1]; i += 2
        elif a == "--json":
            as_json = True; i += 1
        elif a in ("-h", "--help"):
            sys.stdout.write(usage()); return 0
        else:
            raise PreflightError(f"fm-preflight: unknown closure-hash argument '{a}'", 2)
    root = resolve_root(raw_root)
    _base_ref, merge_base = resolve_base(root, base_arg)
    excl_rel = validate_record_dir(root, rec_arg)[1] if rec_arg else None
    code_sha, lint_sha, _changed = compute_closures(root, merge_base, excl_rel)
    if as_json:
        sys.stdout.write(json.dumps({"ok": True, "base_sha": merge_base, "code_closure_sha256": code_sha, "lint_closure_sha256": lint_sha}) + "\n")
    else:
        sys.stdout.write(f"BASE_SHA={merge_base}\nCODE_CLOSURE_SHA256={code_sha}\nLINT_CLOSURE_SHA256={lint_sha}\n")
    return 0


def cmd_record_receipt(args: List[str]) -> int:
    if "--" not in args:
        raise PreflightError("fm-preflight: record-receipt requires '-- <cmd...>'", 2)
    sep = args.index("--")
    opt_args, cmd = args[:sep], args[sep + 1 :]
    if not cmd:
        raise PreflightError("fm-preflight: record-receipt command after '--' cannot be empty", 2)
    raw_root, base_arg, rec_arg, name, i = None, "", "", "", 0
    while i < len(opt_args):
        a = opt_args[i]
        if a == "--root" and i + 1 < len(opt_args):
            raw_root = opt_args[i + 1]; i += 2
        elif a == "--base" and i + 1 < len(opt_args):
            base_arg = opt_args[i + 1]; i += 2
        elif a == "--record-dir" and i + 1 < len(opt_args):
            rec_arg = opt_args[i + 1]; i += 2
        elif a == "--name" and i + 1 < len(opt_args):
            name = opt_args[i + 1]; i += 2
        else:
            raise PreflightError(f"fm-preflight: unknown record-receipt argument '{a}'", 2)
    if not LABEL_RE.match(name):
        raise PreflightError(f"fm-preflight: invalid receipt --name '{name}'", 2)
    root = resolve_root(raw_root)
    _base_ref, merge_base = resolve_base(root, base_arg)
    canon_rec, excl_rel = validate_record_dir(root, rec_arg)
    receipt_file = os.path.join(canon_rec, "closure-receipts", f"{name}.json")
    try:
        os.unlink(receipt_file)
    except FileNotFoundError:
        pass
    pre_code, _pre_lint, _ = compute_closures(root, merge_base, excl_rel)
    proc = subprocess.run(cmd)
    if proc.returncode != 0:
        return proc.returncode
    post_code, post_lint, _ = compute_closures(root, merge_base, excl_rel)
    # FM_DECISION_D7_TOCTOU_CHECK
    if post_code != pre_code:
        raise PreflightError(
            f"fm-preflight: working-tree code closure mutated during '{name}' execution ({pre_code[:12]} -> {post_code[:12]})",
            1,
        )
    head_sha = git_run(root, "rev-parse", "HEAD").stdout.strip()
    atomic_write_json(receipt_file, {"schema": "fm-closure-receipt.v1", "ok": True, "name": name, "command": list(cmd), "exit_code": 0, "base_sha": merge_base, "recorded_head": head_sha, "code_closure_sha256": post_code, "lint_closure_sha256": post_lint})
    return 0


def cmd_verify_head(args: List[str]) -> int:
    raw_root, base_arg, rec_arg, required, as_json, i = None, "", "", [], False, 0
    while i < len(args):
        a = args[i]
        if a == "--root" and i + 1 < len(args):
            raw_root = args[i + 1]; i += 2
        elif a == "--base" and i + 1 < len(args):
            base_arg = args[i + 1]; i += 2
        elif a == "--record-dir" and i + 1 < len(args):
            rec_arg = args[i + 1]; i += 2
        elif a == "--require" and i + 1 < len(args):
            required.append(args[i + 1]); i += 2
        elif a == "--json":
            as_json = True; i += 1
        elif a in ("-h", "--help"):
            sys.stdout.write(usage()); return 0
        else:
            raise PreflightError(f"fm-preflight: unknown verify-head argument '{a}'", 2)
    root = resolve_root(raw_root)
    canon_rec, excl_rel = validate_record_dir(root, rec_arg)
    exact_file = os.path.join(canon_rec, "exact-head-receipt.json")
    # Unlink any stale exact-head-receipt.json first so failed verification never leaves a stale receipt on disk.
    try:
        os.unlink(exact_file)
    except FileNotFoundError:
        pass
    base_ref, merge_base = resolve_base(root, base_arg)
    st = git_run(root, "status", "--porcelain", "--untracked-files=all")
    if st.returncode != 0 or st.stdout.strip():
        raise PreflightError("fm-preflight: verify-head requires a clean git working tree", 1)
    cur_code, cur_lint, _ = compute_closures(root, merge_base, excl_rel)
    for label in required:
        if not LABEL_RE.match(label):
            raise PreflightError(f"fm-preflight: invalid --require label '{label}'", 2)
        rpath = os.path.join(canon_rec, "closure-receipts", f"{label}.json")
        if not os.path.isfile(rpath) or os.path.islink(rpath):
            raise PreflightError(f"fm-preflight: missing required closure receipt '{label}' ({rpath})", 1)
        try:
            rec = json.loads(Path(rpath).read_text(encoding="utf-8"))
        except Exception as exc:
            raise PreflightError(f"fm-preflight: unreadable closure receipt '{label}': {exc}", 1)
        if not isinstance(rec, dict) or rec.get("exit_code") != 0 or rec.get("ok") is not True:
            raise PreflightError(f"fm-preflight: closure receipt '{label}' does not record exit_code=0", 1)
        if rec.get("base_sha") != merge_base:
            raise PreflightError(f"fm-preflight: closure receipt '{label}' base_sha mismatch", 1)
        rec_code = rec.get("code_closure_sha256", "")
        # FM_DECISION_D8_CLOSURE_MATCH
        if rec_code != cur_code:
            raise PreflightError(
                f"fm-preflight: closure receipt '{label}' code_closure_sha256 ({str(rec_code)[:12]}) != HEAD ({cur_code[:12]})",
                1,
            )
    ok, _c, _l, problems = run_preflight_checks(root, base_ref, merge_base)
    if not ok:
        raise PreflightError("fm-preflight: static preflight failed on HEAD:\n" + "\n".join(problems), 1)
    fg = os.path.join(root, "bin", "fm-fast-guards.sh")
    if os.path.isfile(fg) and os.access(fg, os.X_OK):
        fres = subprocess.run(["bash", fg, "--base", base_ref, "--root", root, "--skip-lint"], capture_output=True, text=True)
        if fres.returncode != 0:
            raise PreflightError(f"fm-preflight: fm-fast-guards.sh failed on HEAD:\n{(fres.stdout + fres.stderr).strip()}", 1)
    head_sha = git_run(root, "rev-parse", "HEAD").stdout.strip()
    payload = {"schema": "fm-exact-head-receipt.v1", "ok": True, "exit_code": 0, "head_sha": head_sha, "base_sha": merge_base, "code_closure_sha256": cur_code, "lint_closure_sha256": cur_lint, "verified_receipts": list(required)}
    atomic_write_json(exact_file, payload)
    if as_json:
        sys.stdout.write(json.dumps(payload) + "\n")
    else:
        sys.stdout.write(f"EXACT_HEAD_VERIFIED head={head_sha} base={merge_base} code_closure={cur_code} lint_closure={cur_lint}\n")
    return 0


def main(argv: Sequence[str]) -> int:
    args = list(argv)
    if not args or args[0].startswith("-"):
        if args and args[0] in ("-h", "--help"):
            sys.stdout.write(usage()); return 0
        return cmd_check(args)
    dispatch = {"check": cmd_check, "closure-hash": cmd_closure_hash, "record-receipt": cmd_record_receipt, "verify-head": cmd_verify_head}
    if args[0] in dispatch:
        return dispatch[args[0]](args[1:])
    raise PreflightError(f"fm-preflight: unknown subcommand '{args[0]}'", 2)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except PreflightError as err:
        sys.stderr.write(f"{err}\n")
        sys.exit(err.code)
PY
