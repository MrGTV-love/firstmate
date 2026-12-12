#!/usr/bin/env python3
"""Canonical filesystem and Git-tree loader for sharded and monolithic guard and trigger registries.

Usage:
  fm_guard_registry.py dump [--root DIR] [--registry PATH] [--allow-monolith-duplicates]
                            [--allow-absent] [--pretty]
  fm_guard_registry.py compare-touched --root DIR --base REF [--registry PATH]
                                       [--allow-monolith-duplicates]
  fm_guard_registry.py validate-triggers [--root DIR] [--require-present] [--json]
"""
from __future__ import annotations

import argparse
import errno
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

GUARD_STEM_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")
TRIGGER_STEM_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
ALLOWED_JS_REGEX_FLAGS = frozenset({"g", "i", "m", "s", "u", "v", "y"})

META_REQUIRED_KEYS = ("schema_version", "system", "spec", "audited", "excluded", "beyond_audit_retired")
META_STATIC_KEYS = META_REQUIRED_KEYS + ("unregistered_ids",)
META_FORBIDDEN_SHARD_KEYS = ("guards", "beyond_audit_active")
ROUTINE_REGISTRY_FIELDS = frozenset({
    "sites", "test", "layer_note", "telemetry_note", "fail_direction_note",
    "budget_reason", "remedy_verified", "emitters", "version",
})
TRIGGER_SCHEMA = "fm-mandatory-triggers.v1"
EXTERNAL_TRIGGER_SKILLS = frozenset({
    "no-mistakes", "quota-axi", "guard-design", "eval-design", "hook-design", "hook-audit",
})
REQUIRED_DESIGN_GATE_TRIGGER_IDS = (
    "guard-design-gate", "eval-design-gate", "hook-design-gate", "guard-hook-audit-scout",
)
FALLBACK_DESIGN_TRIGGERS = {
    "guard": (
        r"\bguard-design\b|--guard-design\b|docs/guards/|\.github/(workflows|v3)/|scripts/ci/|"
        r"bin/fm-(?:pr-merge|pr-auto-review|guard-readiness|prepush-check|dod-registry|dod-lib|review-record|"
        r"review-runner|role-lib|write-confinement|slot-provision-lib|arm-pretool-check|arm-command-policy)|"
        r"bin/fm_guard_registry\.py|bin/fm-skill-triggers\.mjs|triggers\.(?:json|d/)|"
        r"\b(guard|guards|ratchet|ratchets|enforcement[- ]plane|enforcement[- ]gate|merge[- ]gate|"
        r"pre-?push(?:\s+check)?|allowlist|deny[- ]?list|blocklist|confinement|pre-code\s+seal)\b[^\n]{0,80}"
        r"\b(add|change|create|design|establish|fix|harden|modify|refactor|update|tighten|weaken|remove|"
        r"loosen|bypass|enforce|protect|gate|ship|implement|build|write)\b|"
        r"\b(add|change|create|design|establish|fix|harden|modify|refactor|update|tighten|weaken|remove|"
        r"loosen|enforce|implement|ship|build|write)\b[^\n]{0,80}"
        r"\b(guards?|ratchets?|enforcement[- ]gates?|merge[- ]gates?|pre-?push|allowlists?|deny[- ]?lists?|baseline)\b",
        "i",
    ),
    "eval": (
        r"\beval-design\b|--eval-design\b|check_evidence\.py|eval-plan\.json|eval-custody|"
        r"review-rubric\.md|cold-verifier-constitution\.md|"
        r"\b(eval[-_ ]?(suite|plan|scorer|rubric|benchmark|gate)|calibration\s+witness(?:es)?|"
        r"min_itt_pass_rate|held[-_ ]out\s+(corpus|cases|dataset))\b|"
        r"\b(benchmarks?|scorers?|rubrics?)\b[^\n]{0,80}\b(add|build|change|create|design|establish|fix|"
        r"harden|update|modify|refactor|calibrate|promot(?:e|ion)|gate|regression|ship|tune|write|implement)\b|"
        r"\b(add|build|change|create|design|establish|fix|harden|update|modify|refactor|calibrate|write|"
        r"implement|ship|tune|wire)\b[^\n]{0,80}\b(eval(?:uation)?s?\b|benchmarks?|scorers?|rubrics?|evals?/)",
        "i",
    ),
    "hook": (
        r"\bhook-design\b|--hook-design\b|\.pre-commit-(?:config|hooks)\.ya?ml|\.githooks/|"
        r"\.(?:claude|codex|cursor|gemini|grok|agents)/hooks(?:\.json|/)|"
        r"\.claude/(?:settings(?:\.local)?\.json|mods/[^\s]+/hooks/)|"
        r"\.(?:omp|pi)/extensions/|\.opencode/plugins/|bin/fm-agy-rewake\.sh|"
        r"\b(add|build|change|create|design|establish|fix|harden|implement|modify|refactor|register|"
        r"ship|update|wire|write)\b[^\n]{0,80}\b(hooks?|PreToolUse|PostToolUse|SessionStart|SessionEnd|"
        r"TurnEnd|UserPromptSubmit|rewake|autoarm|hold-release)\b|"
        r"\b(hooks?|PreToolUse|PostToolUse|SessionStart|SessionEnd|TurnEnd|UserPromptSubmit)\b[^\n]{0,80}"
        r"\b(add|build|change|create|design|establish|fix|harden|implement|modify|refactor|register|ship|update|wire|write)\b",
        "i",
    ),
}
TRIGGERS_ROW_MAP = {"guard-design-gate": "guard", "eval-design-gate": "eval", "hook-design-gate": "hook"}
GUARD_META_REL = "docs/guards/registry/_meta.json"
GUARD_DIR_REL = "docs/guards/registry"
GUARD_MONO_REL = "docs/guards/registry.json"
TRIGGER_DIR_REL = ".agents/skills/agent-skill-trigger-index/triggers.d"
TRIGGER_MONO_REL = ".agents/skills/agent-skill-trigger-index/triggers.json"
_ELOOP = getattr(errno, "ELOOP", -1)


class RegistryError(ValueError):
    """Fail-closed guard or trigger registry error carrying a typed reason code."""

    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def strict_json_loads(raw_text, source_label="JSON"):
    """Parse RFC 8259 JSON, rejecting duplicate object keys and NaN/Infinity constants."""

    def _no_dup(pairs):
        out = {}
        for k, v in pairs:
            if k in out:
                raise RegistryError("MALFORMED_JSON", f"{source_label} contains duplicate JSON key {k!r}")
            out[k] = v
        return out

    def _no_const(tok):
        raise RegistryError("MALFORMED_JSON", f"{source_label} contains non-RFC8259 constant {tok!r}")

    try:
        return json.loads(raw_text, object_pairs_hook=_no_dup, parse_constant=_no_const)
    except RegistryError:
        raise
    except (ValueError, TypeError) as exc:
        raise RegistryError("MALFORMED_JSON", f"{source_label} invalid JSON: {exc}") from exc


def _clean_git_env():
    strip = {
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_GRAFT_FILE",
    }
    env = {k: v for k, v in os.environ.items() if k not in strip and not k.startswith(("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"))}
    env.update({
        "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "diff.renames",
        "GIT_CONFIG_VALUE_0": "false", "GIT_TERMINAL_PROMPT": "0",
    })
    return env


def _git_run_bytes(repo_dir, *args):
    try:
        return subprocess.run(
            ["git", "-C", str(repo_dir), *args],
            stdin=subprocess.DEVNULL, capture_output=True, check=False, env=_clean_git_env(),
        )
    except OSError as exc:
        raise RegistryError("GIT_ERROR", f"failed to run git {' '.join(args)}: {exc}") from exc


def _read_fd_text(fd, label):
    chunks = []
    while True:
        chunk = os.read(fd, 65536)
        if not chunk:
            break
        chunks.append(chunk)
    try:
        return b"".join(chunks).decode("utf-8")
    except UnicodeError as exc:
        raise RegistryError("UNREADABLE", f"{label} is not valid UTF-8: {exc}") from exc


def _open_nofollow(base_dir, rel_parts, *, final_is_dir):
    nofollow, nonblock = getattr(os, "O_NOFOLLOW", 0), getattr(os, "O_NONBLOCK", 0)
    try:
        cur_fd = os.open(os.fspath(base_dir), os.O_RDONLY | os.O_DIRECTORY)
    except FileNotFoundError as exc:
        raise RegistryError("ABSENT", f"root directory missing: {base_dir}") from exc
    except OSError as exc:
        raise RegistryError("UNREADABLE", f"root directory unreadable {base_dir}: {exc}") from exc

    for idx, comp in enumerate(rel_parts):
        want_dir = (idx < len(rel_parts) - 1) or final_is_dir
        flags = os.O_RDONLY | nofollow | (os.O_DIRECTORY if want_dir else nonblock)
        try:
            nxt_fd = os.open(comp, flags, dir_fd=cur_fd)
        except FileNotFoundError as exc:
            os.close(cur_fd)
            raise RegistryError("ABSENT", f"{'/'.join(rel_parts)} absent under {base_dir}") from exc
        except OSError as exc:
            os.close(cur_fd)
            is_link = exc.errno == _ELOOP or os.path.islink(os.path.join(os.fspath(base_dir), *rel_parts[: idx + 1]))
            raise RegistryError("SYMLINK" if is_link else "UNREADABLE",
                                f"blocked symlink or unreadable {'/'.join(rel_parts[: idx + 1])}: {exc}") from exc
        os.close(cur_fd)
        cur_fd = nxt_fd

    try:
        st = os.fstat(cur_fd)
        if final_is_dir and not stat.S_ISDIR(st.st_mode):
            raise RegistryError("INVALID_LAYOUT", f"{'/'.join(rel_parts)} is not a directory")
        if not final_is_dir and not stat.S_ISREG(st.st_mode):
            raise RegistryError("INVALID_LAYOUT", f"{'/'.join(rel_parts)} is not a regular file")
    except Exception:
        os.close(cur_fd)
        raise
    return cur_fd


def _read_dir_texts(dir_fd, dir_label):
    nofollow, nonblock = getattr(os, "O_NOFOLLOW", 0), getattr(os, "O_NONBLOCK", 0)
    try:
        names = sorted(os.listdir(dir_fd))
    except OSError as exc:
        raise RegistryError("UNREADABLE", f"cannot list {dir_label}: {exc}") from exc
    texts = {}
    for name in names:
        if any(ord(c) < 32 or ord(c) == 127 for c in name):
            raise RegistryError("INVALID_ID", f"{dir_label}/{name!r} contains control characters")
        try:
            efd = os.open(name, os.O_RDONLY | nofollow | nonblock, dir_fd=dir_fd)
        except OSError as exc:
            raise RegistryError("SYMLINK" if exc.errno == _ELOOP else "UNREADABLE",
                                f"blocked symlink or unreadable {dir_label}/{name}: {exc}") from exc
        try:
            est = os.fstat(efd)
            if stat.S_ISDIR(est.st_mode):
                raise RegistryError("INVALID_LAYOUT", f"nested directory not allowed in {dir_label}: {name}")
            if not stat.S_ISREG(est.st_mode):
                raise RegistryError("INVALID_LAYOUT", f"non-regular file not allowed in {dir_label}: {name}")
            texts[name] = _read_fd_text(efd, f"{dir_label}/{name}")
        finally:
            os.close(efd)
    return texts


def _load_fs_payload(root_dir, explicit_path, mono_rel, dir_rel, label, *, allow_absent=False):
    """Resolve and read sharded directory or monolith text safely via O_NOFOLLOW; return (mode, payload, label)."""
    root = Path(root_dir)
    if explicit_path is not None:
        raw = Path(explicit_path)
        root_abs, targ_abs = os.path.abspath(str(root)), os.path.abspath(str(raw))
        mono_name, dir_name = os.path.basename(mono_rel), os.path.basename(dir_rel)
        if raw.name == mono_name and os.path.lexists(str(raw.parent / dir_name)):
            raise RegistryError("SPLIT_BRAIN", f"split-brain {label}: both {raw} and {raw.parent / dir_name} exist")
        if raw.name == dir_name and os.path.lexists(str(raw.parent / mono_name)):
            raise RegistryError("SPLIT_BRAIN", f"split-brain {label}: both {raw.parent / mono_name} and {raw} exist")
        if targ_abs in (os.path.join(root_abs, mono_rel), os.path.join(root_abs, dir_rel)):
            _check_fs_split_brain(root, mono_rel, dir_rel, label)
        if os.path.islink(str(raw.parent)) and str(raw.parent) not in ("/tmp", "/var"):
            raise RegistryError("SYMLINK", f"{label} parent must not be a symlink: {raw.parent}")
        if not os.path.lexists(str(raw)):
            raise RegistryError("ABSENT", f"{label} absent: {raw}")
        if raw.is_symlink():
            raise RegistryError("SYMLINK", f"{label} must not be a symlink: {raw}")
        is_dir = os.path.isdir(str(raw))
        if targ_abs == root_abs or targ_abs.startswith(root_abs + os.sep):
            fd = _open_nofollow(root_abs, os.path.relpath(targ_abs, root_abs).split(os.sep), final_is_dir=is_dir)
        else:
            nofollow, nonblock = getattr(os, "O_NOFOLLOW", 0), getattr(os, "O_NONBLOCK", 0)
            try:
                fd = os.open(str(raw), os.O_RDONLY | nofollow | (os.O_DIRECTORY if is_dir else nonblock))
                st = os.fstat(fd)
                if (is_dir and not stat.S_ISDIR(st.st_mode)) or (not is_dir and not stat.S_ISREG(st.st_mode)):
                    os.close(fd)
                    raise RegistryError("INVALID_LAYOUT", f"{raw} has unexpected file type")
            except RegistryError:
                raise
            except OSError as exc:
                raise RegistryError("SYMLINK" if exc.errno == _ELOOP else "UNREADABLE", f"cannot open {raw}: {exc}") from exc
        try:
            return ("sharded", _read_dir_texts(fd, str(raw)), str(raw)) if is_dir else ("monolith", _read_fd_text(fd, str(raw)), str(raw))
        finally:
            os.close(fd)

    has_mono, has_dir = _check_fs_split_brain(root, mono_rel, dir_rel, label)
    if not has_mono and not has_dir:
        if allow_absent:
            return "absent", None, mono_rel
        raise RegistryError("ABSENT", f"{label} not found under {root}")
    rel = dir_rel if has_dir else mono_rel
    fd = _open_nofollow(root, rel.split("/"), final_is_dir=has_dir)
    try:
        return ("sharded", _read_dir_texts(fd, rel), rel) if has_dir else ("monolith", _read_fd_text(fd, rel), rel)
    finally:
        os.close(fd)


def _check_fs_split_brain(root, mono_rel, dir_rel, label):
    mp, dp = root / mono_rel, root / dir_rel
    has_mono, has_dir = os.path.lexists(str(mp)), os.path.lexists(str(dp))
    if has_mono and mp.is_symlink():
        raise RegistryError("SYMLINK", f"{mono_rel} must not be a symlink")
    if has_dir and dp.is_symlink():
        raise RegistryError("SYMLINK", f"{dir_rel} must not be a symlink")
    if has_mono and has_dir:
        raise RegistryError("SPLIT_BRAIN", f"split-brain {label}: both {mono_rel} and {dir_rel} exist")
    return has_mono, has_dir


def _validate_guard_meta(meta, *, is_sharded, source_label):
    if not isinstance(meta, dict):
        raise RegistryError("INVALID_SCHEMA", f"{source_label} must be a JSON object")
    if is_sharded:
        for fk in META_FORBIDDEN_SHARD_KEYS:
            if fk in meta:
                raise RegistryError("INVALID_SCHEMA", f"{source_label} forbids sharded-mode key {fk!r}")
        for rk in META_REQUIRED_KEYS:
            if rk not in meta:
                raise RegistryError("INVALID_SCHEMA", f"{source_label} missing required key {rk!r}")
    if ("schema_version" in meta or is_sharded) and (type(meta.get("schema_version")) is not int or meta.get("schema_version") != 1):
        raise RegistryError("INVALID_SCHEMA", f"{source_label} unsupported schema_version {meta.get('schema_version')!r}")
    for sk in ("system", "spec"):
        if sk in meta and (not isinstance(meta[sk], str) or not meta[sk].strip()):
            raise RegistryError("INVALID_SCHEMA", f"{source_label} invalid {sk} field")
    if "audited" in meta and (type(meta["audited"]) is not int or meta["audited"] < 0):
        raise RegistryError("INVALID_SCHEMA", f"{source_label} invalid audited count {meta['audited']!r}")
    for lk in ("excluded", "beyond_audit_retired"):
        if lk in meta and not isinstance(meta[lk], list):
            raise RegistryError("INVALID_SCHEMA", f"{source_label} {lk!r} must be a list")
    for str_list_k in ("beyond_audit_active", "unregistered_ids"):
        if str_list_k in meta:
            vals = meta[str_list_k]
            if not isinstance(vals, list) or any(not isinstance(x, str) or (str_list_k == "beyond_audit_active" and not x.strip()) for x in vals):
                raise RegistryError("INVALID_SCHEMA", f"{source_label} {str_list_k} must be a list of strings")


def _materialize_guard_sharded(raw_files, source_label):
    if not raw_files:
        raise RegistryError("EMPTY_DIR", f"{source_label} is empty")
    if "_meta.json" not in raw_files:
        raise RegistryError("MISSING_META", f"{source_label} missing _meta.json")
    meta = strict_json_loads(raw_files["_meta.json"], f"{source_label}/_meta.json")
    _validate_guard_meta(meta, is_sharded=True, source_label=f"{source_label}/_meta.json")
    shard_names = [fn for fn in sorted(raw_files) if fn != "_meta.json"]
    if not shard_names:
        raise RegistryError("EMPTY_DIR", f"{source_label} contains zero guard shards")

    guards, seen_ids, seen_lower = [], set(), set()
    for fn in shard_names:
        if fn.startswith((".", "_")):
            raise RegistryError("INVALID_ID", f"{source_label}/{fn} has forbidden leading '.' or '_'")
        if not fn.endswith(".json"):
            raise RegistryError("INVALID_LAYOUT", f"stray non-.json file in {source_label}: {fn}")
        stem = fn[:-5]
        if not GUARD_STEM_RE.fullmatch(stem):
            raise RegistryError("INVALID_ID", f"{source_label}/{fn} invalid guard filename stem {stem!r}")
        entry = strict_json_loads(raw_files[fn], f"{source_label}/{fn}")
        if not isinstance(entry, dict):
            raise RegistryError("INVALID_ENTRY", f"{source_label}/{fn} must contain a JSON object")
        gid = entry.get("id")
        if not isinstance(gid, str) or not GUARD_STEM_RE.fullmatch(gid):
            raise RegistryError("INVALID_ID", f"{source_label}/{fn} invalid id {gid!r}")
        if gid != stem:
            raise RegistryError("STEM_MISMATCH", f"{source_label}/{fn} stem {stem!r} does not match entry id {gid!r}")
        if gid in seen_ids or gid.lower() in seen_lower:
            raise RegistryError("DUPLICATE_ID", f"{source_label} duplicate or case-colliding guard id {gid!r}")
        if "beyond_audit" in entry and type(entry["beyond_audit"]) is not bool:
            raise RegistryError("INVALID_ENTRY", f"{source_label}/{fn} beyond_audit must be a boolean")
        seen_ids.add(gid)
        seen_lower.add(gid.lower())
        guards.append(entry)

    guards.sort(key=lambda g: g["id"])
    out = dict(meta)
    out["guards"] = guards
    out["beyond_audit_active"] = sorted(g["id"] for g in guards if g.get("beyond_audit") is True)
    out["_storage_mode"] = "sharded"
    return out


def _validate_guard_monolith(raw_text, source_label, *, allow_duplicates=False):
    doc = strict_json_loads(raw_text, source_label)
    _validate_guard_meta(doc, is_sharded=False, source_label=source_label)
    raw_guards = doc.get("guards")
    if not isinstance(raw_guards, list):
        raise RegistryError("INVALID_SCHEMA", f"{source_label} missing guards list")
    seen_ids, seen_lower = set(), set()
    for idx, entry in enumerate(raw_guards):
        if not isinstance(entry, dict):
            raise RegistryError("INVALID_ENTRY", f"{source_label} guards[{idx}] is not an object")
        gid = entry.get("id")
        if not isinstance(gid, str) or not gid.strip():
            raise RegistryError("INVALID_ID", f"{source_label} guards[{idx}] missing or invalid id")
        if not allow_duplicates and (gid in seen_ids or gid.lower() in seen_lower):
            raise RegistryError("DUPLICATE_ID", f"{source_label} contains duplicate guard id {gid!r}")
        if "beyond_audit" in entry and type(entry["beyond_audit"]) is not bool:
            raise RegistryError("INVALID_ENTRY", f"{source_label} guards[{idx}] beyond_audit must be a boolean")
        seen_ids.add(gid)
        seen_lower.add(gid.lower())
    out = dict(doc)
    out.setdefault("beyond_audit_active", [])
    out["_storage_mode"] = "monolith"
    return out


def load_guard_registry(root_dir, registry_path=None, *, allow_monolith_duplicates=False, allow_absent=False):
    """Load canonical guard registry dict from sharded directory or backwards-compatible monolith."""
    mode, payload, src_label = _load_fs_payload(
        root_dir, registry_path, GUARD_MONO_REL, GUARD_DIR_REL, "guard registry", allow_absent=allow_absent,
    )
    if mode == "absent":
        return None
    if mode == "sharded":
        return _materialize_guard_sharded(payload, src_label)
    return _validate_guard_monolith(payload, src_label, allow_duplicates=allow_monolith_duplicates)


def _git_batch_read_entries(repo_dir, ref, pathspecs):
    """Run one git ls-tree + one git cat-file --batch for all blobs in pathspecs."""
    ls = _git_run_bytes(repo_dir, "ls-tree", "-r", "-t", "-z", ref, "--", *pathspecs)
    if ls.returncode != 0:
        err = ls.stderr.decode("utf-8", errors="replace").strip()
        raise RegistryError("GIT_ERROR", f"git ls-tree failed on {ref}: {err or f'exit {ls.returncode}'}")
    raw_items = [tok for tok in ls.stdout.split(b"\x00") if tok]
    if not raw_items:
        return []

    parsed, blob_oids, seen_oids = [], [], set()
    for item in raw_items:
        if b"\t" not in item:
            raise RegistryError("GIT_ERROR", f"malformed ls-tree record on {ref}")
        meta_b, _, path_b = item.partition(b"\t")
        parts = meta_b.decode("ascii", errors="replace").split(" ")
        if len(parts) != 3:
            raise RegistryError("GIT_ERROR", f"malformed ls-tree header on {ref}")
        mode, otype, oid = parts
        rel_path = path_b.decode("utf-8", errors="surrogateescape")
        parsed.append((mode, otype, oid, rel_path))
        if mode != "120000" and otype == "blob" and oid not in seen_oids:
            seen_oids.add(oid)
            blob_oids.append(oid)

    blobs = _git_batch_fetch_oids(repo_dir, ref, blob_oids) if blob_oids else {}
    return [(m, t, o, p, blobs.get(o)) for m, t, o, p in parsed]


def _git_batch_fetch_oids(repo_dir, ref, oids):
    req = ("\n".join(oids) + "\n").encode("ascii")
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo_dir), "cat-file", "--batch"],
            input=req, capture_output=True, check=False, env=_clean_git_env(),
        )
    except OSError as exc:
        raise RegistryError("GIT_ERROR", f"git cat-file --batch failed on {ref}: {exc}") from exc
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise RegistryError("GIT_ERROR", f"git cat-file --batch failed on {ref}: {err or f'exit {proc.returncode}'}")

    out, buf, pos = {}, proc.stdout, 0
    for want_oid in oids:
        nl = buf.find(b"\n", pos)
        if nl == -1:
            raise RegistryError("GIT_ERROR", f"truncated cat-file --batch output on {ref} for {want_oid}")
        parts = buf[pos:nl].decode("utf-8", errors="replace").split(" ")
        pos = nl + 1
        if len(parts) == 2 and parts[1] == "missing":
            raise RegistryError("UNREADABLE", f"missing blob {want_oid} at {ref}")
        if len(parts) != 3 or parts[1] != "blob":
            raise RegistryError("GIT_ERROR", f"unexpected cat-file header at {ref}: {' '.join(parts)!r}")
        size = int(parts[2])
        if pos + size > len(buf):
            raise RegistryError("GIT_ERROR", f"truncated blob body {want_oid} at {ref}")
        out[parts[0]] = buf[pos : pos + size]
        pos += size + (1 if buf[pos + size : pos + size + 1] == b"\n" else 0)
    return out


def _collect_git_tree_texts(entries, mono_rel, dir_rel, label):
    mono_entries = [e for e in entries if e[3] == mono_rel]
    dir_entries = [e for e in entries if e[3] == dir_rel or e[3].startswith(dir_rel + "/")]
    for mode, otype, _, rel_p, _ in entries:
        if mode == "120000":
            raise RegistryError("SYMLINK", f"{rel_p} is a symlink (mode 120000)")
        if mode == "160000":
            raise RegistryError("INVALID_LAYOUT", f"{rel_p} is a gitlink (mode 160000)")
        if rel_p != dir_rel and rel_p.startswith(dir_rel + "/") and otype == "tree":
            raise RegistryError("INVALID_LAYOUT", f"nested subtree not allowed in {dir_rel}: {rel_p}")
        if rel_p == mono_rel and otype != "blob":
            raise RegistryError("INVALID_LAYOUT", f"{mono_rel} is not a blob (type={otype})")

    if mono_entries and dir_entries:
        raise RegistryError("SPLIT_BRAIN", f"split-brain {label}: both {mono_rel} and {dir_rel} exist in Git tree")
    if not mono_entries and not dir_entries:
        return "absent", None
    if dir_entries:
        texts = {}
        for _, otype, _, rel_p, blob in dir_entries:
            if rel_p == dir_rel:
                if otype != "tree":
                    raise RegistryError("INVALID_LAYOUT", f"{dir_rel} is not a tree (type={otype})")
                continue
            fname = rel_p[len(dir_rel) + 1 :]
            if "/" in fname or otype != "blob":
                raise RegistryError("INVALID_LAYOUT", f"nested or non-blob entry in {dir_rel}: {rel_p}")
            if any(ord(c) < 32 or ord(c) == 127 for c in fname):
                raise RegistryError("INVALID_ID", f"{rel_p!r} contains control characters")
            try:
                texts[fname] = blob.decode("utf-8")
            except UnicodeError as exc:
                raise RegistryError("UNREADABLE", f"{rel_p} invalid UTF-8: {exc}") from exc
        return "sharded", texts
    try:
        return "monolith", mono_entries[0][4].decode("utf-8")
    except UnicodeError as exc:
        raise RegistryError("UNREADABLE", f"{mono_rel} invalid UTF-8: {exc}") from exc


def load_guard_registry_git(repo_dir, ref, *, allow_missing=False, allow_monolith_duplicates=False):
    """Load canonical guard registry at Git ref using batched tree inspection."""
    entries = _git_batch_read_entries(repo_dir, ref, (GUARD_MONO_REL, GUARD_DIR_REL))
    kind, payload = _collect_git_tree_texts(entries, GUARD_MONO_REL, GUARD_DIR_REL, "guard registry")
    if kind == "absent":
        if allow_missing:
            return None
        raise RegistryError("ABSENT", f"guard registry absent at {ref}")
    if kind == "sharded":
        return _materialize_guard_sharded(payload, f"{ref}:{GUARD_DIR_REL}")
    try:
        return _validate_guard_monolith(payload, f"{ref}:{GUARD_MONO_REL}", allow_duplicates=allow_monolith_duplicates)
    except RegistryError as exc:
        raise RegistryError(exc.code, f"{ref}:{GUARD_MONO_REL} could not be parsed as strict JSON: {exc}") from exc


def _canonicalize_guard_entry(entry, baa_set):
    norm = dict(entry)
    gid = norm.get("id")
    norm["beyond_audit"] = bool(norm.get("beyond_audit") is True or (isinstance(gid, str) and gid in baa_set))
    return norm


def _canonical_meta_snapshot(reg_doc):
    if reg_doc is None:
        return None
    meta = {k: reg_doc[k] for k in META_STATIC_KEYS if k in reg_doc}
    gids = {g["id"] for g in reg_doc.get("guards", []) if isinstance(g, dict) and isinstance(g.get("id"), str)}
    dangling = sorted(x for x in reg_doc.get("beyond_audit_active", []) if x not in gids)
    if dangling:
        meta["_dangling_beyond_audit_active"] = dangling
    return meta


def _is_strict_guard_entry(entry):
    if not isinstance(entry, dict):
        return False
    return (isinstance(entry.get("harm"), str) and entry["harm"].strip().lower() == "irreversible") or (
        isinstance(entry.get("tier"), str) and entry["tier"].strip().upper() == "A"
    )


def _guard_contract_json(entry):
    if isinstance(entry, dict):
        entry = {k: v for k, v in entry.items() if k not in ROUTINE_REGISTRY_FIELDS}
    return json.dumps(entry, sort_keys=True)


def _norm_rel(raw_path):
    p = raw_path.replace("\\", "/")
    while p.startswith("./"):
        p = p[2:]
    return p.lstrip("/").lower()


def registry_has_strict_diff(repo_dir, merge_base, head, changed_paths=None):
    """Return (strict_found, error) comparing guard registries across merge_base..head cleanly."""
    if changed_paths is not None:
        relevant = [_norm_rel(p) for p in changed_paths if _norm_rel(p) == GUARD_MONO_REL or _norm_rel(p) == GUARD_DIR_REL or _norm_rel(p).startswith(GUARD_DIR_REL + "/")]
        if not relevant:
            return False, None
    else:
        diff = _git_run_bytes(repo_dir, "diff", "--name-only", "-z", "--no-renames", merge_base, head, "--", GUARD_MONO_REL, GUARD_DIR_REL)
        if diff.returncode != 0:
            return True, "cannot inspect guard registry diff"
        if not diff.stdout:
            return False, None
        relevant = [_norm_rel(p.decode("utf-8", errors="surrogateescape")) for p in diff.stdout.split(b"\x00") if p]

    try:
        base_reg = load_guard_registry_git(repo_dir, merge_base, allow_missing=True)
    except RegistryError as exc:
        if f"{merge_base}:{GUARD_MONO_REL}" in str(exc) or exc.code in ("MALFORMED_JSON", "INVALID_SCHEMA", "DUPLICATE_ID", "INVALID_ENTRY", "INVALID_ID"):
            return True, f"base docs/guards/registry.json at merge-base could not be parsed as strict JSON ({exc})"
        return True, f"base guard registry at merge-base unreadable: {exc}"
    try:
        head_reg = load_guard_registry_git(repo_dir, head, allow_missing=True)
    except RegistryError as exc:
        return True, f"modified guard registry at head invalid or unreadable: {exc}"

    base_baa = set((base_reg or {}).get("beyond_audit_active", []))
    head_baa = set((head_reg or {}).get("beyond_audit_active", []))
    base_guards = {g["id"]: _canonicalize_guard_entry(g, base_baa) for g in (base_reg or {}).get("guards", [])}
    head_guards = {g["id"]: _canonicalize_guard_entry(g, head_baa) for g in (head_reg or {}).get("guards", [])}
    if head_reg is None:
        return any(_is_strict_guard_entry(g) for g in base_guards.values()), None
    if base_reg is not None and base_reg.get("_storage_mode") == "sharded" and head_reg.get("_storage_mode") == "sharded":
        if GUARD_META_REL in relevant:
            return True, None
    elif base_reg is not None and _canonical_meta_snapshot(base_reg) != _canonical_meta_snapshot(head_reg):
        return True, None

    strict_found = any(gid not in head_guards and _is_strict_guard_entry(b) for gid, b in base_guards.items())
    for gid, entry in head_guards.items():
        base_entry = base_guards.get(gid)
        if json.dumps(base_entry, sort_keys=True) == json.dumps(entry, sort_keys=True):
            continue
        harm_raw, tier_raw = entry.get("harm"), entry.get("tier")
        if not isinstance(harm_raw, str) or harm_raw.strip().lower() not in {"irreversible", "reversible"}:
            return True, f"modified guard {gid!r} has missing or invalid harm classification {harm_raw!r}"
        if not isinstance(tier_raw, str) or tier_raw.strip().upper() not in {"A", "B", "C"}:
            return True, f"modified guard {gid!r} has missing or invalid tier classification {tier_raw!r}"
        if _guard_contract_json(base_entry) != _guard_contract_json(entry) and (_is_strict_guard_entry(entry) or _is_strict_guard_entry(base_entry)):
            strict_found = True
    return strict_found, None


def dynamic_registry_paths_at_ref(repo_dir, ref, normalize_fn):
    """Extract normalized dynamic Row-1 owner and site/emitter paths at ref."""
    try:
        reg = load_guard_registry_git(repo_dir, ref, allow_missing=True, allow_monolith_duplicates=True)
    except RegistryError as exc:
        return None, str(exc)
    if reg is None:
        return set(), None
    paths = set()
    for entry in reg.get("guards", []):
        dec = entry.get("decision")
        if not (_is_strict_guard_entry(entry) or (isinstance(dec, str) and dec.strip().lower() in ("deny", "refuse", "block"))):
            continue
        owner = entry.get("owner")
        if isinstance(owner, str):
            for part in owner.split(","):
                tok = normalize_fn(part.strip())
                if tok:
                    paths.add(tok)
        for key in ("sites", "emitters"):
            for item in (entry.get(key) if isinstance(entry.get(key), list) else ()):
                fp = item.get("file") if isinstance(item, dict) else (item if isinstance(item, str) else None)
                if isinstance(fp, str) and fp.strip():
                    paths.add(normalize_fn(fp.strip()))
    return paths, None


def compare_touched_guards(root_dir, base_ref, registry_path=None, *, allow_monolith_duplicates=True):
    """Compare canonicalized guard multisets between base_ref and current registry."""
    base_reg = load_guard_registry_git(root_dir, base_ref, allow_missing=False, allow_monolith_duplicates=allow_monolith_duplicates)
    now_reg = load_guard_registry(root_dir, registry_path=registry_path, allow_monolith_duplicates=allow_monolith_duplicates)

    def _multiset(reg_doc):
        baa = set(reg_doc.get("beyond_audit_active", []))
        grouped = {}
        for g in reg_doc.get("guards", []):
            norm = _canonicalize_guard_entry(g, baa)
            grouped.setdefault(norm["id"], []).append(json.dumps(norm, sort_keys=True))
        for rows in grouped.values():
            rows.sort()
        return grouped

    was, now = _multiset(base_reg), _multiset(now_reg)
    return sorted(gid for gid, rows in now.items() if was.get(gid) != rows)


def _py_re_flags(raw_flags):
    if not isinstance(raw_flags, str) or any(ch not in ALLOWED_JS_REGEX_FLAGS for ch in raw_flags) or len(set(raw_flags)) != len(raw_flags):
        raise RegistryError("INVALID_FLAGS", f"unsupported trigger regex flags {raw_flags!r}")
    return (re.I if "i" in raw_flags else 0) | (re.M if "m" in raw_flags else 0) | (re.S if "s" in raw_flags else 0)


def _validate_trigger_entry(entry, source_label, *, stem=None, catalog_skills_dir=None, seen_ids=None, seen_lower=None):
    if not isinstance(entry, dict):
        raise RegistryError("INVALID_ENTRY", f"{source_label} trigger entry must be an object")
    if stem is not None and entry.get("schema") != TRIGGER_SCHEMA:
        raise RegistryError("INVALID_SCHEMA", f"{source_label} schema must be {TRIGGER_SCHEMA!r}")
    gid, pat, flags, skills = entry.get("id"), entry.get("pattern"), entry.get("flags", ""), entry.get("skills")
    if not isinstance(gid, str) or not gid.strip() or gid != gid.strip() or not TRIGGER_STEM_RE.fullmatch(gid):
        raise RegistryError("INVALID_ID", f"{source_label} invalid trigger id {gid!r}")
    if stem is not None and gid != stem:
        raise RegistryError("STEM_MISMATCH", f"{source_label} stem {stem!r} mismatches trigger id {gid!r}")
    if not isinstance(pat, str) or not pat.strip():
        raise RegistryError("INVALID_PATTERN", f"{source_label} trigger {gid!r} missing non-empty pattern")
    try:
        re.compile(pat, _py_re_flags(flags))
    except re.error as exc:
        raise RegistryError("INVALID_PATTERN", f"{source_label} trigger {gid!r} invalid regex: {exc}") from exc
    if not isinstance(skills, list) or not skills or any(not isinstance(s, str) or not s.strip() or s != s.strip() for s in skills):
        raise RegistryError("INVALID_SKILLS", f"{source_label} trigger {gid!r} invalid skills array")
    if catalog_skills_dir is not None:
        for sk in skills:
            if sk not in EXTERNAL_TRIGGER_SKILLS and not (catalog_skills_dir / sk / "SKILL.md").is_file():
                raise RegistryError("UNKNOWN_SKILL", f"{source_label} trigger {gid!r} names missing skill {sk!r}")
    if seen_ids is not None:
        if gid in seen_ids or gid.lower() in seen_lower:
            raise RegistryError("DUPLICATE_ID", f"{source_label} duplicate or case-colliding trigger id {gid!r}")
        seen_ids.add(gid)
        seen_lower.add(gid.lower())
    return {"id": gid, "pattern": pat, "flags": flags, "skills": list(skills)}


def _materialize_triggers(mode, payload, source_label, *, catalog_skills_dir=None):
    seen_ids, seen_lower, triggers = set(), set(), []
    if mode == "sharded":
        if not payload:
            raise RegistryError("EMPTY_DIR", f"{source_label} is empty")
        for fn in sorted(payload):
            if fn.startswith(".") or not fn.endswith(".json"):
                raise RegistryError("INVALID_LAYOUT", f"invalid non-.json or hidden file in {source_label}: {fn}")
            stem = fn[:-5]
            if not TRIGGER_STEM_RE.fullmatch(stem):
                raise RegistryError("INVALID_ID", f"{source_label}/{fn} invalid trigger stem {stem!r}")
            obj = strict_json_loads(payload[fn], f"{source_label}/{fn}")
            triggers.append(_validate_trigger_entry(obj, f"{source_label}/{fn}", stem=stem, catalog_skills_dir=catalog_skills_dir, seen_ids=seen_ids, seen_lower=seen_lower))
        triggers.sort(key=lambda t: t["id"])
    else:
        doc = strict_json_loads(payload, source_label)
        if not isinstance(doc, dict) or doc.get("schema") != TRIGGER_SCHEMA or not isinstance(doc.get("triggers"), list) or not doc["triggers"]:
            raise RegistryError("INVALID_SCHEMA", f"{source_label} must declare schema {TRIGGER_SCHEMA!r} with non-empty triggers list")
        for entry in doc["triggers"]:
            triggers.append(_validate_trigger_entry(entry, source_label, catalog_skills_dir=catalog_skills_dir, seen_ids=seen_ids, seen_lower=seen_lower))
    missing = [tid for tid in REQUIRED_DESIGN_GATE_TRIGGER_IDS if tid not in seen_ids]
    if missing:
        raise RegistryError("MISSING_GATE_TRIGGERS", f"{source_label} missing required design-gate trigger(s): {', '.join(missing)}")
    return {"schema": TRIGGER_SCHEMA, "mode": mode, "triggers": triggers}


def load_triggers_fs(fm_root):
    """Load sharded triggers.d/ or legacy triggers.json from fm_root; return None if absent, raise on fault."""
    mode, payload, src_label = _load_fs_payload(
        fm_root, None, TRIGGER_MONO_REL, TRIGGER_DIR_REL, "trigger manifest", allow_absent=True,
    )
    if mode == "absent":
        return None
    skills_dir = Path(fm_root) / ".agents" / "skills"
    catalog = skills_dir if (skills_dir / "check-result-handling" / "SKILL.md").is_file() else None
    return _materialize_triggers(mode, payload, src_label, catalog_skills_dir=catalog)


def load_triggers_git(repo_dir, ref):
    """Load trigger manifest at Git ref using batched tree inspection; return None if absent, raise on fault."""
    entries = _git_batch_read_entries(repo_dir, ref, (TRIGGER_MONO_REL, TRIGGER_DIR_REL))
    kind, payload = _collect_git_tree_texts(entries, TRIGGER_MONO_REL, TRIGGER_DIR_REL, "trigger manifest")
    if kind == "absent":
        return None
    return _materialize_triggers(kind, payload, f"{ref}:{TRIGGER_DIR_REL if kind == 'sharded' else TRIGGER_MONO_REL}")


def load_design_gate_triggers(fm_root):
    """Compile Row 1-3 trigger regexes from sharded/monolith manifest, using fallback ONLY when absent."""
    try:
        manifest = load_triggers_fs(fm_root)
    except RegistryError as exc:
        return None, str(exc)
    if manifest is None:
        return {row: re.compile(pat, re.I if "i" in flags else 0) for row, (pat, flags) in FALLBACK_DESIGN_TRIGGERS.items()}, None
    return {TRIGGERS_ROW_MAP[e["id"]]: re.compile(e["pattern"], _py_re_flags(e["flags"])) for e in manifest["triggers"] if e["id"] in TRIGGERS_ROW_MAP}, None


def main(argv=None):
    p = argparse.ArgumentParser(description="Guard and trigger registry sharded/monolith loader.")
    sub = p.add_subparsers(dest="cmd", required=True)
    pd = sub.add_parser("dump", help="Materialize canonical guard registry JSON")
    pd.add_argument("--root", default=".")
    pd.add_argument("--registry", default=None)
    pd.add_argument("--allow-monolith-duplicates", action="store_true")
    pd.add_argument("--allow-absent", action="store_true")
    pd.add_argument("--pretty", action="store_true")
    pc = sub.add_parser("compare-touched", help="Print guard IDs changed between --base ref and current registry")
    pc.add_argument("--root", required=True)
    pc.add_argument("--base", required=True)
    pc.add_argument("--registry", default=None)
    pc.add_argument("--allow-monolith-duplicates", action="store_true")
    pt = sub.add_parser("validate-triggers", help="Validate triggers.d/ or triggers.json")
    pt.add_argument("--root", default=".")
    pt.add_argument("--require-present", action="store_true")
    pt.add_argument("--json", action="store_true")
    args = p.parse_args(argv)
    try:
        if args.cmd == "dump":
            reg = load_guard_registry(args.root, registry_path=args.registry, allow_monolith_duplicates=args.allow_monolith_duplicates, allow_absent=args.allow_absent)
            if reg is None:
                print('{"absent":true,"guards":[],"beyond_audit_active":[],"excluded":[],"beyond_audit_retired":[]}')
                return 0
            clean = {k: v for k, v in reg.items() if k != "_storage_mode"}
            print(json.dumps(clean, indent=2 if args.pretty else None, sort_keys=args.pretty))
            return 0
        if args.cmd == "compare-touched":
            for gid in compare_touched_guards(args.root, args.base, registry_path=args.registry, allow_monolith_duplicates=args.allow_monolith_duplicates):
                print(gid)
            return 0
        res = load_triggers_fs(args.root)
        if res is None:
            if args.require_present:
                raise RegistryError("ABSENT", "trigger manifest absent")
            print(json.dumps({"ok": True, "absent": True, "triggers": []}) if args.json else "absent")
            return 0
        print(json.dumps({"ok": True, "mode": res["mode"], "count": len(res["triggers"]), "triggers": res["triggers"]}) if args.json else f"{res['mode']} {len(res['triggers'])}")
        return 0
    except RegistryError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
