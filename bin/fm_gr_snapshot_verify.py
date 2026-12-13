#!/usr/bin/python3 -IB
"""Immutable readiness snapshot and review-commit transaction verifier."""
def verify_readiness_snapshot(
    ctx,
    repo_dir,
    record_dir,
    base_arg,
    merge_base,
    head,
    active_rows,
    meta_vals,
    freeze_path=None,
    args=None,
    built_result=None,
):
    """Freeze immutable <head>.json snapshot or verify snapshot, live gh pr view base, and all contributing read_head PASS rows."""
    if freeze_path:
        head_tree, tree_err = _resolve_head_tree_sha(repo_dir, head)
        if tree_err:
            return [tree_err]
        snap_nonce = (getattr(args, "snapshot_nonce", "") or "") or secrets.token_hex(16)
        pr_url = (getattr(args, "pr_url", "") or (meta_vals or {}).get("pr", "")).strip()
        base_tip = (getattr(args, "base_tip", "") or base_arg).strip()
        pack_real = os.path.realpath(str(record_dir))
        pack_digests = {}
        for item in sorted(Path(pack_real).iterdir()):
            if os.path.lexists(str(item)):
                if item.is_symlink() or not item.is_file():
                    return [f"frozen pack contains invalid entry {item}"]
                b, _ = read_regular_file(item)
                pack_digests[item.name] = hashlib.sha256(b).hexdigest()
        live_dir = (getattr(args, "live_data_dir", "") or "").strip()
        live_digests = {}
        if live_dir:
            for k in sorted((built_result or {}).get("input_digests", {}).keys()):
                if k == "config":
                    continue
                fname = {
                    "case_plan": "case-plan.json",
                    "case_plan_md": "case-plan.md",
                    "case_plan_sha": "case-plan.sha256",
                    "eval_plan": "eval-plan.json",
                    "eval_plan_sha": "eval-plan.sha256",
                    "design": "design.md",
                    "pre_code_check": "pre-code-check.md",
                    "readiness": "readiness.json",
                }.get(k)
                if fname:
                    _, _, _, _, dmark = snapshot_input(Path(live_dir) / fname, include_mtime=k in ("case_plan_sha", "pre_code_check"))
                    live_digests[k] = dmark
        snap_doc = {
            "schema": "fm-readiness-snapshot.v1",
            "task_id": ctx["task_id"],
            "pr_url": pr_url,
            "snapshot_nonce": snap_nonce,
            "base_tip_sha": base_tip,
            "base_sha": merge_base,
            "head_sha": head,
            "surface_tree_sha": head_tree,
            "pack_dir": pack_real,
            "pack_digests": pack_digests,
            "live_data_dir": live_dir,
            "input_digests": dict((built_result or {}).get("input_digests") or {}),
            "live_input_digests": live_digests,
            "active_rows": sorted(active_rows),
        }
        snap_bytes = (json.dumps(snap_doc, sort_keys=True, indent=2) + "\n").encode("utf-8")
        _atomic_write_readonly(freeze_path, snap_bytes, mode=0o444)
        built_result["snapshot_sha256"] = hashlib.sha256(snap_bytes).hexdigest()
        built_result["snapshot_nonce"] = snap_nonce
        return []

    state_dir = ctx["state_dir"]
    task_id = ctx["task_id"]
    if state_dir is None or not task_id:
        return []
    rv_dir = state_dir / f"{task_id}.readiness-verified"
    rv_exists = os.path.lexists(str(rv_dir))
    if not rv_exists and not bool(active_rows):
        return []
    head_tree, tree_err = _resolve_head_tree_sha(repo_dir, head)
    if tree_err:
        return [tree_err]
    pr_meta = ((meta_vals or {}).get("pr") or "").strip()
    pr_is_gh = bool(PR_URL_RE.match(pr_meta))
    all_rows, lerr = _load_ledger_rows_for_pr(state_dir, pr_meta) if pr_is_gh else ([], None)
    if lerr:
        return [lerr]
    if getattr(args, "pre_push", False) and not any(
        r.get("kind") == "review" and r.get("head") == head for r in all_rows
    ):
        # Before a push, a head no review has read has no snapshot to verify: the review lane
        # freezes and verifies one before it requests any read, and the snapshot is checked
        # against the live PR head, which only a pushed head can match.
        return []
    read_head = head
    if any(r.get("kind") == "review" and r.get("head") == head and not r.get("repair_lane") for r in all_rows):
        read_head = head
    else:
        prev = next((r for r in reversed(all_rows) if r.get("kind") == "review" and not r.get("repair_lane")), None)
        if prev and isinstance(prev.get("head"), str) and prev["head"] != head:
            prev_head = prev["head"]
            if git_run(repo_dir, "cat-file", "-e", f"{prev_head}^{{commit}}").returncode == 0:
                mt = git_run(repo_dir, "merge-tree", "--write-tree", "--no-messages", merge_base, prev_head)
                if mt.returncode == 0 and mt.stdout.strip() == head_tree:
                    read_head = prev_head
    pass_rows = [
        r for r in all_rows
        if r.get("kind") == "review" and r.get("head") == read_head and r.get("verdict") == "PASS" and not r.get("repair_lane")
    ]
    if not rv_exists and not (bool(active_rows) and pr_is_gh and bool(pass_rows)):
        return []

    ok_rv, err_rv = _is_symlink_free_dir(rv_dir, root_boundary=state_dir)
    if not ok_rv:
        return [f"readiness-verified custody error: {err_rv}"]
    snap_path = rv_dir / f"{head}.json"
    if not os.path.lexists(str(snap_path)):
        return [f"missing frozen readiness snapshot {snap_path}"]
    try:
        snap_bytes, _ = read_regular_file(snap_path)
        snap = strict_json_loads(snap_bytes.decode("utf-8"))
        if not isinstance(snap, dict) or snap.get("schema") != "fm-readiness-snapshot.v1":
            raise ValueError("invalid snapshot schema")
    except (OSError, UnicodeError, ValueError) as exc:
        return [f"readiness snapshot {snap_path} unreadable or invalid: {exc}"]
    snap_sha = hashlib.sha256(snap_bytes).hexdigest()
    if snap.get("head_sha") != head or snap.get("base_sha") != merge_base or snap.get("surface_tree_sha") != head_tree:
        return ["readiness snapshot head_sha, base_sha, or surface_tree_sha does not match current target"]

    pr_url = str(snap.get("pr_url") or pr_meta or "").strip()
    if not PR_URL_RE.match(pr_url):
        return ["readiness snapshot missing valid GitHub pr_url"]
    view, verr = _gh_pr_view_live(pr_url)
    if verr:
        return [verr]
    live_head = str(view.get("headRefOid", ""))
    live_base = str(view.get("baseRefOid", ""))
    if live_head != head:
        return [f"live PR head {live_head} moved away from snapshot head {head}"]
    if live_base != snap.get("base_tip_sha") or (COMMIT_SHA_RE.match(base_arg) and live_base != base_arg):
        return [f"live PR base {live_base} moved after snapshot capture (expected {snap.get('base_tip_sha')})"]

    pack_dir = Path(str(snap.get("pack_dir") or ""))
    expected_pack = os.path.realpath(str(rv_dir / f"{head}.pack"))
    if os.path.realpath(str(pack_dir)) != expected_pack or not _is_symlink_free_dir(pack_dir, root_boundary=rv_dir)[0]:
        return [f"snapshot pack_dir {pack_dir} is missing or outside {expected_pack}"]
    for fname, exp_dig in (snap.get("pack_digests") or {}).items():
        fp = pack_dir / fname
        try:
            fb, _ = read_regular_file(fp)
        except OSError as exc:
            return [f"snapshot pack file {fp} missing or unreadable: {exc}"]
        if hashlib.sha256(fb).hexdigest() != exp_dig:
            return [f"snapshot pack file {fp} digest changed"]

    live_root = Path(str(snap.get("live_data_dir") or "")) if snap.get("live_data_dir") else (
        record_dir if record_dir.parent.name == "data" else None
    )
    if live_root and os.path.lexists(str(live_root)):
        if os.path.islink(str(live_root)):
            return [f"live task data directory {live_root} cannot be a symlink"]
        file_map = {
            "case_plan": "case-plan.json",
            "case_plan_md": "case-plan.md",
            "case_plan_sha": "case-plan.sha256",
            "eval_plan": "eval-plan.json",
            "eval_plan_sha": "eval-plan.sha256",
            "design": "design.md",
            "pre_code_check": "pre-code-check.md",
            "readiness": "readiness.json",
        }
        for key, exp_val in (snap.get("input_digests") or {}).items():
            if key not in file_map:
                continue
            _, _, _, _, live_val = snapshot_input(live_root / file_map[key], include_mtime=key in ("case_plan_sha", "pre_code_check"))
            if live_val != exp_val:
                return [f"live data input {file_map[key]} changed after readiness snapshot was frozen"]

    read_snap_path = rv_dir / f"{read_head}.json"
    if not os.path.lexists(str(read_snap_path)):
        return [f"missing readiness snapshot {read_snap_path} for reviewed head {read_head}"]
    try:
        rs_bytes, _ = read_regular_file(read_snap_path)
        read_snap = strict_json_loads(rs_bytes.decode("utf-8"))
        read_snap_sha = hashlib.sha256(rs_bytes).hexdigest()
    except (OSError, UnicodeError, ValueError) as exc:
        return [f"reviewed head snapshot {read_snap_path} unreadable: {exc}"]

    committed_pairs, revoked_shas, pending_info, st_err = _load_committed_revoked_pending(rv_dir, read_head)
    if st_err:
        return [st_err]
    pending_shas, pending_uncommitted = pending_info
    if pending_uncommitted and not pass_rows:
        return [f"pending uncommitted review transaction present for {read_head}"]

    if not pass_rows:
        return []

    expected_rep_dir = os.path.realpath(str(rv_dir / read_head))
    reasons = []
    for row in pass_rows:
        rep_str = str(row.get("report") or "")
        row_rep_sha = str(row.get("report_sha256") or "")
        if not rep_str or not SHA256_RE.match(row_rep_sha):
            reasons.append(f"PASS row at {read_head[:12]} missing report path or digest")
            continue
        rep_p = Path(rep_str)
        if rep_p.is_symlink() or os.path.realpath(str(rep_p.parent)) != expected_rep_dir:
            reasons.append(f"PASS report {rep_str} sits outside kernel-denied {expected_rep_dir}")
            continue
        try:
            rep_bytes, _ = read_regular_file(rep_p)
        except OSError as exc:
            reasons.append(f"PASS report {rep_str} unreadable: {exc}")
            continue
        actual_rep_sha = hashlib.sha256(rep_bytes).hexdigest()
        if actual_rep_sha != row_rep_sha:
            reasons.append(f"PASS report {rep_str} digest mismatch against review-records.jsonl")
            continue
        if actual_rep_sha in pending_shas:
            reasons.append(f"PASS report {rep_p.name} is still uncommitted in pending transaction")
            continue
        if actual_rep_sha in revoked_shas:
            reasons.append(f"PASS report {rep_p.name} was revoked due to snapshot drift")
            continue
        if (actual_rep_sha, read_snap_sha) not in committed_pairs:
            reasons.append(f"PASS report {rep_p.name} is missing post-record authorization in {read_head}.committed.json")
            continue
        emb = re.search(r"<!--\s*verified-snapshot:\s*([0-9a-f]{64})\s+nonce=([A-Za-z0-9._-]+)\s*-->", rep_bytes.decode("utf-8", errors="replace"))
        if not emb or emb.group(1) != read_snap_sha or emb.group(2) != str(read_snap.get("snapshot_nonce", "")):
            reasons.append(f"PASS report {rep_p.name} lacks matching verified-snapshot attestation")
            continue
        if read_head == head and read_snap_sha != snap_sha:
            reasons.append(f"PASS report {rep_p.name} snapshot digest does not match live head snapshot")
    return reasons

