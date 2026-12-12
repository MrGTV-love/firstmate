#!/usr/bin/env python3
"""Policy, model-family, report-parsing, and receipt verification owner for Firstmate reviews."""

from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import stat

TRIGGERS = ("loosens_deny_allow_list", "widens_guard", "customer_data_billing_spend")
FACTS = (
    ("loosens_deny_allow_list", r"loosens\s+a\s+deny\s+or\s+allow[\s-]*list"),
    ("widens_guard", r"widens\s+what\s+a\s+guard\s+permits"),
    ("customer_data_billing_spend", r"touches\s+customer\s+data,?\s+billing\s+or\s+spend"),
)
CLASSES = ("destructive", "irreversible", "security-sensitive")
GRADES = ("Passed", "Failed", "Unverified", "Blocked", "Planned")

FAMILIES = {
    "anthropic": "anthropic", "claude": "anthropic",
    "opus": "anthropic", "sonnet": "anthropic", "haiku": "anthropic",
    "openai": "openai", "gpt": "openai", "chatgpt": "openai", "codex": "openai",
    "google": "google", "gemini": "google", "gemma": "google",
    "deepseek": "deepseek", "xai": "xai", "grok": "xai",
    "moonshot": "moonshot", "kimi": "moonshot", "meta": "meta", "llama": "meta",
    "glm": "zhipu",
}
# Canonical provider names plus explicit Zhipu provider route spellings used by
# rejected_id() to reject malformed or foreign-family Zhipu-routed model IDs.
PROVIDER_FAMILIES = {
    **{family: family for family in set(FAMILIES.values())},
    "zai": "zhipu",
    "z-ai": "zhipu",
    "zhipuai": "zhipu",
}
RECORDED_FAMILIES = set(FAMILIES.values()) | {"unknown"}


class PolicyError(Exception):
    """Typed review-policy refusal with machine code and exit status."""

    def __init__(self, code: str, message: str, exit_code: int = 1):
        super().__init__(message)
        self.code = code
        self.exit_code = exit_code


def _read_regular_bytes(path: Path, label: str = "file", read_code: str = "FILE_UNREADABLE") -> bytes:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(str(path), flags)
    except FileNotFoundError as exc:
        raise PolicyError("FILE_NOT_FOUND", f"{label} does not exist: {path}", 1) from exc
    except OSError as exc:
        raise PolicyError(read_code, f"{label} cannot be opened safely (symlink or permission error): {path} ({exc})", 1) from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise PolicyError("NOT_REGULAR_FILE", f"{label} must be a regular non-symlink file: {path}", 2)
        with os.fdopen(fd, "rb", closefd=True) as stream:
            fd = -1
            data = stream.read()
        if b"\x00" in data:
            raise PolicyError("NUL_BYTES", f"{label} contains NUL bytes: {path}", 2)
        return data
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def rejected_id(value: object) -> bool:
    """True when value is a malformed or foreign-family Zhipu-routed model identifier."""
    if not isinstance(value, str) or not value:
        return False
    if not value.isascii():
        return True
    segments = value.casefold().split("/")
    prefixes = [re.match(r"[a-z]*", seg).group(0) for seg in segments]
    if not any(
        FAMILIES.get(name) == "zhipu" or PROVIDER_FAMILIES.get(name) == "zhipu"
        for name in (*segments, *prefixes)
    ):
        return False
    tail = segments[-1]
    tail_family = FAMILIES.get(re.match(r"([a-z]*)", tail).group(1))
    return (
        tail_family != "zhipu"
        or not re.fullmatch(r"[a-z0-9]+(?:[._:-][a-z0-9]+)*", tail)
    )


def derive_model_family(value: object, field: str = "model") -> str:
    """Derive canonical model family name (or 'unknown') from a raw model ID."""
    if not isinstance(value, str) or not re.fullmatch(r"[^\s\x00]+", value):
        raise PolicyError("INVALID_MODEL", f"{field} must be an exact model id", 2)
    if rejected_id(value):
        return "unknown"
    tail = value.casefold().rsplit("/", 1)[-1]
    match = re.match(r"([a-z]*)(\d*)", tail)
    if match.group(1) == "o" and match.group(2):
        return "openai"
    return FAMILIES.get(match.group(1), "unknown")


def modelled(value: object, field: str = "model") -> dict[str, str]:
    """Build {model, family} entry using derive_model_family."""
    fam = derive_model_family(value, field)
    return {"model": str(value), "family": fam}


def check_cross_family_coverage(
    reader_families: list[str],
    author_families: list[str],
) -> tuple[bool, str]:
    """Enforce Firstmate cross-family independence; empty author_families always fails closed."""
    known_readers = {
        f.strip().lower() for f in (reader_families or [])
        if isinstance(f, str) and f.strip() and f.strip().lower() != "unknown"
    }
    if not known_readers:
        return False, "reader family is unknown"
    norm_authors = {
        f.strip().lower() for f in (author_families or [])
        if isinstance(f, str) and f.strip()
    }
    if not norm_authors:
        return False, "author_families cannot be empty; provide explicit author families to prove independence"
    if "unknown" in norm_authors and len(known_readers) < 2:
        return False, "unknown author family requires isolated PASS from two distinct known reader families"
    known_authors = norm_authors - {"unknown"}
    mixed = len(known_authors) >= 2
    for af in sorted(known_authors):
        if known_readers - {af}:
            continue
        if mixed and af in known_readers:
            continue
        return (
            False,
            f"author family '{af}' is not covered by an independent reader family (readers: {sorted(known_readers)})",
        )
    return True, ""


def covered_groups(groups: dict[str, list[dict[str, str]]], reader_families: list[str]) -> list[str]:
    """Compute author groups a multi- or single-model read qualifies toward."""
    if len(reader_families) == 1:
        return sorted(g for g, authors in groups.items() if any(a["family"] != reader_families[0] for a in authors))
    if "unknown" in reader_families:
        return []
    return sorted(
        g for g, authors in groups.items()
        if authors and not {a["family"] for a in authors} & ({"unknown"} | set(reader_families))
    )


def parse_review_report(
    path: str | Path,
    expected_head: str,
    allow_blocked: bool = False,
) -> tuple[str | None, dict[str, str], str | None, str | None]:
    """Parse review.md safely once for both PR auto-review and standalone review.

    Returns (verdict, facts, protected, problem) where problem is None when well-formed.
    """
    try:
        raw = _read_regular_bytes(Path(path), "review report")
    except PolicyError:
        return None, {}, None, "no readable report"
    verdict_tokens = "PASS|FAIL|INCOMPLETE|BLOCKED" if allow_blocked else "PASS|FAIL|INCOMPLETE"
    first_pat = rf"^VERDICT: ({verdict_tokens}) head=([0-9a-f]{{40}}|[0-9a-f]{{64}})$"
    first_raw = raw.partition(b"\n")[0]
    try:
        first_str = first_raw.decode("utf-8")
    except UnicodeError:
        return None, {}, None, "first line is not valid UTF-8"
    first = re.fullmatch(first_pat, first_str)
    if not first:
        return None, {}, None, "first line is not exactly 'VERDICT: <PASS|FAIL|INCOMPLETE> head=<head>'"
    verdict, named = first.group(1), first.group(2)
    if named.lower() != expected_head.lower():
        return None, {}, None, f"report names head {named}, not {expected_head}"
    try:
        lines = [line for line in raw.partition(b"\n")[2].decode("utf-8").splitlines() if line.strip()]
    except UnicodeError:
        return verdict, {}, None, "the report is not UTF-8"
    if not lines or lines[-1].strip() != f"VERDICT: {verdict}":
        return verdict, {}, None, "last line does not repeat the first line's verdict"
    facts: dict[str, str] = {}
    for key, phrase in FACTS:
        answers = set()
        for line in lines[:-1]:
            match = re.search(phrase + r"[\s:|*_`()=\-–—]*\b(yes|no)\b", line, re.IGNORECASE)
            if match:
                answers.add(match.group(1).lower())
        if len(answers) == 1:
            facts[key] = answers.pop()
    named_lines = [line.strip() for line in lines[:-1] if re.match(r"\W*protected class\b", line, re.IGNORECASE)]
    answer = re.fullmatch(r"Protected class: (yes|no) - (\S.*)", named_lines[0]) if len(named_lines) == 1 else None
    if answer:
        protected = "no" if answer.group(1) == "no" else f"yes - {answer.group(2)}"
    else:
        protected = "malformed" if named_lines else "missing"
    return verdict, facts, protected, None


def _normalize_items_map(ids_or_manifest: dict[str, dict] | list[dict | str]) -> dict[str, dict[str, str]]:
    if isinstance(ids_or_manifest, dict):
        return {
            str(k): {"tier": str(v.get("tier", "mandatory")).lower(), "stage": str(v.get("stage", "now")).lower()}
            for k, v in ids_or_manifest.items()
        }
    out: dict[str, dict[str, str]] = {}
    for entry in ids_or_manifest or []:
        if isinstance(entry, dict):
            cid = str(entry.get("id", ""))
            if cid:
                out[cid] = {
                    "tier": str(entry.get("tier", "mandatory")).lower(),
                    "stage": str(entry.get("stage", "now")).lower(),
                }
        else:
            cid = str(entry)
            if cid:
                out[cid] = {"tier": "mandatory", "stage": "now"}
    return out


def parse_dod_criterion_grades(
    lines: list[str],
    ids_or_manifest: dict[str, dict] | list[dict | str],
) -> tuple[dict[str, str], list[str], list[str]]:
    """Parse `DoD <id>: <grade>` lines against criteria metadata; return (grades, problems, planned)."""
    items = _normalize_items_map(ids_or_manifest)
    grades: dict[str, str] = {}
    problems: list[str] = []
    planned: list[str] = []
    for ident, meta in items.items():
        pat = re.compile(
            rf"\W*DoD\s+[*_`]*{re.escape(ident)}[*_`]*\s*[:|][\s*_`]*({'|'.join(GRADES)})\b",
            re.IGNORECASE,
        )
        found = [match.group(1).capitalize() for line in lines for match in (pat.match(line),) if match]
        stage = meta.get("stage", "now") or "now"
        allowed = {"Passed", "Planned"} if stage == "after-merge" else {"Passed"}
        if not found:
            problems.append(f"{ident} is not graded")
        elif len(found) > 1:
            grades[ident] = "Unverified"
            problems.append(f"{ident} is graded more than once ({', '.join(found)})")
        else:
            grades[ident] = found[0]
            if meta.get("tier") != "supporting" and found[0] not in allowed:
                stage_label = "after-merge" if len(allowed) > 1 else "due now"
                problems.append(f"mandatory {ident} ({stage_label}) is {found[0]}")
            elif found[0] == "Planned":
                planned.append(ident)
    return grades, problems, planned


def dod_grades(path: str | Path, ids: dict[str, dict]) -> tuple[str | None, list[str]]:
    """Check that report at path grades every id validly; return (problem, planned_ids)."""
    if not ids:
        return "the read has no recorded Definition Of Done item ids", []
    try:
        lines = _read_regular_bytes(Path(path), "review report").decode("utf-8").splitlines()[1:]
    except (PolicyError, UnicodeError):
        return "the report is unreadable", []
    _, problems, planned = parse_dod_criterion_grades(lines, ids)
    return (f"PASS report does not pass every DoD item: {'; '.join(problems)}" if problems else None), planned


def verify_mandatory_pass_grades(reg_row: dict, criteria_grades: dict[str, str]) -> None:
    """Require every mandatory criterion to be Passed, or Planned when stage == after-merge."""
    missing_or_failed = []
    for item in reg_row.get("criteria_manifest") or []:
        cid = item.get("id", "")
        tier = str(item.get("tier", "")).lower()
        if not cid or tier != "mandatory":
            continue
        stage = str(item.get("stage", "now")).strip().lower() or "now"
        allowed = ("Passed", "Planned") if stage == "after-merge" else ("Passed",)
        grade = str((criteria_grades or {}).get(cid, "")).strip()
        if grade not in allowed:
            missing_or_failed.append(f"{cid}={grade or 'missing'}")
    if missing_or_failed:
        raise PolicyError(
            "CARRYOVER_MANDATORY_CRITERION_NOT_PASSED",
            f"PASS outcome invalid because mandatory criteria did not pass: {', '.join(missing_or_failed)}",
            1,
        )


def parse_standalone_report_details(
    report_path: str | Path,
    target_sha: str,
    criteria_manifest: list[dict],
    assumption_ids: list[str],
) -> tuple[str, dict[str, str], dict[str, str], list[str], dict[str, str], str | None, str | None]:
    """Parse a standalone review report with full PR standing-merge & Stage: after-merge parity."""
    verdict_parsed, facts, protected, problem = parse_review_report(
        report_path, target_sha, allow_blocked=True,
    )
    try:
        raw = _read_regular_bytes(Path(report_path), "review report").decode("utf-8", errors="replace")
    except PolicyError:
        return "UNVERIFIED", {}, {}, [], {}, None, problem or "no readable report"
    lines = [line.strip() for line in raw.splitlines() if line.strip()]
    body_lines = lines[1:]
    criteria_grades, grade_problems, _ = parse_dod_criterion_grades(body_lines, criteria_manifest)

    if problem or verdict_parsed is None:
        verdict = "UNVERIFIED"
    else:
        verdict = {"PASS": "PASS", "FAIL": "FAIL", "BLOCKED": "BLOCKED", "INCOMPLETE": "UNVERIFIED"}.get(
            verdict_parsed, "UNVERIFIED"
        )
    if verdict == "PASS":
        if grade_problems or len(facts) < 3 or protected in ("missing", "malformed"):
            verdict = "UNVERIFIED"

    assumption_grades: dict[str, str] = {}
    for aid in assumption_ids:
        pat = re.compile(
            rf"\W*(?:Assumption|Assump)?\s*[*_`]*{re.escape(aid)}[*_`]*\s*[:|][\s*_`]*"
            r"(held|invalidated|unexercised|holds|violated|unverified|blocked|passed|failed)\b",
            re.IGNORECASE,
        )
        found = [m.group(1).lower() for l in body_lines for m in (pat.match(l),) if m]
        if found:
            assumption_grades[aid] = found[-1]

    fingerprints: list[str] = []
    if verdict != "PASS":
        fingerprints = sorted(set(re.findall(r"\bCV-(?:0[1-9]|1[0-5])\b", raw)))
        for cid, grade in sorted(criteria_grades.items()):
            if grade in ("Failed", "Blocked", "Unverified"):
                fp = f"DoD:{cid}:{grade}"
                if fp not in fingerprints:
                    fingerprints.append(fp)
        if protected in ("missing", "malformed"):
            fingerprints.append(f"Protected-class:{protected}")
    return verdict, criteria_grades, assumption_grades, fingerprints, facts, protected, problem


def parse_standalone_report(
    report_path: str | Path,
    target_sha: str,
    criteria_manifest: list[dict],
    assumption_ids: list[str],
) -> tuple[str, dict[str, str], dict[str, str], list[str]]:
    """Return (verdict, criteria_grades, assumption_grades, fingerprints) using unified policy parsing."""
    verdict, c_grades, a_grades, fingerprints, _, _, _ = parse_standalone_report_details(
        report_path, target_sha, criteria_manifest, assumption_ids,
    )
    return verdict, c_grades, a_grades, fingerprints


def verified_skill_receipt_sha256(report: str | Path, outcome: dict) -> tuple[str | None, str | None]:
    """Verify sibling session-record.jsonl exists as regular non-symlink non-empty file and matches receipt digest."""
    if outcome.get("skill_receipt_invalid"):
        return None, "the runner printed a malformed or conflicting skill-receipt-sha256 line"
    emitted = outcome.get("skill_receipt_sha256")
    if emitted is not None and not (isinstance(emitted, str) and re.fullmatch(r"[0-9a-f]{64}", emitted)):
        return None, "the runner recorded a malformed skill_receipt_sha256"
    receipt_path = Path(report).parent / "session-record.jsonl"
    try:
        data = _read_regular_bytes(receipt_path, "session-record.jsonl skill receipt")
    except PolicyError as exc:
        if exc.code == "FILE_NOT_FOUND":
            return None, "missing session-record.jsonl skill receipt beside the report"
        if exc.code == "NOT_REGULAR_FILE":
            return None, "missing session-record.jsonl skill receipt beside the report"
        return None, "session-record.jsonl skill receipt is unreadable"
    if not data.strip():
        return None, "session-record.jsonl skill receipt is empty"
    actual = hashlib.sha256(data).hexdigest()
    if emitted is not None and actual != emitted:
        return None, f"session-record.jsonl sha256 ({actual[:12]}) does not match runner skill-receipt-sha256 ({emitted[:12]})"
    return actual, None


def verify_isolated_pass_artifacts(
    report_path_str: str,
    expected_receipt_sha: str,
    reader_model: str,
    expected_report_sha: str = "",
    expected_contract_sha: str = "",
    expected_target_shas: tuple[str, ...] = (),
    expected_receipt_path: str = "",
    harnesses: dict | None = None,
) -> tuple[str, str, str]:
    """Re-hash report.md and sibling session-record.jsonl and verify PASS verdict, target/contract binding, skill load, and served model."""
    if not report_path_str:
        raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", "isolated PASS requires a readable --report-path beside session-record.jsonl", 1)
    report_path = Path(report_path_str)
    try:
        report_bytes = _read_regular_bytes(report_path, "review report")
    except PolicyError as exc:
        raise PolicyError("CARRYOVER_REPORT_TAMPERED", f"isolated review report is missing or unreadable at {report_path}: {exc}", 1) from exc
    if not report_bytes.strip():
        raise PolicyError("CARRYOVER_REPORT_TAMPERED", f"isolated review report is empty: {report_path}", 1)
    report_sha = hashlib.sha256(report_bytes).hexdigest()
    if expected_report_sha and report_sha != expected_report_sha.lower():
        raise PolicyError(
            "CARRYOVER_REPORT_TAMPERED",
            f"review report {report_path} changed after PASS (expected {expected_report_sha[:12]}, got {report_sha[:12]})",
            1,
        )
    report_lines = [ln.strip() for ln in report_bytes.decode("utf-8", errors="replace").splitlines() if ln.strip()]
    if not report_lines:
        raise PolicyError("CARRYOVER_REPORT_TAMPERED", f"isolated review report is blank: {report_path}", 1)
    m_first = re.match(r"^VERDICT:\s*PASS\s+head=([0-9a-f]{40}|[0-9a-f]{64})$", report_lines[0], re.IGNORECASE)
    m_last = re.match(r"^VERDICT:\s*PASS$", report_lines[-1], re.IGNORECASE)
    if not m_first or not m_last:
        raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"review report at {report_path} does not carry VERDICT: PASS head=<sha> ... VERDICT: PASS", 1)
    report_head = m_first.group(1).lower()
    norm_targets = {s.lower() for s in expected_target_shas if s}
    if norm_targets and report_head not in norm_targets:
        raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"review report head={report_head[:12]} does not match target binding {sorted(t[:12] for t in norm_targets)}", 1)

    receipt_path = Path(expected_receipt_path) if expected_receipt_path else report_path.parent / "session-record.jsonl"
    try:
        receipt_bytes = _read_regular_bytes(receipt_path, "session-record.jsonl skill receipt")
    except PolicyError as exc:
        raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"missing or unreadable session-record.jsonl beside {report_path}: {exc}", 1) from exc
    if not receipt_bytes.strip():
        raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl is empty: {receipt_path}", 1)
    actual_receipt_sha = hashlib.sha256(receipt_bytes).hexdigest()
    if actual_receipt_sha != expected_receipt_sha.lower():
        raise PolicyError(
            "CARRYOVER_RECEIPT_MISMATCH",
            f"session-record.jsonl sha256 ({actual_receipt_sha[:12]}) does not match recorded skill_receipt_sha256 ({expected_receipt_sha[:12]})",
            1,
        )
    receipt_text = receipt_bytes.decode("utf-8", errors="replace")
    entries = []
    try:
        for raw_line in receipt_text.splitlines():
            if not raw_line.strip():
                continue
            obj = json.loads(raw_line)
            if not isinstance(obj, dict):
                raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl contains non-object entry: {receipt_path}", 1)
            entries.append(obj)
    except (UnicodeError, ValueError) as exc:
        raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl is malformed JSONL: {exc}", 1) from exc
    if not entries:
        raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl has no JSON records: {receipt_path}", 1)
    if expected_contract_sha and expected_contract_sha.lower() not in receipt_text.lower():
        raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl is not bound to contract sha256 {expected_contract_sha[:12]}", 1)
    if norm_targets and not any(t in receipt_text.lower() for t in norm_targets):
        raise PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl is not bound to target {sorted(t[:12] for t in norm_targets)}", 1)

    if harnesses is None:
        import fm_review_staging  # late import breaks cycle while staging owns harness log adapters
        harnesses = fm_review_staging.HARNESSES
    expected_family = derive_model_family(reader_model, "reader_model")
    verified_harness = False
    served_seen: list[str] = []
    for harness_cls in harnesses.values():
        loads = harness_cls.loads(entries)
        served = harness_cls.served(entries)
        if served:
            served_seen.extend(served)
        if loads and served:
            served_fams = {derive_model_family(m, "served_model") for m in served}
            if reader_model in served or (expected_family != "unknown" and expected_family in served_fams):
                verified_harness = True
                break
    if not verified_harness:
        raise PolicyError(
            "CARRYOVER_UNVERIFIED_RECEIPT",
            f"session-record.jsonl does not prove assess-done-and-grade load by {reader_model} (served={sorted(set(served_seen))})",
            1,
        )
    return report_sha, str(receipt_path), actual_receipt_sha


def qualify_carryover_passes(rows: list[dict], regs: dict[str, dict], target_csha: str, tree_sha: str,
                             base_sha: str, author_families: list[str], artifact_sha256: str = "") -> tuple[dict, str, list[str]]:
    """Verify and select qualifying isolated cross-family PASS outcomes for one exact candidate namespace."""
    artifact = artifact_sha256.strip().lower()
    if artifact and not re.fullmatch(r"[0-9a-f]{64}", artifact):
        raise PolicyError("ARTIFACT_BINDING_INVALID", "artifact_sha256 must be a 64-hex sha256 digest", 2)
    if not author_families:
        raise PolicyError("CARRYOVER_AUTHOR_FAMILIES_MISSING", "verify-carryover requires non-empty --author-families to prove cross-family independence", 1)
    def matches(row: dict) -> bool:
        binding = row.get("target_binding") or {}
        if row.get("event") != "assessed" or row.get("dod_id") not in regs or row.get("contract_sha256") != target_csha:
            return False
        if artifact:
            return binding.get("kind") == "artifact" and binding.get("artifact_sha256") == artifact
        return binding.get("kind") != "artifact" and binding.get("surface_tree_sha") == tree_sha
    outcomes = [r for r in rows if matches(r)]
    label = artifact[:12] if artifact else tree_sha[:12]
    if not outcomes:
        raise PolicyError("CARRYOVER_NOT_FOUND", f"no assessed outcome for contract_sha256={target_csha[:12]} target={label}", 1)
    last_fail = max((i for i, r in enumerate(outcomes) if r.get("verdict") == "FAIL"), default=-1)
    if last_fail == len(outcomes) - 1:
        raise PolicyError("CARRYOVER_STANDING_FAIL", f"latest assessment for target={label} is FAIL; carry-over refused", 1)
    passes, last_exc, req_base = [], None, base_sha.lower() if base_sha else ""
    for row in outcomes[last_fail + 1:]:
        rcpt, tb = row.get("reviewer_receipt") or {}, row.get("target_binding") or {}
        if row.get("verdict") != "PASS" or rcpt.get("isolated") is not True:
            continue
        if req_base and not artifact and (tb.get("base_sha") or "").lower() != req_base:
            last_exc = PolicyError("CARRYOVER_BASE_MISMATCH", f"isolated PASS for {row['dod_id']} reviewed base {(tb.get('base_sha') or 'none')[:12]}, not required merge-base {req_base[:12]}", 1)
            continue
        r_sha, rep_sha, rpath = str(rcpt.get("skill_receipt_sha256", "")), str(rcpt.get("report_sha256", "")), str(row.get("report_path", ""))
        if not re.fullmatch(r"[0-9a-f]{64}", r_sha) or not re.fullmatch(r"[0-9a-f]{64}", rep_sha) or not rpath:
            last_exc = PolicyError("CARRYOVER_UNVERIFIED_RECEIPT", f"isolated PASS for {row['dod_id']} lacks hash-bound report_path and session-record.jsonl receipt", 1)
            continue
        re_fam = derive_model_family(str(rcpt.get("reader_model", "")), "reader_model")
        if re_fam == "unknown":
            continue
        try:
            verify_mandatory_pass_grades(regs[row["dod_id"]], (row.get("grades") or {}).get("criteria") or {})
            verify_isolated_pass_artifacts(
                rpath, r_sha, str(rcpt.get("reader_model", "")), expected_report_sha=rep_sha,
                expected_contract_sha=target_csha,
                expected_target_shas=(artifact,) if artifact else tuple(s for s in (str(tb.get("commit_sha", "")).lower(), tree_sha) if s),
            )
        except PolicyError as exc:
            last_exc = exc
            continue
        passes.append((row, re_fam))
    if not passes:
        raise last_exc or PolicyError("CARRYOVER_NO_ISOLATED_PASS", f"no isolated skill-receipt-verified PASS exists for surface_tree_sha={tree_sha[:12]}", 1)
    covered, why = check_cross_family_coverage([f for _, f in passes], author_families)
    if not covered:
        raise PolicyError("CARRYOVER_UNCOVERED_FAMILY", f"isolated PASS cannot carry over: {why}", 1)
    chosen, fam = passes[-1]
    return chosen, fam, [r["reviewer_receipt"]["reader_model"] for r, _ in passes]


def build_fixture_payload(dod_id: str, contract_info: dict, input_state: dict, verdict: str, reader_model: str,
                          receipt_sha256: str, override_reason: str = "", grades: dict | None = None,
                          fingerprints: list[str] | None = None, report_path: str | None = None,
                          diff_path: str | None = None, created_at: str = "") -> tuple[bytes, str, str]:
    """Serialize deterministic fm-regression-fixture.v1 bytes, sha256, and content-tagged filename."""
    rep = Path(report_path).read_text(encoding="utf-8", errors="replace")[:8192] if report_path and Path(report_path).is_file() else ""
    diff = Path(diff_path).read_text(encoding="utf-8", errors="replace")[:8192] if diff_path and Path(diff_path).is_file() else ""
    fps = list(fingerprints) if fingerprints is not None else sorted(set(re.findall(r"\bCV-(?:0[1-9]|1[0-5])\b", rep)))
    doc = {"schema_version": "fm-regression-fixture.v1", "dod_id": dod_id, "contract": contract_info,
           "input_state": {**input_state, "diff_excerpt": diff},
           "bad_output": {"verdict": verdict, "grades": grades if grades is not None else {}, "failure_fingerprints": fps,
                          "reader_model": reader_model, "skill_receipt_sha256": receipt_sha256, "report_excerpt": rep},
           "override_reason": override_reason or "", "created_at": created_at or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
    raw = (json.dumps(doc, indent=2, sort_keys=True) + "\n").encode("utf-8")
    dig = hashlib.sha256(raw).hexdigest()
    sha12 = (input_state.get("commit_sha") or input_state.get("surface_tree_sha") or "unknown")[:12]
    return raw, dig, f"{re.sub(r'[^A-Za-z0-9._-]', '_', dod_id)}-{sha12}-{'override' if override_reason else verdict.lower()}-{dig[:10]}.json"


def prepare_assessed_outcome(*, schema_version: str, reg: dict, dod_id: str, verdict: str, repo: str, commit_sha: str,
                             base_sha: str, surface_tree_sha: str, reader_model: str, author_families: list[str],
                             isolated: bool, skill_receipt_sha256: str, round_num: int, criteria_grades: dict[str, str],
                             assumption_grades: dict[str, str], failure_fingerprints: list[str], pr_url: str,
                             v3_evidence_receipt_sha: str, regression_fixture_path: str, override_reason: str,
                             report_path: str, artifact_sha256: str = "") -> dict:
    """Validate assessed verdict/artifacts and construct immutable dod-registry.jsonl row."""
    reader_family = derive_model_family(reader_model, "reader_model")
    artifact = artifact_sha256.strip().lower()
    if artifact and (not re.fullmatch(r"[0-9a-f]{64}", artifact) or commit_sha or base_sha or surface_tree_sha or pr_url):
        raise PolicyError("ARTIFACT_BINDING_INVALID", "an artifact assessment binds artifact_sha256 and no Git or PR target", 2)
    if verdict == "PASS":
        verify_mandatory_pass_grades(reg, criteria_grades)
    rep_sha, rec_path = "", ""
    tshas = (artifact,) if artifact else tuple(s for s in (commit_sha.lower(), surface_tree_sha.lower()) if s)
    if verdict == "PASS" and isolated:
        rep_sha, rec_path, _ = verify_isolated_pass_artifacts(
            report_path, skill_receipt_sha256.lower(), reader_model,
            expected_contract_sha=reg["contract_sha256"], expected_target_shas=tshas,
        )
    elif report_path and (rp := Path(report_path)).is_file() and not rp.is_symlink():
        rep_sha = hashlib.sha256(_read_regular_bytes(rp, "review report")).hexdigest()
    receipt = {"reader_model": reader_model, "reader_family": reader_family, "author_families": author_families,
               "isolated": bool(isolated), "skill_receipt_sha256": skill_receipt_sha256.lower(), "round": round_num,
               **({"report_sha256": rep_sha} if rep_sha else {}), **({"session_record_path": rec_path} if rec_path else {})}
    tb = ({"repo": repo, "commit_sha": "", "surface_tree_sha": "", "kind": "artifact", "artifact_sha256": artifact,
           "pr_url": "", "v3_evidence_receipt_sha": v3_evidence_receipt_sha.lower()} if artifact else
          {"repo": repo, "commit_sha": commit_sha.lower(), "surface_tree_sha": surface_tree_sha.lower(),
           "pr_url": pr_url, "v3_evidence_receipt_sha": v3_evidence_receipt_sha.lower(),
           **({"base_sha": base_sha.lower()} if base_sha else {})})
    return {"schema_version": schema_version, "event": "assessed", "dod_id": dod_id, "contract_sha256": reg["contract_sha256"],
            "target_binding": tb, "reviewer_receipt": receipt, "verdict": verdict,
            "grades": {"criteria": criteria_grades, "assumptions": assumption_grades}, "failure_fingerprints": failure_fingerprints,
            "regression_fixture_path": regression_fixture_path, "override_reason": override_reason,
            "assessed_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            **({"report_path": report_path} if report_path else {})}
