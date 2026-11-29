#!/usr/bin/env python3
"""Deterministic pre-review readiness gate for Strict-tier non-P12 guard/hook/machinery work.

Usage:
  fm-guard-readiness.py check --record-dir DIR --repo-dir REPO --base SHA --head SHA
      [--brief PATH] [--config-file PATH] [--derived-author-families CSV]
      [--require-brief-or-scope SCOPE] [--auto] [--json]

Single owner of the mechanical pre-review readiness contract (guard-design Step 3 and Step 4):
  1. Scope resolution (--auto): enforces when brief.md carries an unfenced
     `Guard-design scope: strict` line (outside `## Captain's intent`), when
     `<record-dir>/readiness.json` exists, or when `merge_base..head` adds or
     modifies an `irreversible` or `tier: "A"` entry in `docs/guards/registry.json`.
     `Guard-design scope: exempt-p12` opts P12 work out (zero delay).
     Cross-home non-ship records (--require-brief-or-scope) fail closed when
     neither an originating brief nor an explicit non-Strict scope is supplied.
  2. Target, config, plan-hash, probe, and timing binding: validates regular
     non-symlink artifacts (`case-plan.md`, `case-plan.sha256`, `pre-code-check.md`,
     `readiness.json`), exact SHA-256 digests (`plan_sha256`, `config_sha256`),
     exact `head_sha == head` and `base_sha == merge-base(base, head)`, non-empty
     `pre_code_probe`, and cooperative pre-code timing (allowing `late_plan: true`
     with reason and disclosure in `case-plan.md`, never waiving late `pre-code-check.md`).
  3. Pre-code different-family check: verifies `pre-code-check.md` binds `Plan-SHA256`
     (and `Design-SHA256` when `design.md` exists), carries a non-conflicting
     `Verdict: PASS` or `Verdict: PASS WITH NOTES`, and names a known reviewer
     family strictly outside all known author families (reconciled against
     `--derived-author-families`), using `bin/fm-review-record.py` as the single
     owner of model-family derivation.
  4. Full inventory reconciliation: verifies `criteria_trace` covers every ID in
     `case-plan.md`'s `## Contract criteria` and every row in `## Required cases`
     (rejecting omissions, undeclared rows, and duplicates), and verifies
     `decision_point_faults` covers every atomic decision ID in `## Decision points`
     at its exact `<repo-relative-path>::<symbol>` location present in `<head>` and
     modified in `merge_base..head`.

Exit codes:
  0  ready (or out of scope under --auto)
  1  blocked or unreadable/malformed evidence
  2  usage or invalid CLI input
"""
import argparse
import ast
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

BIN = Path(__file__).resolve().parent
DEFAULT_GUARD_DESIGN_SKILL = Path.home() / ".agents" / "skills" / "guard-design" / "SKILL.md"
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_SHA_RE = re.compile(r"^[0-9a-f]{40}$|^[0-9a-f]{64}$")
ID_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.-]*$")
LOCATION_RE = re.compile(r"^([^:\s][^:]*)::([A-Za-z_][A-Za-z0-9_]*)$")
SCOPE_LINE_RE = re.compile(r"^Guard-design\s+scope:\s*(.*)$", re.IGNORECASE)
VALID_SCOPES = {"strict", "standard", "exempt-p12"}
VALID_FAULT_KINDS = {"absent", "unreadable", "failed", "stale", "malformed", "forged"}
VALID_VERDICTS = {"PASS", "PASS WITH NOTES"}

_RECORD_MODULE = []


def load_record_module():
    if not _RECORD_MODULE:
        spec = importlib.util.spec_from_file_location("fm_review_record", BIN / "fm-review-record.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _RECORD_MODULE.append(module)
    return _RECORD_MODULE[0]


def derive_model_family(model_id):
    mod = load_record_module()
    try:
        return mod.model(model_id, "model")
    except Exception:
        return "unknown"


def clean_git_env():
    env = {k: v for k, v in os.environ.items()
           if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = os.devnull
    return env


def git_run(repo_dir, *args):
    return subprocess.run(["git", "-C", str(repo_dir), *args],
                          capture_output=True, text=True, check=False, env=clean_git_env())


def read_regular_file_stat(path):
    """Open a regular, non-symlink file with O_NOFOLLOW|O_NONBLOCK and return (bytes, mtime, mtime_ns)."""
    try:
        fd = os.open(str(path), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError as exc:
        raise OSError(f"{path} cannot be opened as a regular non-symlink file ({exc.strerror or exc})") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise OSError(f"{path} is not a regular file")
        with os.fdopen(fd, "rb") as stream:
            fd = -1
            data = stream.read()
        return data, info.st_mtime, info.st_mtime_ns
    finally:
        if fd >= 0:
            os.close(fd)


def read_regular_file(path):
    """Open a regular, non-symlink file with O_NOFOLLOW and return (bytes, mtime)."""
    data, mtime, _ = read_regular_file_stat(path)
    return data, mtime


def digest_or_marker(path):
    if path is None:
        return "none"
    p = Path(path)
    if not os.path.lexists(str(p)):
        return "absent"
    if p.is_symlink():
        return "symlink"
    try:
        data, _ = read_regular_file(p)
        return hashlib.sha256(data).hexdigest()
    except OSError:
        return "unreadable"


def snapshot_input(path, include_mtime=False):
    """Read one input file ONCE, returning (exists, raw_bytes, mtime, error, digest_marker)."""
    if path is None:
        return False, None, None, None, "absent"
    p = Path(path)
    if not os.path.lexists(str(p)):
        return False, None, None, None, "absent"
    try:
        data, mtime, mtime_ns = read_regular_file_stat(p)
        digest = hashlib.sha256(data).hexdigest()
        marker = f"{digest}:{mtime_ns}" if include_mtime else digest
        return True, data, mtime, None, marker
    except OSError as exc:
        return True, None, None, exc, "unreadable"


def iter_unfenced_lines(text):
    """Yield (line_no, raw_line, current_h2_lower) outside CommonMark fenced and indented code blocks."""
    in_fence = None  # (char, length, indent)
    list_indent = None
    h2 = ""
    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.rstrip("\r\n")
        stripped = line.strip()
        if in_fence is not None:
            close_m = re.match(r"^( *)(`{3,}|~{3,})[ \t]*$", line)
            if close_m:
                c_ind, marker_str = len(close_m.group(1)), close_m.group(2)
                if c_ind <= in_fence[2] + 3 and marker_str[0] == in_fence[0] and len(marker_str) >= in_fence[1]:
                    in_fence = None
            continue
        if not stripped:
            continue
        expanded = line.expandtabs(4)
        leading = len(expanded) - len(expanded.lstrip(" "))
        list_m = re.match(r"^( *)(?:[-*+]|\d+[.)])[ \t]+", expanded)
        if list_m:
            # List item at root or nested inside current list updates active list content indent.
            if len(list_m.group(1)) <= 3 or (list_indent is not None and len(list_m.group(1)) <= list_indent + 3):
                list_indent = len(list_m.group(0))
        elif leading <= 3:
            list_indent = None
        fence_bt = re.match(r"^( *)(`{3,})[^`]*$", expanded)
        fence_ti = re.match(r"^( *)(~{3,}).*$", expanded)
        fence = fence_bt or fence_ti
        if fence:
            f_ind = len(fence.group(1))
            if f_ind <= 3 or (list_indent is not None and f_ind <= list_indent + 3):
                marker_str = fence.group(2)
                in_fence = (marker_str[0], len(marker_str), f_ind)
                continue
        # Indented code block (4+ spaces outside a list, or 4+ spaces past list content indent) is not prose or heading.
        if (list_indent is None and leading >= 4) or (list_indent is not None and leading >= list_indent + 4):
            continue
        h2_m = re.match(r"^ {0,3}##[ \t]+(.+)$", line)
        if h2_m:
            h2 = h2_m.group(1).strip().lower()
        yield lineno, line, h2


def parse_brief_scope(brief_path, snap=None):
    """Parse Guard-design scope line(s) outside fences and outside Captain's intent.

    Returns (scope, error_reason): scope in ('strict', 'standard', 'exempt-p12', None).
    """
    if snap is not None:
        exists, raw, _, exc, _ = snap
        if not exists:
            return None, None
        if exc is not None or raw is None:
            return "invalid", f"brief {brief_path} could not be read: {exc}"
        try:
            text = raw.decode("utf-8")
        except UnicodeError as uexc:
            return "invalid", f"brief {brief_path} could not be read: {uexc}"
    else:
        if not brief_path or not os.path.lexists(str(brief_path)):
            return None, None
        try:
            raw, _ = read_regular_file(brief_path)
            text = raw.decode("utf-8")
        except (OSError, UnicodeError) as exc:
            return "invalid", f"brief {brief_path} could not be read: {exc}"
    found = set()
    for _, line, h2 in iter_unfenced_lines(text):
        if h2 == "captain's intent":
            continue
        match = SCOPE_LINE_RE.match(line.strip())
        if not match:
            continue
        rest = match.group(1).strip()
        if not rest:
            return "invalid", "Guard-design scope line has no value"
        token = rest.split()[0].lower()
        if token not in VALID_SCOPES:
            return "invalid", f"Guard-design scope has unrecognized value {token!r}"
        found.add(token)
    if not found:
        return None, None
    if len(found) > 1:
        return "invalid", f"conflicting Guard-design scope declarations: {', '.join(sorted(found))}"
    return next(iter(found)), None


def registry_has_strict_diff(repo_dir, merge_base, head):
    """True when merge_base..head adds or modifies an irreversible or tier-A guard in docs/guards/registry.json."""
    diff = git_run(repo_dir, "diff", "--name-only", "-z", "--no-renames", merge_base, head, "--", "docs/guards/registry.json")
    if diff.returncode != 0:
        return True, "cannot inspect docs/guards/registry.json diff"
    if not diff.stdout:
        return False, None
    head_show = git_run(repo_dir, "show", f"{head}:docs/guards/registry.json")
    if head_show.returncode != 0:
        return False, None  # file deleted in head
    try:
        head_reg = json.loads(head_show.stdout)
    except ValueError:
        return True, "modified docs/guards/registry.json at head is not valid JSON"
    if not isinstance(head_reg, dict) or not isinstance(head_reg.get("guards"), list):
        return True, "modified docs/guards/registry.json at head has invalid guards list"
    head_guards = {}
    for idx, entry in enumerate(head_reg["guards"]):
        if not isinstance(entry, dict):
            return True, f"modified docs/guards/registry.json guards[{idx}] is not an object"
        gid = entry.get("id")
        if not isinstance(gid, str) or not gid.strip():
            return True, f"modified docs/guards/registry.json guards[{idx}] has missing or invalid id"
        if gid in head_guards:
            return True, f"modified docs/guards/registry.json contains duplicate guard id {gid!r}"
        head_guards[gid] = entry
    base_guards = {}
    base_show = git_run(repo_dir, "show", f"{merge_base}:docs/guards/registry.json")
    if base_show.returncode == 0:
        try:
            base_reg = json.loads(base_show.stdout)
            if isinstance(base_reg, dict) and isinstance(base_reg.get("guards"), list):
                for entry in base_reg["guards"]:
                    if isinstance(entry, dict) and isinstance(entry.get("id"), str) and entry["id"].strip():
                        base_guards[entry["id"]] = entry
        except (ValueError, TypeError, AttributeError):
            base_guards = {}
    valid_harms = {"irreversible", "reversible"}
    valid_tiers = {"A", "B", "C"}
    strict_found = False
    for gid, entry in head_guards.items():
        if base_guards.get(gid) == entry:
            continue
        harm_raw = entry.get("harm")
        tier_raw = entry.get("tier")
        if not isinstance(harm_raw, str) or harm_raw.strip().lower() not in valid_harms:
            return True, f"modified docs/guards/registry.json guard {gid!r} has missing or invalid harm classification {harm_raw!r}"
        if not isinstance(tier_raw, str) or tier_raw.strip().upper() not in valid_tiers:
            return True, f"modified docs/guards/registry.json guard {gid!r} has missing or invalid tier classification {tier_raw!r}"
        if harm_raw.strip().lower() == "irreversible" or tier_raw.strip().upper() == "A":
            strict_found = True
    for gid, bentry in base_guards.items():
        if gid in head_guards:
            continue
        bharm = bentry.get("harm")
        btier = bentry.get("tier")
        if (isinstance(bharm, str) and bharm.strip().lower() == "irreversible") or (isinstance(btier, str) and btier.strip().upper() == "A"):
            strict_found = True
    return strict_found, None


def resolve_scope_cross_home(require_brief_or_scope, brief_snap, brief_scope=None, has_readiness=False):
    """Cross-home non-ship records require an originating brief with explicit scope (or readiness.json) or explicit non-Strict scope."""
    if not require_brief_or_scope:
        return None, None
    brief_exists, brief_raw, _, brief_exc, _ = brief_snap
    if brief_exists:
        if brief_exc is not None or brief_raw is None:
            return "invalid", f"cross-home landing originating brief.md is unreadable: {brief_exc}"
        try:
            brief_text = brief_raw.decode("utf-8")
        except UnicodeError as uexc:
            return "invalid", f"cross-home landing originating brief.md is unreadable: {uexc}"
        if not brief_text.strip():
            return "invalid", "cross-home landing originating brief.md is empty; provide a non-empty originating brief or omit it with explicit guard_design_scope=standard|exempt-p12"
        if brief_scope is None and not has_readiness:
            if require_brief_or_scope in ("standard", "exempt-p12"):
                return require_brief_or_scope, None
            return "invalid", "cross-home landing originating brief.md declares no Guard-design scope and has no readiness.json; declare Guard-design scope in brief.md or set explicit guard_design_scope=standard|exempt-p12"
        return None, None
    if require_brief_or_scope == "__missing__":
        return "invalid", "cross-home landing requires originating readiness_dir or explicit guard_design_scope=standard|exempt-p12"
    val = require_brief_or_scope.strip().lower()
    if val not in ("standard", "exempt-p12"):
        return "invalid", f"cross-home guard_design_scope {val!r} must be standard or exempt-p12 (use readiness_dir for strict)"
    return val, None


def resolve_scope_exempt(scope_token):
    """P12 exemption opts out before Strict checks (zero delay to P12)."""
    return scope_token == "exempt-p12"


def resolve_scope_conflict(scope_token, strict_registry_diff):
    """A standard scope declaration conflicts with a Strict-guard registry diff."""
    if scope_token == "standard" and strict_registry_diff:
        return "conflicting scope: brief/meta declares standard while diff adds or modifies an irreversible or tier-A guard in docs/guards/registry.json"
    return None


def resolve_scope_readiness_file(record_dir, snap=None):
    """Presence of readiness.json (even as a symlink) puts the task in scope for validation."""
    if snap is not None:
        return snap[0]
    return os.path.lexists(str(Path(record_dir) / "readiness.json"))


def resolve_effective_config_path(explicit_config):
    if explicit_config:
        return Path(explicit_config), True
    return DEFAULT_GUARD_DESIGN_SKILL, False


def verify_plan_hash(record_dir, readiness, plan_snap=None, sha_snap=None):
    """Check case-plan.md, case-plan.sha256, and readiness.plan_sha256 match exactly."""
    reasons = []
    plan_path = Path(record_dir) / "case-plan.md"
    sha_path = Path(record_dir) / "case-plan.sha256"
    plan_text, actual_sha, sha_mtime = None, None, None
    try:
        if plan_snap is not None:
            exists, plan_bytes, _, exc, _ = plan_snap
            if not exists:
                raise FileNotFoundError(str(plan_path))
            if exc is not None or plan_bytes is None:
                raise exc or OSError("unreadable")
        else:
            plan_bytes, _ = read_regular_file(plan_path)
        plan_text = plan_bytes.decode("utf-8")
        if not plan_text.strip():
            reasons.append("case-plan.md is empty")
        actual_sha = hashlib.sha256(plan_bytes).hexdigest()
    except (OSError, UnicodeError) as exc:
        reasons.append(f"case-plan.md unavailable: {exc}")
    try:
        if sha_snap is not None:
            exists, sha_bytes, sha_mtime, exc, _ = sha_snap
            if not exists:
                raise FileNotFoundError(str(sha_path))
            if exc is not None or sha_bytes is None:
                raise exc or OSError("unreadable")
        else:
            sha_bytes, sha_mtime = read_regular_file(sha_path)
        tokens = sha_bytes.decode("utf-8").split()
        recorded = tokens[0].lower() if tokens else ""
        if not SHA256_RE.match(recorded):
            reasons.append("case-plan.sha256 does not contain a valid 64-hex SHA-256 digest")
        elif actual_sha and recorded != actual_sha:
            reasons.append("case-plan.sha256 does not match case-plan.md bytes")
    except (OSError, UnicodeError) as exc:
        reasons.append(f"case-plan.sha256 unavailable: {exc}")
    declared_sha = readiness.get("plan_sha256")
    if not isinstance(declared_sha, str) or not SHA256_RE.match(declared_sha):
        reasons.append("readiness.json plan_sha256 must be a 64-hex lowercase SHA-256")
    elif actual_sha and declared_sha != actual_sha:
        reasons.append("readiness.json plan_sha256 does not match case-plan.md")
    return reasons, plan_text, actual_sha, sha_mtime


def verify_config_hash(readiness, config_path, explicit, config_snap=None):
    """Check readiness.config_sha256 against the resolved effective config file."""
    reasons = []
    declared = readiness.get("config_sha256")
    if not isinstance(declared, str) or not SHA256_RE.match(declared):
        reasons.append("readiness.json config_sha256 must be a 64-hex lowercase SHA-256")
        return reasons
    if config_path is None:
        return reasons
    try:
        if config_snap is not None:
            exists, raw, _, exc, _ = config_snap
            if not exists:
                if not explicit:
                    return reasons
                raise FileNotFoundError(str(config_path))
            if exc is not None or raw is None:
                raise exc or OSError("unreadable")
        else:
            if not explicit and not os.path.lexists(str(config_path)):
                return reasons
            raw, _ = read_regular_file(config_path)
    except OSError as exc:
        if explicit:
            reasons.append(f"effective config file unavailable: {exc}")
        else:
            reasons.append(f"default guard-design config unreadable: {exc}")
        return reasons
    actual = hashlib.sha256(raw).hexdigest()
    if declared != actual:
        reasons.append("readiness.json config_sha256 does not match effective guard-design skill digest")
    return reasons


def verify_head_binding(readiness, head):
    declared = readiness.get("head_sha")
    if not isinstance(declared, str) or declared != head:
        return [f"readiness.json head_sha ({declared!r}) does not match target head {head}"]
    return []


def verify_base_binding(readiness, merge_base):
    declared = readiness.get("base_sha")
    if not isinstance(declared, str) or declared != merge_base:
        return [f"readiness.json base_sha ({declared!r}) does not match merge-base {merge_base}"]
    return []


def verify_plan_timing(sha_mtime, earliest_author, readiness, plan_text):
    """Verify case-plan.sha256 predates earliest commit in merge_base..head, or late_plan is explicitly disclosed."""
    if sha_mtime is None or earliest_author is None:
        return []
    if sha_mtime <= earliest_author:
        return []
    if readiness.get("late_plan") is not True:
        return ["case-plan.sha256 postdates the earliest commit in merge_base..head and late_plan is not true"]
    reason = readiness.get("late_reason")
    if not isinstance(reason, str) or not reason.strip():
        return ["late_plan is true but late_reason is missing or empty"]
    disclosed = False
    if plan_text:
        for _, line, _ in iter_unfenced_lines(plan_text):
            if re.search(r"\blate\b", line, re.IGNORECASE):
                disclosed = True
                break
    if not disclosed:
        return ["late_plan is true but case-plan.md contains no explicit late disclosure"]
    return []


def verify_pre_code_timing(check_mtime, earliest_author):
    """pre-code-check.md must predate the earliest commit in merge_base..head (no waiver)."""
    if check_mtime is None or earliest_author is None:
        return []
    if check_mtime > earliest_author:
        return ["pre-code-check.md postdates the earliest commit in merge_base..head (late pre-code check is not waived)"]
    return []


def parse_pre_code_headers(check_path, expected_plan_sha, design_path, check_snap=None, design_snap=None):
    """Parse Model, Verdict, Plan-SHA256, and Design-SHA256 headers from pre-code-check.md."""
    reasons = []
    models, verdicts, plan_shas, design_shas = [], [], [], []
    check_mtime = None
    try:
        if check_snap is not None:
            exists, raw, check_mtime, exc, _ = check_snap
            if not exists:
                raise FileNotFoundError(str(check_path))
            if exc is not None or raw is None:
                raise exc or OSError("unreadable")
        else:
            raw, check_mtime = read_regular_file(check_path)
        text = raw.decode("utf-8")
    except (OSError, UnicodeError) as exc:
        return [f"pre-code-check.md unavailable: {exc}"], [], None
    if not text.strip():
        return ["pre-code-check.md is empty"], [], check_mtime
    for _, line, _ in iter_unfenced_lines(text):
        s = line.strip()
        m = re.match(r"^Model:\s*(\S+)\s*$", s)
        if m:
            models.append(m.group(1))
            continue
        v = re.match(r"^Verdict:\s*(.+?)\s*$", s)
        if v:
            verdicts.append(v.group(1))
            continue
        p = re.match(r"^Plan-SHA256:\s*([0-9a-fA-F]{64})\s*$", s)
        if p:
            plan_shas.append(p.group(1).lower())
            continue
        d = re.match(r"^Design-SHA256:\s*([0-9a-fA-F]{64})\s*$", s)
        if d:
            design_shas.append(d.group(1).lower())
            continue
    if not verdicts:
        reasons.append("pre-code-check.md missing Verdict: header")
    elif len(set(verdicts)) > 1:
        reasons.append(f"pre-code-check.md has conflicting Verdict headers: {sorted(set(verdicts))}")
    elif verdicts[0] not in VALID_VERDICTS:
        reasons.append(f"pre-code-check.md Verdict is {verdicts[0]!r}, expected PASS or PASS WITH NOTES")
    if not models:
        reasons.append("pre-code-check.md missing Model: header")
    if not plan_shas:
        reasons.append("pre-code-check.md missing Plan-SHA256: header")
    elif len(set(plan_shas)) > 1:
        reasons.append("pre-code-check.md has conflicting Plan-SHA256 headers")
    elif expected_plan_sha and plan_shas[0] != expected_plan_sha:
        reasons.append("pre-code-check.md Plan-SHA256 does not match case-plan.md")
    design_exists = design_snap[0] if design_snap is not None else os.path.lexists(str(design_path))
    if design_exists:
        try:
            if design_snap is not None:
                _, design_bytes, _, dexc, _ = design_snap
                if dexc is not None or design_bytes is None:
                    raise dexc or OSError("unreadable")
            else:
                design_bytes, _ = read_regular_file(design_path)
            actual_design_sha = hashlib.sha256(design_bytes).hexdigest()
            if not design_shas:
                reasons.append("pre-code-check.md missing Design-SHA256: header while design.md exists")
            elif len(set(design_shas)) > 1:
                reasons.append("pre-code-check.md has conflicting Design-SHA256 headers")
            elif design_shas[0] != actual_design_sha:
                reasons.append("pre-code-check.md Design-SHA256 does not match design.md")
        except OSError as exc:
            reasons.append(f"design.md unavailable: {exc}")
    return reasons, sorted(set(models)), check_mtime


def verify_reviewer_independence(reviewer_models, declared_authors, derived_author_families):
    """Require a known reviewer family strictly outside all known author families (and 2 if any author is unknown)."""
    reasons = []
    if not isinstance(declared_authors, list) or not declared_authors or any(not isinstance(m, str) or not m.strip() for m in declared_authors):
        reasons.append("readiness.json author_models must be a non-empty list of model ids")
        declared_families = set()
    else:
        declared_families = {derive_model_family(m) for m in declared_authors}
    derived_set = {f.strip().lower() for f in derived_author_families if f.strip()}
    missing_derived = (derived_set - {"unknown"}) - declared_families
    if missing_derived:
        reasons.append(f"readiness.json author_models omits derived author family(ies): {', '.join(sorted(missing_derived))}")
    all_author_families = declared_families | derived_set
    known_author_families = all_author_families - {"unknown"}
    has_unknown_author = "unknown" in all_author_families

    reviewer_families = set()
    for m in reviewer_models:
        fam = derive_model_family(m)
        if fam == "unknown":
            reasons.append(f"pre-code-check.md reviewer model {m!r} has unknown family")
        else:
            reviewer_families.add(fam)
    qualifying = reviewer_families - known_author_families
    if has_unknown_author:
        if len(qualifying) < 2:
            reasons.append("unknown author family requires at least two distinct known pre-code reviewer families outside all known author families")
    else:
        if not qualifying:
            reasons.append("pre-code-check.md requires at least one known reviewer family outside all known author families")
    return reasons


def _split_markdown_row(stripped):
    """Split one GFM table row preserving empty leading/trailing cells (strips at most one outer pipe each side)."""
    s = stripped
    if s.startswith("|"):
        s = s[1:]
    if s.endswith("|"):
        s = s[:-1]
    return [c.strip().strip("`") for c in s.split("|")]


def parse_markdown_table(text, heading_lower):
    """Return list of cell-lists for the first Markdown table under `## <heading_lower>`."""
    rows = []
    in_section = False
    seen_header = False
    seen_sep = False
    for _, line, h2 in iter_unfenced_lines(text):
        stripped = line.strip()
        if re.match(r"^ {0,3}##[ \t]+", line):
            in_section = (h2 == heading_lower)
            if in_section:
                seen_header = False
                seen_sep = False
            continue
        if not in_section:
            continue
        if not stripped or re.match(r"^ {0,3}#{1,6}(?:[ \t]|$)", line) or "|" not in stripped:
            if seen_sep:
                break
            if seen_header:
                seen_header = False
            continue
        cells = _split_markdown_row(stripped)
        if not seen_header:
            seen_header = True
            continue
        if not seen_sep:
            if cells and all(re.fullmatch(r":?-{3,}:?", c.replace(" ", "")) for c in cells):
                seen_sep = True
                continue
            seen_header = False
            continue
        rows.append(cells)
    return rows


def check_criteria_trace(plan_text, readiness):
    """Reconcile criteria_trace against all ## Contract criteria IDs and all ## Required cases row IDs."""
    reasons = []
    criteria_rows = parse_markdown_table(plan_text or "", "contract criteria")
    case_rows = parse_markdown_table(plan_text or "", "required cases")
    declared_criteria = []
    for idx, row in enumerate(criteria_rows):
        if not row or not ID_RE.match(row[0]):
            reasons.append(f"case-plan.md '## Contract criteria' row {idx + 1} has invalid ID {row[0] if row else ''!r}")
            continue
        declared_criteria.append(row[0])
    declared_cases = []
    for idx, row in enumerate(case_rows):
        if not row or not ID_RE.match(row[0]):
            reasons.append(f"case-plan.md '## Required cases' row {idx + 1} has invalid ID {row[0] if row else ''!r}")
            continue
        declared_cases.append(row[0])
    if not declared_criteria:
        reasons.append("case-plan.md must declare at least one ID in a '## Contract criteria' table")
    if not declared_cases:
        reasons.append("case-plan.md must declare at least one row ID in a '## Required cases' table")
    trace = readiness.get("criteria_trace")
    if not isinstance(trace, list) or not trace:
        reasons.append("readiness.json criteria_trace must be a non-empty list")
        return reasons
    seen_pairs = set()
    covered_criteria = set()
    covered_cases = set()
    case_set = set(declared_cases)
    for idx, item in enumerate(trace):
        if not isinstance(item, dict):
            reasons.append(f"criteria_trace[{idx}] must be an object")
            continue
        cid = item.get("id")
        prow = item.get("plan_row")
        cmd = item.get("test_command")
        obs = item.get("observed")
        res = item.get("result")
        for fname, fval in (("id", cid), ("plan_row", prow), ("test_command", cmd), ("observed", obs)):
            if not isinstance(fval, str) or not fval.strip():
                reasons.append(f"criteria_trace[{idx}].{fname} must be a non-empty string")
        if res != "pass":
            reasons.append(f"criteria_trace[{idx}] ({cid}/{prow}) result is {res!r}, must be 'pass'")
            continue
        if isinstance(cid, str) and isinstance(prow, str):
            pair = (cid, prow)
            if pair in seen_pairs:
                reasons.append(f"criteria_trace contains duplicate (id, plan_row) pair {pair}")
            seen_pairs.add(pair)
            if case_set and prow not in case_set:
                reasons.append(f"criteria_trace[{idx}] references undeclared plan_row {prow!r}")
            else:
                covered_cases.add(prow)
            covered_criteria.add(cid)
    missing_criteria = [c for c in declared_criteria if c not in covered_criteria]
    if missing_criteria:
        reasons.append(f"criteria_trace omits declared contract criteria: {', '.join(missing_criteria)}")
    missing_cases = [r for r in declared_cases if r not in covered_cases]
    if missing_cases:
        reasons.append(f"criteria_trace omits declared required case rows: {', '.join(missing_cases)}")
    return reasons


def blob_contains_symbol(path_str, content, symbol):
    """Verify the named symbol exists in the candidate blob."""
    if path_str.endswith(".py"):
        try:
            tree = ast.parse(content)
        except SyntaxError:
            return False
        for node in ast.walk(tree):
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and node.name == symbol:
                return True
        return False
    return re.search(rf"(?<![A-Za-z0-9_]){re.escape(symbol)}(?![A-Za-z0-9_])", content) is not None


def check_decision_faults(plan_text, readiness, repo_dir, merge_base, head):
    """Reconcile decision_point_faults against every atomic ID and <path>::<symbol> in ## Decision points."""
    reasons = []
    dp_rows = parse_markdown_table(plan_text or "", "decision points")
    declared = {}
    for idx, row in enumerate(dp_rows):
        if len(row) < 2 or not ID_RE.match(row[0]):
            reasons.append(f"case-plan.md '## Decision points' row {idx + 1} is malformed: {row!r}")
            continue
        did, loc = row[0], row[1]
        if did in declared:
            reasons.append(f"case-plan.md declares duplicate decision ID {did!r}")
        if not LOCATION_RE.match(loc):
            reasons.append(f"case-plan.md decision {did!r} location {loc!r} must use '<repo-relative-path>::<symbol>'")
        declared[did] = loc
    if not declared:
        reasons.append("case-plan.md must declare at least one atomic branch in '## Decision points'")
    faults = readiness.get("decision_point_faults")
    if not isinstance(faults, list) or not faults:
        reasons.append("readiness.json decision_point_faults must be a non-empty list")
        return reasons
    diff = git_run(repo_dir, "diff", "--name-only", "-z", "--no-renames", "--diff-filter=AM", merge_base, head)
    if diff.returncode != 0:
        reasons.append("cannot compute changed files in merge_base..head")
        return reasons
    changed_files = {p for p in diff.stdout.split("\x00") if p}
    blob_cache = {}
    covered = set()
    for idx, item in enumerate(faults):
        if not isinstance(item, dict):
            reasons.append(f"decision_point_faults[{idx}] must be an object")
            continue
        did = item.get("decision_id")
        loc = item.get("location")
        branch = item.get("branch")
        fkind = item.get("fault_kind")
        tcmd = item.get("test_command")
        res = item.get("result")
        ccmd = item.get("control_command")
        cobs = item.get("control_observed")
        for fname, fval in (("decision_id", did), ("location", loc), ("branch", branch),
                            ("test_command", tcmd), ("control_command", ccmd), ("control_observed", cobs)):
            if not isinstance(fval, str) or not fval.strip():
                reasons.append(f"decision_point_faults[{idx}].{fname} must be a non-empty string")
        if fkind not in VALID_FAULT_KINDS:
            reasons.append(f"decision_point_faults[{idx}].fault_kind {fkind!r} must be one of {sorted(VALID_FAULT_KINDS)}")
        if res != "pass":
            reasons.append(f"decision_point_faults[{idx}] ({did}) result is {res!r}, must be 'pass'")
            continue
        if did not in declared:
            reasons.append(f"decision_point_faults[{idx}] references undeclared decision_id {did!r}")
            continue
        if loc != declared[did]:
            reasons.append(f"decision_point_faults[{idx}] ({did}) location {loc!r} does not match declared {declared[did]!r}")
            continue
        m = LOCATION_RE.match(loc)
        if not m:
            reasons.append(f"decision_point_faults[{idx}] ({did}) location {loc!r} is malformed")
            continue
        rel_path, symbol = m.group(1), m.group(2)
        if rel_path not in changed_files:
            reasons.append(f"decision_point_faults[{idx}] ({did}) file {rel_path!r} is not added/modified in merge_base..head")
            continue
        if rel_path not in blob_cache:
            show = git_run(repo_dir, "show", f"{head}:{rel_path}")
            blob_cache[rel_path] = show.stdout if show.returncode == 0 else None
        content = blob_cache[rel_path]
        if content is None:
            reasons.append(f"decision_point_faults[{idx}] ({did}) file {rel_path!r} does not exist at {head}")
            continue
        if not blob_contains_symbol(rel_path, content, symbol):
            reasons.append(f"decision_point_faults[{idx}] ({did}) symbol {symbol!r} not found in {head}:{rel_path}")
            continue
        covered.add(did)
    missing = [did for did in declared if did not in covered]
    if missing:
        reasons.append(f"decision_point_faults omits declared decision branch(es): {', '.join(missing)}")
    return reasons


def run_check(args):
    record_dir = Path(args.record_dir)
    repo_dir = Path(args.repo_dir)
    base = args.base
    head = args.head
    brief_path = Path(args.brief) if args.brief else (record_dir / "brief.md")
    config_path, explicit_config = resolve_effective_config_path(args.config_file)
    design_path = record_dir / "design.md"
    plan_path = record_dir / "case-plan.md"
    sha_path = record_dir / "case-plan.sha256"
    pre_check_path = record_dir / "pre-code-check.md"
    readiness_path = record_dir / "readiness.json"

    # Snapshot every input ONCE so inputs_sha256 strictly hashes the exact bytes
    # (and mtime_ns for timing-sensitive inputs) validated.
    input_paths = {
        "brief": (brief_path, False),
        "case_plan": (plan_path, False),
        "case_plan_sha": (sha_path, True),
        "design": (design_path, False),
        "pre_code_check": (pre_check_path, True),
        "readiness": (readiness_path, False),
        "config": (config_path, False),
    }
    brief_snap = snapshot_input(brief_path, False)
    plan_snap = snapshot_input(plan_path, False)
    sha_snap = snapshot_input(sha_path, True)
    design_snap = snapshot_input(design_path, False)
    pre_check_snap = snapshot_input(pre_check_path, True)
    readiness_snap = snapshot_input(readiness_path, False)
    config_snap = snapshot_input(config_path, False)
    start_digests = {
        "brief": brief_snap[4],
        "case_plan": plan_snap[4],
        "case_plan_sha": sha_snap[4],
        "design": design_snap[4],
        "pre_code_check": pre_check_snap[4],
        "readiness": readiness_snap[4],
        "config": config_snap[4],
    }

    def build_result(ok, in_scope, reasons, plan_sha="", readiness_sha="", watch_keys=None):
        final_ok = ok
        final_reasons = list(reasons)
        keys_to_watch = list(watch_keys) if watch_keys is not None else list(input_paths.keys())
        if final_ok:
            # Verify no watched readiness input (including timing mtimes) changed during validation.
            changed = [
                name for name in keys_to_watch
                if snapshot_input(input_paths[name][0], input_paths[name][1])[4] != start_digests[name]
            ]
            if changed:
                final_ok = False
                final_reasons.append(f"guard readiness input changed during validation: {', '.join(sorted(changed))}")
        watched_digests = {name: start_digests[name] for name in keys_to_watch}
        vec = dict(watched_digests)
        vec["in_scope"] = in_scope
        inputs_sha = hashlib.sha256(json.dumps(vec, sort_keys=True, separators=(",", ":")).encode("ascii")).hexdigest()
        return {
            "schema": "fm-guard-readiness-result.v1",
            "ok": final_ok,
            "in_scope": in_scope,
            "reasons": final_reasons,
            "plan_sha256": plan_sha,
            "readiness_sha256": readiness_sha,
            "brief_sha256": brief_snap[4],
            "inputs_sha256": inputs_sha,
            "input_digests": watched_digests,
            "config_path": str(config_path),
        }

    # Validate git commits and compute merge_base and earliest commit author time.
    for label, ref in (("base", base), ("head", head)):
        if git_run(repo_dir, "cat-file", "-e", f"{ref}^{{commit}}").returncode != 0:
            return build_result(False, True, [f"{label} commit {ref} is not reachable in {repo_dir}"])
    mb_res = git_run(repo_dir, "merge-base", base, head)
    if mb_res.returncode != 0 or not COMMIT_SHA_RE.match(mb_res.stdout.strip()):
        return build_result(False, True, [f"cannot compute merge-base of {base} and {head} in {repo_dir}"])
    merge_base = mb_res.stdout.strip()

    # Scope resolution under --auto.
    in_scope = True
    if args.auto:
        brief_exists = brief_snap[0]
        brief_scope, brief_err = parse_brief_scope(brief_path, snap=brief_snap) if brief_exists else (None, None)
        if brief_err:
            return build_result(False, True, [brief_err])
        has_readiness = resolve_scope_readiness_file(record_dir, snap=readiness_snap)
        xh_scope, xh_err = resolve_scope_cross_home(
            args.require_brief_or_scope, brief_snap, brief_scope=brief_scope, has_readiness=has_readiness
        )
        if xh_err:
            return build_result(False, True, [xh_err])
        scope_token = brief_scope if brief_scope is not None else xh_scope
        if resolve_scope_exempt(scope_token):
            return build_result(True, False, [], watch_keys=("brief",))
        reg_strict, reg_err = registry_has_strict_diff(repo_dir, merge_base, head)
        if reg_err:
            return build_result(False, True, [reg_err])
        conflict = resolve_scope_conflict(scope_token, reg_strict)
        if conflict:
            return build_result(False, True, [conflict])
        in_scope = (scope_token == "strict") or has_readiness or reg_strict
        if not in_scope:
            return build_result(True, False, [], watch_keys=("brief", "readiness"))

    log_res = git_run(repo_dir, "log", "--format=%at", f"{merge_base}..{head}")
    if log_res.returncode != 0:
        return build_result(False, True, [f"cannot read commit log for {merge_base}..{head}"])
    author_times = [int(t) for t in log_res.stdout.splitlines() if t.strip().isdigit()]
    if not author_times:
        return build_result(False, True, [f"commit range {merge_base}..{head} is empty"])
    earliest_author = min(author_times)

    # Full Strict readiness validation.
    reasons = []
    try:
        r_exists, readiness_bytes, _, r_exc, _ = readiness_snap
        if not r_exists:
            raise FileNotFoundError(str(readiness_path))
        if r_exc is not None or readiness_bytes is None:
            raise r_exc or OSError("unreadable")
        readiness_sha = hashlib.sha256(readiness_bytes).hexdigest()
        readiness = json.loads(readiness_bytes.decode("utf-8"))
        if not isinstance(readiness, dict):
            raise ValueError("top-level JSON must be an object")
    except (OSError, UnicodeError, ValueError) as exc:
        return build_result(False, True, [f"readiness.json unavailable or invalid: {exc}"])

    if readiness.get("schema") != "fm-guard-readiness.v1":
        reasons.append(f"readiness.json schema must be 'fm-guard-readiness.v1', got {readiness.get('schema')!r}")
    if readiness.get("tier") != "strict":
        reasons.append(f"readiness.json tier must be 'strict', got {readiness.get('tier')!r}")
    harm = readiness.get("harm_record")
    if not isinstance(harm, str) or not harm.strip():
        reasons.append("readiness.json harm_record must be a non-empty string")
    probe = readiness.get("pre_code_probe")
    if (not isinstance(probe, dict)
            or not isinstance(probe.get("command"), str) or not probe["command"].strip()
            or not isinstance(probe.get("observed"), str) or not probe["observed"].strip()):
        reasons.append("readiness.json pre_code_probe must include non-empty command and observed")

    plan_reasons, plan_text, plan_sha, sha_mtime = verify_plan_hash(record_dir, readiness, plan_snap=plan_snap, sha_snap=sha_snap)
    reasons.extend(plan_reasons)
    reasons.extend(verify_config_hash(readiness, config_path, explicit_config, config_snap=config_snap))
    reasons.extend(verify_head_binding(readiness, head))
    reasons.extend(verify_base_binding(readiness, merge_base))
    reasons.extend(verify_plan_timing(sha_mtime, earliest_author, readiness, plan_text))

    check_reasons, reviewer_models, check_mtime = parse_pre_code_headers(
        pre_check_path, plan_sha, design_path, check_snap=pre_check_snap, design_snap=design_snap)
    reasons.extend(check_reasons)
    reasons.extend(verify_pre_code_timing(check_mtime, earliest_author))

    derived_families = args.derived_author_families.split(",") if args.derived_author_families else []
    reasons.extend(verify_reviewer_independence(reviewer_models, readiness.get("author_models"), derived_families))
    reasons.extend(check_criteria_trace(plan_text, readiness))
    reasons.extend(check_decision_faults(plan_text, readiness, repo_dir, merge_base, head))

    return build_result(not reasons, True, reasons, plan_sha=plan_sha or "", readiness_sha=readiness_sha)


def emit_outcome(result, as_json, record_dir):
    if as_json:
        print(json.dumps(result, separators=(",", ":")))
    elif result["ok"]:
        status = "ready" if result["in_scope"] else "out-of-scope"
        print(f"guard-readiness: {status}")
    else:
        detail = "; ".join(result["reasons"])
        print(f"REFUSED: guard=guard-readiness-gate rule=strict-pre-review-readiness missing={detail}")
        print(f"completing-command: python3 bin/fm-guard-readiness.py check --record-dir {record_dir} --repo-dir <worktree> --base <base> --head <head>")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    chk = sub.add_parser("check", help="validate Strict-tier pre-review guard readiness")
    chk.add_argument("--record-dir", required=True)
    chk.add_argument("--repo-dir", required=True)
    chk.add_argument("--base", required=True)
    chk.add_argument("--head", required=True)
    chk.add_argument("--brief", default="")
    chk.add_argument("--config-file", default="")
    chk.add_argument("--derived-author-families", default="")
    chk.add_argument("--require-brief-or-scope", default="")
    chk.add_argument("--auto", action="store_true")
    chk.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    if not COMMIT_SHA_RE.match(args.base) or not COMMIT_SHA_RE.match(args.head):
        msg = "base and head must be full 40- or 64-hex commit SHAs"
        if args.json:
            print(json.dumps({"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [msg]}, separators=(",", ":")))
        else:
            print(f"error: {msg}", file=sys.stderr)
        return 2
    result = run_check(args)
    emit_outcome(result, args.json, args.record_dir)
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
