#!/usr/bin/python3 -IB
"""Pre-code review header, plan/config hash, timing, and session-receipt parsers."""
def _leading_indent_cols(s):
    col = 0
    for ch in s:
        if ch == " ":
            col += 1
        elif ch == "\t":
            col += 4 - (col % 4)
        else:
            break
    return col


def _parse_single_header_block(lines, start_idx):
    header_re = re.compile(r"^\s*(Model|Verdict|Plan-SHA256|Eval-Plan-SHA256|Design-SHA256|Round):\s*(.+?)\s*$", re.IGNORECASE)
    heading_re = re.compile(r"^[ ]{0,3}#{1,6}(?:[ \t]+.*|[ \t]*)$")
    idx = start_idx
    started = False
    fields = {"model": [], "verdict": [], "plan-sha256": [], "eval-plan-sha256": [], "design-sha256": [], "round": []}
    while idx < len(lines):
        raw_line = lines[idx]
        s = raw_line.strip()
        if not s:
            idx += 1
            if started:
                break
            continue
        if not started and _leading_indent_cols(raw_line) >= 4:
            break
        if not started and heading_re.match(raw_line):
            idx += 1
            continue
        m = header_re.match(raw_line)
        if not m:
            break
        started = True
        idx += 1
        key = m.group(1).lower()
        val = m.group(2).strip()
        fields[key].append(val)
    return fields, idx, started


def parse_pre_code_headers(
    pre_check_path,
    expected_plan_sha,
    design_path,
    check_snap=None,
    design_snap=None,
    expected_eval_sha=None,
    return_meta=False,
):
    """Parse 1-round or append-only 2-round (Round 1/2 -> Round 2/2) pre-code-check.md."""
    _load_extended_stdlib()
    def _ret(reasons_list, models_list, mtime_val, extra=None):
        if return_meta:
            return reasons_list, models_list, mtime_val, extra or {}
        return reasons_list, models_list, mtime_val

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
        return _ret([f"pre-code-check.md unavailable: {exc}"], [], None)

    lines = text.splitlines()
    r1_fields, r1_body_start, r1_started = _parse_single_header_block(lines, 0)
    fence_re = re.compile(r"^\s*(?:```|~~~)")
    col0_round_re = re.compile(r"^Round:\s*([0-9]+)\s*/\s*([0-9]+)\s*$", re.IGNORECASE)
    any_round_re = re.compile(r"^\s*Round:\s*([0-9]+)\s*/\s*([0-9]+)\s*$", re.IGNORECASE)
    body_verdict_re = re.compile(r"^Verdict:\s*(.+?)\s*$", re.IGNORECASE)

    # Reject fenced Round headers anywhere after r1_body_start or before.
    in_fence = False
    round_markers = []
    for i, raw_line in enumerate(lines):
        if fence_re.match(raw_line):
            in_fence = not in_fence
            continue
        if i >= r1_body_start:
            rm_any = any_round_re.match(raw_line)
            if rm_any:
                if in_fence or not col0_round_re.match(raw_line):
                    return _ret([f"pre-code-check.md has indented or fenced Round header at line {i + 1}"], [], check_mtime)
                round_markers.append((i, int(rm_any.group(1)), int(rm_any.group(2))))

    reasons = []
    rounds_to_check = []
    if r1_started and r1_fields["round"]:
        if len(r1_fields["round"]) != 1:
            return _ret(["pre-code-check.md Round 1 header has duplicate Round: lines"], [], check_mtime)
        rm1 = col0_round_re.match(f"Round: {r1_fields['round'][0]}")
        if not rm1 or int(rm1.group(1)) != 1 or int(rm1.group(2)) != 2:
            return _ret([f"pre-code-check.md initial Round header must be 'Round: 1/2', got {r1_fields['round'][0]!r}"], [], check_mtime)
        if not round_markers:
            rounds_to_check.append((1, r1_fields, lines[r1_body_start:], True))
        else:
            if len(round_markers) > 1 or round_markers[0][1] != 2 or round_markers[0][2] != 2:
                return _ret(["pre-code-check.md only permits append-only Round 1/2 followed by Round 2/2"], [], check_mtime)
            r2_marker = round_markers[0][0]
            header_re = re.compile(r"^\s*(Model|Verdict|Plan-SHA256|Eval-Plan-SHA256|Design-SHA256|Round):\s*(.+?)\s*$", re.IGNORECASE)
            r2_start = r2_marker
            while r2_start > r1_body_start and lines[r2_start - 1].strip() and header_re.match(lines[r2_start - 1]):
                r2_start -= 1
            rounds_to_check.append((1, r1_fields, lines[r1_body_start:r2_start], False))
            r2_fields, r2_body_start, r2_started = _parse_single_header_block(lines, r2_start)
            if not r2_started or len(r2_fields["round"]) != 1:
                return _ret(["pre-code-check.md Round 2/2 header block malformed"], [], check_mtime)
            rounds_to_check.append((2, r2_fields, lines[r2_body_start:], True))
    else:
        if round_markers:
            return _ret(["pre-code-check.md cannot append Round 2/2 without leading Round: 1/2 header"], [], check_mtime)
        rounds_to_check.append((1, r1_fields, lines[r1_body_start:], True))

    auth_models = []
    auth_verdict = None
    auth_round = 1
    for rnum, fields, body_lines, is_final in rounds_to_check:
        models = fields["model"]
        h_verdicts = [v.upper() for v in fields["verdict"]]
        b_verdicts = []
        for ln in body_lines:
            vm = body_verdict_re.match(ln.strip())
            if vm:
                b_verdicts.append(vm.group(1).strip().upper())
        p_shas = [v.lower() for v in fields["plan-sha256"]]
        e_shas = [v.lower() for v in fields["eval-plan-sha256"]]
        d_shas = [v.lower() for v in fields["design-sha256"]]
        if not models:
            reasons.append("pre-code-check.md missing Model: header")
        if not h_verdicts:
            reasons.append("pre-code-check.md missing Verdict: header")
        else:
            all_v = h_verdicts + b_verdicts
            allowed_v = VALID_VERDICTS if is_final else (VALID_VERDICTS | {"FAIL"})
            bad = [v for v in all_v if v not in allowed_v]
            if bad or len(set(all_v)) > 1:
                reasons.append(f"pre-code-check.md has invalid or conflicting Verdict headers: {all_v}")
        if is_final:
            if not p_shas or len(set(p_shas)) != 1 or (expected_plan_sha and p_shas[0] != expected_plan_sha):
                reasons.append("pre-code-check.md Plan-SHA256 header missing or does not match case-plan.json")
            if expected_eval_sha:
                if not e_shas or len(set(e_shas)) != 1 or e_shas[0] != expected_eval_sha:
                    reasons.append("pre-code-check.md Eval-Plan-SHA256 header missing or does not match eval-plan.json")
            design_exists = design_snap[0] if design_snap is not None else os.path.lexists(str(design_path))
            if design_exists:
                try:
                    if design_snap is not None:
                        _, dbytes, _, dexc, _ = design_snap
                        if dexc is not None or dbytes is None:
                            raise dexc or OSError("unreadable")
                    else:
                        dbytes, _ = read_regular_file(design_path)
                    exp_d = hashlib.sha256(dbytes).hexdigest()
                    if not d_shas or len(set(d_shas)) != 1 or d_shas[0] != exp_d:
                        reasons.append("pre-code-check.md Design-SHA256 header missing or does not match design.md")
                except OSError as exc:
                    reasons.append(f"design.md unreadable: {exc}")
            auth_models = models
            auth_verdict = h_verdicts[0] if h_verdicts else None
            auth_round = rnum
        else:
            if not p_shas or any(not SHA256_RE.match(s) for s in p_shas):
                reasons.append("pre-code-check.md Round 1 Plan-SHA256 header missing or invalid")
    return _ret(reasons, auth_models, check_mtime, {"round": auth_round, "verdict": auth_verdict})


def verify_plan_hash(record_dir, readiness, plan_snap=None, sha_snap=None):
    """Check case-plan.json, case-plan.sha256, and readiness.plan_sha256 match exactly."""
    _load_extended_stdlib()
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
    late_plan = readiness.get("late_plan")
    if late_plan is not None and not isinstance(late_plan, bool):
        return ["readiness.json late_plan must be a boolean"]
    if late_plan is True or (isinstance(plan_obj, dict) and plan_obj.get("late_plan_disclosed") is True):
        return ["late_plan has been retired; complete pre-code design and seal on a clean 0-commit branch before implementing"]
    if sha_mtime is None or earliest_author_epoch is None:
        return []
    if sha_mtime <= earliest_author_epoch:
        return []
    return [f"case-plan.sha256 mtime ({int(sha_mtime)}) is after earliest commit author time ({earliest_author_epoch}); late_plan has been retired"]


def verify_pre_code_timing(check_mtime, earliest_author_epoch, readiness, plan_obj):
    if readiness.get("late_plan") is True:
        return ["late_plan has been retired; pre-code check must run on a clean 0-commit branch before first implementation commit"]
    if check_mtime is None or earliest_author_epoch is None or check_mtime <= earliest_author_epoch:
        return []
    return [f"pre-code-check.md mtime ({int(check_mtime)}) is after earliest commit author time ({earliest_author_epoch}); pre-code check must run before first implementation commit"]


def verify_reviewer_independence(reviewer_models, author_models, derived_author_families):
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


def _extract_session_served_models_and_prompts(jsonl_bytes):
    """Parse child session-record.jsonl extracting non-<synthetic> served models and user prompt strings."""
    try:
        text = jsonl_bytes.decode("utf-8")
    except UnicodeError:
        return None, None, "session-record.jsonl is not valid UTF-8"
    entries = []
    for raw_ln in text.splitlines():
        if not raw_ln.strip():
            continue
        try:
            obj = strict_json_loads(raw_ln)
        except ValueError as exc:
            return None, None, f"session-record.jsonl contains malformed line: {exc}"
        if not isinstance(obj, dict):
            return None, None, "session-record.jsonl line is not a JSON object"
        entries.append(obj)
    if not entries:
        return None, None, "session-record.jsonl is empty"

    rr = load_runner_module()
    sname_fn = rr.served_name if rr is not None else _builtin_served_name
    served = set()
    prompts = []
    saw_model_field = False
    has_missing_model = False

    for entry in entries:
        etype = entry.get("type")
        msg = entry.get("message") if isinstance(entry.get("message"), dict) else {}
        if etype == "user" or msg.get("role") == "user":
            content = msg.get("content")
            if isinstance(content, str):
                prompts.append(content)
            elif isinstance(content, list):
                for blk in content:
                    if isinstance(blk, dict) and isinstance(blk.get("text"), str):
                        prompts.append(blk["text"])
        if etype == "assistant" and not entry.get("isSidechain"):
            saw_model_field = True
            nm = sname_fn(msg.get("model"))
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
        elif etype == "message" and msg.get("role") == "assistant":
            saw_model_field = True
            nm = sname_fn(msg.get("model"), msg.get("provider"))
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
        elif etype == "PLANNER_RESPONSE" and entry.get("source") == "MODEL":
            saw_model_field = True
            nm = sname_fn(entry.get("model"))
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
            if isinstance(entry.get("prompt"), str):
                prompts.append(entry["prompt"])
        elif etype == "assistant/message":
            saw_model_field = True
            src = ((entry.get("data") or {}).get("message") or {}).get("source") or {}
            prov = src.get("provider")
            if prov == "deepseek-official":
                prov = "deepseek"
            nm = rr.served_name(src.get("model"), prov)
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
        if isinstance(entry.get("prompt"), str):
            prompts.append(entry["prompt"])

    if not saw_model_field or has_missing_model or not served:
        return None, None, "session-record.jsonl lacks authenticated non-<synthetic> served model entries"
    return sorted(served), prompts, None

