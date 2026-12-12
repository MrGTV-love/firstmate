#!/usr/bin/env python3
"""Immutable non-Git artifact staging and per-candidate review coordination.

An artifact is a durable plain-text deliverable with no Git commit: its bytes are read once, staged
read-only into the review pack, and re-hashed against the digest the assessment binds, in a target
namespace (`kind=artifact`) that can never authorize a PR merge. PR review and standalone assessment of
one candidate share a blocking OS file lock keyed by the registered contract plus the exact delivered
tree and merge-base or the artifact digest. After acquiring it a caller revalidates the qualifying
receipts the assessment ledger and the PR review records hold, and the claim a peer read left, instead
of launching a duplicate reviewer; the OS releases the lock on exit, interruption or kill.
"""
from __future__ import annotations

import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import time

ARTIFACT_SHA = re.compile(r"[0-9a-f]{64}")
_HEX64 = re.compile(r"[0-9a-f]{64}")

class Refused(Exception):
    """Refusal raised before any reviewer launches."""

def read_artifact(path):
    """(bytes, sha256) for one regular non-symlink, non-empty, NUL-free plain-text artifact."""
    p = Path(path)
    try:
        info = os.lstat(str(p))
    except OSError as exc:
        raise Refused(f"--artifact does not exist: {p} ({exc})")
    if not stat.S_ISREG(info.st_mode):
        raise Refused(f"--artifact must be a regular non-symlink file: {p}")
    try:
        data = p.read_bytes()
    except OSError as exc:
        raise Refused(f"--artifact is unreadable: {p} ({exc})")
    if not data.strip():
        raise Refused(f"--artifact is empty: {p}")
    if b"\x00" in data:
        raise Refused(f"--artifact is not plain text (NUL bytes): {p}")
    return data, hashlib.sha256(data).hexdigest()

def stage_artifact(review_dir, data, digest):
    """Write the read-once artifact bytes read-only into the pack, then re-hash the staged copy."""
    dest = Path(review_dir) / "artifact.txt"
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)
    os.chmod(str(dest), 0o444)
    if hashlib.sha256(dest.read_bytes()).hexdigest() != digest:
        raise Refused(f"staged artifact bytes do not match digest {digest}")
    return dest

def candidate_key(contract_sha256, tree_sha="", base_sha="", artifact_sha256=""):
    if artifact_sha256:
        raw = f"artifact\0{(contract_sha256 or '').lower()}\0{artifact_sha256.lower()}"
    else:
        raw = f"git\0{(contract_sha256 or '').lower()}\0{tree_sha.lower()}\0{base_sha.lower()}"
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()

def _claims_dir(home):
    path = Path(home.state) / "review-candidates"
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    return path

def acquire_candidate(home, key, blocking=True):
    """(claim_path, lock_fd); lock_fd is None when a non-blocking acquire found the candidate busy."""
    base = str(_claims_dir(home) / key)
    fd = os.open(base + ".lock", os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | (0 if blocking else fcntl.LOCK_NB))
    except BlockingIOError:
        os.close(fd)
        return base + ".json", None
    return base + ".json", fd

@contextlib.contextmanager
def candidate_lock(home, key, blocking=True):
    """Yield (claim_path, acquired); the OS releases the lock on exit, crash or kill."""
    claim_path, fd = acquire_candidate(home, key, blocking)
    try:
        yield claim_path, fd is not None
    finally:
        if fd is not None:
            os.close(fd)

def read_claim(path):
    try:
        doc = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return doc if isinstance(doc, dict) else {}

def write_claim(path, doc):
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as stream:
        json.dump({"schema": "fm-review-candidate-claim.v1", **doc}, stream, sort_keys=True)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)

def claim_running(path):
    """The claim when a live peer process is still reading this candidate, else {}."""
    doc = read_claim(path)
    if doc.get("status") != "running":
        return {}
    try:
        os.kill(int(doc.get("pid", 0)), 0)
    except (OSError, ValueError):
        return {}
    return doc

def claim_done(path):
    doc = read_claim(path)
    report = Path(str(doc.get("report") or ""))
    if doc.get("status") != "done" or doc.get("verdict") != "PASS" or not report.is_file() or report.is_symlink():
        return {}
    return doc

def invalidate_claim(path):
    """Clear a finished PASS claim that no longer verifies; the next acquire may launch again."""
    if path and read_claim(path).get("status") == "done":
        write_claim(path, {"status": "invalid", "invalidated_at": int(time.time())})

def clear_claim(home, contract_sha256, tree_sha="", base_sha="", artifact_sha256=""):
    """Invalidate a done claim for this candidate under its lock, without waiting on a live peer."""
    try:
        claim_path, fd = acquire_candidate(home, candidate_key(contract_sha256, tree_sha, base_sha, artifact_sha256), blocking=False)
        try:
            if fd is not None:
                invalidate_claim(claim_path)
        finally:
            if fd is not None:
                os.close(fd)
    except OSError:
        return

def rulings_present(home, task):
    """True when the task carries a non-empty ruling or steering note; the PR carry-over check's rule."""
    if not task:
        return False
    for path in (Path(home.data) / task / "rulings.md", Path(home.state) / f"{task}.rulings",
                 Path(home.state) / f"{task}.steering"):
        try:
            if path.is_file() and path.read_text(encoding="utf-8", errors="replace").strip():
                return True
        except OSError:
            return True
    return False

def _rows(path):
    rows = []
    try:
        lines = Path(path).read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return rows
    for line in lines:
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if isinstance(row, dict):
            rows.append(row)
    return rows

def verified_pass(home, report_path, receipt_sha, reader_model, *, contract_sha256, commit_sha, tree_sha,
                  criteria_manifest, assumption_ids, author_families, report_sha256="", receipt_path=""):
    """Verify isolated PASS bytes and their mandatory grades; None when they cannot authorize reuse."""
    import fm_review_policy as policy
    report = Path(str(report_path or ""))
    if not report.is_file() or report.is_symlink() or not _HEX64.fullmatch(receipt_sha or ""):
        return None
    try:
        policy.verify_isolated_pass_artifacts(
            report, receipt_sha, reader_model, expected_report_sha=report_sha256,
            expected_contract_sha=contract_sha256, expected_target_shas=(commit_sha, tree_sha),
            expected_receipt_path=receipt_path,
        )
        verdict, c_grades, a_grades, _ = policy.parse_standalone_report(report, commit_sha, criteria_manifest, assumption_ids)
        policy.verify_mandatory_pass_grades({"criteria_manifest": criteria_manifest}, c_grades)
        covered, _ = policy.check_cross_family_coverage(
            [policy.derive_model_family(reader_model, "reader_model")], author_families)
    except policy.PolicyError:
        return None
    if verdict != "PASS" or not covered:
        return None
    return {"report_path": str(report), "reader_model": reader_model, "skill_receipt_sha256": receipt_sha,
            "session_record_path": receipt_path or str(report.parent / "session-record.jsonl"),
            "criteria_grades": c_grades, "assumption_grades": a_grades}

def pr_review_receipt(home, *, dod_id, contract_sha256, commit_sha, tree_sha, base_sha, criteria_manifest,
                      assumption_ids, author_families):
    """The newest PR review PASS recorded for exactly this candidate, verified, or None."""
    for row in reversed(_rows(Path(home.state) / "review-records.jsonl")):
        if (row.get("kind") != "review" or row.get("verdict") != "PASS" or row.get("repair_lane")
                or row.get("dod_id") != dod_id or row.get("dod_grades_verified") is not True
                or row.get("head") != commit_sha or (row.get("surface_tree_sha") or "") != tree_sha
                or (row.get("base_sha") or "") != base_sha):
            continue
        found = verified_pass(
            home, row.get("report"), str(row.get("skill_receipt_sha256") or ""), str(row.get("reader_model") or ""),
            contract_sha256=contract_sha256, commit_sha=commit_sha, tree_sha=tree_sha,
            criteria_manifest=criteria_manifest, assumption_ids=assumption_ids, author_families=author_families,
            report_sha256=str(row.get("report_sha256") or ""), receipt_path=str(row.get("session_record_path") or ""),
        )
        if found:
            return found
    return None

def claim_receipt(home, claim, *, contract_sha256, commit_sha, tree_sha, criteria_manifest, assumption_ids, author_families):
    """A competing read's finished PASS bytes, when they verify for this candidate."""
    receipt = str(claim.get("skill_receipt_sha256") or "")
    receipt_path = str(claim.get("session_record") or "")
    try:
        sibling = Path(receipt_path) if receipt_path else Path(claim["report"]).parent / "session-record.jsonl"
        sibling_sha = hashlib.sha256(sibling.read_bytes()).hexdigest()
    except (OSError, KeyError):
        return None
    if sibling_sha != receipt:
        return None
    return verified_pass(
        home, claim.get("report"), receipt, str(claim.get("reader_model") or ""),
        contract_sha256=contract_sha256, commit_sha=commit_sha, tree_sha=tree_sha,
        criteria_manifest=criteria_manifest, assumption_ids=assumption_ids, author_families=author_families,
        receipt_path=receipt_path,
    )

_NO_FALLBACK = {"CARRYOVER_STANDING_FAIL", "CARRYOVER_REPORT_TAMPERED", "CARRYOVER_RECEIPT_MISMATCH",
                "CARRYOVER_UNVERIFIED_RECEIPT", "CARRYOVER_MANDATORY_CRITERION_NOT_PASSED"}

def registry_carryover(home, *, dod_id, contract_sha256, tree_sha="", base_sha="", artifact_sha256="", author_families):
    """Run the registry's own exact-candidate carryover check; (payload, status, reason), status "ok" on a pass."""
    import subprocess
    cmd = [sys.executable, str(Path(__file__).resolve().parent / "fm-dod-registry.py"), "verify-carryover",
           "--dod-id", dod_id, "--contract-sha256", contract_sha256,
           "--author-families", ",".join(author_families), "--json"]
    if artifact_sha256:
        cmd += ["--artifact-sha256", artifact_sha256]
    else:
        cmd += ["--surface-tree-sha", tree_sha]
        if base_sha:
            cmd += ["--base-sha", base_sha]
    env = home.env() if hasattr(home, "env") else {**os.environ, "FM_HOME": str(home.home)}
    done = subprocess.run(cmd, capture_output=True, text=True, check=False, env=env)
    try:
        payload = json.loads(done.stdout)
    except ValueError:
        return None, "error", (done.stderr or done.stdout).strip()[:200]
    if done.returncode == 0 and payload.get("ok") is True:
        return payload, "ok", ""
    return None, str(payload.get("code") or "error"), str(payload.get("message") or "")[:200]

def revalidate_standalone(home, *, dod_id, contract_sha256, commit_sha="", tree_sha="", base_sha="", artifact_sha256="",
                          criteria_manifest, assumption_ids, author_families, claim_path="", task_id=""):
    """After the candidate lock: the ledger PASS, else a verified PR-first read, else a peer's finished read."""
    if rulings_present(home, task_id):
        invalidate_claim(claim_path)
        return {}
    common = dict(contract_sha256=contract_sha256, criteria_manifest=criteria_manifest,
                  assumption_ids=assumption_ids, author_families=author_families)
    if artifact_sha256:
        payload, code, _ = registry_carryover(home, dod_id=dod_id, contract_sha256=contract_sha256, artifact_sha256=artifact_sha256, author_families=author_families)
        if payload:
            return {"registry": payload}
        if code in _NO_FALLBACK:
            invalidate_claim(claim_path)
        return {}
    payload, code, _ = registry_carryover(home, dod_id=dod_id, contract_sha256=contract_sha256, tree_sha=tree_sha, base_sha=base_sha, author_families=author_families)
    if payload:
        return {"registry": payload}
    if code in _NO_FALLBACK:
        invalidate_claim(claim_path)
        return {}
    found = pr_review_receipt(home, dod_id=dod_id, commit_sha=commit_sha, tree_sha=tree_sha, base_sha=base_sha, **common)
    if not found and claim_path:
        claim = claim_done(claim_path)
        if claim:
            found = claim_receipt(home, claim, **{**common, "commit_sha": commit_sha, "tree_sha": tree_sha})
            if not found:
                invalidate_claim(claim_path)
    return {"evidence": found} if found else {}


PACK_REQUIRED_FILES = ("pr.diff", "contract.md", "ci-evidence.md", "dod-items.txt", "target.md")


def verify_pack_inputs_atomic(review_dir: Path):
    """Verify every required review pack file exists as a regular non-symlink readable non-empty file."""
    missing = []
    for name in PACK_REQUIRED_FILES:
        p = review_dir / name
        try:
            st = os.lstat(str(p))
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode) or st.st_size <= 0:
                missing.append(name)
                continue
            if not p.read_text(encoding="utf-8").strip():
                missing.append(name)
        except (OSError, UnicodeError):
            missing.append(name)
    return f"review pack incomplete before launch: {', '.join(missing)}" if missing else None


def has_identical_session_or_verdict(side, sha, contract_sha, model_id, reask):
    """Prevent launching a redundant review session over an identical (head_sha, contract_sha256)."""
    if reask:
        return None
    attempts = (side.head(sha).get("attempts") or {})
    if any(isinstance(att, dict) and att.get("state") == "requested" for att in attempts.values()):
        return "this candidate already has an in-flight review"
    if contract_sha:
        prev = attempts.get(model_id)
        if (
            isinstance(prev, dict)
            and prev.get("contract_sha256") == contract_sha
            and prev.get("state") in ("recorded", "passed", "failed")
        ):
            return "an identical review session for this head and contract is already recorded"
    return None
