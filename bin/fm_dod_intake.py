"""Admission and current-task decisions over the existing DoD registry rows."""

from __future__ import annotations

import re
import shlex
import sys
from pathlib import Path

import fm_review_policy as policy


class RegistryError(Exception):
    """Typed registry/custody error with machine code and exit status."""

    def __init__(self, code: str, message: str, exit_code: int = 1):
        super().__init__(message)
        self.code, self.exit_code = code, exit_code


def _named(value: str) -> bool:
    return isinstance(value, str) and value.strip().lower() not in {
        '', 'none', 'unknown', 'not run', 'pending', 'n/a', 'unresolved', 'tbd', 'self',
    } and not value.strip().startswith('<')


def validate_adoption(adoption: dict) -> None:
    if not _named(adoption.get('approved_by')):
        raise RegistryError('DOD_NOT_ADOPTED', 'record the actual adopting authority with --approved-by')
    disposition = re.fullmatch(r'(clear|review|unresolved) - (.+)', adoption.get('intake') or '')
    if not disposition or not _named(disposition[2]):
        raise RegistryError('INTAKE_REQUIRED', 'supply one Intake: clear, review or unresolved followed by " - reason"')
    decision, result = disposition[1], adoption.get('contract_review_exit')
    if decision == 'unresolved':
        raise RegistryError('INTAKE_UNRESOLVED', 'resolve material acceptance choices with the owner before adoption')
    if decision == 'clear' and result == 'NOT RUN':
        return
    if result != 'pass' or not _named(adoption.get('reviewer_model')):
        raise RegistryError('CONTRACT_REVIEW_REQUIRED', 'record an independent pass and reviewer before adoption')
    try:
        family = policy.derive_model_family(adoption['reviewer_model'])
    except policy.PolicyError as exc:
        raise RegistryError(exc.code, str(exc), exc.exit_code) from exc
    if family == 'unknown' or adoption['reviewer_model'] == adoption['approved_by']:
        raise RegistryError('CONTRACT_REVIEW_REQUIRED', 'identify the independent reviewer model, not the adopter')


def _registrations(rows: list[dict], task: str, stage: str):
    return [r for r in rows if r.get('event') == 'registered' and r.get('stage') == stage
            and r.get('work_ref', {}).get('task_id') == task]


def _session_head(rows: list[dict], session: str) -> dict | None:
    for row in reversed(rows):
        if row.get('session') == session:
            if row.get('event') == 'pr-settled':
                return None
            if row.get('event') == 'registered':
                return row
    return None


def validate_registration(rows: list[dict], row: dict) -> None:
    """Compare and append under one exclusive registry lock. Never infer an amendment."""
    ref, did, stage = row['work_ref'], row['dod_id'], row['stage']
    if not _named(ref['task_id']) or not _named(ref['repo']):
        raise RegistryError('INVALID_INPUT', 'adoption requires --task-id and --repo', 2)
    validate_adoption(row['adoption'])
    if not any(card['tier'] == 'mandatory' for card in row['criteria_manifest']):
        raise RegistryError('CONTRACT_EXPORT_INVALID', 'adoption requires at least one mandatory outcome')
    prior = _registrations(rows, ref['task_id'], stage)
    parent = row['adoption']['supersedes_dod_id']
    if parent:
        if not prior or prior[-1]['dod_id'] != parent or prior[-1]['work_ref']['repo'] != ref['repo']:
            raise RegistryError('DOD_WRONG_PREDECESSOR', 'supersede the current registered ID for this task, repo and stage')
        match = re.fullmatch(r'(.+)-r([1-9][0-9]*)', parent)
        expected = f'{match[1]}-r{int(match[2]) + 1}' if match else f'{parent}-r2'
        if did != expected:
            raise RegistryError('DOD_BAD_REVISION', f'next immutable revision must be {expected}')
        if prior[-1].get('session') and row.get('session') != prior[-1]['session']:
            raise RegistryError('DOD_SESSION_MISMATCH', 'amend in the original interactive session')
    elif prior or (re.search(r'-r[0-9]+$', did) and not did.endswith('-r1')):
        raise RegistryError('DOD_AMENDMENT_REQUIRED', 'start at -r1 or name the current --supersedes-dod-id')
    if session := row.get('session'):
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', session):
            raise RegistryError('INVALID_INPUT', 'use a stable letters/digits/dot/dash/underscore session key', 2)
        active = _session_head(rows, session)
        if active and active['dod_id'] != parent:
            raise RegistryError('DOD_SESSION_BUSY', f"{session} already governs {active['dod_id']}; settle it or use a distinct session")


def require_current(rows: list[dict], reg: dict) -> None:
    ref = reg.get('work_ref') or {}
    if not ref.get('task_id') or not ref.get('repo') or not reg.get('criteria_manifest') or not reg.get('stage'):
        raise RegistryError('DOD_NOT_ADOPTED', 'missing work or criterion binding; adopt a linked revision')
    validate_adoption(reg.get('adoption') or {})
    lineage = _registrations(rows, ref['task_id'], reg['stage'])
    if lineage[-1]['dod_id'] != reg['dod_id']:
        raise RegistryError('DOD_SUPERSEDED', f"{reg['dod_id']} superseded by {lineage[-1]['dod_id']}")
    if any(new['adoption'].get('supersedes_dod_id') != old['dod_id'] or new['work_ref']['repo'] != old['work_ref']['repo']
           for old, new in zip(lineage, lineage[1:])):
        raise RegistryError('REGISTRY_CORRUPT', 'conflicting registrations for this task and stage')


def resume(args) -> dict:
    """Resolve exactly one binding. Return the same bytes that passed digest verification."""
    import fm_dod_store as store

    home, root, _, path, _ = store._prepare_store_ctx(args.scope, args.repo_root, args.registry, None)
    with store._acquire_custody_locks(home, path, use_state_lock=args.scope != 'repo') as (_, fd):
        rows = store.read_all_rows(fd)
        if args.session:
            active = _session_head(rows, args.session)
        else:
            if not args.stage:
                raise RegistryError('INVALID_INPUT', 'resume --task-id requires --stage', 2)
            candidates = _registrations(rows, args.task_id, args.stage)
            active = candidates[-1] if candidates else None
        if not active:
            raise RegistryError('DOD_NOT_REGISTERED', 'no active adoption for this session or task and stage; do not resume from a summary')
        reg = store.resolve_registered(rows, active['dod_id'], root, path, include_body=not (args.pointer or args.json))
        if reg['work_ref'] != active['work_ref'] or reg.get('session') != active.get('session') or reg['stage'] != active['stage']:
            raise RegistryError('REGISTRY_CORRUPT', 'conflicting task, session or stage for the same ID')
        if args.contract_sha256 and args.contract_sha256 != reg['contract_sha256']:
            raise RegistryError('CONTRACT_DRIFT_UNREGISTERED', 'pinned bytes do not match the adopted contract')
        if (reg.get('session') and _session_head(rows, reg['session']) != active) or any(
            expected and expected != actual for expected, actual in (
                (args.dod_id, reg['dod_id']),
                (args.repo, reg['work_ref']['repo']), (args.stage, reg['stage']),
            )
        ):
            raise RegistryError('DOD_BINDING_MISMATCH', 'expected task reference does not match the current adoption')
        result = {'ok': True, 'record': reg, 'registry_path': str(path)}
        if 'body' in reg:
            result['contract'] = reg.pop('body')
        return result


def confirmation(reg: dict) -> str:
    criteria = ', '.join(item['id'] for item in reg['criteria_manifest'])
    return (f"{reg['dod_id']} task={reg['work_ref']['task_id']} stage={reg['stage']} "
            f"sha256={reg['contract_sha256']} criteria={criteria} path={reg.get('resolved_contract_path', reg['contract_path'])}")


def resume_command(result: dict, args) -> str:
    reg = result['record']
    owner = ['--session', args.session] if args.session else ['--task-id', args.task_id]
    scope = ['--scope', 'repo', '--repo-root', str(Path(args.repo_root).resolve())] if args.scope == 'repo' else []
    return shlex.join([sys.executable, str(Path(sys.argv[0]).resolve()), 'resume', *owner, *scope,
                       '--registry', result['registry_path'], '--stage', reg['stage'], '--dod-id', reg['dod_id'],
                       '--contract-sha256', reg['contract_sha256']])


def verify_session_grade(rows: list[dict], reg: dict) -> None:
    active = _session_head(rows, reg['session'])
    if not active or active['dod_id'] != reg['dod_id']:
        raise RegistryError('DOD_BINDING_MISMATCH', 'cannot settle an inactive adoption')
    last = next((r for r in reversed(rows) if r.get('event') == 'assessed' and r.get('dod_id') == reg['dod_id']), None)
    if not last or last.get('verdict') != 'PASS':
        raise RegistryError('DOD_UNGRADED', 'obtain an independent PASS for the current adoption before settling')
    target, receipt = last['target_binding'], last['reviewer_receipt']
    artifact = target.get('artifact_sha256', '')
    try:
        policy.qualify_carryover_passes(rows, {reg['dod_id']: reg}, reg['contract_sha256'],
                                        target['surface_tree_sha'], target.get('base_sha', ''), receipt['author_families'],
                                        **({'artifact_sha256': artifact} if artifact else {}))
    except policy.PolicyError as exc:
        raise RegistryError(exc.code, str(exc), exc.exit_code) from exc
