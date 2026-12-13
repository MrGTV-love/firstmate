#!/usr/bin/env python3
"""Resolve pending application roles immediately before launch.

Usage:
  fm-application-roles.py < requirements.json
  fm-application-roles.py --preflight-eval <eval-plan.json>
Input: {"requirements":{"ROLE":{"agent":"omp","tiers":["sol"],"effort":"high",
        "effortSource":"application","reasoning":"powerful"}}}
Callers specify acceptable same-class tiers, not a release or dispatch profile.
Agents: omp (subscription GPT, or ["glm"] alone for powerful/high on Z.ai),
agy (Gemini), claude (TeamClaude, optional
"context":"[1m]"). reasoning: powerful or fast. effortSource: application or
explicit. Optional top-level horizonSeconds is required for projected runway.
--preflight-eval checks a non-symlink eval-plan.json across all model_roles and
any legacy reviewer/judges/judge_efforts declarations before plan freeze,
returning fm-eval-role-preflight.v1 with canonical roles_sha256.
Only exit 0 returns all roles and current decision evidence. Never replay it.
"""
import errno
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time
from datetime import datetime, timezone

BIN = Path(__file__).resolve().parent


class AdmissionError(ValueError):
    pass


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise AdmissionError("duplicate field in application input or evidence")
        result[key] = value
    return result


def run(*args, data=""):
    proc = subprocess.run(args, input=data, text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if proc.returncode:
        raise AdmissionError(f"{Path(args[0]).name} failed; check discovery and quota availability")
    return proc.stdout


def read_json(*args, data=""):
    return json.loads(run(*args, data=data), object_pairs_hook=unique)


# Route ownership is fixed by the application adapters, not by worker profiles.
ROUTES = {
    "omp": ("omp", "openai-codex", "gpt"),
    "agy": ("agy", "", "gemini"),
    "claude": ("teamclaude", "", "claude"),
}
# Accepted effort tokens per application boundary (model-and-effort.md, omp --help).
# OMP GLM and Backpass keep their narrower effort rules in their own checks.
AGENT_EFFORTS = {
    "omp": ("off", "minimal", "low", "medium", "high", "xhigh", "max", "auto"),
    "agy": ("low", "medium", "high", "xhigh", "max"),
    "claude": ("low", "medium", "high", "xhigh", "max"),
}
PARSE = '''include "fm-model-family";
    [.models[] | (.resolved_id // .id) | parse | select(.version != [])]'''


def requirements(spec):
    fields = {"agent", "tiers", "effort", "effortSource", "reasoning"}
    if not isinstance(spec, dict) or set(spec) - {"context"} != fields:
        raise AdmissionError("expected work requirements, not a model or dispatch profile")
    agent, tiers = spec["agent"], spec["tiers"]
    if agent not in ROUTES or ("context" in spec and (agent != "claude" or spec["context"] != "[1m]")):
        raise AdmissionError("unsupported application route or context")
    if (not isinstance(tiers, list) or not tiers or
            not all(isinstance(t, str) and re.fullmatch(r"[a-z][a-z0-9-]*", t) for t in tiers)
            or len(set(tiers)) != len(tiers)):
        raise AdmissionError("supply distinct catalog tiers")
    if spec["reasoning"] not in ("fast", "powerful") or spec["effortSource"] not in ("explicit", "application"):
        raise AdmissionError("missing reasoning class or effort source")
    if agent == "omp" and "glm" in tiers:
        if tiers != ["glm"] or spec["reasoning"] != "powerful" or spec["effort"] != "high":
            raise AdmissionError("OMP GLM requires a separate powerful role at high effort")
    # The program owns the class assignment for its allowed tiers. Backpass
    # additionally defines Luna as fast and other GPT tiers as powerful.
    if agent == "omp" and any((t == "luna") != (spec["reasoning"] == "fast") for t in tiers):
        raise AdmissionError("incompatible Backpass reasoning class")
    if not isinstance(spec["effort"], str) or spec["effort"] not in AGENT_EFFORTS[agent]:
        raise AdmissionError("incomplete or unsupported application effort")
    return {key: spec[key] for key in ("agent", "effort", "effortSource", "reasoning")}


def discovery(spec, catalogs):
    agent = spec["agent"]
    catalog, provider, family = ROUTES[agent]
    if catalog not in catalogs:
        data = run(BIN / "fm-model-index.sh", "catalog", catalog, "--active")
        catalogs[catalog] = read_json("jq", "-L", str(BIN), PARSE, data=data)
    for tier in spec["tiers"]:
        glm = agent == "omp" and tier == "glm"
        route = ("zai", "glm", "") if glm else (provider, family, tier)
        stable = [m for m in catalogs[catalog]
                  if (m["prov"], m["family"], m["tier"]) == route
                  and (re.fullmatch(r"zai/glm-[0-9]+(?:\.[0-9]+)*", m["raw"]) if glm else
                       m["raw"].startswith((provider + "/" if provider else "") + family + "-"))
                  and ":" not in m["raw"] and m["ctx"] in ("", spec.get("context", ""))
                  and (agent != "omp" or m["unadorned"])
                  and (not m["variant"] or agent == "agy" and m["variant"] in ("low", "medium", "high", "xhigh", "max"))]
        if not stable:
            yield {"tier": tier, "rejected": f"no stable {tier} release in {catalog} catalog"}
            continue
        latest = max(m["version"] for m in stable)
        current = [m for m in stable if m["version"] == latest]
        if agent == "agy":
            effort = spec["effort"]
            current = [m for m in current if m["variant"] == effort and m["raw"].endswith("-" + effort)] or [
                m for m in current if not m["variant"] and effort in ("low", "medium", "high")]
        ids = {m["raw"].removesuffix("[1m]") + spec.get("context", "") for m in current}
        if not ids:
            yield {"tier": tier, "rejected": "Gemini effort unavailable on current release; older releases superseded"}
            continue
        if len(ids) != 1:
            raise AdmissionError(f"ambiguous current {tier} releases: {sorted(ids)}")
        model = ids.pop()
        run(BIN / "fm-model-index.sh", "check", agent, model)
        yield {"tier": tier, "model": model}


def number(value):
    return type(value) in (int, float) and math.isfinite(value)


def team_capacity(model):
    status = read_json("tc", "status", "--json")
    if os.environ.get("TC_ACCT") or status["blockedModels"]:
        raise AdmissionError("TeamClaude account pin or model block requires route-specific evidence")
    usable = 0
    for account in status["accounts"]:
        if (account["provider"] != "anthropic" or account["type"] != "oauth" or account["disabled"] is not False
                or account["status"] != "active" or account.get("unavailable")):
            continue
        quota = account["quota"]
        windows = [quota.get("unified5h"), quota.get("unified7d")]
        if model.startswith("claude-sonnet-"):
            windows.append(quota.get("unified7dSonnet"))
        if model.startswith("claude-fable-"):
            windows.append(quota.get("unified7dFable"))
        measured = [v for v in windows if v is not None]
        if quota.get("unifiedStatus") == "allowed" and measured and all(number(v) and 0 <= v < 1 for v in measured):
            usable += 1
    if not usable:
        raise AdmissionError("no usable TeamClaude subscription quota")
    return {"provider": "teamclaude", "usableAccounts": usable, "spendPriority": None, "runway": "unknown"}


def gemini_rows(snapshot, model):
    scopes = {"all_models", "all_products", "gemini", "model:" + model, "product:" + model}
    return [row for provider in snapshot["providers"]
            if provider["provider"] == "agy" and provider.get("accountKey", "default") == "default"
            for row in provider["quotaSemantics"]["effectiveAvailability"] if row["scope"] in scopes]


def snapshot(*flags):
    raw = run("quota-axi", *flags)
    return read_json(BIN / "fm-quota-choose.sh", "--normalize", data=raw)


def ambiguous(snapshot, candidates):
    priorities = []
    for candidate in candidates:
        if "model" not in candidate:
            continue
        rows = gemini_rows(snapshot, candidate["model"])
        if any(r.get("effectivePercentRemaining") == 0 or r.get("runway", {}).get("status") == "exhausted_now"
               for r in rows):
            continue
        # Normalized TOON retains the projection status, but not its seconds
        # or confidence. A finite window needs those facts before admission.
        if not rows or any(r["status"] != "known" or r["runway"]["status"] != "through_reset"
                           or not number(r.get("selection", {}).get("spendPriority")) for r in rows):
            return True
        named = [r for r in rows if r["scope"].startswith(("model:", "product:"))]
        priorities.append({r["selection"]["spendPriority"] for r in named})
    if len(priorities) < 2:
        return False
    return any(len(p) != 1 for p in priorities) or len(set.union(*priorities)) != len(priorities)


def zai_capacity():
    # The native report is generated now but may include a cached measurement.
    # A fetch before either current window cannot establish present capacity.
    started = time.time_ns() // 1_000_000
    usage = read_json("omp", "usage", "--provider", "zai", "--no-extensions", "--json")
    now = time.time_ns() // 1_000_000
    generated, reports = usage["generatedAt"], usage["reports"]
    if (type(generated) is not int or not started <= generated <= now
            or usage["accountsWithoutUsage"] != [] or usage["disabledCredentials"] != []
            or not isinstance(reports, list) or len(reports) != 1):
        raise AdmissionError("OMP Z.ai requires one current account report")
    report = reports[0]
    fetched = report["fetchedAt"]
    credential = report["metadata"]["credentialId"]
    if (report["provider"] != "zai" or type(credential) is not int or credential <= 0
            or type(fetched) is not int or fetched > generated):
        raise AdmissionError("invalid OMP Z.ai account or measurement")

    windows = {"5h": 18_000_000, "1w": 604_800_000}
    bounds = []
    for limit in report["limits"]:
        window, scope, amount = limit["window"], limit["scope"], limit["amount"]
        key = window["id"]
        duration = windows.pop(key, None)
        if (duration is None or limit["id"] != "zai:credits:" + key
                or scope["provider"] != "zai" or scope["shared"] is not True or scope["windowId"] != key
                or window["durationMs"] != duration or amount["unit"] != "credits"):
            raise AdmissionError("unsupported or duplicate OMP Z.ai credit window")
        reset = window.get("resetsAt")
        if type(reset) is not int or not reset - duration <= fetched <= now < reset:
            raise AdmissionError(f"OMP Z.ai {key} reset time missing or measurement outside the current window")
        total, used, remaining = amount["limit"], amount["used"], amount["remaining"]
        used_share, left_share = amount["usedFraction"], amount["remainingFraction"]
        # OMP exposes whole credits rounded down separately from fractions.
        if (limit["status"] != "ok" or not all(map(number, (total, used, remaining, used_share, left_share)))
                or not 0 <= used < total or not 0 < remaining <= total - used <= remaining + 1
                or not 0 < left_share <= 1 or not 0 <= used_share < 1
                or not math.isclose(used_share, used / total) or not math.isclose(left_share, 1 - used_share)):
            raise AdmissionError(f"OMP Z.ai {key} credits exhausted or inconsistent")
        bounds.append({"window": key, "remaining": remaining, "resetsAt": reset})
    if windows:
        raise AdmissionError("incomplete OMP Z.ai credit windows")
    return {"provider": "zai", "fetchedAt": fetched, "bounds": bounds,
            "spendPriority": None, "runway": "unknown"}


def check_quota(agent, model, snapshots, horizon):
    if agent == "omp":
        if model.startswith("zai/"):
            return zai_capacity()
        pool = read_json(BIN / "fm-dispatch-capacity.sh", "--harness", agent, "--model", model, "--json")
        if pool["status"] != "usable":
            raise AdmissionError("OMP subscription pool exhausted or unmeasured")
        return {"provider": "openai-codex", "pool": pool, "spendPriority": None, "runway": "unknown"}
    if agent == "claude":
        return team_capacity(model)

    rows = gemini_rows(snapshots[0], model)
    if any(row.get("effectivePercentRemaining") == 0 or row.get("runway", {}).get("status") == "exhausted_now" for row in rows):
        raise AdmissionError("Gemini quota exhausted")
    if len(snapshots) > 1:
        resolved = gemini_rows(snapshots[1], model)
        if {r["scope"] for r in rows} - {r["scope"] for r in resolved}:
            raise AdmissionError("missing Gemini quota for a previously reported scope")
        rows = resolved
    if not rows:
        raise AdmissionError("missing Gemini quota for the selected account")
    evidence = []
    for row in rows:
        runway = row.get("runway", {})
        seconds = runway.get("usableRunwaySeconds")
        enough = runway.get("status") == "through_reset" or (
            runway.get("status") == "projected_exhaustion" and runway.get("projectionConfidence") == "established"
            and horizon is not None and number(seconds) and seconds >= horizon)
        remaining = row.get("effectivePercentRemaining")
        if row["status"] != "known" or not number(remaining) or not 0 < remaining <= 100 or not enough:
            raise AdmissionError("Gemini quota exhausted or runway not established for this run")
        evidence.append({"scope": row["scope"], "remaining": remaining,
                         "runway": runway["status"], "seconds": seconds,
                         "spendPriority": row.get("selection", {}).get("spendPriority")})
    # Every bound vetoes. Only comparable named windows discriminate models;
    # shared provider economics never stand in for missing model economics.
    named = [b for b in evidence if b["scope"].startswith(("model:", "product:"))]
    priorities = {b["spendPriority"] for b in named or evidence}
    priority = next(iter(priorities)) if len(priorities) == 1 else None
    return {"provider": "agy", "accountKey": "default", "bounds": evidence,
            "named": bool(named), "spendPriority": priority if number(priority) else None}


def selection(candidates):
    viable = [c for c in candidates if "capacity" in c]
    if len(viable) == 1:
        return viable[0]
    # An unresolved window is not a veto. Dropping an incomparable contender
    # would turn missing or contradictory evidence into a win for its peer.
    if not viable or any(not c["capacity"].get("named") or not number(c["capacity"]["spendPriority"])
                         for c in viable):
        return None
    best = max(c["capacity"]["spendPriority"] for c in viable)
    winners = [c for c in viable if c["capacity"]["spendPriority"] == best]
    return winners[0] if len(winners) == 1 else None


def resolve(request):
    if not isinstance(request, dict) or set(request) - {"requirements", "horizonSeconds"}:
        raise AdmissionError("expected application requirements only; no dispatch profile or saved proof")
    specs = request.get("requirements")
    if not isinstance(specs, dict) or not specs or not all(re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_-]*", r) for r in specs):
        raise AdmissionError("supply a nonempty mapping of application roles")
    horizon = request.get("horizonSeconds")
    if horizon is not None and (type(horizon) is not int or horizon <= 0):
        raise AdmissionError("horizonSeconds must be a positive integer")
    started = datetime.now(timezone.utc).isoformat()
    roles = {role: requirements(spec) for role, spec in specs.items()}
    catalogs, evidence = {}, {}
    for role, spec in specs.items():
        catalog = ROUTES[spec["agent"]][0]
        evidence[role] = {"discovery": f"fm-model-index.sh catalog {catalog} --active",
                          "requested": spec, "candidates": list(discovery(spec, catalogs))}
    try:
        run("bash", "-c", '. "$1" && fm_quota_axi_compatible', "_", BIN / "fm-quota-axi-lib.sh")
    except AdmissionError as exc:
        raise AdmissionError("quota-axi version unavailable or below the required floor") from exc
    snapshots = [snapshot()]
    if any(spec["agent"] == "agy" and ambiguous(snapshots[0], evidence[role]["candidates"])
           for role, spec in specs.items()):
        snapshots.append(snapshot("--json"))
    capacities = {}
    for role, result in roles.items():
        agent = result["agent"]
        candidates = evidence[role]["candidates"]
        for candidate in candidates:
            if "model" not in candidate:
                continue
            key = agent, candidate["model"]
            if key not in capacities:
                try:
                    capacities[key] = {"capacity": check_quota(*key, snapshots, horizon)}
                except AdmissionError as exc:
                    capacities[key] = {"rejected": str(exc)}
            candidate.update(capacities[key])
        winner = selection(candidates)
        if not winner:
            raise AdmissionError(f"{role}: no unique eligible candidate: {json.dumps(candidates)}")
        result["model"] = winner["model"]
        evidence[role].update(current=winner["model"], capacity=winner["capacity"], effectiveEffort=result["effort"])
    return {"roles": roles, "evidence": {"started": started, "catalogSource": os.environ.get("FM_MODEL_CATALOG_DIR", "live"),
            "quotaSource": "quota-axi" if len(snapshots) == 1 else "quota-axi then --json", "roles": evidence}}


ROLE_HASH_FIELDS = (
    "agent", "tiers", "effort", "effortSource", "reasoning", "context",
    "estimated_calls", "estimated_seconds_per_call",
)
MODEL_VARIANTS = frozenset({
    "off", "minimal", "low", "medium", "high", "xhigh", "max", "auto",
    "thinking", "preview", "latest", "exp", "experimental",
})


def _reject_constant(token):
    raise AdmissionError(f"non-standard JSON constant {token!r} in eval-plan.json")


def open_regular_file(plan_path):
    """Open a regular non-symlink file safely with O_NOFOLLOW|O_NONBLOCK and identity verification."""
    try:
        lst = os.lstat(plan_path)
    except OSError as exc:
        raise AdmissionError(f"eval-plan.json cannot be read: {exc.strerror or exc}") from exc
    if not stat.S_ISREG(lst.st_mode):
        raise AdmissionError("eval-plan.json must be a regular non-symlink file")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(plan_path, flags)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise AdmissionError("eval-plan.json must be a regular non-symlink file") from exc
        raise AdmissionError(f"eval-plan.json cannot be opened: {exc.strerror or exc}") from exc
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode) or (lst.st_dev, lst.st_ino) != (fst.st_dev, fst.st_ino):
            raise AdmissionError("eval-plan.json must be a regular non-symlink file")
        with os.fdopen(fd, "rb") as handle:
            fd = -1
            return handle.read()
    finally:
        if fd >= 0:
            os.close(fd)


def read_eval_plan(plan_path):
    """Read and validate strict eval-plan.json structure, model_roles, and positive call estimates."""
    raw = open_regular_file(plan_path)
    try:
        text = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError as exc:
        raise AdmissionError("eval-plan.json must be valid UTF-8") from exc
    try:
        plan = json.loads(text, object_pairs_hook=unique, parse_constant=_reject_constant)
    except AdmissionError:
        raise
    except ValueError as exc:
        raise AdmissionError("eval-plan.json must be valid strict JSON") from exc
    if not isinstance(plan, dict):
        raise AdmissionError("eval-plan.json must be a JSON object")
    eval_id = plan.get("eval_id")
    if not isinstance(eval_id, str) or not eval_id.strip():
        raise AdmissionError("eval-plan.json must define a non-empty eval_id")
    if "horizon_seconds" in plan:
        top_horizon = plan["horizon_seconds"]
        if type(top_horizon) is not int or top_horizon <= 0:
            raise AdmissionError("horizon_seconds must be a positive integer")
    model_roles = plan.get("model_roles")
    if not isinstance(model_roles, dict) or not model_roles:
        if "reviewer" in plan or "judges" in plan or "judge_efforts" in plan:
            raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
        raise AdmissionError("eval-plan.json must declare a nonempty model_roles mapping")
    if not all(isinstance(r, str) and re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_-]*", r) for r in model_roles):
        raise AdmissionError("supply valid role names in model_roles")
    req_fields = {"agent", "tiers", "effort", "effortSource", "reasoning"}
    est_fields = {"estimated_calls", "estimated_seconds_per_call"}
    for role, spec in model_roles.items():
        if not isinstance(spec, dict) or set(spec) - {"context"} != req_fields | est_fields:
            raise AdmissionError(f"{role}: model_roles entry must declare requirements and positive call estimates")
        calls, secs = spec["estimated_calls"], spec["estimated_seconds_per_call"]
        if type(calls) is not int or calls <= 0 or type(secs) is not int or secs <= 0:
            raise AdmissionError(f"{role}: estimated_calls and estimated_seconds_per_call must be positive integers")
        requirements({k: v for k, v in spec.items() if k not in est_fields})
    return plan


def _parse_model_id(raw):
    if not isinstance(raw, str) or not raw or raw != raw.strip() or ":" in raw:
        return None
    ctx_match = re.search(r"(\[[^\]]*\])$", raw)
    ctx = ctx_match.group(1) if ctx_match else ""
    no_ctx = raw[:-len(ctx)] if ctx else raw
    parts = [p for p in no_ctx.lower().split("/") if p]
    if not parts:
        return None
    leaf = parts[-1]
    prov = "/".join(parts[:-1])
    all_toks = leaf.split("-")
    date_idx = next((idx for idx, t in enumerate(all_toks) if re.fullmatch(r"[0-9]{4,}", t)), None)
    tok = all_toks[:date_idx] if date_idx is not None else all_toks
    isv = [bool(re.fullmatch(r"v?[0-9]{1,3}(?:\.[0-9]{1,3})*", t)) for t in tok]
    if not any(isv):
        return None
    first = isv.index(True)
    last = first
    while last + 1 < len(tok) and isv[last + 1]:
        last += 1
    name = tok[:first]
    after = tok[last + 1:]
    family = name[0] if name else ""
    tier = "-".join(t for t in name[1:] + after if t not in MODEL_VARIANTS and not re.fullmatch(r"[0-9]+", t))
    variant = "-".join(t for t in name[1:] + after if t in MODEL_VARIANTS)
    unadorned = (
        raw == "/".join(parts)
        and date_idx is None
        and len(name) == 1
        and all(not tok[i].startswith("v") for i in range(first + 1, last + 1))
        and all(not re.fullmatch(r"[0-9]+", t) for t in after)
    )
    return {
        "raw": raw, "prov": prov, "family": family, "tier": tier,
        "ctx": ctx, "variant": variant, "unadorned": unadorned,
    }


def _model_matches_spec(raw, spec):
    parsed = _parse_model_id(raw)
    if parsed is None:
        return False
    agent = spec["agent"]
    _, provider, family = ROUTES[agent]
    if parsed["ctx"] != spec.get("context", ""):
        return False
    effort = spec["effort"]
    for tier in spec["tiers"]:
        glm = agent == "omp" and tier == "glm"
        route = ("zai", "glm", "") if glm else (provider, family, tier)
        if (parsed["prov"], parsed["family"], parsed["tier"]) != route:
            continue
        if glm:
            if not re.fullmatch(r"zai/glm-[0-9]+(?:\.[0-9]+)*", raw):
                continue
        elif not raw.startswith((provider + "/" if provider else "") + family + "-"):
            continue
        if agent == "omp" and not parsed["unadorned"]:
            continue
        if parsed["variant"] and not (agent == "agy" and parsed["variant"] in ("low", "medium", "high", "xhigh", "max")):
            continue
        if agent == "agy":
            if parsed["variant"]:
                if parsed["variant"] != effort or not raw.endswith("-" + effort):
                    continue
            elif effort not in ("low", "medium", "high"):
                continue
        return True
    return False


def _legacy_entry_model(entry):
    if isinstance(entry, str):
        return entry
    if isinstance(entry, dict) and "model" in entry:
        return entry["model"]
    return None


def _legacy_entry_matches(entry, role_name, spec):
    if isinstance(entry, str):
        return bool(entry) and entry == entry.strip() and _model_matches_spec(entry, spec)
    if not isinstance(entry, dict) or not entry:
        return False
    if "role" in entry:
        rval = entry["role"]
        if not isinstance(rval, str) or not rval or rval != rval.strip() or rval != role_name:
            return False
    if not any(k in entry for k in ("model", "role", "agent", "harness")):
        return False
    if "agent" in entry and "harness" in entry and entry["agent"] != entry["harness"]:
        return False
    for key in ("agent", "harness"):
        if key in entry:
            aval = entry[key]
            if not isinstance(aval, str) or aval != spec["agent"]:
                return False
    if "effort" in entry:
        if not isinstance(entry["effort"], str) or not entry["effort"] or entry["effort"] != spec["effort"]:
            return False
    if "tiers" in entry and entry["tiers"] != spec["tiers"]:
        return False
    if "context" in entry and entry["context"] != spec.get("context", ""):
        return False
    if "model" in entry:
        mval = entry["model"]
        if not isinstance(mval, str) or not mval or mval != mval.strip() or not _model_matches_spec(mval, spec):
            return False
    return True


def _match_legacy_judges(judges_list, judge_candidates, required_roles):
    """Find a unique O(V*E) bipartite assignment covering all judges and required_roles."""
    n = len(judges_list)
    if len(required_roles) > n:
        raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
    roles = sorted(judge_candidates)
    adj = [
        [r for r in roles if _legacy_entry_matches(judges_list[i], r, judge_candidates[r])]
        for i in range(n)
    ]
    if any(not edges for edges in adj):
        raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
    rev_adj = {r: [i for i in range(n) if r in adj[i]] for r in roles}
    match_l, match_r = {}, {}

    def aug_req(r, seen_l):
        for i in rev_adj[r]:
            if i in seen_l:
                continue
            seen_l.add(i)
            prev_r = match_l.get(i)
            if prev_r is None or aug_req(prev_r, seen_l):
                match_l[i] = r
                match_r[r] = i
                return True
        return False

    for req in sorted(required_roles):
        if not aug_req(req, set()):
            raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")

    def aug_judge(i, seen_r):
        for r in adj[i]:
            if r in seen_r:
                continue
            seen_r.add(r)
            prev_i = match_r.get(r)
            if prev_i is None or aug_judge(prev_i, seen_r):
                match_l[i] = r
                match_r[r] = i
                return True
        return False

    for i in range(n):
        if i not in match_l and not aug_judge(i, set()):
            raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")

    # A second valid matching exists iff the directed residual graph has an alternating cycle
    # or an alternating path from a non-required matched role to an unmatched candidate role.
    for start_i in range(n):
        start_r = match_l[start_i]
        allow_unmatched = start_r not in required_roles
        queue = [r for r in adj[start_i] if r != start_r]
        visited_r = set(queue)
        head = 0
        while head < len(queue):
            r = queue[head]
            head += 1
            if r not in match_r:
                if allow_unmatched:
                    raise AdmissionError(
                        "model_roles must cover every declared reviewer and judge role before plan freeze: "
                        "ambiguous legacy judge mapping"
                    )
                continue
            next_i = match_r[r]
            if next_i == start_i:
                raise AdmissionError(
                    "model_roles must cover every declared reviewer and judge role before plan freeze: "
                    "ambiguous legacy judge mapping"
                )
            for nxt_r in adj[next_i]:
                if nxt_r != r and nxt_r not in visited_r:
                    visited_r.add(nxt_r)
                    queue.append(nxt_r)
    return match_l


def verify_legacy_coverage(plan, model_roles):
    """Fail closed if legacy reviewer, judges, or judge_efforts omit, collide on, or contradict model_roles."""
    expected_models = {}
    rev_role = None
    if "reviewer" in plan:
        rev = plan["reviewer"]
        if isinstance(rev, str):
            rev_role = "reviewer"
        elif isinstance(rev, dict) and rev:
            if "role" in rev:
                rval = rev["role"]
                if not isinstance(rval, str) or not rval or rval != rval.strip():
                    raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
                rev_role = rval
            else:
                rev_role = "reviewer"
        else:
            raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
        if rev_role not in model_roles or not _legacy_entry_matches(rev, rev_role, model_roles[rev_role]):
            raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
        rev_model = _legacy_entry_model(rev)
        if rev_model is not None:
            expected_models[rev_role] = rev_model

    judge_candidates = {r: s for r, s in model_roles.items() if r != rev_role}
    required_roles = set()
    if "judge_efforts" in plan:
        je = plan["judge_efforts"]
        if not isinstance(je, dict) or not je:
            raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
        for jrole, jeffort in je.items():
            if (not isinstance(jrole, str) or not jrole or jrole != jrole.strip()
                    or jrole not in judge_candidates or not isinstance(jeffort, str)
                    or not jeffort or judge_candidates[jrole]["effort"] != jeffort):
                raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
            required_roles.add(jrole)

    if "judges" in plan:
        judges = plan["judges"]
        if isinstance(judges, dict):
            if not judges or not required_roles <= set(judges):
                raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
            for jrole, jentry in judges.items():
                if jrole not in judge_candidates or not _legacy_entry_matches(jentry, jrole, judge_candidates[jrole]):
                    raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
                jmodel = _legacy_entry_model(jentry)
                if jmodel is not None:
                    expected_models[jrole] = jmodel
        elif isinstance(judges, list):
            if not judges:
                raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
            match_l = _match_legacy_judges(judges, judge_candidates, required_roles)
            for idx, role_name in match_l.items():
                jmodel = _legacy_entry_model(judges[idx])
                if jmodel is not None:
                    expected_models[role_name] = jmodel
        else:
            raise AdmissionError("model_roles must cover every declared reviewer and judge role before plan freeze")
    return expected_models


def verify_resolved_legacy_models(expected_models, resolved_roles):
    """Require exact model ID agreement between bound legacy declarations and resolved roles."""
    for role_name, expected_model in expected_models.items():
        if resolved_roles[role_name]["model"] != expected_model:
            raise AdmissionError(
                "model_roles must cover every declared reviewer and judge role before plan freeze: "
                "resolved model mismatch"
            )


def canonical_roles_sha256(model_roles):
    """Compute canonical SHA-256 of normalized model_roles for preflight and evidence verification."""
    normalized = {
        role: {k: spec[k] for k in sorted(spec) if k in ROLE_HASH_FIELDS}
        for role, spec in sorted(model_roles.items())
    }
    payload = json.dumps(normalized, sort_keys=True, separators=(",", ":"), ensure_ascii=True, allow_nan=False)
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def preflight_eval(plan_path):
    """Preflight every model role in eval-plan.json against combined horizon and legacy declarations."""
    plan = read_eval_plan(plan_path)
    model_roles = plan["model_roles"]
    expected_models = verify_legacy_coverage(plan, model_roles)
    req_specs = {
        role: {k: v for k, v in spec.items() if k not in ("estimated_calls", "estimated_seconds_per_call")}
        for role, spec in model_roles.items()
    }
    horizon = max(
        1,
        sum(math.ceil(spec["estimated_calls"] * spec["estimated_seconds_per_call"]) for spec in model_roles.values()),
    )
    if "horizon_seconds" in plan:
        horizon = max(horizon, plan["horizon_seconds"])
    resolved = resolve({"requirements": req_specs, "horizonSeconds": horizon})
    verify_resolved_legacy_models(expected_models, resolved["roles"])
    return {
        "schema": "fm-eval-role-preflight.v1",
        "eval_id": plan["eval_id"],
        "roles_sha256": canonical_roles_sha256(model_roles),
        "horizonSeconds": horizon,
        "roles": resolved["roles"],
        "evidence": resolved["evidence"],
    }


if __name__ == "__main__":
    if sys.argv[1:] == ["--help"]:
        print(__doc__)
        sys.exit(0)
    try:
        if len(sys.argv) == 1:
            print(json.dumps(resolve(json.load(sys.stdin, object_pairs_hook=unique)), allow_nan=False))
        elif len(sys.argv) == 3 and sys.argv[1] == "--preflight-eval" and sys.argv[2]:
            print(json.dumps(preflight_eval(sys.argv[2]), sort_keys=True, allow_nan=False))
        else:
            raise AdmissionError("supply application intent on stdin or pass --preflight-eval <eval-plan.json>; see --help")
    except (ValueError, OSError, KeyError, TypeError, AttributeError, OverflowError) as exc:
        reason = str(exc) if isinstance(exc, AdmissionError) else "invalid or unavailable application input, catalog or quota evidence"
        sys.exit(f"REFUSED: application-role-intake: {reason}; correct the evidence and rerun the command")
