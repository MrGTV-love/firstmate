#!/usr/bin/env python3
"""Immutable .meta round counters, delta-closure finding extraction, and 2-round cap / tie-break policy."""

from __future__ import annotations

import contextlib
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import stat
import sys

BIN = Path(__file__).resolve().parent
PROTECTED_CLASSES = ("destructive", "irreversible", "security-sensitive")
VALID_TIEBREAK_OUTCOMES = ("PASS", "PASS WITH NOTES")

_REDESIGN_MOD = []
_POLICY_MOD = []


def _load_redesign():
    if not _REDESIGN_MOD:
        spec = importlib.util.spec_from_file_location("fm_premise_redesign", BIN / "fm-premise-redesign-check.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _REDESIGN_MOD.append(mod)
    return _REDESIGN_MOD[0]


def _load_policy():
    if not _POLICY_MOD:
        spec = importlib.util.spec_from_file_location("fm_review_policy", BIN / "fm_review_policy.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _POLICY_MOD.append(mod)
    return _POLICY_MOD[0]


def hard_round_limit() -> int:
    """Single owner of the 2-round gate cap via fm-premise-redesign-check's ratified threshold."""
    return int(_load_redesign().FAIL_STREAK_REDESIGN_THRESHOLD)


def derive_family(model_id: str) -> str:
    if not model_id or not str(model_id).strip():
        return "unknown"
    try:
        return _load_policy().derive_model_family(str(model_id).strip(), "model")
    except Exception:
        return "unknown"


@contextlib.contextmanager
def meta_flock(state_dir: Path, task_id: str):
    """Acquire an advisory flock dedicated to Python round-counter updates without colliding with mkdir dir locks."""
    sdir = Path(state_dir)
    if os.path.islink(str(sdir)):
        raise OSError(f"state_dir {sdir} must not be a symlink")
    sdir.mkdir(parents=True, exist_ok=True, mode=0o700)
    safe_tid = re.sub(r"[^A-Za-z0-9._-]", "_", task_id or "task")
    lock_path = sdir / f".meta-{safe_tid}.flock"
    if os.path.islink(str(lock_path)):
        raise OSError(f"meta flock path {lock_path} must not be a symlink")
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        with contextlib.suppress(OSError):
            fcntl.flock(fd, fcntl.LOCK_UN)
        with contextlib.suppress(OSError):
            os.close(fd)


def _read_meta_lines(meta_path: Path) -> list[str]:
    if not os.path.lexists(str(meta_path)):
        return []
    if os.path.islink(str(meta_path)):
        raise OSError(f"meta path {meta_path} must not be a symlink")
    o_no = getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(str(meta_path), os.O_RDONLY | o_no)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise OSError(f"meta path {meta_path} must be a regular file")
        with os.fdopen(fd, "rb", closefd=True) as fh:
            fd = -1
            raw = fh.read()
    finally:
        if fd >= 0:
            with contextlib.suppress(OSError):
                os.close(fd)
    return raw.decode("utf-8").splitlines()


def _parse_meta_dict(lines: list[str]) -> dict[str, str]:
    vals: dict[str, str] = {}
    for ln in lines:
        if "=" not in ln:
            continue
        k, v = ln.split("=", 1)
        vals[k.strip()] = v.strip()
    return vals


def _write_meta_updates(meta_path: Path, updates: dict[str, str]) -> dict[str, str]:
    lines = _read_meta_lines(meta_path)
    out_lines: list[str] = []
    seen = set()
    for ln in lines:
        if "=" in ln:
            k = ln.split("=", 1)[0].strip()
            if k in updates:
                if k not in seen:
                    out_lines.append(f"{k}={updates[k]}")
                    seen.add(k)
                continue
        out_lines.append(ln)
    for k, v in updates.items():
        if k not in seen:
            out_lines.append(f"{k}={v}")
            seen.add(k)
    payload = ("\n".join(out_lines) + "\n").encode("utf-8") if out_lines else b""
    tmp = meta_path.with_name(f".{meta_path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.write(fd, payload)
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(str(tmp), str(meta_path))
    return _parse_meta_dict(out_lines)


def read_meta_fields(state_dir: Path, task_id: str) -> dict[str, str]:
    meta_path = Path(state_dir) / f"{task_id}.meta"
    try:
        return _parse_meta_dict(_read_meta_lines(meta_path))
    except OSError:
        return {}


def parse_pos_int(raw: str | None) -> int:
    s = (raw or "").strip()
    if s.isdigit():
        return int(s)
    return 0


def csv_tokens(raw: str | None) -> list[str]:
    out: list[str] = []
    for tok in (raw or "").split(","):
        t = tok.strip()
        if t and t not in out:
            out.append(t)
    return out


def is_protected_task(meta: dict[str, str] | None) -> bool:
    """True when task metadata marks a protected class or strict design-gate surface."""
    m = meta or {}
    prot = (m.get("protected") or "").strip().lower()
    if prot in PROTECTED_CLASSES:
        return True
    for k in ("guard_design_scope", "eval_design_scope", "hook_design_scope"):
        if (m.get(k) or "").strip().lower() == "strict":
            return True
    return False


def extract_open_finding_ids(report_text: str) -> list[str]:
    """Extract deterministic open blocker / criterion IDs from a Round 1 FAIL report."""
    if not report_text:
        return []
    found: list[str] = []

    def add(item: str) -> None:
        clean = item.strip()
        if clean and clean not in found:
            found.append(clean)

    for ln in report_text.splitlines():
        m_dod = re.match(r"^\s*(?:-\s+)?DoD\s+([A-Za-z][A-Za-z0-9_.-]*)\s*:\s*(Failed|Unverified|Blocked|NOT MET)\b", ln, re.I)
        if m_dod:
            add(f"DoD:{m_dod.group(1)}")
            continue
        for tok in re.findall(r"\b(CV-(?:0[1-9]|1[0-5])|F\d+|B\d+|R\d+-\d+|P[012]|BLOCK-\d+|FINDING-\d+)\b", ln):
            add(tok)
        m_bul = re.match(r"^\s*(?:[-*]|\d+[.)])\s+(?:\*\*|`)?([A-Za-z][A-Za-z0-9_.-]{1,24})(?:\*\*|`)?\s*[:\-]\s*(.+)$", ln)
        if m_bul and not re.match(r"^(Model|Verdict|Round|Plan-SHA256|Eval-Plan-SHA256|Design-SHA256|Protected class|Loosens|Widens|Touches)$", m_bul.group(1), re.I):
            ident = m_bul.group(1)
            if any(ch.isdigit() for ch in ident):
                add(ident)
    return found


def build_closure_scope_lines(prior_text: str, prev_label: str = "Round 1") -> list[str]:
    """Build explicit Round 2 delta-closure instructions naming Round 1 open findings."""
    ids = extract_open_finding_ids(prior_text)
    if ids:
        joined = ", ".join(ids[:24])
        lines = [
            f"Delta-bounded Round 2 closure check (verify ONLY {prev_label} open findings + fix diff):",
            f"Open finding IDs from {prev_label}: {joined}",
            "Do not raise new unrelated blockers on unchanged sections/files.",
        ]
    else:
        lines = [
            f"Delta-bounded Round 2 closure check (verify ONLY {prev_label} open blockers + fix diff).",
            "Do not re-audit unchanged sections/files for new non-regression nits.",
        ]
    return lines


def load_dispatch_review_entries(config_dir: Path | None) -> list[dict]:
    if config_dir is None:
        return []
    cfg_path = Path(config_dir) / "crew-dispatch.json"
    if not os.path.lexists(str(cfg_path)) or os.path.islink(str(cfg_path)):
        return []
    try:
        doc = json.loads(cfg_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    rules = doc.get("rules") if isinstance(doc, dict) else None
    if not isinstance(rules, list):
        return []
    matching = [r for r in rules if isinstance(r, dict) and str(r.get("when", "")).startswith("Isolated independent quality review")]
    if len(matching) != 1:
        return []
    entries: list[dict] = []
    for tier in ("use", "fallback"):
        for item in (matching[0].get(tier) or []):
            if isinstance(item, dict) and isinstance(item.get("model"), str) and item["model"].strip():
                entries.append(item)
    return entries


def select_tiebreak_entry(
    config_dir: Path | None,
    author_models: list[str] | set[str],
    burned_models: list[str] | set[str],
    allowed_harnesses: set[str] | frozenset[str] | None = None,
    explicit_model: str = "",
) -> dict | None:
    """Pick 1 alternate-family reviewer entry outside author families AND prior burned reader families."""
    entries = load_dispatch_review_entries(config_dir)
    if not entries:
        return None
    author_fams = {derive_family(m) for m in author_models if m} - {"unknown"}
    burned_fams = {derive_family(m) for m in burned_models if m} - {"unknown"}
    excluded_fams = author_fams | burned_fams
    for entry in entries:
        model_id = entry["model"].strip()
        if explicit_model and model_id != explicit_model:
            continue
        if allowed_harnesses is not None and entry.get("harness") not in allowed_harnesses:
            continue
        fam = derive_family(model_id)
        if fam == "unknown" or fam in excluded_fams:
            continue
        return entry
    return None


def _quarantine_updates(kind: str, reason: str, extra: dict[str, str] | None = None) -> dict[str, str]:
    clean_reason = " ".join((reason or "").replace("\n", " ").split())[:240]
    updates = {
        "quarantined_status": "quarantined:round-cap",
        "quarantined_reason": clean_reason or f"{kind} reached hard round cap",
    }
    if extra:
        updates.update(extra)
    return updates


def write_quarantined_meta(state_dir: Path, task_id: str, kind: str, reason: str, extra: dict[str, str] | None = None) -> dict[str, str]:
    meta_path = Path(state_dir) / f"{task_id}.meta"
    with meta_flock(state_dir, task_id):
        return _write_meta_updates(meta_path, _quarantine_updates(kind, reason, extra))


def begin_pre_code_attempt(
    state_dir: Path,
    task_id: str,
    config_dir: Path | None,
    author_models: list[str],
    allowed_harnesses: set[str] | frozenset[str],
    explicit_model: str = "",
) -> dict:
    """Atomically allocate the next monotonic pre-code round under flock, or run tie-break / quarantine."""
    meta_path = Path(state_dir) / f"{task_id}.meta"
    limit = hard_round_limit()
    with meta_flock(state_dir, task_id):
        meta = _parse_meta_dict(_read_meta_lines(meta_path))
        if meta.get("quarantined_status") == "quarantined:round-cap":
            return {
                "action": "quarantined",
                "round_num": parse_pos_int(meta.get("pre_code_rounds")),
                "reason": meta.get("quarantined_reason") or "pre-code check already in quarantined:round-cap",
                "protected": is_protected_task(meta),
            }
        cur = parse_pos_int(meta.get("pre_code_rounds"))
        used_models = csv_tokens(meta.get("pre_code_models_used"))
        if cur < limit:
            next_round = cur + 1
            entries = load_dispatch_review_entries(config_dir)
            author_fams = {derive_family(m) for m in author_models if m} - {"unknown"}
            chosen = None
            for entry in entries:
                m = entry["model"].strip()
                if explicit_model and m != explicit_model:
                    continue
                if entry.get("harness") not in allowed_harnesses:
                    continue
                fam = derive_family(m)
                if fam != "unknown" and fam not in author_fams:
                    chosen = entry
                    break
            if chosen is None:
                return {"action": "error", "reason": "no cross-family reviewer entry in config/crew-dispatch.json"}
            new_used = csv_tokens(",".join(used_models + [chosen["model"].strip()]))
            _write_meta_updates(meta_path, {
                "pre_code_rounds": str(next_round),
                "pre_code_models_used": ",".join(new_used),
            })
            return {
                "action": "run",
                "round_num": next_round,
                "is_tiebreak": False,
                "entry": chosen,
                "protected": is_protected_task(meta),
            }
        # Round > hard_round_limit() requested after Round 2: try 1 alternate-family tie-break if unused.
        tie_used = meta.get("pre_code_tiebreak_used") == "1"
        if not tie_used:
            chosen = select_tiebreak_entry(config_dir, author_models, used_models, allowed_harnesses, explicit_model=explicit_model)
            if chosen is not None:
                next_round = cur + 1
                new_used = csv_tokens(",".join(used_models + [chosen["model"].strip()]))
                _write_meta_updates(meta_path, {
                    "pre_code_rounds": str(next_round),
                    "pre_code_tiebreak_used": "1",
                    "pre_code_models_used": ",".join(new_used),
                })
                return {
                    "action": "tiebreak",
                    "round_num": next_round,
                    "is_tiebreak": True,
                    "entry": chosen,
                    "protected": is_protected_task(meta),
                }
        reason = f"pre-code round cap ({limit}) exceeded with no remaining alternate-family tie-break"
        _write_meta_updates(meta_path, _quarantine_updates("pre-code", reason))
        return {
            "action": "quarantined",
            "round_num": cur,
            "reason": reason,
            "protected": is_protected_task(meta),
        }


def finish_pre_code_attempt(
    state_dir: Path,
    task_id: str,
    verdict: str,
    served_models: list[str],
    is_tiebreak: bool,
) -> dict:
    """Persist served models/verdict after pre-code check and quarantine if a tie-break did not PASS."""
    meta_path = Path(state_dir) / f"{task_id}.meta"
    norm_v = (verdict or "").strip().upper()
    with meta_flock(state_dir, task_id):
        meta = _parse_meta_dict(_read_meta_lines(meta_path))
        used = csv_tokens(",".join(csv_tokens(meta.get("pre_code_models_used")) + list(served_models)))
        updates = {
            "pre_code_models_used": ",".join(used),
            "pre_code_last_verdict": norm_v or "FAIL",
        }
        quarantined = False
        if is_tiebreak and norm_v not in VALID_TIEBREAK_OUTCOMES:
            quarantined = True
            updates.update(_quarantine_updates("pre-code", f"alternate-family pre-code tie-break returned {norm_v or 'FAIL'}"))
        _write_meta_updates(meta_path, updates)
        return {"quarantined": quarantined, "protected": is_protected_task(meta)}


def post_code_round_plan(state_dir: Path, task_id: str, config_dir: Path | None, author_models: list[str], prior_fail: dict | None) -> dict:
    """Decide whether post-code review can run normally, needs a single tie-break, or hits quarantined:round-cap."""
    meta_path = Path(state_dir) / f"{task_id}.meta"
    limit = hard_round_limit()
    with meta_flock(state_dir, task_id):
        meta = _parse_meta_dict(_read_meta_lines(meta_path))
        prot = is_protected_task(meta)
        if meta.get("quarantined_status") == "quarantined:round-cap":
            return {
                "action": "quarantined",
                "rounds": parse_pos_int(meta.get("post_code_review_rounds")),
                "reason": meta.get("quarantined_reason") or "quarantined at hard 2-round cap",
                "protected": prot,
            }
        cur = parse_pos_int(meta.get("post_code_review_rounds"))
        if prior_fail is None or cur < limit:
            return {"action": "normal", "rounds": cur, "protected": prot}
        if prot:
            return {"action": "protected", "rounds": cur, "protected": True}
        used_models = csv_tokens(meta.get("post_code_models_used"))
        if meta.get("post_code_tiebreak_used") != "1":
            entry = select_tiebreak_entry(config_dir, author_models, used_models)
            if entry is not None:
                return {
                    "action": "tiebreak",
                    "rounds": cur,
                    "model": entry["model"].strip(),
                    "used_models": used_models,
                    "protected": False,
                }
        reason = f"post-code round cap ({limit}) exceeded after FAIL with no remaining alternate-family tie-break"
        _write_meta_updates(meta_path, _quarantine_updates("post-code", reason))
        return {"action": "quarantined", "rounds": cur, "reason": reason, "protected": False}


def record_post_code_dispatch(state_dir: Path, task_id: str, sha: str, model_id: str, is_tiebreak: bool = False) -> dict[str, str]:
    """Monotonically advance post_code_review_rounds once per distinct head (or tie-break) under flock."""
    meta_path = Path(state_dir) / f"{task_id}.meta"
    with meta_flock(state_dir, task_id):
        meta = _parse_meta_dict(_read_meta_lines(meta_path))
        cur = parse_pos_int(meta.get("post_code_review_rounds"))
        last_head = (meta.get("post_code_last_head") or "").strip()
        used = csv_tokens(",".join(csv_tokens(meta.get("post_code_models_used")) + ([model_id] if model_id else [])))
        updates: dict[str, str] = {"post_code_models_used": ",".join(used)}
        if last_head != sha:
            updates["post_code_review_rounds"] = str(cur + 1)
            updates["post_code_last_head"] = sha
        if is_tiebreak:
            updates["post_code_tiebreak_used"] = "1"
        return _write_meta_updates(meta_path, updates)


def record_post_code_served(state_dir: Path, task_id: str, served_models: list[str], quarantine_reason: str = "") -> dict[str, str]:
    meta_path = Path(state_dir) / f"{task_id}.meta"
    with meta_flock(state_dir, task_id):
        meta = _parse_meta_dict(_read_meta_lines(meta_path))
        used = csv_tokens(",".join(csv_tokens(meta.get("post_code_models_used")) + list(served_models)))
        updates = {"post_code_models_used": ",".join(used)}
        if quarantine_reason:
            updates.update(_quarantine_updates("post-code", quarantine_reason))
        return _write_meta_updates(meta_path, updates)


def pre_code_archive_path(state_dir: Path, task_id: str, round_num: int) -> Path:
    return Path(state_dir) / f"{task_id}.pre-code-r{round_num}.md"
