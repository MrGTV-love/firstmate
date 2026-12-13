#!/usr/bin/env python3
"""Resolve pending application roles immediately before launch.

Usage: fm-application-roles.py < requirements.json
Input: {"requirements":{"ROLE":{"agent":"omp","tiers":["sol"],"effort":"high",
        "effortSource":"application","reasoning":"powerful"}}}
Callers specify acceptable same-class tiers, not a release or dispatch profile.
Agents: omp (subscription GPT, or ["glm"] alone for powerful/high on Z.ai),
agy (Gemini), claude (TeamClaude, optional
"context":"[1m]"). reasoning: powerful or fast. effortSource: application or
explicit. Optional top-level horizonSeconds is required for projected runway.
Only exit 0 returns all roles and current decision evidence. Never replay it.
"""
import json
import math
import os
from pathlib import Path
import re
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


if __name__ == "__main__":
    if sys.argv[1:] == ["--help"]:
        print(__doc__)
        sys.exit(0)
    try:
        if len(sys.argv) != 1:
            raise AdmissionError("supply application intent on stdin; see --help")
        print(json.dumps(resolve(json.load(sys.stdin, object_pairs_hook=unique)), allow_nan=False))
    except (ValueError, OSError, KeyError, TypeError, AttributeError, OverflowError) as exc:
        reason = str(exc) if isinstance(exc, AdmissionError) else "invalid or unavailable application input, catalog or quota evidence"
        sys.exit(f"REFUSED: application-role-intake: {reason}; correct the evidence and rerun the command")
