#!/usr/bin/env python3
"""Fail-closed declarative standing merge policy loader, evaluator, and CLI."""

import argparse, importlib.util, json, os, re, stat, sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple, Union

BIN = Path(__file__).resolve().parent
if str(BIN) not in sys.path:
    sys.path.insert(0, str(BIN))
import fm_review_policy as review_policy

POLICY_SCHEMA = "firstmate-merge-policy.v1"
PROTECTED_META_CLASSES = ("destructive", "irreversible", "security-sensitive")
ALLOWED_REPORT_FACTS = ("loosens_deny_allow_list", "widens_guard", "customer_data_billing_spend")
ALLOWED_LANES = ("standard", "repair")
TOP_KEYS = frozenset({"schema", "rule_id", "standard_lane", "repair_lane"})
STANDARD_KEYS = frozenset({
    "require_green_ci", "require_independent_review_pass", "hold_on_protected_class",
    "require_protected_class_line_on_pass", "require_yolo_for_auto_merge", "hold_on_report_facts",
})
REPAIR_KEYS = frozenset({"require_fast_guards", "require_green_ci", "require_independent_review_pass"})
CARRY_RE = re.compile(r"(?m)^review: review carried from ([0-9a-f]{40}|[0-9a-f]{64}):")
PROTECTED_LINE_RE = re.compile(r"^Protected class: (yes|no) - (\S.*)$")
_RECORD_MODULE: list[object] = []


class MergePolicyError(ValueError):
    """Fail-closed error raised when merge policy loading, schema, or inputs are invalid."""


@dataclass(frozen=True)
class StandardLanePolicy:
    """Declarative merge policy rules for standard PRs."""
    require_green_ci: bool
    require_independent_review_pass: bool
    hold_on_protected_class: bool
    require_protected_class_line_on_pass: bool
    require_yolo_for_auto_merge: bool
    hold_on_report_facts: Tuple[str, ...]


@dataclass(frozen=True)
class RepairLanePolicy:
    """Declarative merge policy rules for repair-lane gate-owner PRs."""
    require_fast_guards: bool
    require_green_ci: bool
    require_independent_review_pass: bool


@dataclass(frozen=True)
class MergePolicy:
    """Validated standing merge policy loaded from docs/merge-policy.json or config override."""
    schema: str
    rule_id: str
    standard_lane: StandardLanePolicy
    repair_lane: RepairLanePolicy
    source_path: str = ""


@dataclass(frozen=True)
class MergeFacts:
    """Normalized factual inputs passed to pure evaluate_merge_policy."""
    lane: str = "standard"
    green_ci: bool = False
    independent_review_pass: bool = False
    fast_guards_passed: bool = False
    yolo: bool = False
    autonomous: bool = False
    attended_override: bool = False
    protected_reasons: Tuple[str, ...] = ()
    report_integrity_errors: Tuple[str, ...] = ()
    report_facts_yes: Tuple[str, ...] = ()
    report_facts_missing: Tuple[str, ...] = ()


@dataclass(frozen=True)
class MergeDecision:
    """Deterministic outcome of evaluating MergeFacts against a MergePolicy."""
    action: str
    rule_id: str
    reasons: Tuple[str, ...]
    hold_kind: str = ""
    cleared_holds: Tuple[str, ...] = ()


def _load_record_module():
    if not _RECORD_MODULE:
        spec = importlib.util.spec_from_file_location("fm_review_record", BIN / "fm-review-record.py")
        if spec is None or spec.loader is None:
            raise MergePolicyError("cannot load sibling fm-review-record.py")
        mod = importlib.util.module_from_spec(spec)
        sys.modules.setdefault("fm_review_record", mod)
        spec.loader.exec_module(mod)
        _RECORD_MODULE.append(mod)
    return _RECORD_MODULE[0]


def _resolve_policy_path(home_dir: Optional[Union[str, Path]] = None, policy_path: Optional[Union[str, Path]] = None,
                         config_dir: Optional[Union[str, Path]] = None) -> Path:
    if policy_path is not None:
        return Path(policy_path)
    cfg: Optional[Path] = None
    cfg = (Path(config_dir) if config_dir is not None else
           Path(home_dir) / "config" if home_dir is not None else
           Path(os.environ["FM_CONFIG_OVERRIDE"]) if os.environ.get("FM_CONFIG_OVERRIDE") else
           Path(os.environ["FM_HOME"]) / "config" if os.environ.get("FM_HOME") else None)
    if cfg is not None:
        if os.path.islink(str(cfg)):
            raise MergePolicyError(f"config directory must not be a symlink: {cfg}")
        override = cfg / "merge-policy.json"
        if os.path.lexists(str(override)):
            return override
    sibling = BIN.parent / "docs" / "merge-policy.json"
    if os.path.lexists(str(sibling)):
        return sibling
    root_env = os.environ.get("FM_ROOT_OVERRIDE") or os.environ.get("FM_ROOT") or ""
    return (Path(root_env) / "docs" / "merge-policy.json") if root_env else sibling


def _strict_json_loads(text: str, label: str) -> object:
    def _reject_const(token: str) -> object:
        raise MergePolicyError(f"non-finite JSON constant disallowed: {token}")

    def _no_dups(pairs: List[Tuple[str, object]]) -> Dict[str, object]:
        obj: Dict[str, object] = {}
        for k, v in pairs:
            if k in obj:
                raise MergePolicyError(f"duplicate JSON key {k!r} in {label}")
            obj[k] = v
        return obj

    try:
        return json.loads(text, parse_constant=_reject_const, object_pairs_hook=_no_dups)
    except ValueError as exc:
        raise MergePolicyError(f"invalid JSON in {label}: {exc}") from exc


def _read_strict_json(path: Path) -> object:
    try:
        fd = os.open(str(path), os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0))
    except OSError as exc:
        raise MergePolicyError(f"merge policy unreadable or symlinked: {path} ({exc})") from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or (st.st_mode & 0o444) == 0:
            raise MergePolicyError(f"merge policy must be a readable regular file: {path}")
        if st.st_nlink != 1:
            raise MergePolicyError(f"merge policy must not be hard-linked (st_nlink={st.st_nlink}): {path}")
        with os.fdopen(fd, "rb") as stream:
            fd = -1
            raw = stream.read()
    finally:
        if fd >= 0:
            os.close(fd)
    if b"\x00" in raw:
        raise MergePolicyError(f"merge policy contains NUL bytes: {path}")
    try:
        return _strict_json_loads(raw.decode("utf-8"), str(path))
    except UnicodeError as exc:
        raise MergePolicyError(f"merge policy is not valid UTF-8: {path}") from exc


def _req_bool(obj: Dict[str, object], key: str, section: str) -> bool:
    val = obj.get(key)
    if type(val) is not bool:
        raise MergePolicyError(f"{section}.{key} must be boolean")
    return val


def _validate_policy_dict(raw: object, source: str) -> MergePolicy:
    if not isinstance(raw, dict) or set(raw.keys()) != TOP_KEYS:
        raise MergePolicyError(f"merge policy root must be JSON object with keys {sorted(TOP_KEYS)}")
    if raw.get("schema") != POLICY_SCHEMA:
        raise MergePolicyError(f"unsupported merge policy schema: {raw.get('schema')!r}")
    rule_id = raw.get("rule_id")
    if not isinstance(rule_id, str) or not rule_id.strip():
        raise MergePolicyError("rule_id must be a non-empty string")
    std_raw, rep_raw = raw.get("standard_lane"), raw.get("repair_lane")
    if not isinstance(std_raw, dict) or set(std_raw.keys()) != STANDARD_KEYS:
        raise MergePolicyError("standard_lane keys invalid")
    if not isinstance(rep_raw, dict) or set(rep_raw.keys()) != REPAIR_KEYS:
        raise MergePolicyError("repair_lane keys invalid")
    req_green = _req_bool(std_raw, "require_green_ci", "standard_lane")
    req_rev = _req_bool(std_raw, "require_independent_review_pass", "standard_lane")
    if not req_green or not req_rev:
        raise MergePolicyError("v1 policy cannot disable standard_lane require_green_ci or require_independent_review_pass")
    facts_raw = std_raw.get("hold_on_report_facts")
    if not isinstance(facts_raw, list) or any(not isinstance(f, str) or f not in ALLOWED_REPORT_FACTS for f in facts_raw):
        raise MergePolicyError(f"standard_lane.hold_on_report_facts must list only {ALLOWED_REPORT_FACTS}")
    std = StandardLanePolicy(
        req_green, req_rev, _req_bool(std_raw, "hold_on_protected_class", "standard_lane"),
        _req_bool(std_raw, "require_protected_class_line_on_pass", "standard_lane"),
        _req_bool(std_raw, "require_yolo_for_auto_merge", "standard_lane"), tuple(dict.fromkeys(facts_raw)),
    )
    rep_fast = _req_bool(rep_raw, "require_fast_guards", "repair_lane")
    rep_green = _req_bool(rep_raw, "require_green_ci", "repair_lane")
    if not rep_fast or not rep_green:
        raise MergePolicyError("v1 policy cannot disable repair_lane require_fast_guards or require_green_ci")
    rep = RepairLanePolicy(rep_fast, rep_green, _req_bool(rep_raw, "require_independent_review_pass", "repair_lane"))
    return MergePolicy(POLICY_SCHEMA, rule_id, std, rep, source)


def load_merge_policy(home_dir: Optional[Union[str, Path]] = None, policy_path: Optional[Union[str, Path]] = None,
                      *, config_dir: Optional[Union[str, Path]] = None) -> MergePolicy:
    """Resolve and validate merge policy from override or SSOT docs/merge-policy.json."""
    target = _resolve_policy_path(home_dir=home_dir, policy_path=policy_path, config_dir=config_dir)
    return _validate_policy_dict(_read_strict_json(target), str(target))


def evaluate_merge_policy(facts: MergeFacts, policy: MergePolicy) -> MergeDecision:
    """Pure, side-effect-free evaluator returning merge, hold, or refuse decision."""
    if facts.lane not in ALLOWED_LANES:
        return MergeDecision("refuse", policy.rule_id, (f"unknown merge lane {facts.lane!r}",), "policy-refuse")
    if facts.lane == "repair":
        rep_refusals = [m for cond, m in (
            (policy.repair_lane.require_fast_guards and not facts.fast_guards_passed, "repair lane requires fast local guards to pass"),
            (policy.repair_lane.require_green_ci and not facts.green_ci, "repair lane requires green required CI"),
            (policy.repair_lane.require_independent_review_pass and not facts.independent_review_pass,
             "repair lane requires independent review PASS under active policy"),
        ) if cond]
        if rep_refusals:
            return MergeDecision("refuse", policy.rule_id, tuple(rep_refusals), "policy-refuse")
        if not policy.repair_lane.require_independent_review_pass:
            return MergeDecision("merge", policy.rule_id, ())
    else:
        std_refusals = [m for cond, m in (
            (policy.standard_lane.require_green_ci and not facts.green_ci, "required CI checks are not green"),
            (policy.standard_lane.require_independent_review_pass and not facts.independent_review_pass,
             "independent review PASS is required"),
        ) if cond]
        if std_refusals:
            return MergeDecision("refuse", policy.rule_id, tuple(std_refusals), "policy-refuse")
    if facts.report_integrity_errors:
        return MergeDecision("hold", policy.rule_id, tuple(sorted(set(facts.report_integrity_errors))), "review-integrity")
    owner_holds: List[Tuple[str, str]] = []
    if policy.standard_lane.hold_on_protected_class:
        owner_holds.extend(("protected", r) for r in facts.protected_reasons)
    for fact in policy.standard_lane.hold_on_report_facts:
        if fact in facts.report_facts_yes:
            owner_holds.append(("policy-hold", f"report fact {fact} is yes"))
        elif fact in facts.report_facts_missing:
            owner_holds.append(("policy-hold", f"report fact {fact} is missing or unreadable"))
    if policy.standard_lane.require_yolo_for_auto_merge and not facts.yolo:
        owner_holds.append(("policy-hold", "policy requires yolo=on unless attended override or captain word is verified"))
    hold_msgs = tuple(dict.fromkeys(msg for _, msg in owner_holds))
    if not hold_msgs:
        return MergeDecision("merge", policy.rule_id, ())
    if facts.attended_override:
        return MergeDecision("merge", policy.rule_id, (), "", hold_msgs)
    kind = "protected" if any(k == "protected" for k, _ in owner_holds) else "policy-hold"
    return MergeDecision("hold", policy.rule_id, hold_msgs, kind)


def _scan_direct_report(path: str, sha: str, want: str, need_prot: bool) -> Tuple[str, Optional[str]]:
    try:
        raw = review_policy._read_regular_bytes(Path(path), "review report").decode("utf-8")
    except (review_policy.PolicyError, UnicodeError):
        return "missing", "its report is missing or unreadable"
    if any(ln.strip() != f"VERDICT: {want}" for ln in raw.splitlines()[1:] if re.match(r"VERDICT\s*:", ln.strip(), re.I)):
        return "missing", "its report names another verdict"
    if not need_prot:
        return "no", None
    _, _, parsed_prot, problem = review_policy.parse_review_report(path, sha)
    if problem is None and parsed_prot is not None:
        return parsed_prot, None
    lines = [ln.strip() for ln in raw.splitlines()[1:] if ln.strip() and not ln.strip().startswith("VERDICT:")]
    named = [ln for ln in lines if re.match(r"\W*protected class\b", ln, re.IGNORECASE)]
    m = PROTECTED_LINE_RE.fullmatch(named[0]) if len(named) == 1 else None
    return (("no" if m.group(1) == "no" else f"yes - {m.group(2)}") if m else ("malformed" if named else "missing")), None


def _read_meta_dict(meta_path: str) -> Dict[str, str]:
    p = Path(meta_path)
    if os.path.islink(str(p)):
        raise MergePolicyError(f"task metadata must not be a symlink: {meta_path}")
    if not p.exists():
        return {}
    try:
        return dict(ln.split("=", 1) for ln in p.read_text(encoding="utf-8").splitlines() if "=" in ln)
    except (OSError, UnicodeError) as exc:
        raise MergePolicyError(f"cannot read task metadata {meta_path}: {exc}") from exc


def evaluate_review_ledger(home_dir: Optional[Union[str, Path]], pr_url: str, sha: str, meta: Dict[str, str],
                           policy: MergePolicy, *, lane: str = "standard", green_ci: bool = True,
                           independent_review_pass: bool = True, fast_guards_passed: bool = True,
                           autonomous: bool = False, attended_override: bool = False,
                           integrity_scope: str = "all_rows", require_pass_rows: bool = True) -> MergeDecision:
    """Evaluate exact-head recorded reviews, digest integrity, and meta against policy."""
    classes = sorted({c for c in (meta or {}).get("protected", "").split(",") if c in PROTECTED_META_CLASSES})
    prot_reasons = [f"protected class {','.join(classes)}"] if classes else []
    integrity_errors: List[str] = []
    yes_facts: set[str] = set()
    missing_facts: set[str] = set()
    record = _load_record_module()
    try:
        with record.ledger(False, Path(home_dir) if home_dir else record.task_home()) as fd:
            _, all_rows = record.newest(fd, record.canonical_pr(pr_url))
    except (record.RecordError, OSError, ValueError) as exc:
        integrity_errors.append(f"the review record history cannot be read: {str(exc)[:120]}")
        all_rows = []
    rows = [r for r in all_rows if r.get("kind") == "review" and r.get("head") == sha and not r.get("repair_lane")]
    pass_rows = [r for r in rows if r.get("verdict") == "PASS"]
    if not pass_rows and require_pass_rows and not integrity_errors:
        if integrity_scope == "all_rows" and policy.standard_lane.hold_on_protected_class:
            prot_reasons.append("no review record for the head answers the protected-class question")
        else:
            integrity_errors.append(f"no verified PASS review record found for head {sha[:12]}")
    need_prot = policy.standard_lane.hold_on_protected_class or policy.standard_lane.require_protected_class_line_on_pass
    for row in rows:
        is_pass = row.get("verdict") == "PASS"
        for fk in ALLOWED_REPORT_FACTS:
            val = row.get(fk)
            (yes_facts if val == "yes" else missing_facts if val != "no" else set()).add(fk)
        if not is_pass and integrity_scope == "pass_rows" and not need_prot:
            continue
        who = f"the {row['verdict']} review by {row['reader_model']}"
        try:
            intact = record.report_digest(row["report"], row["verdict"], sha) == row.get("report_sha256")
        except record.RecordError:
            intact = False
        if not intact:
            integrity_errors.append(f"{who} cannot be verified: its report is missing or changed since it was recorded")
            continue
        if integrity_scope == "all_rows":
            verdict, _, protected, problem = review_policy.parse_review_report(row["report"], sha)
            if problem or verdict != row["verdict"]:
                integrity_errors.append(f"{who} cannot be verified: {problem or 'its report names another verdict'}")
                continue
        else:
            protected, v_err = _scan_direct_report(row["report"], sha, row["verdict"], need_prot)
            if v_err and is_pass:
                integrity_errors.append(f"{who} cannot be verified: {v_err}"); continue
        if protected.startswith("yes"):
            prot_reasons.append(f"protected class {protected}")
        elif protected != "no" and is_pass and policy.standard_lane.require_protected_class_line_on_pass:
            prot_reasons.append(f"protected class line {protected} in a report")
    return evaluate_merge_policy(MergeFacts(
        lane=lane, green_ci=green_ci, independent_review_pass=independent_review_pass,
        fast_guards_passed=fast_guards_passed, yolo=((meta or {}).get("yolo", "").strip() == "on"),
        autonomous=autonomous, attended_override=attended_override,
        protected_reasons=tuple(sorted(set(prot_reasons))),
        report_integrity_errors=tuple(sorted(set(integrity_errors))),
        report_facts_yes=tuple(sorted(yes_facts)), report_facts_missing=tuple(sorted(missing_facts)),
    ), policy)


def _bool_arg(val: str) -> bool:
    if val in ("true", "1", "yes"):
        return True
    if val in ("false", "0", "no"):
        return False
    raise argparse.ArgumentTypeError(f"expected boolean, got {val!r}")


def _query_field(policy: MergePolicy, dotted: str) -> str:
    cur: object = asdict(policy)
    for part in dotted.split("."):
        if not isinstance(cur, dict) or part not in cur:
            raise MergePolicyError(f"unknown merge policy field: {dotted}")
        cur = cur[part]
    return ("true" if cur else "false") if isinstance(cur, bool) else json.dumps(cur) if isinstance(cur, (list, tuple, dict)) else str(cur)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Modular standing merge policy evaluator.")
    sub = parser.add_subparsers(dest="cmd", required=True)
    for name in ("evaluate", "query", "enforce-pr"):
        p = sub.add_parser(name)
        p.add_argument("--home", default=None)
        p.add_argument("--policy", default=None)
        if name == "query":
            p.add_argument("--field", required=True)
        elif name == "evaluate":
            p.add_argument("--json", required=True)
        else:
            p.add_argument("--lane", required=True, choices=ALLOWED_LANES)
            p.add_argument("--pr", required=True)
            p.add_argument("--head", required=True)
            p.add_argument("--meta", default="")
            p.add_argument("--taskless", type=_bool_arg, default=False)
            p.add_argument("--attended", type=_bool_arg, default=False)
            p.add_argument("--fast-guards-passed", type=_bool_arg, default=False)
            p.add_argument("--green-ci", type=_bool_arg, default=True)
            p.add_argument("--verification", default="")
    args = parser.parse_args(argv)
    try:
        policy = load_merge_policy(home_dir=args.home, policy_path=args.policy)
        if args.cmd == "query":
            print(_query_field(policy, args.field))
            return 0
        if args.cmd == "evaluate":
            raw = _strict_json_loads(args.json, "--json")
            if not isinstance(raw, dict):
                raise MergePolicyError("--json payload must be an object")
            bf = {k: (_req_bool(raw, k, "facts") if k in raw else False) for k in (
                "green_ci", "independent_review_pass", "fast_guards_passed", "yolo", "autonomous", "attended_override")}
            dec = evaluate_merge_policy(MergeFacts(
                lane=str(raw.get("lane", "standard")),
                protected_reasons=tuple(raw.get("protected_reasons", ())),
                report_integrity_errors=tuple(raw.get("report_integrity_errors", ())),
                report_facts_yes=tuple(raw.get("report_facts_yes", ())),
                report_facts_missing=tuple(raw.get("report_facts_missing", ())),
                **bf,
            ), policy)
            print(json.dumps(asdict(dec)))
            return 0 if dec.action == "merge" else 1
        if args.lane == "repair" and not args.verification.strip():
            dec = evaluate_merge_policy(MergeFacts(lane="repair", green_ci=args.green_ci,
                                                   fast_guards_passed=args.fast_guards_passed,
                                                   attended_override=args.attended), policy)
            if dec.action == "merge":
                return 0
            if policy.repair_lane.require_independent_review_pass and args.fast_guards_passed and args.green_ci:
                return 10
            for reason in dec.reasons:
                print(f"error: refusing merge ({dec.hold_kind}): {reason}", file=sys.stderr)
            return 1
        meta = {} if args.taskless or not args.meta else _read_meta_dict(args.meta)
        first = (args.verification.splitlines() or [""])[0].strip()
        is_word = (first == "review: captain-word")
        if first not in ("review: PASS", "review: captain-word"):
            print("error: refusing merge (review-integrity): missing verified review basis output", file=sys.stderr)
            return 1
        carried = CARRY_RE.findall(args.verification)
        dec = evaluate_review_ledger(
            args.home, args.pr, args.head if not carried else carried[-1], meta, policy,
            lane=args.lane, green_ci=args.green_ci, independent_review_pass=True,
            fast_guards_passed=args.fast_guards_passed, autonomous=not (args.attended or is_word),
            attended_override=(args.attended or is_word), integrity_scope="pass_rows", require_pass_rows=(not is_word),
        )
        for cleared in dec.cleared_holds:
            print(f"merge-policy: attended override cleared hold: {cleared}", file=sys.stderr)
        if dec.action != "merge":
            for reason in dec.reasons:
                print(f"error: refusing merge ({dec.hold_kind or dec.action}): {reason}", file=sys.stderr)
            return 1
        return 0
    except (MergePolicyError, ValueError) as exc:
        print(f"error: refusing merge (merge-policy): {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
