#!/usr/bin/env python3
"""Universal immutable Definition-of-Done contract and isolated assessment outcome registry.

Usage:
  fm-dod-registry.py register --dod-id ID --contract PATH --stage STAGE --repo REPO
    --task-id ID --approved-by WHO [--linear-id ID] [--capability-ids CSV] [--slice-id ID]
    [--reviewer-model MODEL] [--session KEY] [--supersedes-dod-id ID]
    [--ack-tracked-ledger] [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]
  fm-dod-registry.py resume (--session KEY | --task-id ID --stage STAGE) [--pointer] [--json]
  fm-dod-registry.py resolve DOD_ID [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]
  fm-dod-registry.py record-outcome --dod-id ID --verdict PASS|FAIL|BLOCKED|UNVERIFIED
    --repo REPO --commit-sha SHA --surface-tree-sha SHA
    --reader-model MODEL --author-families CSV_OR_JSON --skill-receipt-sha256 SHA64
    [--isolated|--no-isolated] [--round N] [--pr-url URL] [--v3-evidence-receipt-sha SHA]
    [--criteria-grades JSON] [--assumption-grades JSON] [--failure-fingerprints JSON_OR_CSV]
    [--regression-fixture-path PATH] [--override-reason TEXT] [--report-path PATH]
    [--diff-path PATH] [--serialize-fixture] [--max-fixtures N] [--max-bytes N]
    [--retention-days N] [--ack-tracked-ledger]
    [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]
  fm-dod-registry.py verify-carryover (--dod-id ID | --contract-sha256 SHA64)
    (--surface-tree-sha SHA | --repo-root PATH --commit REV)
    [--author-families CSV_OR_JSON] [--scope home|repo] [--repo-root PATH]
    [--registry PATH] [--json]
  fm-dod-registry.py prune-fixtures [--max-fixtures N] [--max-bytes N] [--retention-days N]
    [--retire-settled] [--settled-pr URL]... [--ack-tracked-ledger]
    [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]
  fm-dod-registry.py settle (--pr-url URL | --dod-id ID) [--ack-tracked-ledger]
    [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]
  fm-dod-registry.py render [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys

BIN = Path(__file__).resolve().parent
if str(BIN) not in sys.path:
    sys.path.insert(0, str(BIN))

import fm_dod_store as store  # noqa: E402
import fm_dod_intake as intake  # noqa: E402
import fm_review_policy as policy  # noqa: E402

REPO = BIN.parent
CHECK_CONTRACT = REPO / "skills" / "define-done-and-grading" / "scripts" / "check_contract.py"
SCHEMA_VERSION = store.SCHEMA_VERSION
FIXTURE_SCHEMA_VERSION = store.FIXTURE_SCHEMA_VERSION
VALID_STAGES = store.VALID_STAGES
VALID_VERDICTS = store.VALID_VERDICTS
RegistryError = store.RegistryError
register_contract = store.register_contract
resolve_registered = store.resolve_registered
record_outcome = store.record_outcome
verify_carryover = store.verify_carryover


def derive_model_family(model_id: str) -> str:
    try:
        return policy.derive_model_family(model_id, "reader_model")
    except policy.PolicyError as exc:
        raise RegistryError("INVALID_MODEL", str(exc), 2) from exc


def parse_csv_or_json_list(raw: str | None) -> list[str]:
    if not raw or not raw.strip():
        return []
    s = raw.strip()
    if s.startswith("["):
        try:
            parsed = json.loads(s)
        except ValueError as exc:
            raise RegistryError("INVALID_INPUT", f"expected JSON list or CSV, got invalid JSON: {exc}", 2) from exc
        if not isinstance(parsed, list) or any(not isinstance(x, str) for x in parsed):
            raise RegistryError("INVALID_INPUT", "JSON list must contain strings only", 2)
        return [x.strip() for x in parsed if x.strip()]
    return [part.strip() for part in s.split(",") if part.strip()]


def parse_json_dict(raw: str | None, field_name: str) -> dict[str, str]:
    if not raw or not raw.strip():
        return {}
    try:
        parsed = json.loads(raw)
    except ValueError as exc:
        raise RegistryError("INVALID_INPUT", f"{field_name} must be a JSON object: {exc}", 2) from exc
    if not isinstance(parsed, dict):
        raise RegistryError("INVALID_INPUT", f"{field_name} must be a JSON object", 2)
    return {str(k): str(v) for k, v in parsed.items()}


def run_check_contract_export(contract_path: Path, repo_root: Path | None) -> dict:
    """Invoke the sole canonical contract parser/validator in export JSON mode."""
    if not CHECK_CONTRACT.is_file():
        raise RegistryError("CHECK_CONTRACT_MISSING", f"check_contract.py missing at {CHECK_CONTRACT}", 2)
    cmd = [sys.executable, str(CHECK_CONTRACT), str(contract_path), "--stage", "export", "--json"]
    if repo_root is not None:
        cmd.extend(["--repo-root", str(repo_root)])
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    try:
        payload = json.loads(proc.stdout)
    except ValueError as exc:
        detail = (proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}")[:300]
        raise RegistryError("CONTRACT_CHECK_ERROR", f"check_contract.py --stage export failed to emit JSON: {detail}", 1) from exc
    if proc.returncode != 0 or not isinstance(payload, dict) or payload.get("ok") is not True:
        issues = payload.get("issues", []) if isinstance(payload, dict) else []
        errs = [f"{i.get('code')}: {i.get('message')}" for i in issues if i.get("severity") == "error"]
        summary = "; ".join(errs[:5]) if errs else f"exit {proc.returncode}"
        raise RegistryError("CONTRACT_EXPORT_INVALID", f"check_contract.py --stage export rejected {contract_path}: {summary}", 1)
    return payload


def cmd_register(args) -> dict:
    if not store.DOD_ID_RE.fullmatch(args.dod_id):
        raise RegistryError("INVALID_INPUT", f"invalid --dod-id '{args.dod_id}'", 2)
    if args.stage not in VALID_STAGES:
        raise RegistryError("INVALID_INPUT", f"invalid --stage '{args.stage}'", 2)
    if args.supersedes_dod_id and not store.DOD_ID_RE.fullmatch(args.supersedes_dod_id):
        raise RegistryError("INVALID_INPUT", f"invalid --supersedes-dod-id '{args.supersedes_dod_id}'", 2)

    src_arg = Path(args.contract)
    raw_bytes = store.read_regular_file_bytes(src_arg, "contract")
    src_path = src_arg.resolve()
    repo_root_path = Path(args.repo_root).resolve() if args.repo_root else None

    exported = run_check_contract_export(src_path, repo_root_path)
    criteria_manifest = list(exported.get("criteria_manifest") or [])
    assumptions = list(exported.get("assumptions") or [])
    cr = exported.get("contract_review") or {}
    review_exit = str(cr.get("exit") or "")
    doc_reviewer = str(cr.get("reviewer") or "")

    if not criteria_manifest:
        raise RegistryError("CONTRACT_EXPORT_INVALID", "contract has zero parsed DoD criteria", 1)
    if review_exit == "pending" or not review_exit:
        raise RegistryError("CONTRACT_EXPORT_INVALID", "Contract Review Exit is pending or missing", 1)
    if exported.get("contract_sha256") != hashlib.sha256(raw_bytes).hexdigest():
        raise RegistryError("CONTRACT_DRIFT_UNREGISTERED", "checked bytes differ from the contract read for adoption")
    if not exported.get("intent_complete"):
        raise RegistryError("INTENT_MISSING", "include the original ## Request and binding ## Context")
    if args.reviewer_model and doc_reviewer and args.reviewer_model != doc_reviewer:
        raise RegistryError("REVIEWER_MISMATCH", "reviewer disagrees with the contract")

    registered = store.register_contract(
        dod_id=args.dod_id,
        contract_path=src_path,
        raw_bytes=raw_bytes,
        stage=args.stage,
        repo=args.repo,
        criteria_manifest=criteria_manifest,
        assumptions=assumptions,
        review_exit=review_exit,
        doc_reviewer=doc_reviewer,
        reviewer_model=args.reviewer_model or "",
        approved_by=args.approved_by or "",
        supersedes_dod_id=args.supersedes_dod_id or "",
        linear_id=args.linear_id or "",
        task_id=args.task_id or "",
        capability_ids=parse_csv_or_json_list(args.capability_ids),
        slice_id=args.slice_id or "",
        disposition=cr.get("intake", ""),
        session=args.session,
        scope=args.scope,
        repo_root=args.repo_root,
        registry_override=args.registry,
        ack_tracked_ledger=bool(args.ack_tracked_ledger),
    )
    return {**registered, "confirmation": exported["confirmation"]}


def cmd_resolve(args) -> dict:
    if not store.DOD_ID_RE.fullmatch(args.dod_id):
        raise RegistryError("INVALID_INPUT", f"invalid dod_id '{args.dod_id}'", 2)
    hdir, repo_root_path, _, reg_path, _ = store._prepare_store_ctx(
        args.scope, args.repo_root, args.registry, None,
    )
    with store._acquire_custody_locks(hdir, reg_path, exclusive=False, use_state_lock=(args.scope != "repo")) as (_, dfd):
        rows = store.read_all_rows(dfd)
        reg = store.resolve_registered(rows, args.dod_id, repo_root=repo_root_path, registry_path=reg_path, historical=args.historical)
        assessments = [
            r for r in rows
            if r.get("event") == "assessed" and r.get("dod_id") == args.dod_id
            and r.get("contract_sha256") == reg["contract_sha256"]
        ]
    return {
        "ok": True,
        "record": reg,
        "latest_assessment": assessments[-1] if assessments else None,
        "assessment_count": len(assessments),
        "registry_path": str(reg_path),
    }


def cmd_record_outcome(args) -> dict:
    if not store.DOD_ID_RE.fullmatch(args.dod_id):
        raise RegistryError("INVALID_INPUT", f"invalid --dod-id '{args.dod_id}'", 2)
    if args.verdict not in VALID_VERDICTS:
        raise RegistryError("INVALID_INPUT", f"invalid --verdict '{args.verdict}'", 2)
    if args.commit_sha and not store.HEX_SHA_RE.fullmatch(args.commit_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--commit-sha must be a 40- or 64-hex commit SHA", 2)
    if args.base_sha and not store.HEX_SHA_RE.fullmatch(args.base_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--base-sha must be a 40- or 64-hex commit SHA", 2)
    if args.artifact_sha256:
        if args.commit_sha or args.base_sha or args.pr_url or not store.HEX_SHA64_RE.fullmatch(args.artifact_sha256):
            raise RegistryError("INVALID_INPUT", "an artifact needs a SHA256 and no Git or PR binding", 2)
    elif not store.HEX_SHA_RE.fullmatch(args.surface_tree_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--surface-tree-sha must be a 40- or 64-hex Git tree SHA", 2)
    if not store.HEX_SHA64_RE.fullmatch(args.skill_receipt_sha256.lower()):
        raise RegistryError("INVALID_INPUT", "--skill-receipt-sha256 must be a 64-hex sha256 digest", 2)
    if args.v3_evidence_receipt_sha and not store.HEX_SHA64_RE.fullmatch(args.v3_evidence_receipt_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--v3-evidence-receipt-sha must be a 64-hex sha256 digest", 2)
    if args.round < 1:
        raise RegistryError("INVALID_INPUT", "--round must be >= 1", 2)

    return store.record_outcome(
        dod_id=args.dod_id,
        verdict=args.verdict,
        repo=args.repo,
        commit_sha=args.commit_sha or "",
        base_sha=args.base_sha or "",
        surface_tree_sha=args.surface_tree_sha,
        artifact_sha256=args.artifact_sha256,
        reader_model=args.reader_model,
        author_families=parse_csv_or_json_list(args.author_families),
        isolated=bool(args.isolated),
        skill_receipt_sha256=args.skill_receipt_sha256,
        round_num=args.round,
        criteria_grades=parse_json_dict(args.criteria_grades, "--criteria-grades"),
        assumption_grades=parse_json_dict(args.assumption_grades, "--assumption-grades"),
        failure_fingerprints=parse_csv_or_json_list(args.failure_fingerprints),
        pr_url=args.pr_url or "",
        v3_evidence_receipt_sha=args.v3_evidence_receipt_sha or "",
        regression_fixture_path=args.regression_fixture_path or "",
        override_reason=args.override_reason or "",
        report_path=args.report_path or "",
        diff_path=args.diff_path or "",
        serialize_fixture=bool(args.serialize_fixture),
        scope=args.scope,
        repo_root=args.repo_root,
        registry_override=args.registry,
        max_fixtures=args.max_fixtures,
        max_bytes=args.max_bytes,
        retention_days=args.retention_days,
        ack_tracked_ledger=bool(args.ack_tracked_ledger),
    )


def cmd_verify_carryover(args) -> dict:
    if not args.dod_id and not args.contract_sha256:
        raise RegistryError("INVALID_INPUT", "supply --dod-id or --contract-sha256", 2)
    if args.contract_sha256 and not store.HEX_SHA64_RE.fullmatch(args.contract_sha256.lower()):
        raise RegistryError("INVALID_INPUT", "--contract-sha256 must be a 64-hex sha256 digest", 2)
    if args.base_sha and not store.HEX_SHA_RE.fullmatch(args.base_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--base-sha must be a 40- or 64-hex commit SHA", 2)
    tree_sha = (args.surface_tree_sha or "").lower()
    if args.artifact_sha256:
        if tree_sha or args.commit or args.base_sha or not store.HEX_SHA64_RE.fullmatch(args.artifact_sha256):
            raise RegistryError("INVALID_INPUT", "an artifact needs a SHA256 and no Git binding", 2)
    elif not tree_sha:
        if not args.repo_root or not args.commit:
            raise RegistryError("INVALID_INPUT", "supply --surface-tree-sha or both --repo-root and --commit", 2)
    elif not store.HEX_SHA_RE.fullmatch(tree_sha):
        raise RegistryError("INVALID_INPUT", "--surface-tree-sha must be a 40- or 64-hex Git tree SHA", 2)
    author_families = parse_csv_or_json_list(args.author_families)
    if not author_families:
        raise RegistryError(
            "CARRYOVER_AUTHOR_FAMILIES_MISSING",
            "verify-carryover requires non-empty --author-families to prove cross-family independence",
            1,
        )
    return store.verify_carryover(
        dod_id=args.dod_id or "",
        contract_sha256=args.contract_sha256 or "",
        surface_tree_sha=tree_sha,
        artifact_sha256=args.artifact_sha256,
        base_sha=args.base_sha or "",
        commit=args.commit or "",
        author_families=author_families,
        scope=args.scope,
        repo_root=args.repo_root,
        registry_override=args.registry,
    )


def cmd_prune_fixtures(args) -> dict:
    return store.prune_regression_fixtures(
        scope=args.scope,
        repo_root=args.repo_root,
        registry_override=args.registry,
        max_fixtures=args.max_fixtures,
        max_bytes=args.max_bytes,
        retention_days=args.retention_days,
        retire_settled=bool(args.retire_settled),
        settled_prs=set(args.settled_pr or ()),
        ack_tracked_ledger=bool(args.ack_tracked_ledger),
    )


def cmd_settle(args) -> dict:
    return store.settle_entry(
        pr_url=args.pr_url or "",
        dod_id=args.dod_id or "",
        scope=args.scope,
        repo_root=args.repo_root,
        registry_override=args.registry,
        ack_tracked_ledger=bool(args.ack_tracked_ledger),
    )


def cmd_render(args) -> dict:
    hdir, repo_root_path, _, reg_path, _ = store._prepare_store_ctx(
        args.scope, args.repo_root, args.registry, None,
    )
    with store._acquire_custody_locks(hdir, reg_path, exclusive=False, use_state_lock=(args.scope != "repo")) as (_, dfd):
        rows = store.read_all_rows(dfd)
    regs = [r for r in rows if r.get("event") == "registered"]
    outcomes_by_dod: dict[str, list[dict]] = {}
    for r in rows:
        if r.get("event") == "assessed":
            outcomes_by_dod.setdefault(r["dod_id"], []).append(r)

    items = []
    for reg in regs:
        dod_id = reg["dod_id"]
        cpath = store.resolve_contract_disk_path(reg["contract_path"], repo_root=repo_root_path, registry_path=reg_path)
        try:
            actual_sha = hashlib.sha256(store.read_regular_file_bytes(cpath, dod_id)).hexdigest()
            drift = "clean" if actual_sha == reg["contract_sha256"] else "CONTRACT_DRIFT_UNREGISTERED"
        except RegistryError:
            drift = "CONTRACT_DRIFT_UNREGISTERED"
        outs = outcomes_by_dod.get(dod_id, [])
        latest = outs[-1] if outs else None
        fixtures = [o["regression_fixture_path"] for o in outs if o.get("regression_fixture_path")]
        overrides = [o["override_reason"] for o in outs if o.get("override_reason")]
        latest_verdict = "UNASSESSED"
        if latest:
            latest_verdict = f"{latest['verdict']} (overridden)" if latest.get("override_reason") else latest["verdict"]
        items.append({
            "dod_id": dod_id,
            "repo": (reg.get("work_ref") or {}).get("repo", ""),
            "stage": reg.get("stage", ""),
            "contract_sha256": reg["contract_sha256"],
            "contract_status": drift,
            "criteria_count": len(reg.get("criteria_manifest") or []),
            "latest_verdict": latest_verdict,
            "latest_tree_sha": (latest.get("target_binding") or {}).get("surface_tree_sha", "") if latest else "",
            "latest_reader": (latest.get("reviewer_receipt") or {}).get("reader_model", "") if latest else "",
            "assessments": len(outs),
            "regression_fixtures": fixtures,
            "overrides": overrides,
        })
    return {"ok": True, "schema_version": SCHEMA_VERSION, "registry_path": str(reg_path), "items": items}


def render_markdown(data: dict) -> str:
    lines = [
        "# DoD Contract & Outcome Registry",
        "",
        f"Ledger: `{data['registry_path']}` (`{data['schema_version']}`)",
        "",
        "| DOD-ID | Repo | Stage | Contract | Latest Verdict | Tree SHA | Reader | Fixtures | Overrides |",
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for it in data["items"]:
        tree = it["latest_tree_sha"][:12] if it["latest_tree_sha"] else "-"
        reader = it["latest_reader"] or "-"
        lines.append(
            f"| `{it['dod_id']}` | {it['repo'] or '-'} | {it['stage']} | {it['contract_status']} | "
            f"{it['latest_verdict']} | `{tree}` | {reader} | {len(it['regression_fixtures'])} | {len(it['overrides'])} |"
        )
    return "\n".join(lines) + "\n"


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    def add_common(p):
        p.add_argument("--scope", choices=("home", "repo"), default="home")
        p.add_argument("--repo-root", default=None)
        p.add_argument("--registry", default=None)
        p.add_argument("--json", action="store_true")

    p_reg = sub.add_parser("register", help="Validate via check_contract.py --stage export and register immutable contract.")
    add_common(p_reg)
    p_reg.add_argument("--dod-id", required=True)
    p_reg.add_argument("--contract", required=True)
    p_reg.add_argument("--stage", required=True, choices=VALID_STAGES)
    p_reg.add_argument("--repo", required=True)
    p_reg.add_argument("--linear-id", default="")
    p_reg.add_argument("--task-id", default="")
    p_reg.add_argument("--capability-ids", default="")
    p_reg.add_argument("--slice-id", default="")
    p_reg.add_argument("--reviewer-model", default="")
    p_reg.add_argument("--approved-by", default="")
    p_reg.add_argument("--supersedes-dod-id", default="")
    p_reg.add_argument("--session", default="", help="Bind interactive work to a persistent session key.")
    p_reg.add_argument("--ack-tracked-ledger", action="store_true")

    p_res = sub.add_parser("resolve", help="Resolve DOD-ID and fail closed with CONTRACT_DRIFT_UNREGISTERED on 1-byte drift.")
    add_common(p_res)
    p_res.add_argument("dod_id")
    p_res.add_argument("--historical", action="store_true", help="Audit a prior revision, not authority to execute.")

    resume = sub.add_parser("resume", help="Recover and print the current adopted contract, not a summary.")
    add_common(resume)
    owner = resume.add_mutually_exclusive_group(required=True)
    owner.add_argument("--session")
    owner.add_argument("--task-id")
    resume.add_argument("--stage", choices=VALID_STAGES)
    resume.add_argument("--repo")
    resume.add_argument("--dod-id")
    resume.add_argument("--contract-sha256")
    resume.add_argument("--pointer", action="store_true")

    p_rec = sub.add_parser("record-outcome", help="Append isolated assess-done-and-grade outcome row and auto-serialize failure/override fixtures.")
    add_common(p_rec)
    p_rec.add_argument("--dod-id", required=True)
    p_rec.add_argument("--verdict", required=True, choices=VALID_VERDICTS)
    p_rec.add_argument("--repo", required=True)
    p_rec.add_argument("--commit-sha", default="")
    p_rec.add_argument("--base-sha", default="")
    target = p_rec.add_mutually_exclusive_group(required=True)
    target.add_argument("--surface-tree-sha", default="")
    target.add_argument("--artifact-sha256", default="")
    p_rec.add_argument("--pr-url", default="")
    p_rec.add_argument("--v3-evidence-receipt-sha", default="")
    p_rec.add_argument("--reader-model", required=True)
    p_rec.add_argument("--author-families", default="")
    p_rec.add_argument("--isolated", action=argparse.BooleanOptionalAction, default=True)
    p_rec.add_argument("--skill-receipt-sha256", required=True)
    p_rec.add_argument("--round", type=int, default=1)
    p_rec.add_argument("--criteria-grades", default="{}")
    p_rec.add_argument("--assumption-grades", default="{}")
    p_rec.add_argument("--failure-fingerprints", default="")
    p_rec.add_argument("--regression-fixture-path", default="")
    p_rec.add_argument("--override-reason", default="")
    p_rec.add_argument("--report-path", default="")
    p_rec.add_argument("--diff-path", default="")
    p_rec.add_argument("--serialize-fixture", action="store_true")
    p_rec.add_argument("--max-fixtures", type=int, default=None)
    p_rec.add_argument("--max-bytes", type=int, default=None)
    p_rec.add_argument("--retention-days", type=int, default=None)
    p_rec.add_argument("--ack-tracked-ledger", action="store_true")

    p_cov = sub.add_parser("verify-carryover", help="Verify an exact (contract_sha256, surface_tree_sha) isolated PASS for zero-duplicate PR carry-over.")
    add_common(p_cov)
    p_cov.add_argument("--dod-id", default="")
    p_cov.add_argument("--contract-sha256", default="")
    p_cov.add_argument("--surface-tree-sha", default="")
    p_cov.add_argument("--artifact-sha256", default="")
    p_cov.add_argument("--base-sha", default="")
    p_cov.add_argument("--commit", default="")
    p_cov.add_argument("--author-families", default="")

    p_prune = sub.add_parser("prune-fixtures", help="Prune orphan fixtures safely under Lock 1->2 and optionally retire settled historical fixtures.")
    add_common(p_prune)
    p_prune.add_argument("--max-fixtures", type=int, default=None)
    p_prune.add_argument("--max-bytes", type=int, default=None)
    p_prune.add_argument("--retention-days", type=int, default=None)
    p_prune.add_argument("--retire-settled", action="store_true")
    p_prune.add_argument("--settled-pr", action="append", default=[])
    p_prune.add_argument("--ack-tracked-ledger", action="store_true")

    p_settle = sub.add_parser("settle", help="Record an append-only PR or DOD settlement marker in dod-registry.jsonl.")
    add_common(p_settle)
    p_settle.add_argument("--pr-url", default="")
    p_settle.add_argument("--dod-id", default="")
    p_settle.add_argument("--ack-tracked-ledger", action="store_true")

    p_ren = sub.add_parser("render", help="Render deterministic receipt-computed DoD registry status table.")
    add_common(p_ren)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    handlers = {
        "register": cmd_register,
        "resolve": cmd_resolve,
        "resume": intake.resume,
        "record-outcome": cmd_record_outcome,
        "verify-carryover": cmd_verify_carryover,
        "prune-fixtures": cmd_prune_fixtures,
        "settle": cmd_settle,
        "render": cmd_render,
    }
    try:
        result = handlers[args.command](args)
    except RegistryError as exc:
        if args.json:
            print(json.dumps({"ok": False, "code": exc.code, "message": str(exc)}, separators=(",", ":")))
        else:
            print(f"error: {exc.code}: {exc}", file=sys.stderr)
        return exc.exit_code

    if args.json:
        print(json.dumps(result, separators=(",", ":"), sort_keys=True))
    elif args.command == "render":
        sys.stdout.write(render_markdown(result))
    elif args.command == "register":
        rec = result["record"]
        print("registered:", intake.confirmation(rec))
        for criterion in result["confirmation"]:
            print(f"{criterion['id']}: {criterion['outcome']} Evidence: {criterion['evidence']}")
        print("Confirm the outcome and required evidence before execution.")
    elif args.command == "resume":
        print("Active DoD:", intake.confirmation(result["record"]))
        if args.pointer:
            print("Read before continuing:", intake.resume_command(result, args))
        else:
            sys.stdout.write(result["contract"])
    elif args.command == "resolve":
        rec = result["record"]
        print(f"resolved: {rec['dod_id']} sha256={rec['contract_sha256']} path={rec['contract_path']}")
    elif args.command == "record-outcome":
        rec = result["record"]
        extra = f" fixture={rec['regression_fixture_path']}" if rec.get("regression_fixture_path") else ""
        print(f"assessed: {rec['dod_id']} verdict={rec['verdict']} tree={rec['target_binding']['surface_tree_sha'][:12]}{extra}")
    elif args.command == "verify-carryover":
        print(
            f"carryover: PASS dod_id={result['dod_id']} tree={result['surface_tree_sha'][:12]} "
            f"reader={result['reader_model']} receipt={result['skill_receipt_sha256'][:12]}"
        )
    elif args.command == "prune-fixtures":
        print(
            f"pruned: orphans={len(result['orphans_removed'])} retired={len(result['retired_fixtures'])} "
            f"protected={result['protected_count']}"
        )
    elif args.command == "settle":
        rec = result["record"]
        print(f"settled: pr={rec['pr_url'] or '-'} dod_id={rec['dod_id'] or '-'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
