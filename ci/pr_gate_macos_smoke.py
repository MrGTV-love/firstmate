#!/usr/bin/env python3
"""Bounded 1-shard pull_request macOS smoke selector and completeness verifier.

Stdlib-only helper for ci/pr-gate.py. Selects a single macOS Bash 3.2 smoke
shard (`1of1`) on non-merge_group events while unconditionally retaining every
macOS-only test suite (such as Darwin confinement tests) and prioritizing
touched test scripts under a bounded smoke estimate budget.
"""

from __future__ import annotations

import math
import os
from typing import Any, Callable, Dict, Iterable, List, Optional, Sequence, Tuple

PR_MAX_MACOS_SHARDS = 1
PR_MACOS_SMOKE_BUDGET_S = 180.0


def _norm_rel(path: str) -> str:
    rel = path.strip()
    while rel.startswith("./"):
        rel = rel[2:]
    return rel


def _unit_est_s(unit: Any) -> float:
    """Validate unit shape and return finite non-negative est_s."""
    if not isinstance(unit, dict):
        raise ValueError(f"macOS smoke unit must be a dict, got {type(unit).__name__}")
    uid = unit.get("id")
    if not isinstance(uid, str) or not uid.strip():
        raise ValueError(f"macOS smoke unit missing non-empty id: {unit!r}")
    raw = unit.get("est_s")
    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        raise ValueError(f"invalid est_s for unit {uid!r}: {raw!r}")
    est = float(raw)
    if not math.isfinite(est) or est < 0.0:
        raise ValueError(f"non-finite or negative est_s for unit {uid!r}: {raw!r}")
    return est


def is_macos_only_unit(unit: Dict[str, Any]) -> bool:
    """Return True when unit executes on macOS only (skipped on Linux)."""
    if not isinstance(unit, dict):
        raise ValueError(f"macOS smoke unit must be a dict, got {type(unit).__name__}")
    return (not bool(unit.get("portable_linux", True))) and bool(unit.get("portable_macos", True))


def select_pr_macos_smoke_units(
    macos_units: Sequence[Dict[str, Any]],
    changed_files: Sequence[str],
    budget_s: float = PR_MACOS_SMOKE_BUDGET_S,
) -> List[Dict[str, Any]]:
    """Select deterministic 1-shard pull_request macOS smoke units.

    1. Validate every input unit and budget; deduplicate by id and keep
       portable_macos units.
    2. Unconditionally include all macOS-only units and all directly touched
       portable test scripts ordered by (est_s, id).
    3. Greedily pack remaining untouched transitive portable units ordered by
       (est_s, id) while cumulative est_s <= budget_s.
    4. When no macOS-only, directly touched, or <= budget_s unit fits, fall
       back to the single lightest portable unit (never packing extra monoliths).
    """
    if (
        isinstance(budget_s, bool)
        or not isinstance(budget_s, (int, float))
        or not math.isfinite(float(budget_s))
        or float(budget_s) < 0.0
    ):
        raise ValueError(f"invalid PR macOS smoke budget_s={budget_s!r}")
    budget = float(budget_s)

    seen_ids = set()
    eligible: List[Dict[str, Any]] = []
    for unit in macos_units:
        _unit_est_s(unit)
        uid = unit["id"]
        if uid in seen_ids:
            continue
        seen_ids.add(uid)
        if bool(unit.get("portable_macos", True)):
            eligible.append(unit)

    if not eligible:
        return []

    changed_set = {
        _norm_rel(p) for p in changed_files if isinstance(p, str) and p.strip()
    }
    macos_only = sorted(
        (u for u in eligible if is_macos_only_unit(u)),
        key=lambda u: (_unit_est_s(u), u["id"]),
    )
    portable = [u for u in eligible if not is_macos_only_unit(u)]

    selected: List[Dict[str, Any]] = list(macos_only)
    cum_s = round(sum(_unit_est_s(u) for u in selected), 6)

    touched = sorted(
        (u for u in portable if _norm_rel(str(u.get("script", ""))) in changed_set),
        key=lambda u: (_unit_est_s(u), u["id"]),
    )
    untouched = sorted(
        (u for u in portable if _norm_rel(str(u.get("script", ""))) not in changed_set),
        key=lambda u: (_unit_est_s(u), u["id"]),
    )

    selected.extend(touched)
    cum_s = round(sum(_unit_est_s(u) for u in selected), 6)

    for unit in untouched:
        est = _unit_est_s(unit)
        if round(cum_s + est, 6) <= round(budget, 6):
            selected.append(unit)
            cum_s = round(cum_s + est, 6)

    if not selected and portable:
        lightest = min(portable, key=lambda u: (_unit_est_s(u), u["id"]))
        selected.append(lightest)

    return selected


def pack_pr_macos_smoke_shards(
    macos_units: Sequence[Dict[str, Any]],
    changed_files: Sequence[str],
    max_shards: int = PR_MAX_MACOS_SHARDS,
    budget_s: float = PR_MACOS_SMOKE_BUDGET_S,
) -> List[Dict[str, Any]]:
    """Pack selected pull_request macOS smoke units into [] or one 1of1 shard."""
    if isinstance(max_shards, bool) or not isinstance(max_shards, int) or max_shards != PR_MAX_MACOS_SHARDS:
        raise ValueError(
            f"pull_request macOS smoke requires max_shards=={PR_MAX_MACOS_SHARDS}, got {max_shards!r}"
        )
    chosen = select_pr_macos_smoke_units(macos_units, changed_files, budget_s=budget_s)
    if not chosen:
        return []
    est_total = round(sum(_unit_est_s(u) for u in chosen), 2)
    return [
        {
            "shard": 1,
            "total": 1,
            "lane_id": "1of1",
            "est_s": est_total,
            "units": [u["id"] for u in chosen],
        }
    ]


def verify_macos_smoke_plan(
    plan: Dict[str, Any],
    units: Sequence[Dict[str, Any]],
    assigned_mac: Iterable[str],
    max_shards: int = PR_MAX_MACOS_SHARDS,
    merge_group: bool = False,
) -> Tuple[bool, str]:
    """Verify pull_request macOS smoke plan invariants and selection parity."""
    if merge_group:
        return False, "MERGE_GROUP_SMOKE_FORBIDDEN: merge_group requires full macOS validation"
    if isinstance(max_shards, bool) or not isinstance(max_shards, int) or max_shards != PR_MAX_MACOS_SHARDS:
        return False, f"MACOS_SMOKE_SHARD_LIMIT: invalid max_shards={max_shards!r}"

    shards = list(plan.get("macos_shards", []))
    if len(shards) > max_shards:
        return False, f"MACOS_SMOKE_SHARD_LIMIT: {len(shards)} > {max_shards}"
    if shards and shards[0].get("lane_id") != "1of1":
        return False, f"MACOS_SMOKE_SHARD_LIMIT: expected lane_id '1of1', got {shards[0].get('lane_id')!r}"

    assigned_set = set(assigned_mac)
    has_shell_or_py = bool(plan.get("flags", {}).get("has_shell_or_py"))
    if not has_shell_or_py:
        if shards or assigned_set:
            return False, "UNEXPECTED_MACOS_SMOKE_SHARDS"
        return True, "ok"

    eligible = [u for u in units if bool(u.get("portable_macos", True))]
    if not eligible and shards:
        return False, "UNEXPECTED_MACOS_SMOKE_SHARDS: no eligible portable macOS units"
    changed_set = {
        _norm_rel(p) for p in plan.get("changed_files", []) if isinstance(p, str) and p.strip()
    }
    for unit in eligible:
        uid = str(unit.get("id", ""))
        if is_macos_only_unit(unit) and uid not in assigned_set:
            return False, f"UNASSIGNED_MACOS_ONLY_UNIT: {uid}"
        if _norm_rel(str(unit.get("script", ""))) in changed_set and uid not in assigned_set:
            return False, f"UNASSIGNED_TOUCHED_MACOS_UNIT: {uid}"

    if eligible and not shards:
        return False, "MISSING_MACOS_SMOKE_UNIT: missing 1of1 shard for portable macOS units"

    assigned_list = [uid for s in shards for uid in s.get("units", [])]
    if len(assigned_list) != len(assigned_set):
        return False, "MACOS_SMOKE_SELECTION_MISMATCH: duplicate unit ids across smoke shards"

    expected = select_pr_macos_smoke_units(
        eligible,
        list(plan.get("changed_files", [])),
        budget_s=PR_MACOS_SMOKE_BUDGET_S,
    )
    expected_ids = {str(u.get("id", "")) for u in expected}
    if assigned_set != expected_ids:
        missing = sorted(expected_ids - assigned_set)
        extra = sorted(assigned_set - expected_ids)
        return False, f"MACOS_SMOKE_SELECTION_MISMATCH: missing={missing} extra={extra}"

    return True, "ok"


def resolve_workflow_dispatch_base(
    repo: Any,
    base_ref: Optional[str],
    parents: Sequence[str],
    run_git_fn: Callable[[Any, List[str]], Tuple[int, str, str]],
) -> Optional[str]:
    """Resolve full PR merge-base against main on non-main workflow_dispatch runs."""
    if os.environ.get("GITHUB_EVENT_NAME", "").strip() != "workflow_dispatch":
        return base_ref
    if len(parents) >= 2 or os.environ.get("GITHUB_REF", "").strip() == "refs/heads/main":
        return base_ref
    if base_ref is not None and base_ref.strip() != "HEAD^1":
        return base_ref
    src, sout, _ = run_git_fn(repo, ["rev-parse", "--is-shallow-repository"])
    has_origin = run_git_fn(repo, ["remote", "get-url", "origin"])[0] == 0
    if has_origin and src == 0 and sout.strip() == "true":
        if run_git_fn(repo, ["fetch", "--no-tags", "--unshallow", "origin", "+refs/heads/main:refs/remotes/origin/main"])[0] != 0:
            run_git_fn(repo, ["fetch", "--no-tags", "--deepen=200", "origin", "+refs/heads/main:refs/remotes/origin/main"])
    elif has_origin and run_git_fn(repo, ["rev-parse", "--verify", "refs/remotes/origin/main^{commit}"])[0] != 0:
        run_git_fn(repo, ["fetch", "--no-tags", "origin", "+refs/heads/main:refs/remotes/origin/main"])
    _, hout, _ = run_git_fn(repo, ["rev-parse", "HEAD"])
    for cand in ("refs/remotes/origin/main", "origin/main", "refs/heads/main", "main"):
        crc, cout, _ = run_git_fn(repo, ["rev-parse", "--verify", f"{cand}^{{commit}}"])
        if crc == 0 and cout.strip():
            mrc, mout, _ = run_git_fn(repo, ["merge-base", cout.strip(), "HEAD"])
            if mrc == 0 and mout.strip() and mout.strip() != hout.strip():
                return mout.strip()
    return base_ref
