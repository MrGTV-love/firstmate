#!/usr/bin/python3 -IB
"""Per-ref pushed-branch and supervisor context resolver for check-worktree."""
def _resolve_worktree_supervisor_context(
    repo_dir,
    info,
    *,
    pushed_branch="",
    explicit_record_dir="",
    explicit_task_id="",
    explicit_state_dir="",
    explicit_home="",
):
    wt_real = os.path.realpath(str(info["repo_top"]))
    common_parent = str(info["common_dir"].parent)
    write_conf = os.environ.get("FM_WRITE_CONFINEMENT", "").strip()
    in_confined_wt = bool(write_conf) or any(seg in (".pool", ".treehouse") for seg in Path(wt_real).parts)

    def canon_path(p):
        return os.path.realpath(os.path.abspath(str(p)))

    def peek_worktree_line(path):
        try:
            raw = Path(path).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return ""
        for ln in raw.splitlines():
            if ln.startswith("worktree="):
                return ln.split("=", 1)[1].strip()
        return ""

    def read_meta_kv(path):
        st = os.lstat(path)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise ValueError(f"task metadata {path} must be a regular non-symlink file")
        raw, _ = _read_no_follow_bytes(path)
        text = raw.decode("utf-8")
        kv = {}
        for ln in text.splitlines():
            if "=" in ln:
                k, v = ln.split("=", 1)
                kv[k] = v.strip()
        return kv

    def check_state_dir_safe(sd):
        st = os.lstat(sd)
        if stat.S_ISLNK(st.st_mode):
            raise ValueError(f"state directory {sd!r} must not be a symlink")
        if stat.S_ISDIR(st.st_mode) and (st.st_mode & 0o002) != 0:
            raise ValueError(f"state directory {sd!r} must not be world-writable")

    def scan_state_for_worktree(cand_st):
        if not cand_st or not os.path.lexists(str(cand_st)):
            return []
        check_state_dir_safe(str(cand_st))
        if not os.path.isdir(str(cand_st)):
            return []
        matches = []
        branch_matches = []
        for fn in sorted(os.listdir(str(cand_st))):
            if not fn.endswith(".meta"):
                continue
            cand_m = os.path.join(str(cand_st), fn)
            tid_c = fn[:-5]
            if os.path.islink(cand_m):
                mw = peek_worktree_line(cand_m)
                if mw and canon_path(mw) == wt_real:
                    raise ValueError(f"task metadata {cand_m} must not be a symlink")
                continue
            try:
                kv = read_meta_kv(cand_m)
            except (OSError, UnicodeError, ValueError) as exc:
                mw = peek_worktree_line(cand_m)
                if mw and canon_path(mw) == wt_real:
                    raise ValueError(str(exc))
                continue
            mw = kv.get("worktree", "")
            if pushed_branch and (kv.get("branch") == pushed_branch or f"fm/{tid_c}" == pushed_branch):
                branch_matches.append((str(cand_st), tid_c, cand_m, kv))
            if mw and os.path.realpath(mw) == wt_real:
                matches.append((str(cand_st), tid_c, cand_m, kv))
        if pushed_branch and len(branch_matches) == 1:
            return branch_matches
        if len(matches) > 1:
            raise ValueError(f"multiple state/*.meta entries claim worktree {wt_real}")
        return matches

    enclosed_states, enc_keys = [], set()
    repo_states, rep_keys = [], set()
    has_pool_seg = False
    for par in Path(wt_real).parents:
        if par.name in (".pool", ".treehouse"):
            has_pool_seg = True
            cand = par.parent / "state"
            if os.path.lexists(str(cand)):
                check_state_dir_safe(str(cand))
            if os.path.isdir(str(cand)):
                k = canon_path(cand)
                if k not in enc_keys:
                    enc_keys.add(k)
                    enclosed_states.append(str(cand))
        elif par.name == ".repair-worktrees":
            cand = par.parent / "state"
            if os.path.lexists(str(cand)):
                check_state_dir_safe(str(cand))
            if os.path.isdir(str(cand)):
                k = canon_path(cand)
                if k not in enc_keys and k not in rep_keys:
                    rep_keys.add(k)
                    repo_states.append(str(cand))
    if common_parent:
        cp_path = Path(common_parent)
        for cand in (cp_path / "state", cp_path.parent.parent / "state" if cp_path.parent.name == "projects" else None):
            if cand is None:
                continue
            if os.path.lexists(str(cand)):
                check_state_dir_safe(str(cand))
            if os.path.isdir(str(cand)):
                k = canon_path(cand)
                if k not in enc_keys and k not in rep_keys:
                    rep_keys.add(k)
                    repo_states.append(str(cand))

    enc_matches = []
    for st in enclosed_states:
        enc_matches.extend(scan_state_for_worktree(st))
    rep_matches = []
    for st in repo_states:
        rep_matches.extend(scan_state_for_worktree(st))

    if len({(canon_path(m[0]), m[1]) for m in (enc_matches + rep_matches)}) > 1:
        raise ValueError(f"conflicting state/*.meta entries claim worktree {wt_real}")

    auth_state = ""
    auth_home = ""
    auth_tid = ""
    auth_meta = ""
    auth_kv = {}
    if enclosed_states:
        auth_state = enc_matches[0][0] if enc_matches else enclosed_states[0]
        auth_home = str(Path(auth_state).parent)
        if enc_matches:
            _, auth_tid, auth_meta, auth_kv = enc_matches[0]
        elif rep_matches:
            raise ValueError(f"repository state metadata conflicts with enclosing worker state {auth_state}")
    elif has_pool_seg:
        raise ValueError(f"enclosing worker worktree {wt_real} lacks authoritative supervisor state directory")
    elif rep_matches:
        auth_state, auth_tid, auth_meta, auth_kv = rep_matches[0]
        auth_home = str(Path(auth_state).parent)

    exp_rec = explicit_record_dir.strip()
    rec_dir = os.path.abspath(exp_rec) if exp_rec else ""
    env_tid = (explicit_task_id or os.environ.get("FM_TASK_ID") or "").strip()
    state_ovr = (explicit_state_dir or os.environ.get("FM_STATE_OVERRIDE") or "").strip()
    fm_home = (explicit_home or os.environ.get("FM_HOME") or "").strip()
    data_ovr = os.environ.get("FM_DATA_OVERRIDE", "").strip()
    cfg_ovr = os.environ.get("FM_CONFIG_OVERRIDE", "").strip()

    rec_sib_st = ""
    if rec_dir:
        rpath_cand = Path(rec_dir)
        if rpath_cand.parent.name.endswith(".readiness-verified"):
            rec_sib_st = str(rpath_cand.parent.parent)
        elif rpath_cand.parent.name == "data":
            rec_sib_st = str(rpath_cand.parent.parent / "state")
    fm_home_st = os.path.join(fm_home, "state") if fm_home else ""

    ordered_states = []
    if auth_state:
        auth_st_real = canon_path(auth_state)
        auth_home_real = canon_path(auth_home)
        auth_data_real = canon_path(os.path.join(auth_home, "data"))
        auth_cfg_real = canon_path(os.path.join(auth_home, "config"))
        if state_ovr and canon_path(state_ovr) != auth_st_real:
            raise ValueError(f"FM_STATE_OVERRIDE={state_ovr!r} mismatches authoritative supervisor state {auth_state!r}")
        if fm_home and canon_path(fm_home) != auth_home_real:
            raise ValueError(f"FM_HOME={fm_home!r} mismatches authoritative supervisor home {auth_home!r}")
        if data_ovr and canon_path(data_ovr) != auth_data_real:
            raise ValueError(f"FM_DATA_OVERRIDE={data_ovr!r} mismatches authoritative supervisor data {os.path.join(auth_home, 'data')!r}")
        if cfg_ovr and canon_path(cfg_ovr) != auth_cfg_real:
            raise ValueError(f"FM_CONFIG_OVERRIDE={cfg_ovr!r} mismatches authoritative supervisor config {os.path.join(auth_home, 'config')!r}")
        if auth_tid and env_tid and env_tid != auth_tid:
            raise ValueError(f"FM_TASK_ID={env_tid!r} mismatches authoritative worktree task {auth_tid!r} ({auth_meta})")
        eff_t = auth_tid or env_tid
        if exp_rec:
            rec_real = canon_path(exp_rec)
            rec_p = Path(rec_real)
            is_data_child = (rec_p.parent == Path(auth_data_real)) and (not eff_t or rec_p.name == eff_t)
            is_rv_pack = (
                rec_p.parent == (Path(auth_st_real) / f"{eff_t}.readiness-verified")
                if eff_t else (rec_p.parent.parent == Path(auth_st_real) and rec_p.parent.name.endswith(".readiness-verified"))
            )
            if not (is_data_child or is_rv_pack):
                raise ValueError(f"--record-dir {exp_rec!r} is outside authoritative supervisor home {auth_home!r}")
            if rec_sib_st and canon_path(rec_sib_st) != auth_st_real:
                raise ValueError(f"--record-dir sibling state {rec_sib_st!r} mismatches authoritative supervisor state {auth_state!r}")
        home_dir = auth_home
        state_dir = auth_state
        data_dir = os.path.join(auth_home, "data")
        task_id = auth_tid
        meta_file = auth_meta
        meta_vals = dict(auth_kv)
        explicit_tid = bool(auth_tid or env_tid)
    else:
        if repo_states:
            rep_key_set = {canon_path(s) for s in repo_states}
            for label, s_val in (("FM_STATE_OVERRIDE", state_ovr), ("FM_HOME state", fm_home_st), ("--record-dir sibling state", rec_sib_st)):
                if s_val and os.path.isdir(s_val) and canon_path(s_val) not in rep_key_set:
                    raise ValueError(f"{label} {s_val!r} conflicts with repository state {repo_states[0]!r}")
        if rec_sib_st and os.path.isdir(rec_sib_st):
            for label, s_val in (("FM_STATE_OVERRIDE", state_ovr), ("FM_HOME state", fm_home_st)):
                if s_val and os.path.isdir(s_val) and canon_path(s_val) != canon_path(rec_sib_st):
                    raise ValueError(f"--record-dir sibling state {rec_sib_st!r} conflicts with {label} {s_val!r}")
        cand_states = [state_ovr, fm_home_st, rec_sib_st] + repo_states
        seen_states = set()
        for st_cand in cand_states:
            if not st_cand:
                continue
            if os.path.lexists(os.path.abspath(st_cand)):
                check_state_dir_safe(os.path.abspath(st_cand))
            key = canon_path(st_cand)
            if key not in seen_states:
                seen_states.add(key)
                ordered_states.append(st_cand)
        all_matches = []
        for cand_st in ordered_states:
            all_matches.extend(scan_state_for_worktree(cand_st))
        if len(all_matches) > 1:
            raise ValueError(f"conflicting state/*.meta entries claim worktree {wt_real}")
        home_cand = fm_home or common_parent
        home_dir = home_cand
        state_dir = next((s for s in ordered_states if os.path.isdir(s)), "") or (ordered_states[0] if ordered_states else (state_ovr or (os.path.join(home_cand, "state") if home_cand else "")))
        data_dir = data_ovr or (os.path.join(home_cand, "data") if home_cand else "")
        task_id = ""
        explicit_tid = bool(env_tid)
        meta_file = ""
        meta_vals = {}
        if len(all_matches) == 1:
            matched_st, auth_tid, m_cand, kv = all_matches[0]
            if env_tid and env_tid != auth_tid:
                raise ValueError(f"FM_TASK_ID={env_tid!r} mismatches authoritative worktree task {auth_tid!r} ({m_cand})")
            if exp_rec:
                rp = Path(rec_dir)
                if rp.parent.name == "data" and rp.name != auth_tid:
                    raise ValueError(f"--record-dir task {rp.name!r} mismatches authoritative worktree task {auth_tid!r}")
            state_dir = matched_st
            home_dir = str(Path(matched_st).parent)
            data_dir = data_ovr or str(Path(matched_st).parent / "data")
            mb = (kv.get("branch") or "").strip()
            if not (pushed_branch and mb and mb != pushed_branch and not env_tid and not exp_rec and kv.get("kind") != "scout"):
                task_id = auth_tid
                meta_file = m_cand
                meta_vals = dict(kv)
                explicit_tid = True

    if not meta_file:
        task_id = env_tid
        if rec_dir and not auth_state:
            rpath = Path(rec_dir)
            if rpath.parent.name == "data":
                if env_tid and rpath.name != env_tid:
                    raise ValueError(f"FM_TASK_ID={env_tid!r} mismatches --record-dir task {rpath.name!r}")
                task_id = task_id or rpath.name
                if not state_dir:
                    cand_st = rpath.parent.parent / "state"
                    if os.path.isdir(str(cand_st)):
                        check_state_dir_safe(str(cand_st))
                        state_dir = str(cand_st)
        if not task_id and pushed_branch:
            b_id = pushed_branch.split("/", 1)[-1] if "/" in pushed_branch else pushed_branch
            if b_id and data_dir and os.path.isdir(os.path.join(data_dir, b_id)):
                task_id = b_id
        if task_id:
            search_states = [auth_state] if auth_state else (([state_dir] if state_dir else []) + ordered_states)
            found_by_tid = []
            seen_t_keys = set()
            for cand_st in search_states:
                if not cand_st:
                    continue
                sk = canon_path(cand_st)
                if sk in seen_t_keys:
                    continue
                seen_t_keys.add(sk)
                m = os.path.join(cand_st, f"{task_id}.meta")
                if os.path.lexists(m):
                    kv = read_meta_kv(m)
                    mw = kv.get("worktree", "")
                    mb = kv.get("branch", "")
                    if mw and os.path.realpath(mw) != wt_real and (not pushed_branch or (mb != pushed_branch and f"fm/{task_id}" != pushed_branch)):
                        raise ValueError(f"task {task_id!r} metadata belongs to worktree {mw!r}, not {wt_real!r}")
                    found_by_tid.append((cand_st, m, kv))
            if len(found_by_tid) > 1:
                raise ValueError(f"conflicting {task_id}.meta files across candidate state directories")
            if len(found_by_tid) == 1:
                cand_st, meta_file, kv = found_by_tid[0]
                meta_vals = dict(kv)
                state_dir = cand_st
                home_dir = str(Path(cand_st).parent)
                if not auth_state:
                    data_dir = data_ovr or str(Path(cand_st).parent / "data")
                explicit_tid = True

    if state_dir and os.path.lexists(state_dir):
        check_state_dir_safe(state_dir)

    if not rec_dir:
        if task_id and data_dir and os.path.isdir(os.path.join(data_dir, task_id)):
            rec_dir = os.path.join(data_dir, task_id)
        elif data_dir and pushed_branch:
            b_id = pushed_branch.split("/", 1)[-1] if "/" in pushed_branch else pushed_branch
            if b_id and os.path.lexists(os.path.join(data_dir, b_id)):
                rec_dir = os.path.join(data_dir, b_id)
                task_id = task_id or b_id
        if not rec_dir:
            rec_dir = str(info["repo_top"] / ".git" / "fm-nonexistent-design-gate-record")

    seal_file = ""
    if task_id and state_dir:
        s_cand = os.path.join(state_dir, f"{task_id}.pre-code-seal.json")
        if os.path.lexists(s_cand):
            seal_file = s_cand
            explicit_tid = True

    require_seal = bool(
        meta_file
        or seal_file
        or env_tid
        or explicit_tid
        or in_confined_wt
        or (state_dir and os.path.isdir(state_dir))
    )
    return {
        "home_dir": home_dir,
        "state_dir": state_dir,
        "data_dir": data_dir,
        "task_id": task_id,
        "meta_file": meta_file,
        "meta_vals": meta_vals,
        "rec_dir": rec_dir,
        "seal_file": seal_file,
        "require_seal": require_seal,
    }

