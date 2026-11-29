#!/usr/bin/env python3
"""Deterministic pre-review readiness gate for Strict-tier non-P12 guard/hook/machinery work.

Usage:
  fm-guard-readiness.py check --record-dir DIR --repo-dir REPO --base SHA --head SHA
      [--scope SCOPE] [--require-scope] [--config-file PATH]
      [--derived-author-families CSV] [--auto] [--json]

Single owner of the mechanical pre-review readiness contract (guard-design Step 3 and Step 4):
  1. Scope resolution (--auto): uses structured metadata (--scope strict|standard|exempt-p12),
     presence of `<record-dir>/readiness.json`, and `docs/guards/registry.json` diff for
     `irreversible` or `tier: "A"` guards. `exempt-p12` opts P12 work out immediately
     (zero delay, no readiness-file wait). Cross-home non-ship records (--require-scope)
     fail closed unless `readiness.json` is present or an explicit non-Strict scope is given.
  2. Target, config, plan-hash, probe, and timing binding: validates regular non-symlink
     artifacts (`case-plan.json`, `case-plan.sha256`, `pre-code-check.md`, `readiness.json`),
     exact SHA-256 digests (`plan_sha256`, `config_sha256`), exact `head_sha == head` and
     `base_sha == merge-base(base, head)`, non-empty `pre_code_probe`, and cooperative
     pre-code timing (allowing `late_plan: true` with reason and `late_plan_disclosed: true`
     in `case-plan.json`, never waiving late `pre-code-check.md`).
  3. Pre-code different-family check: verifies `pre-code-check.md` binds `Plan-SHA256`
     (and `Design-SHA256` when `design.md` exists), carries a non-conflicting
     `Verdict: PASS` or `Verdict: PASS WITH NOTES`, and names a known reviewer family
     strictly outside all known author families (reconciled against
     `--derived-author-families`), using `bin/fm-review-record.py` as the single owner of
     model-family derivation.
  4. Strict JSON inventory reconciliation: parses `case-plan.json` (`schema: "fm-case-plan.v1"`)
     with `json.loads()`, verifies `criteria_trace` covers every ID in `contract_criteria`
     and every row in `required_cases`, and verifies `decision_point_faults` covers every
     atomic decision ID in `decision_points` at its exact `<repo-relative-path>::<symbol>`
     location present in `<head>` and modified in `merge_base..head`.

Written limit (cooperative-agent model): file freshness checks bind validated content
and timing mtimes across the check and pre-dispatch boundary; an unsynchronized external
OS writer mutating files in the window between the final read and process spawn is
outside userspace scope.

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


def _reject_nonstandard_json_constant(token):
    raise ValueError(f"non-standard JSON constant {token!r} is not allowed")


def _reject_duplicate_json_keys(pairs):
    obj = {}
    for key, val in pairs:
        if key in obj:
            raise ValueError(f"duplicate JSON object key {key!r}")
        obj[key] = val
    return obj


def strict_json_loads(text):
    """Parse strict RFC 8259 JSON, rejecting duplicate object keys and NaN/Infinity constants."""
    return json.loads(
        text,
        object_pairs_hook=_reject_duplicate_json_keys,
        parse_constant=_reject_nonstandard_json_constant,
    )


def _is_strict_guard_entry(entry):
    if not isinstance(entry, dict):
        return False
    harm = entry.get("harm")
    tier = entry.get("tier")
    return (isinstance(harm, str) and harm.strip().lower() == "irreversible") or (
        isinstance(tier, str) and tier.strip().upper() == "A"
    )


def parse_scope_token(raw_scope):
    """Normalize structured --scope metadata token; refuse unrecognized non-empty tokens."""
    val = (raw_scope or "").strip().lower()
    if not val:
        return None, None
    if val not in VALID_SCOPES:
        return "invalid", f"guard_design_scope has unrecognized value {val!r}"
    return val, None


def registry_has_strict_diff(repo_dir, merge_base, head):
    """True when merge_base..head adds, modifies, downgrades, or deletes an irreversible or tier-A guard in docs/guards/registry.json."""
    diff = git_run(repo_dir, "diff", "--name-only", "-z", "--no-renames", merge_base, head, "--", "docs/guards/registry.json")
    if diff.returncode != 0:
        return True, "cannot inspect docs/guards/registry.json diff"
    if not diff.stdout:
        return False, None
    base_guards = {}
    base_parse_err = False
    base_show = git_run(repo_dir, "show", f"{merge_base}:docs/guards/registry.json")
    if base_show.returncode == 0:
        try:
            base_reg = strict_json_loads(base_show.stdout)
            if isinstance(base_reg, dict) and isinstance(base_reg.get("guards"), list):
                for entry in base_reg["guards"]:
                    if isinstance(entry, dict) and isinstance(entry.get("id"), str) and entry["id"].strip():
                        base_guards[entry["id"]] = entry
            else:
                base_parse_err = True
        except (ValueError, TypeError, AttributeError):
            base_parse_err = True
    if base_parse_err:
        return True, "base docs/guards/registry.json at merge-base could not be parsed as strict JSON"
    head_show = git_run(repo_dir, "show", f"{head}:docs/guards/registry.json")
    if head_show.returncode != 0:
        if any(_is_strict_guard_entry(bentry) for bentry in base_guards.values()):
            return True, None
        return False, None
    try:
        head_reg = strict_json_loads(head_show.stdout)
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
        if _is_strict_guard_entry(entry) or _is_strict_guard_entry(base_guards.get(gid)):
            strict_found = True
    for gid, bentry in base_guards.items():
        if gid in head_guards:
            continue
        if _is_strict_guard_entry(bentry):
            strict_found = True
    return strict_found, None


def resolve_scope_cross_home(require_scope, scope_token, has_readiness):
    """Cross-home non-ship records require readiness.json or an explicit guard_design_scope."""
    if not require_scope:
        return None
    if has_readiness or scope_token in VALID_SCOPES:
        return None
    return "cross-home landing requires originating readiness_dir with readiness.json or explicit guard_design_scope=standard|exempt-p12"


def resolve_scope_exempt(scope_token):
    """P12 exemption opts out before Strict checks (zero delay to P12)."""
    return scope_token == "exempt-p12"


def resolve_scope_conflict(scope_token, strict_registry_diff):
    """A standard scope declaration conflicts with a Strict-guard registry diff."""
    if scope_token == "standard" and strict_registry_diff:
        return "conflicting scope: guard_design_scope declares standard while diff adds, modifies, or deletes an irreversible or tier-A guard in docs/guards/registry.json"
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
    """Check case-plan.json, case-plan.sha256, and readiness.plan_sha256 match exactly."""
    reasons = []
    plan_path = Path(record_dir) / "case-plan.json"
    sha_path = Path(record_dir) / "case-plan.sha256"
    plan_obj, actual_sha, sha_mtime = None, None, None
    try:
        if plan_snap is not None:
            exists, plan_bytes, _, exc, _ = plan_snap
            if not exists:
                raise FileNotFoundError(str(plan_path))
            if exc is not None or plan_bytes is None:
                raise exc or OSError("unreadable")
        else:
            plan_bytes, _ = read_regular_file(plan_path)
        actual_sha = hashlib.sha256(plan_bytes).hexdigest()
        parsed = strict_json_loads(plan_bytes.decode("utf-8"))
        if not isinstance(parsed, dict):
            reasons.append("case-plan.json top-level value must be a JSON object")
        elif parsed.get("schema") != "fm-case-plan.v1":
            reasons.append(f"case-plan.json schema must be 'fm-case-plan.v1', got {parsed.get('schema')!r}")
        else:
            plan_obj = parsed
    except (OSError, UnicodeError, ValueError) as exc:
        reasons.append(f"case-plan.json unavailable or invalid: {exc}")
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
            reasons.append("case-plan.sha256 does not match case-plan.json bytes")
    except (OSError, UnicodeError) as exc:
        reasons.append(f"case-plan.sha256 unavailable: {exc}")
    declared_sha = readiness.get("plan_sha256")
    if not isinstance(declared_sha, str) or not SHA256_RE.match(declared_sha):
        reasons.append("readiness.json plan_sha256 must be a 64-hex lowercase SHA-256")
    elif actual_sha and declared_sha != actual_sha:
        reasons.append("readiness.json plan_sha256 does not match case-plan.json")
    return reasons, plan_obj, actual_sha, sha_mtime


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


def verify_plan_timing(sha_mtime, earliest_author_epoch, readiness, plan_obj):
    """Verify case-plan.sha256 predates earliest commit author time unless late_plan is explicitly disclosed."""
    if sha_mtime is None or earliest_author_epoch is None:
        return []
    late_plan = readiness.get("late_plan")
    if late_plan is not None and not isinstance(late_plan, bool):
        return ["readiness.json late_plan must be a boolean"]
    if sha_mtime <= earliest_author_epoch:
        return []
    if late_plan is True:
        reason = readiness.get("late_reason")
        if not isinstance(reason, str) or not reason.strip():
            return ["late_plan is true but readiness.json late_reason is missing or empty"]
        if not isinstance(plan_obj, dict) or plan_obj.get("late_plan_disclosed") is not True:
            return ["late_plan is true but case-plan.json does not set late_plan_disclosed: true"]
        return []
    return [f"case-plan.sha256 mtime ({int(sha_mtime)}) is after earliest commit author time ({earliest_author_epoch}); set late_plan=true with late_reason and late_plan_disclosed=true in case-plan.json"]


def parse_pre_code_headers(pre_check_path, expected_plan_sha, design_path, check_snap=None, design_snap=None):
    """Parse structured header block at top of pre-code-check.md (before first blank line)."""
    reasons = []
    models = []
    header_verdicts = []
    body_verdicts = []
    plan_shas = []
    design_shas = []
    check_mtime = None
    try:
        if check_snap is not None:
            exists, raw, check_mtime, exc, _ = check_snap
            if not exists:
                raise FileNotFoundError(str(pre_check_path))
            if exc is not None or raw is None:
                raise exc or OSError("unreadable")
        else:
            raw, check_mtime = read_regular_file(pre_check_path)
        text = raw.decode("utf-8")
    except (OSError, UnicodeError) as exc:
        return [f"pre-code-check.md unavailable: {exc}"], [], None

    def leading_indent_cols(s):
        col = 0
        for ch in s:
            if ch == " ":
                col += 1
            elif ch == "\t":
                col += 4 - (col % 4)
            else:
                break
        return col

    def list_marker_content_col(s):
        """Return content column if line begins a CommonMark list item at < 4 indent, else None."""
        col = 0
        pos = 0
        n = len(s)
        while pos < n and s[pos] in (" ", "\t"):
            col += 1 if s[pos] == " " else (4 - (col % 4))
            pos += 1
        if pos >= n:
            return None
        rest = s[pos:]
        lm = re.match(r"^(?:[-+*]|\d{1,9}[.)])(?:([ \t]+)|$)", rest)
        if not lm:
            return None
        marker_end = pos + len(lm.group(0))
        c = col
        for ch in s[pos:marker_end]:
            c += (4 - (c % 4)) if ch == "\t" else 1
        if not lm.group(1):
            c += 1
        return col, c

    header_re = re.compile(r"^\s*(Model|Verdict|Plan-SHA256|Design-SHA256):\s*(.+?)\s*$", re.IGNORECASE)
    heading_re = re.compile(r"^[ ]{0,3}#{1,6}(?:[ \t]+.*|[ \t]*)$")
    body_verdict_re = re.compile(r"^Verdict:\s*(.+?)\s*$", re.IGNORECASE)
    bt_fence_open_re = re.compile(r"^[ ]{0,3}(`{3,})[^`]*$")
    tilde_fence_open_re = re.compile(r"^[ ]{0,3}(~{3,}).*$")
    lines = text.splitlines()
    idx = 0
    body_start = len(lines)
    started = False
    ended_on_blank = False
    # Parse only the leading unfenced header block (allowing leading blank lines or Markdown ATX
    # headings before the first header, never fences, arbitrary prose, or a 4-column indented code
    # block as the first header line); stop on the first blank or non-header line once headers begin.
    while idx < len(lines):
        raw_line = lines[idx]
        s = raw_line.strip()
        if not s:
            idx += 1
            if started:
                body_start = idx
                ended_on_blank = True
                break
            continue
        if not started and leading_indent_cols(raw_line) >= 4:
            body_start = idx
            break
        if not started and heading_re.match(raw_line):
            idx += 1
            continue
        m = header_re.match(raw_line)
        if not m:
            body_start = idx
            break
        started = True
        idx += 1
        key, val = m.group(1).lower(), m.group(2).strip()
        if key == "model":
            models.append(val)
        elif key == "verdict":
            header_verdicts.append(val.upper())
        elif key == "plan-sha256":
            plan_shas.append(val.lower())
        elif key == "design-sha256":
            design_shas.append(val.lower())
    # Scan all remaining unfenced lines for conflicting/failing Verdict: declarations,
    # respecting CommonMark fenced code blocks, ATX headings, list-container indentation,
    # and genuine 4-column indented code blocks (including space+tab column expansion).
    fence_char, fence_len = None, 0
    can_start_indented_code = ended_on_blank
    in_indented_code = False
    list_stack = []  # stack of content columns for active list containers
    for line in lines[body_start:]:
        if fence_char is None:
            if not line.strip():
                can_start_indented_code = True
                in_indented_code = False
                continue
            indent_col = leading_indent_cols(line)
            # Pop list containers whose content column exceeds this non-blank line's indentation.
            while list_stack and indent_col < list_stack[-1]:
                list_stack.pop()
            base_col = list_stack[-1] if list_stack else 0
            if indent_col >= base_col + 4 and (can_start_indented_code or in_indented_code):
                in_indented_code = True
                can_start_indented_code = False
                continue
            in_indented_code = False
            # Strip active list-container indent prefix for block-construct matching.
            unindented = line.lstrip(" \t")
            rel_indent = indent_col - base_col
            if rel_indent < 4:
                lm = list_marker_content_col(line)
                if lm is not None and lm[0] - base_col < 4:
                    list_stack.append(lm[1])
                    can_start_indented_code = False
                    # Check inline text after list marker in case a Verdict: starts on the marker line.
                    after_marker = re.sub(r"^[ \t]*(?:[-+*]|\d{1,9}[.)])[ \t]*", "", line)
                    vm = body_verdict_re.match(after_marker.strip())
                    if vm:
                        body_verdicts.append(vm.group(1).strip().upper())
                    continue
                if heading_re.match(" " * rel_indent + unindented):
                    list_stack.clear()
                    can_start_indented_code = True
                    continue
                fm = bt_fence_open_re.match(" " * rel_indent + unindented) or tilde_fence_open_re.match(" " * rel_indent + unindented)
                if fm:
                    fence_char = fm.group(1)[0]
                    fence_len = len(fm.group(1))
                    can_start_indented_code = False
                    continue
            can_start_indented_code = False
        else:
            close_re = re.compile(rf"^[ ]{{0,3}}{re.escape(fence_char)}{{{fence_len},}}[ \t]*$")
            if close_re.match(line):
                fence_char, fence_len = None, 0
                can_start_indented_code = True
            continue
        vm = body_verdict_re.match(line.strip())
        if vm:
            body_verdicts.append(vm.group(1).strip().upper())

    if not models:
        reasons.append("pre-code-check.md missing Model: header")
    if not header_verdicts:
        reasons.append("pre-code-check.md missing Verdict: header")
    else:
        all_verdicts = header_verdicts + body_verdicts
        bad = [v for v in all_verdicts if v not in VALID_VERDICTS]
        if bad or len(set(all_verdicts)) > 1:
            reasons.append(f"pre-code-check.md has invalid or conflicting Verdict headers: {all_verdicts}")
    if not plan_shas or len(set(plan_shas)) != 1 or (expected_plan_sha and plan_shas[0] != expected_plan_sha):
        reasons.append("pre-code-check.md Plan-SHA256 header missing or does not match case-plan.json")
    design_exists = design_snap[0] if design_snap is not None else os.path.lexists(str(design_path))
    if design_exists:
        try:
            if design_snap is not None:
                _, dbytes, _, dexc, _ = design_snap
                if dexc is not None or dbytes is None:
                    raise dexc or OSError("unreadable")
            else:
                dbytes, _ = read_regular_file(design_path)
            expected_design = hashlib.sha256(dbytes).hexdigest()
            if not design_shas or len(set(design_shas)) != 1 or design_shas[0] != expected_design:
                reasons.append("pre-code-check.md Design-SHA256 header missing or does not match design.md")
        except OSError as exc:
            reasons.append(f"design.md unreadable: {exc}")
    return reasons, models, check_mtime


def verify_pre_code_timing(check_mtime, earliest_author_epoch):
    """Strict pre-code check mtime must predate earliest commit author time (no waiver)."""
    if check_mtime is None or earliest_author_epoch is None:
        return []
    if check_mtime > earliest_author_epoch:
        return [f"pre-code-check.md mtime ({int(check_mtime)}) is after earliest commit author time ({earliest_author_epoch}); pre-code check must run before first implementation commit (no waiver)"]
    return []


def verify_reviewer_independence(reviewer_models, author_models, derived_author_families):
    """Verify pre-code reviewer family is known and strictly outside all known author families."""
    reasons = []
    if not isinstance(author_models, list) or not author_models:
        return ["readiness.json author_models must be a non-empty list"]
    known_author_families = set()
    has_unknown_author = False
    for am in author_models:
        if not isinstance(am, str) or not am.strip():
            reasons.append("readiness.json author_models contains empty or non-string entry")
            continue
        fam = derive_model_family(am)
        if fam == "unknown":
            has_unknown_author = True
        else:
            known_author_families.add(fam)
    for df in derived_author_families:
        df_clean = df.strip().lower()
        if not df_clean:
            continue
        if df_clean == "unknown":
            has_unknown_author = True
        elif df_clean not in known_author_families:
            reasons.append(f"readiness.json author_models omits derived author family {df_clean!r}")
            known_author_families.add(df_clean)
    if not reviewer_models:
        return reasons
    reviewer_families = set()
    for rm in reviewer_models:
        fam = derive_model_family(rm)
        if fam == "unknown":
            reasons.append(f"pre-code-check.md Model {rm!r} has unknown model family")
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


def check_criteria_trace(plan_obj, readiness):
    """Reconcile criteria_trace against all contract_criteria IDs and required_cases IDs in case-plan.json."""
    reasons = []
    if not isinstance(plan_obj, dict):
        return ["case-plan.json invalid; cannot reconcile criteria_trace"]
    raw_criteria = plan_obj.get("contract_criteria")
    raw_cases = plan_obj.get("required_cases")
    if not isinstance(raw_criteria, list) or not raw_criteria:
        reasons.append("case-plan.json contract_criteria must be a non-empty list")
        raw_criteria = []
    if not isinstance(raw_cases, list) or not raw_cases:
        reasons.append("case-plan.json required_cases must be a non-empty list")
        raw_cases = []
    declared_criteria = []
    seen_c = set()
    for idx, item in enumerate(raw_criteria):
        cid = item.get("id") if isinstance(item, dict) else None
        if not isinstance(cid, str) or not ID_RE.match(cid):
            reasons.append(f"case-plan.json contract_criteria[{idx}] has invalid id {cid!r}")
            continue
        if cid in seen_c:
            reasons.append(f"case-plan.json contract_criteria contains duplicate id {cid!r}")
            continue
        seen_c.add(cid)
        declared_criteria.append(cid)
    declared_cases = []
    seen_r = set()
    for idx, item in enumerate(raw_cases):
        rid = item.get("id") if isinstance(item, dict) else None
        if not isinstance(rid, str) or not ID_RE.match(rid):
            reasons.append(f"case-plan.json required_cases[{idx}] has invalid id {rid!r}")
            continue
        if rid in seen_r:
            reasons.append(f"case-plan.json required_cases contains duplicate id {rid!r}")
            continue
        seen_r.add(rid)
        declared_cases.append(rid)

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


def check_decision_faults(plan_obj, readiness, repo_dir, merge_base, head):
    """Reconcile decision_point_faults against every atomic ID and <path>::<symbol> in case-plan.json."""
    reasons = []
    if not isinstance(plan_obj, dict):
        return ["case-plan.json invalid; cannot reconcile decision_point_faults"]
    raw_dps = plan_obj.get("decision_points")
    if not isinstance(raw_dps, list) or not raw_dps:
        reasons.append("case-plan.json decision_points must be a non-empty list")
        raw_dps = []
    declared = {}
    for idx, item in enumerate(raw_dps):
        if not isinstance(item, dict):
            reasons.append(f"case-plan.json decision_points[{idx}] must be an object")
            continue
        did = item.get("id")
        loc = item.get("location")
        if not isinstance(did, str) or not ID_RE.match(did):
            reasons.append(f"case-plan.json decision_points[{idx}] has invalid id {did!r}")
            continue
        if did in declared:
            reasons.append(f"case-plan.json declares duplicate decision id {did!r}")
            continue
        if not isinstance(loc, str) or not LOCATION_RE.match(loc):
            reasons.append(f"case-plan.json decision {did!r} location {loc!r} must use '<repo-relative-path>::<symbol>'")
            continue
        declared[did] = loc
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
        obs = item.get("observed")
        res = item.get("result")
        ccmd = item.get("control_command")
        cobs = item.get("control_observed")
        entry_ok = True
        for fname, fval in (
            ("decision_id", did),
            ("location", loc),
            ("branch", branch),
            ("test_command", tcmd),
            ("observed", obs),
            ("control_command", ccmd),
            ("control_observed", cobs),
        ):
            if not isinstance(fval, str) or not fval.strip():
                reasons.append(f"decision_point_faults[{idx}].{fname} must be a non-empty string")
                entry_ok = False
        if not isinstance(fkind, str) or fkind not in VALID_FAULT_KINDS:
            reasons.append(f"decision_point_faults[{idx}].fault_kind ({fkind!r}) must be one of {sorted(VALID_FAULT_KINDS)}")
            entry_ok = False
        if res != "pass":
            reasons.append(f"decision_point_faults[{idx}] ({did}) result is {res!r}, must be 'pass'")
            continue
        if not isinstance(did, str) or did not in declared:
            reasons.append(f"decision_point_faults[{idx}] references undeclared decision_id {did!r}")
            continue
        if loc != declared[did]:
            reasons.append(f"decision_point_faults[{idx}] location {loc!r} does not match declared {declared[did]!r} for {did!r}")
            continue
        m = LOCATION_RE.match(loc)
        if not m:
            reasons.append(f"decision_point_faults[{idx}] invalid location {loc!r}")
            continue
        rel_path, symbol = m.group(1), m.group(2)
        if rel_path not in changed_files:
            reasons.append(f"decision {did!r} path {rel_path!r} is not added or modified in {merge_base[:12]}..{head[:12]}")
            continue
        if rel_path not in blob_cache:
            show = git_run(repo_dir, "show", f"{head}:{rel_path}")
            blob_cache[rel_path] = show.stdout if show.returncode == 0 else None
        blob = blob_cache[rel_path]
        if blob is None:
            reasons.append(f"decision {did!r} path {rel_path!r} does not exist in {head[:12]}")
            continue
        if not blob_contains_symbol(rel_path, blob, symbol):
            reasons.append(f"decision {did!r} symbol {symbol!r} not found in {head[:12]}:{rel_path}")
            continue
        if entry_ok:
            covered.add(did)
    missing = [d for d in declared if d not in covered]
    if missing:
        reasons.append(f"decision_point_faults omits declared decision points: {', '.join(missing)}")
    return reasons


def run_check(args):
    record_dir = Path(args.record_dir)
    repo_dir = Path(args.repo_dir)
    base = args.base
    head = args.head
    config_path, explicit_config = resolve_effective_config_path(args.config_file)
    design_path = record_dir / "design.md"
    plan_path = record_dir / "case-plan.json"
    sha_path = record_dir / "case-plan.sha256"
    pre_check_path = record_dir / "pre-code-check.md"
    readiness_path = record_dir / "readiness.json"

    input_paths = {
        "case_plan": (plan_path, False),
        "case_plan_sha": (sha_path, True),
        "design": (design_path, False),
        "pre_code_check": (pre_check_path, True),
        "readiness": (readiness_path, False),
        "config": (config_path, False),
    }
    snaps = {}
    start_digests = {}

    def get_snap(name):
        if name not in snaps:
            p, inc_mtime = input_paths[name]
            snap = snapshot_input(p, inc_mtime)
            snaps[name] = snap
            start_digests[name] = snap[4]
        return snaps[name]

    def build_result(ok, in_scope, reasons, plan_sha="", readiness_sha="", watch_keys=None):
        final_ok = ok
        final_reasons = list(reasons)
        keys_to_watch = list(watch_keys) if watch_keys is not None else list(start_digests.keys())
        if final_ok:
            changed = [
                name for name in keys_to_watch
                if snapshot_input(input_paths[name][0], input_paths[name][1])[4] != start_digests[name]
            ]
            if changed:
                final_ok = False
                final_reasons.append(f"guard readiness input changed during validation: {', '.join(sorted(changed))}")
        watched_digests = {name: start_digests[name] for name in keys_to_watch if name in start_digests}
        vec = dict(watched_digests)
        vec["in_scope"] = in_scope
        vec["scope"] = (args.scope or "").strip().lower()
        inputs_sha = hashlib.sha256(json.dumps(vec, sort_keys=True, separators=(",", ":")).encode("ascii")).hexdigest()
        return {
            "schema": "fm-guard-readiness-result.v1",
            "ok": final_ok,
            "in_scope": in_scope,
            "reasons": final_reasons,
            "plan_sha256": plan_sha,
            "readiness_sha256": readiness_sha,
            "inputs_sha256": inputs_sha,
            "input_digests": watched_digests,
            "config_path": str(config_path),
        }

    # Resolve P12 exemption before reading ANY readiness file or running git diffs (zero delay to P12).
    if args.auto:
        scope_token, scope_err = parse_scope_token(args.scope)
        if scope_err:
            return build_result(False, True, [scope_err], watch_keys=())
        if resolve_scope_exempt(scope_token):
            return build_result(True, False, [], watch_keys=())

    for label, ref in (("base", base), ("head", head)):
        if git_run(repo_dir, "cat-file", "-e", f"{ref}^{{commit}}").returncode != 0:
            return build_result(False, True, [f"{label} commit {ref} is not reachable in {repo_dir}"], watch_keys=())
    mb_res = git_run(repo_dir, "merge-base", base, head)
    if mb_res.returncode != 0 or not COMMIT_SHA_RE.match(mb_res.stdout.strip()):
        return build_result(False, True, [f"cannot compute merge-base of {base} and {head} in {repo_dir}"], watch_keys=())
    merge_base = mb_res.stdout.strip()

    in_scope = True
    if args.auto:
        readiness_snap = get_snap("readiness")
        has_readiness = resolve_scope_readiness_file(record_dir, snap=readiness_snap)
        xh_err = resolve_scope_cross_home(args.require_scope, scope_token, has_readiness)
        if xh_err:
            return build_result(False, True, [xh_err], watch_keys=("readiness",))
        reg_strict, reg_err = registry_has_strict_diff(repo_dir, merge_base, head)
        if reg_err:
            return build_result(False, True, [reg_err], watch_keys=("readiness",))
        conflict = resolve_scope_conflict(scope_token, reg_strict)
        if conflict:
            return build_result(False, True, [conflict], watch_keys=("readiness",))
        in_scope = (scope_token == "strict") or has_readiness or reg_strict
        if not in_scope:
            return build_result(True, False, [], watch_keys=("readiness",))

    # Only now that the task is confirmed in-scope do we snapshot all readiness artifacts.
    readiness_snap = get_snap("readiness")
    plan_snap = get_snap("case_plan")
    sha_snap = get_snap("case_plan_sha")
    design_snap = get_snap("design")
    pre_check_snap = get_snap("pre_code_check")
    config_snap = get_snap("config")

    log_res = git_run(repo_dir, "log", "--format=%at", f"{merge_base}..{head}")
    if log_res.returncode != 0:
        return build_result(False, True, [f"cannot read commit log for {merge_base}..{head}"])
    author_times = [int(t) for t in log_res.stdout.splitlines() if t.strip().isdigit()]
    if not author_times:
        return build_result(False, True, [f"commit range {merge_base}..{head} is empty"])
    earliest_author = min(author_times)

    reasons = []
    try:
        r_exists, readiness_bytes, _, r_exc, _ = readiness_snap
        if not r_exists:
            raise FileNotFoundError(str(readiness_path))
        if r_exc is not None or readiness_bytes is None:
            raise r_exc or OSError("unreadable")
        readiness_sha = hashlib.sha256(readiness_bytes).hexdigest()
        readiness = strict_json_loads(readiness_bytes.decode("utf-8"))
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

    plan_reasons, plan_obj, plan_sha, sha_mtime = verify_plan_hash(record_dir, readiness, plan_snap=plan_snap, sha_snap=sha_snap)
    reasons.extend(plan_reasons)
    reasons.extend(verify_config_hash(readiness, config_path, explicit_config, config_snap=config_snap))
    reasons.extend(verify_head_binding(readiness, head))
    reasons.extend(verify_base_binding(readiness, merge_base))
    reasons.extend(verify_plan_timing(sha_mtime, earliest_author, readiness, plan_obj))

    check_reasons, reviewer_models, check_mtime = parse_pre_code_headers(
        pre_check_path, plan_sha, design_path, check_snap=pre_check_snap, design_snap=design_snap)
    reasons.extend(check_reasons)
    reasons.extend(verify_pre_code_timing(check_mtime, earliest_author))

    derived_families = args.derived_author_families.split(",") if args.derived_author_families else []
    reasons.extend(verify_reviewer_independence(reviewer_models, readiness.get("author_models"), derived_families))
    reasons.extend(check_criteria_trace(plan_obj, readiness))
    reasons.extend(check_decision_faults(plan_obj, readiness, repo_dir, merge_base, head))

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
    chk.add_argument("--scope", default="")
    chk.add_argument("--require-scope", action="store_true")
    chk.add_argument("--config-file", default="")
    chk.add_argument("--derived-author-families", default="")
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
