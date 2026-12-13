#!/usr/bin/python3 -IB
"""Eval custody, hook-surface, criteria-trace, and decision-point fault verifiers."""
def _load_eval_custody(custody_root, eval_id, repo_dir, record_dir, head):
    """Verify symlink-free config/eval-custody/<eval_id>, compute custody digests, and check anti-contamination."""
    _load_extended_stdlib()
    if not eval_id or not ID_RE.match(eval_id):
        return None, f"invalid eval_id {eval_id!r}"
    if custody_root is None:
        return None, "missing config/eval-custody directory"
    ok_root, err_root = _is_symlink_free_dir(custody_root, root_boundary=custody_root.parent)
    if not ok_root:
        return None, f"unsafe eval-custody root: {err_root}"
    cdir = custody_root / eval_id
    ok_cdir, err_cdir = _is_symlink_free_dir(cdir, root_boundary=custody_root)
    if not ok_cdir:
        return None, f"unsafe eval custody directory {cdir}: {err_cdir}"
    digests = {}
    raws = {}
    for key, fname in (("held_out_digest", "held-out-cases.jsonl"), ("answer_key_sha256", "answer-key.json"), ("rubric_sha256", "rubric.md")):
        fp = cdir / fname
        try:
            st = os.lstat(str(fp))
        except OSError as exc:
            return None, f"eval custody missing {fp}: {exc}"
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode) or st.st_nlink > 1:
            return None, f"eval custody file {fp} must be a single-link regular non-symlink file"
        try:
            raw, _ = read_regular_file(fp)
        except OSError as exc:
            return None, f"eval custody file unreadable {fp}: {exc}"
        digests[key] = hashlib.sha256(raw).hexdigest()
        raws[key] = raw
    calib_sha, calib_err = _hash_calibration_dir(cdir / "calibration")
    if calib_err:
        return None, calib_err
    digests["calibration_digest"] = calib_sha
    forbidden_hashes = {digests["held_out_digest"], digests["answer_key_sha256"], digests["rubric_sha256"]}

    hd_res = git_run(repo_dir, "rev-parse", "--verify", f"{head}^{{commit}}")
    resolved_head = hd_res.stdout.strip()
    if hd_res.returncode != 0 or not COMMIT_SHA_RE.match(resolved_head):
        err = hd_res.stderr.strip()
        return None, f"cannot resolve head commit {head!r} for eval custody check: {err or f'exit {hd_res.returncode}'}"

    tree, terr = _iter_repo_tree(repo_dir, resolved_head)
    if terr:
        return None, terr
    ls_t = git_run_bytes(repo_dir, "--literal-pathspecs", "ls-tree", "-r", "-t", "-z", resolved_head)
    if ls_t.returncode != 0:
        err = ls_t.stderr.decode("utf-8", errors="replace").strip()
        return None, f"git ls-tree failed for {resolved_head}: {err or f'exit {ls_t.returncode}'}"
    exact_tree = {}
    norm_entries = {}
    for raw_rec in ls_t.stdout.split(b"\x00"):
        if not raw_rec:
            continue
        head_part, sep, raw_path_b = raw_rec.partition(b"\t")
        if not sep:
            return None, f"malformed ls-tree entry at {resolved_head}"
        parts = head_part.decode("ascii", errors="replace").split(" ")
        if len(parts) != 3:
            return None, f"malformed ls-tree metadata at {resolved_head}"
        mode, obj_type, oid = parts
        try:
            orig_path = raw_path_b.decode("utf-8", errors="strict")
        except UnicodeError:
            return None, f"anti-contamination refusal: non-UTF8 repository path at {resolved_head}"
        if not orig_path:
            return None, f"malformed ls-tree path at {resolved_head}"
        entry = (mode, obj_type, oid, orig_path)
        if orig_path in exact_tree:
            return None, f"anti-contamination refusal: duplicate repository path at {orig_path}"
        exact_tree[orig_path] = entry
        norm_entries.setdefault(normalize_repo_path(orig_path), []).append(entry)

    # Pass 1: custody path prefixes and all mode-120000 symlinks, driven strictly by exact_tree.
    for orig_path, item in sorted(exact_tree.items()):
        norm_p = normalize_repo_path(orig_path)
        if "config/eval-custody" in norm_p or "eval-custody/" in norm_p:
            return None, f"anti-contamination refusal: custody path committed in repo at {norm_p}"
        if item[0] == "120000":
            if len({e[3] for e in norm_entries.get(norm_p, ())}) > 1:
                return None, f"anti-contamination refusal: ambiguous normalized symlink collision at {orig_path}"
            serr = _check_repo_symlink_entry(
                repo_dir, norm_p, item, forbidden_hashes,
                head=resolved_head, tree=tree, exact_tree=exact_tree, norm_entries=norm_entries,
            )
            if serr:
                return None, serr

    # Pass 2: all non-120000, non-040000 entries via _read_blob_from_entry (preserves 160000 & missing checks).
    blob_digests = {}
    for orig_path, item in sorted(exact_tree.items()):
        mode, obj_type, oid, _ = item
        if mode in ("120000", "040000"):
            continue
        norm_p = normalize_repo_path(orig_path)
        if obj_type == "blob" and oid in blob_digests:
            digest = blob_digests[oid]
        else:
            blob, berr = _read_blob_from_entry(repo_dir, resolved_head, item)
            if berr:
                return None, berr
            digest = hashlib.sha256(blob).hexdigest()
            if obj_type == "blob":
                blob_digests[oid] = digest
        if digest in forbidden_hashes:
            return None, f"anti-contamination refusal: custody file contents committed at {norm_p}"
    for item in Path(record_dir).iterdir():
        if os.path.lexists(str(item)) and not item.is_dir():
            try:
                rbytes, _ = read_regular_file(item)
            except OSError:
                continue
            if hashlib.sha256(rbytes).hexdigest() in forbidden_hashes:
                return None, f"anti-contamination refusal: custody contents leaked into {item}"
    return {"dir": cdir, "digests": digests, "raws": raws}, None


def _load_pinned_checker_sha(config_dir, explicit_sha, seal):
    _load_extended_stdlib()
    pins = []
    if explicit_sha:
        if not SHA256_RE.match(explicit_sha.lower()):
            return None, "--eval-checker-sha256 must be 64-hex"
        pins.append(explicit_sha.lower())
    if config_dir is not None:
        pin_file = config_dir / "eval-checker.sha256"
        if os.path.lexists(str(pin_file)):
            try:
                pbytes, _ = read_regular_file(pin_file)
                tok = pbytes.decode("utf-8").split()[0].lower()
                if not SHA256_RE.match(tok):
                    return None, f"{pin_file} does not hold a valid 64-hex sha256"
                pins.append(tok)
            except (OSError, UnicodeError, IndexError) as exc:
                return None, f"config/eval-checker.sha256 unreadable: {exc}"
    if isinstance(seal, dict) and seal.get("eval_checker_sha256"):
        pins.append(str(seal["eval_checker_sha256"]).lower())
    if len(set(pins)) > 1:
        return None, f"conflicting eval_checker_sha256 pins: {sorted(set(pins))}"
    return (pins[0] if pins else None), None


_EVAL_CHECKER_PY39_BOOTSTRAP = (
    "import __future__, sys\n"
    "p = sys.argv[1]\n"
    "sys.argv = sys.argv[1:]\n"
    "with open(p, 'rb') as fh:\n"
    "    src = fh.read()\n"
    "exec(compile(src, p, 'exec', flags=__future__.annotations.compiler_flag), {'__name__': '__main__', '__file__': p})\n"
)


def _run_eval_checker_script(checker_path, *checker_args):
    _load_extended_stdlib()
    return subprocess.run(
        ["/usr/bin/python3", "-I", "-B", "-c", _EVAL_CHECKER_PY39_BOOTSTRAP, str(checker_path), *checker_args],
        capture_output=True, text=True, check=False, env=_scrubbed_exec_env(),
    )


def verify_eval_readiness(args, record_dir, repo_dir, head, ctx, readiness, seal_obj):
    """Verify Row 2 eval-design pre-code plan, held-out custody, anti-contamination, supervisor receipt, and protected check_evidence.py."""
    _load_extended_stdlib()
    reasons = []
    ep_path = Path(record_dir) / "eval-plan.json"
    ep_sha_path = Path(record_dir) / "eval-plan.sha256"
    try:
        ep_bytes, _ = read_regular_file(ep_path)
        ep_sha = hashlib.sha256(ep_bytes).hexdigest()
        eval_plan = strict_json_loads(ep_bytes.decode("utf-8"))
        if not isinstance(eval_plan, dict):
            raise ValueError("eval-plan.json must be a JSON object")
    except (OSError, UnicodeError, ValueError) as exc:
        return [f"eval-plan.json unavailable or invalid: {exc}"], None
    try:
        sh_bytes, _ = read_regular_file(ep_sha_path)
        rec_sha = sh_bytes.decode("utf-8").split()[0].lower()
        if rec_sha != ep_sha:
            reasons.append("eval-plan.sha256 does not match eval-plan.json bytes")
    except (OSError, UnicodeError, IndexError) as exc:
        reasons.append(f"eval-plan.sha256 unavailable: {exc}")
        rec_sha = ""
    if readiness.get("eval_plan_sha256") != ep_sha:
        reasons.append("readiness.json eval_plan_sha256 does not match eval-plan.json")

    pw_tmp = str(Path(pwd.getpwuid(os.getuid()).pw_dir) / "tmp")
    data_dir = record_dir.parent if record_dir.parent.name == "data" else None
    custody_dir_arg = getattr(args, "eval_custody_dir", "") or ""
    custody_root = Path(custody_dir_arg) if custody_dir_arg else (
        (ctx["config_dir"] / "eval-custody") if ctx["config_dir"] is not None else None
    )
    if custody_dir_arg and _is_under_any(custody_dir_arg, [repo_dir, record_dir, data_dir, "/tmp", "/private/tmp", "/var/tmp", os.environ.get("TMPDIR", ""), pw_tmp]):
        reasons.append("standalone --eval-custody-dir cannot reside inside worker-writable or temporary directories")
    pinned_checker_sha, pin_err = _load_pinned_checker_sha(
        ctx["config_dir"], getattr(args, "eval_checker_sha256", "") or "", seal_obj
    )
    if pin_err:
        reasons.append(pin_err)
    elif ctx["require_seal"] and not pinned_checker_sha:
        reasons.append("Row 2 strict verification requires config/eval-checker.sha256 pin")

    checker_path, checker_sha, chk_err = _resolve_protected_eval_checker(
        repo_dir, record_dir, data_dir=data_dir,
        expected_sha=pinned_checker_sha,
    )
    if chk_err:
        reasons.append(chk_err)

    custody_info, cust_err = _load_eval_custody(custody_root, eval_plan.get("eval_id"), repo_dir, record_dir, head)
    if cust_err:
        reasons.append(cust_err)
    else:
        dig = custody_info["digests"]
        for k in ("held_out_digest", "answer_key_sha256", "rubric_sha256", "calibration_digest"):
            if eval_plan.get(k) != dig[k]:
                reasons.append(f"eval-plan.json {k} does not match supervisor custody")
            if isinstance(seal_obj, dict) and seal_obj.get(k) != dig[k]:
                reasons.append(f"pre-code-seal {k} does not match supervisor custody")

    receipt_path = ctx["receipt_path"]
    if receipt_path is None or not os.path.lexists(str(receipt_path)):
        reasons.append("supervisor eval runner receipt (state/<id>.eval-runner-receipt.json) is missing")
        return reasons, ep_sha
    explicit_rec = bool(getattr(args, "trusted_eval_receipt", "") or "")
    live_data_dir = getattr(args, "live_data_dir", "") or ""
    if _is_forbidden_eval_receipt(
        receipt_path, ctx, repo_dir, record_dir, data_dir, pw_tmp, explicit_rec, live_data_dir=live_data_dir
    ):
        reasons.append(f"eval runner receipt {receipt_path} cannot sit inside worker-writable or temp paths")
        return reasons, ep_sha
    try:
        rec_bytes, _ = read_regular_file(receipt_path)
        receipt = strict_json_loads(rec_bytes.decode("utf-8"))
        if not isinstance(receipt, dict):
            raise ValueError("receipt must be a JSON object")
    except (OSError, UnicodeError, ValueError) as exc:
        reasons.append(f"eval runner receipt unavailable or invalid: {exc}")
        return reasons, ep_sha

    # Reject worker-forged data/<id>/runner-receipt.json mismatching supervisor receipt.
    local_rec = Path(record_dir) / "runner-receipt.json"
    if os.path.lexists(str(local_rec)):
        try:
            lr_bytes, _ = read_regular_file(local_rec)
            if hashlib.sha256(lr_bytes).hexdigest() != hashlib.sha256(rec_bytes).hexdigest():
                reasons.append("data/<id>/runner-receipt.json diverges from authoritative supervisor eval-runner-receipt.json")
        except OSError:
            reasons.append("data/<id>/runner-receipt.json is unreadable or a symlink")

    tree_proc = git_run(repo_dir, "rev-parse", "--verify", f"{head}^{{tree}}")
    head_tree = tree_proc.stdout.strip() if tree_proc.returncode == 0 else ""
    if receipt.get("exit_status") != 0:
        reasons.append(f"eval runner receipt recorded non-zero candidate exit_status {receipt.get('exit_status')!r}")
    if receipt.get("surface_tree_sha") != head_tree:
        reasons.append("eval runner receipt surface_tree_sha does not match target head tree")
    neg_ctrls = receipt.get("calibration_negative_controls")
    if not isinstance(neg_ctrls, dict) or neg_ctrls.get("ok") is not True:
        reasons.append("eval runner receipt failed calibration_negative_controls")
    expected_cfg = eval_plan.get("expected_config") or receipt.get("config")
    expected_run = getattr(args, "expect_eval_run", "") or readiness.get("eval_run_id")
    if not isinstance(expected_run, str) or not expected_run.strip():
        reasons.append("readiness.json missing eval_run_id (or --expect-eval-run)")
    elif receipt.get("run_id") != expected_run:
        reasons.append(f"eval runner receipt run_id ({receipt.get('run_id')!r}) does not match expected {expected_run!r}")
    if not isinstance(expected_cfg, str) or not expected_cfg.strip() or receipt.get("config") != expected_cfg:
        reasons.append("eval runner receipt config does not match expected_config")

    if not reasons and checker_path is not None and custody_info is not None:
        chk = _run_eval_checker_script(
            checker_path, str(ep_path), str(receipt_path),
            "--expect-plan", ep_sha,
            "--expect-revision", head,
            "--expect-config", expected_cfg,
            "--expect-held-out", custody_info["digests"]["held_out_digest"],
            "--expect-run", expected_run,
        )
        if chk.returncode != 0:
            msg = (chk.stderr or chk.stdout).strip().replace("\n", "; ")
            reasons.append(f"check_evidence.py blocked Row 2 readiness: {msg[:300]}")
    return reasons, ep_sha


def verify_hook_surface(plan_obj, readiness):
    """Enforce pre-code Row 3 hook_surface metadata and failure-mode criteria trace in case-plan.json."""
    if not isinstance(plan_obj, dict):
        return ["case-plan.json unavailable for hook_surface check"]
    hs = plan_obj.get("hook_surface")
    if not isinstance(hs, dict):
        return ["Row 3 hook-design requires case-plan.json hook_surface object"]
    reasons = []
    for k in ("harness", "event", "registration", "role", "timeout_disposition"):
        val = hs.get(k)
        if not isinstance(val, str) or not val.strip():
            reasons.append(f"case-plan.json hook_surface.{k} must be a non-empty string")
    fmc = hs.get("failure_mode_cases")
    nar = hs.get("not_applicable_reasons") if isinstance(hs.get("not_applicable_reasons"), dict) else {}
    if not isinstance(fmc, dict):
        reasons.append("case-plan.json hook_surface.failure_mode_cases must be an object")
        return reasons
    declared_cases = {
        c.get("id") for c in (plan_obj.get("required_cases") or []) if isinstance(c, dict) and isinstance(c.get("id"), str)
    }
    passing_rows = {
        t.get("plan_row")
        for t in (readiness.get("criteria_trace") or [])
        if isinstance(t, dict) and t.get("result") == "pass" and isinstance(t.get("plan_row"), str)
    }
    for cat in HOOK_MODES_REQ:
        na_msg = nar.get(cat)
        if isinstance(na_msg, str) and na_msg.strip():
            continue
        ref = fmc.get(cat)
        ids = [ref] if isinstance(ref, str) else (ref if isinstance(ref, list) else [])
        ids = [x for x in ids if isinstance(x, str) and x.strip()]
        if not ids:
            reasons.append(f"hook_surface.failure_mode_cases missing case or not_applicable_reasons for {cat!r}")
            continue
        for cid in ids:
            if cid not in declared_cases:
                reasons.append(f"hook_surface.failure_mode_cases[{cat}] references undeclared required_case {cid!r}")
            elif cid not in passing_rows:
                reasons.append(f"hook_surface.failure_mode_cases[{cat}] case {cid!r} lacks passing criteria_trace")
    return reasons


def check_criteria_trace(plan_obj, readiness):
    """Reconcile criteria_trace against all contract_criteria IDs and required_cases IDs in case-plan.json."""
    reasons = []
    if not isinstance(plan_obj, dict):
        return ["case-plan.json invalid; cannot reconcile criteria_trace"]
    for key in ("callers", "routes", "states"):
        items = plan_obj.get(key)
        if not isinstance(items, list) or not items or not all(
            (isinstance(it, str) and it.strip()) or (isinstance(it, dict) and any(isinstance(v, str) and v.strip() for v in it.values()))
            for it in items
        ):
            reasons.append(f"case-plan.json {key} must be a non-empty list of non-empty entries")
    raw_criteria = plan_obj.get("contract_criteria")
    raw_cases = plan_obj.get("required_cases")
    if not isinstance(raw_criteria, list) or not raw_criteria:
        reasons.append("case-plan.json contract_criteria must be a non-empty list")
        raw_criteria = []
    if not isinstance(raw_cases, list) or not raw_cases:
        reasons.append("case-plan.json required_cases must be a non-empty list")
        raw_cases = []
    declared_criteria, seen_c = [], set()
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
    declared_cases, seen_r = [], set()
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
    seen_pairs, covered_criteria, covered_cases = set(), set(), set()
    case_set = set(declared_cases)
    for idx, item in enumerate(trace):
        if not isinstance(item, dict):
            reasons.append(f"criteria_trace[{idx}] must be an object")
            continue
        cid, prow, cmd, obs, res = item.get("id"), item.get("plan_row"), item.get("test_command"), item.get("observed"), item.get("result")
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
    _load_extended_stdlib()
    if path_str.endswith(".py"):
        try:
            tree = ast.parse(content)
        except SyntaxError:
            return False
        return any(isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and n.name == symbol for n in ast.walk(tree))
    return re.search(rf"(?<![A-Za-z0-9_]){re.escape(symbol)}(?![A-Za-z0-9_])", content) is not None


def check_decision_faults(plan_obj, readiness, repo_dir, merge_base, head):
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
        did, loc = item.get("id"), item.get("location")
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
    diff = git_run_bytes(repo_dir, "diff", "--name-only", "-z", "--no-renames", "--diff-filter=AM", merge_base, head)
    if diff.returncode != 0:
        return ["cannot compute changed files in merge_base..head"]
    changed_files = {p.decode("utf-8", errors="surrogateescape") for p in diff.stdout.split(b"\x00") if p}
    blob_cache = {}
    covered = set()
    for idx, item in enumerate(faults):
        if not isinstance(item, dict):
            reasons.append(f"decision_point_faults[{idx}] must be an object")
            continue
        did, loc, branch, fkind = item.get("decision_id"), item.get("location"), item.get("branch"), item.get("fault_kind")
        tcmd, obs, res, ccmd, cobs = item.get("test_command"), item.get("observed"), item.get("result"), item.get("control_command"), item.get("control_observed")
        entry_ok = True
        for fname, fval in (("decision_id", did), ("location", loc), ("branch", branch), ("test_command", tcmd), ("observed", obs), ("control_command", ccmd), ("control_observed", cobs)):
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
        rel_path, symbol = m.group(1), m.group(2)
        if rel_path not in changed_files:
            reasons.append(f"decision {did!r} path {rel_path!r} is not added or modified in {merge_base[:12]}..{head[:12]}")
            continue
        if rel_path not in blob_cache:
            found, blob_b, berr = _read_git_path_strict(repo_dir, head, rel_path)
            blob_cache[rel_path] = None if (not found or berr) else blob_b.decode("utf-8", errors="replace")
        blob = blob_cache[rel_path]
        if blob is None:
            reasons.append(f"decision {did!r} path {rel_path!r} unreadable or missing in {head[:12]}")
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


def _load_ledger_rows_for_pr(state_dir, pr_url):
    ledger_path = Path(state_dir) / "review-records.jsonl"
    if not os.path.lexists(str(ledger_path)):
        return [], None
    try:
        raw, _ = read_regular_file(ledger_path)
        text = raw.decode("utf-8")
    except (OSError, UnicodeError) as exc:
        return None, f"review-records.jsonl unreadable: {exc}"
    canon = pr_url.rstrip("/")
    rows = []
    for ln in text.splitlines():
        if not ln.strip():
            continue
        try:
            obj = strict_json_loads(ln)
        except ValueError as exc:
            return None, f"review-records.jsonl malformed row: {exc}"
        if not isinstance(obj, dict):
            return None, "review-records.jsonl non-object row"
        if str(obj.get("pr", "")).rstrip("/") == canon:
            rows.append(obj)
    return rows, None


def _gh_pr_view_live(pr_url):
    _load_extended_stdlib()
    gh_bin = os.environ.get("FM_PR_GH_BIN") or "gh"
    proc = subprocess.run(
        [gh_bin, "pr", "view", pr_url, "--json", "state,isDraft,mergeStateStatus,headRefOid,baseRefOid"],
        capture_output=True, text=True, check=False,
    )
    if proc.returncode != 0:
        return None, f"gh pr view failed for {pr_url}: {(proc.stderr or proc.stdout).strip()[:160]}"
    try:
        view = strict_json_loads(proc.stdout)
    except ValueError as exc:
        return None, f"gh pr view returned invalid JSON: {exc}"
    if not isinstance(view, dict) or not COMMIT_SHA_RE.match(str(view.get("headRefOid", ""))):
        return None, "gh pr view missing valid headRefOid"
    return view, None


def _load_committed_revoked_pending(rv_dir, sha):
    committed_pairs = set()
    committed_p = rv_dir / f"{sha}.committed.json"
    if os.path.lexists(str(committed_p)):
        try:
            cb, _ = read_regular_file(committed_p)
            cobj = strict_json_loads(cb.decode("utf-8"))
            entries = cobj.get("entries") if isinstance(cobj, dict) else (cobj if isinstance(cobj, list) else None)
            if not isinstance(entries, list):
                return None, None, None, f"{committed_p} invalid committed entries list"
            for item in entries:
                if not isinstance(item, dict) or not SHA256_RE.match(str(item.get("report_sha256", ""))) or not SHA256_RE.match(str(item.get("snapshot_sha256", ""))):
                    return None, None, None, f"{committed_p} malformed entry"
                committed_pairs.add((item["report_sha256"], item["snapshot_sha256"]))
        except (OSError, UnicodeError, ValueError) as exc:
            return None, None, None, f"{committed_p} unreadable or corrupt: {exc}"
    revoked_shas = set()
    revoked_p = rv_dir / f"{sha}.revoked.json"
    if os.path.lexists(str(revoked_p)):
        try:
            rb, _ = read_regular_file(revoked_p)
            robj = strict_json_loads(rb.decode("utf-8"))
            entries = robj.get("entries") if isinstance(robj, dict) else (robj if isinstance(robj, list) else None)
            if not isinstance(entries, list):
                return None, None, None, f"{revoked_p} invalid revoked entries list"
            for item in entries:
                if isinstance(item, dict) and isinstance(item.get("report_sha256"), str):
                    revoked_shas.add(item["report_sha256"])
        except (OSError, UnicodeError, ValueError) as exc:
            return None, None, None, f"{revoked_p} unreadable or corrupt: {exc}"
    pending_shas = set()
    pending_uncommitted = False
    for pfile in sorted(rv_dir.glob(f"{sha}.pending.*.json")):
        pending_uncommitted = True
        try:
            pb, _ = read_regular_file(pfile)
            pobj = strict_json_loads(pb.decode("utf-8"))
            if isinstance(pobj, dict) and isinstance(pobj.get("report_sha256"), str):
                pending_shas.add(pobj["report_sha256"])
        except (OSError, UnicodeError, ValueError) as exc:
            return None, None, None, f"{pfile} unreadable or corrupt: {exc}"
    return committed_pairs, revoked_shas, (pending_shas, pending_uncommitted), None


def _resolve_head_tree_sha(repo_dir, head):
    """Resolve commit head's tree SHA under clean Git env, returning (sha, error)."""
    tree_proc = git_run(repo_dir, "rev-parse", "--verify", f"{head}^{{tree}}")
    head_tree = tree_proc.stdout.strip()
    if tree_proc.returncode != 0 or not COMMIT_SHA_RE.match(head_tree):
        return "", "cannot resolve surface_tree_sha at head"
    return head_tree, None

