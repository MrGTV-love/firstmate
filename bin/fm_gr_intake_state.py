#!/usr/bin/python3 -IB
"""Design-gate brief intake classifier and Firstmate state/meta worktree resolver."""
def _extract_intake_text(brief_text, contract_text):
    """Extract only Captain's intent, Firstmate spec (before Out of scope), Design gates, and contract Scope."""
    chunks = []
    lines = brief_text.splitlines()
    section = None
    for raw in lines:
        s = raw.strip()
        if s.startswith("# ") or s == "## Definition Of Done (task)":
            if s != "# Task":
                section = None
            continue
        if s == "## Captain's intent":
            section = "intent"
            continue
        if s == "## Firstmate spec":
            section = "spec"
            continue
        if s.startswith("### Out of scope") or s.startswith("Egress needs:"):
            if section in ("intent", "spec"):
                section = None
            continue
        if s.startswith("Design gates:"):
            chunks.append(s)
            continue
        if section in ("intent", "spec") and s not in ("{TASK}", "{FIRSTMATE_SPEC}"):
            chunks.append(raw)
    if contract_text:
        in_scope = False
        for raw in contract_text.splitlines():
            s = raw.strip()
            if s.startswith("### Out of scope"):
                in_scope = False
                continue
            if re.match(r"^(?:-\s*)?Scope\s*:", s, re.IGNORECASE) or re.match(r"^##\s+Scope\b", s, re.IGNORECASE):
                if "### Out of scope" in s and "is outside this task" in s:
                    continue
                in_scope = True
                chunks.append(raw)
                continue
            if s.startswith("## "):
                in_scope = False
                continue
            if in_scope:
                chunks.append(raw)
    return "\n".join(chunks)


def _extract_design_gate_markers(brief_text):
    declared = {}
    for line in brief_text.splitlines():
        if line.startswith("Design gates:"):
            for key in ("guard", "eval", "hook"):
                m = re.search(rf"\b{key}=(strict|standard|exempt-p12)\b", line)
                if m:
                    declared[key] = m.group(1).lower()
    return declared


_TRIGGERS_ROW_MAP = {
    "guard-design-gate": "guard",
    "eval-design-gate": "eval",
    "hook-design-gate": "hook",
}
_FALLBACK_DESIGN_TRIGGERS = {
    "guard": (
        r"\bguard-design\b|--guard-design\b|docs/guards/|\.github/(workflows|v3)/|scripts/ci/|triggers\.json|"
        r"\b(add|change|create|design|establish|fix|harden|modify|refactor|update|tighten|weaken|remove|loosen|enforce|implement|ship|build|write)\b"
        r"[^\n]{0,80}\b(guards?|ratchets?|enforcement[- ]gates?|merge[- ]gates?|pre-?push|allowlists?|deny[- ]?lists?|baseline)\b",
        "i",
    ),
    "eval": (
        r"\beval-design\b|--eval-design\b|check_evidence\.py|eval-plan\.json|eval-custody|"
        r"\b(eval[-_ ]?(suite|plan|scorer|rubric|benchmark|gate)|calibration\s+witness(?:es)?|min_itt_pass_rate)\b|"
        r"\b(benchmarks?|scorers?|rubrics?)\b[^\n]{0,80}\b(add|build|change|create|design|establish|fix|harden|update|modify|refactor|calibrate|promot(?:e|ion)|gate|regression|ship|tune|write|implement)\b|"
        r"\b(add|build|change|create|design|establish|fix|harden|update|modify|refactor|calibrate|write|implement|ship|tune|wire)\b"
        r"[^\n]{0,80}\b(eval(?:uation)?s?\b|benchmarks?|scorers?|rubrics?|evals?/)",
        "i",
    ),
    "hook": (
        r"\bhook-design\b|--hook-design\b|\.pre-commit-(?:config|hooks)\.ya?ml|\.githooks/|"
        r"\.(?:claude|codex|cursor|gemini|grok|agents)/hooks(?:\.json|/)|\.claude/(?:settings(?:\.local)?\.json|mods/[^\s]+/hooks/)|"
        r"\.(?:omp|pi)/extensions/|\.opencode/plugins/|bin/fm-agy-rewake\.sh|"
        r"\b(add|build|change|create|design|establish|fix|harden|implement|modify|refactor|register|ship|update|wire|write)\b"
        r"[^\n]{0,80}\b(hooks?|PreToolUse|PostToolUse|SessionStart|SessionEnd|TurnEnd|UserPromptSubmit|rewake|autoarm|hold-release)\b",
        "i",
    ),
}


def _load_design_gate_triggers():
    """Compile Row 1-3 mandatory trigger regexes from triggers.json (or embedded fallback when triggers.json is absent)."""
    if not os.path.lexists(str(TRIGGERS_JSON)):
        return {
            row: re.compile(pat, re.I if "i" in flags else 0)
            for row, (pat, flags) in _FALLBACK_DESIGN_TRIGGERS.items()
        }, None
    try:
        raw, _ = read_regular_file(TRIGGERS_JSON)
        doc = strict_json_loads(raw.decode("utf-8"))
    except (OSError, UnicodeError, ValueError) as exc:
        return None, f"triggers.json unavailable or invalid: {exc}"
    if not isinstance(doc, dict) or doc.get("schema") != "fm-mandatory-triggers.v1" or not isinstance(doc.get("triggers"), list):
        return None, "triggers.json must declare schema 'fm-mandatory-triggers.v1' with a triggers list"
    compiled = {}
    for entry in doc["triggers"]:
        if not isinstance(entry, dict):
            continue
        row = _TRIGGERS_ROW_MAP.get(entry.get("id"))
        if not row:
            continue
        pat = entry.get("pattern")
        flags_raw = entry.get("flags", "")
        if not isinstance(pat, str) or not pat.strip() or not isinstance(flags_raw, str):
            return None, f"triggers.json entry {entry.get('id')!r} has invalid pattern or flags"
        try:
            compiled[row] = re.compile(pat, re.I if "i" in flags_raw else 0)
        except re.error as exc:
            return None, f"triggers.json entry {entry.get('id')!r} failed to compile: {exc}"
    missing = [tid for tid, row in _TRIGGERS_ROW_MAP.items() if row not in compiled]
    if missing:
        return None, f"triggers.json missing required design-gate trigger(s): {', '.join(missing)}"
    return compiled, None


_INTAKE_SLASH_PATH_RE = re.compile(r"[`\s\"'(]([A-Za-z0-9_.*-]+(?:/[A-Za-z0-9_.*-]+)+)[`\s\"'),;.]?")
_INTAKE_PATH_TRIGGERS = (
    ("guard", re.compile(r"\bguard-design\b|--guard-design\b|docs/guards/|\.github/(workflows|v3)/|scripts/ci/|triggers\.json|\b(guard|ratchet|enforcement[- ]plane|enforcement[- ]gate|merge[- ]gate|pre-?push check|allowlist|deny[- ]?list|pre-code seal)\b", re.I)),
    ("eval", re.compile(r"\beval-design\b|--eval-design\b|check_evidence\.py|eval-plan\.json|eval-custody|review-rubric\.md|cold-verifier-constitution\.md|\b(eval[-_ ]?(suite|plan|scorer|rubric|benchmark|gate)|calibration witness(?:es)?|min_itt_pass_rate|held[-_ ]out (?:corpus|cases|dataset))\b|\b(?:a|an|the|new|custom|model|release|eval(?:uation)?)\s+(?:benchmarks?|scorers?|rubrics?)\b|\b(?:benchmark|scorer|rubric)\s+(?:for|suite|harness|runner|pipeline)\b", re.I)),
    ("hook", re.compile(r"\bhook-design\b|--hook-design\b|\.pre-commit-(?:config|hooks)\.ya?ml|\.githooks/|\.(?:claude|codex|cursor|gemini|grok|agents)/hooks|\.(?:claude/settings|claude/mods/[^/\s]+/hooks)|\.omp/extensions/|\.pi/extensions/|\.opencode/plugins/|bin/fm-agy-rewake\.sh|\b(PreToolUse|PostToolUse|SessionStart|SessionEnd|TurnEnd|UserPromptSubmit|hook handler|harness hook)\b|\b(?:a|an|the|new|custom|pre[- ]?commit|post[- ]?commit|pre[- ]?push|git|harness|claude|codex|omp|pi|opencode|turn[- ]?end|session[- ]?start|session[- ]?end)\s+hooks?\b|\bhooks?\s+(?:to|that|for)\s+(?:intercept|block|deny|enforce|rewake|arm|validate|guard)\b", re.I)),
)


def classify_intake(brief_path, contract_path=None, repo_dir=None, owned_paths=()):
    """Classify a pending ship brief/contract/owned_paths into Rows 1-3 before worktree allocation."""
    trigger_rxs, trig_err = _load_design_gate_triggers()
    if trig_err:
        return {"ok": False, "error": trig_err}
    try:
        brief_bytes, _ = read_regular_file(brief_path)
        brief_text = brief_bytes.decode("utf-8")
    except (OSError, UnicodeError) as exc:
        return {"ok": False, "error": f"brief unreadable: {exc}"}
    contract_text = ""
    if contract_path and os.path.lexists(str(contract_path)):
        try:
            cbytes, _ = read_regular_file(contract_path)
            contract_text = cbytes.decode("utf-8")
        except (OSError, UnicodeError) as exc:
            return {"ok": False, "error": f"contract unreadable: {exc}"}
    elif not contract_path:
        m_con = re.search(r"^contract=(.+)$", brief_text, re.MULTILINE)
        if m_con:
            c_cand = Path(m_con.group(1).strip())
            if os.path.lexists(str(c_cand)):
                try:
                    cbytes, _ = read_regular_file(c_cand)
                    contract_text = cbytes.decode("utf-8")
                except (OSError, UnicodeError) as exc:
                    return {"ok": False, "error": f"contract {c_cand} unreadable: {exc}"}
    declared = _extract_design_gate_markers(brief_text)
    intake_text = _extract_intake_text(brief_text, contract_text)
    owned_norm = [normalize_repo_path(op) for op in owned_paths]
    text_norm = [normalize_repo_path(m.group(1)) for m in _INTAKE_SLASH_PATH_RE.finditer(intake_text)]
    # Only query git HEAD^{tree} and dynamic inventory when owned_paths has a non-excluded path
    # or intake_text names a slash path not already decided by static prefix/pattern rules.
    need_dynamic = any(not _is_excluded_repo_path(np) for np in owned_norm) or any(
        not _is_excluded_repo_path(np) and not _classify_single_path(np, _EMPTY_SET, _EMPTY_SET, True)
        for np in text_norm
    )
    row1_dyn, row2_dyn, row3_dyn = _EMPTY_SET, _EMPTY_SET, _EMPTY_SET
    if need_dynamic and repo_dir and git_run(repo_dir, "cat-file", "-e", "HEAD^{tree}").returncode == 0:
        r1, r2, r3, derr = _dynamic_inventory_at_ref(repo_dir, "HEAD")
        if derr:
            return {"ok": False, "error": derr}
        row1_dyn, row2_dyn, row3_dyn = r1, r2, r3
    matched = {"guard": [], "eval": [], "hook": []}
    for np in owned_norm:
        for r in _classify_single_path(np, row1_dyn, row3_dyn, True, row2_dyn=row2_dyn):
            matched[r].append(np)
    for np in text_norm:
        for r in _classify_single_path(np, row1_dyn, row3_dyn, True, row2_dyn=row2_dyn):
            if np not in matched[r]:
                matched[r].append(np)
    for row in ("guard", "eval", "hook"):
        hit = trigger_rxs[row].search(intake_text)
        if hit and hit.group(0) not in matched[row]:
            matched[row].append(hit.group(0))
    for row, rx in _INTAKE_PATH_TRIGGERS:
        hit = rx.search(intake_text)
        if hit and hit.group(0) not in matched[row]:
            matched[row].append(hit.group(0))
    rows = sorted(r for r, mlist in matched.items() if mlist)
    return {"ok": True, "rows": rows, "declared_scopes": declared, "matched_tokens": matched}


def reconcile_intake_scopes(doc, task_id="", guard_scope="", eval_scope="", hook_scope=""):
    """Reconcile detected Rows 1-3 intake surfaces against declared brief and CLI scopes."""
    if not doc.get("ok"):
        return False, "", doc.get("error") or "classify-intake failed", "classify"
    declared = doc.get("declared_scopes") or {}
    detected = set(doc.get("rows") or [])
    matched = doc.get("matched_tokens") or {}
    out = {}
    problems = []
    specs = (
        ("guard", guard_scope, declared.get("guard", ""), "--guard-design", "--guard-design-scope", "Row 1 guard-design"),
        ("eval", eval_scope, declared.get("eval", ""), "--eval-design", "--eval-design-scope", "Row 2 eval-design"),
        ("hook", hook_scope, declared.get("hook", ""), "--hook-design", "--hook-design-scope", "Row 3 hook-design"),
    )
    for row, cli_val, br_val, bflag, sflag, label in specs:
        if cli_val and br_val and cli_val != br_val:
            problems.append(f"{label} scope mismatch for {task_id}: brief declares {br_val!r} while spawn passed {cli_val!r}")
        eff = cli_val or br_val
        if row in detected:
            exempt = row == "guard" and eff == "exempt-p12"
            if not eff or (eff == "standard" and not exempt):
                toks = ", ".join(matched.get(row) or [])
                problems.append(
                    f"{label} surface detected ({toks}) without strict declaration (got {eff or 'unset'!r}); "
                    f"re-scaffold mutating ship work with bin/fm-brief.sh ... {bflag} strict and spawn with {sflag} strict "
                    f"(or use a read-only --scout brief with guard-design + hook-audit skills delivering data/{task_id}/report.md; "
                    f"or --guard-design-scope exempt-p12 for approved P12)"
                )
        out[row] = eff
    if problems:
        return False, "", "; ".join(problems), "reconcile"
    return True, f"{out['guard']}|{out['eval']}|{out['hook']}", "", ""


def _canon_path(p):
    return os.path.realpath(os.path.abspath(str(p)))


def _derive_repo_state_groups(repo_dir_str, repo_real):
    """Return (enclosed_states, repo_states, has_pool_seg, error)."""
    enclosed, enc_keys = [], set()
    repo_states, rep_keys = [], set()
    has_pool_seg = False
    if repo_real:
        for par in Path(repo_real).parents:
            if par.name in (".pool", ".treehouse"):
                has_pool_seg = True
                cand = par.parent / "state"
                if os.path.islink(str(cand)):
                    return [], [], has_pool_seg, f"enclosing worker state directory {cand} must not be a symlink"
                if os.path.isdir(str(cand)):
                    k = _canon_path(cand)
                    if k not in enc_keys:
                        enc_keys.add(k)
                        enclosed.append(cand)
            elif par.name == ".repair-worktrees":
                cand = par.parent / "state"
                if os.path.islink(str(cand)):
                    return [], [], has_pool_seg, f"derived state directory {cand} must not be a symlink"
                if os.path.isdir(str(cand)):
                    k = _canon_path(cand)
                    if k not in enc_keys and k not in rep_keys:
                        rep_keys.add(k)
                        repo_states.append(cand)
        if repo_dir_str:
            try:
                r_info_disc = _resolve_git_dirs_pure(repo_dir_str)
                c_parent = r_info_disc["common_dir"].parent
            except (OSError, ObjectIntegrityError):
                c_parent = None
            if c_parent is not None:
                for cand in (c_parent / "state", c_parent.parent.parent / "state" if c_parent.parent.name == "projects" else None):
                    if cand is None:
                        continue
                    if os.path.islink(str(cand)):
                        return [], [], has_pool_seg, f"derived state directory {cand} must not be a symlink"
                    if os.path.isdir(str(cand)):
                        k = _canon_path(cand)
                        if k not in enc_keys and k not in rep_keys:
                            rep_keys.add(k)
                            repo_states.append(cand)
    return enclosed, repo_states, has_pool_seg, None


def _derive_repo_state_candidates(repo_dir_str, repo_real):
    enc, rep, _, _ = _derive_repo_state_groups(repo_dir_str, repo_real)
    return enc + rep


def _co_resident_downgrade_error(repo_real, probe_match, matches):
    """Return an error string if selecting probe_match beside co-resident matches relaxes kind or Row 1-3 scope."""
    _, ptid, _, pvals = probe_match
    pkind = (pvals.get("kind") or "").strip().lower()
    pguard = (pvals.get("guard_design_scope") or "").strip().lower()
    peval = (pvals.get("eval_design_scope") or "").strip().lower()
    phook = (pvals.get("hook_design_scope") or "").strip().lower()
    for _, otid, _, ovals in matches:
        if otid == ptid:
            continue
        okind = (ovals.get("kind") or "").strip().lower()
        oguard = (ovals.get("guard_design_scope") or "").strip().lower()
        oeval = (ovals.get("eval_design_scope") or "").strip().lower()
        ohook = (ovals.get("hook_design_scope") or "").strip().lower()
        if pkind == "scout" and okind != "scout":
            return f"multiple state/*.meta entries claim worktree {repo_real}"
        if (
            (oguard == "strict" and pguard != "strict")
            or (oeval == "strict" and peval != "strict")
            or (ohook == "strict" and phook != "strict")
        ):
            return f"multiple state/*.meta entries claim worktree {repo_real}"
        if pguard == "exempt-p12" and okind != "scout" and oguard != "exempt-p12":
            return f"multiple state/*.meta entries claim worktree {repo_real}"
    return None


def _is_unrelaxed_ship_meta(vals):
    kind = (vals.get("kind") or "").strip().lower()
    guard = (vals.get("guard_design_scope") or "").strip().lower()
    ev = (vals.get("eval_design_scope") or "").strip().lower()
    hk = (vals.get("hook_design_scope") or "").strip().lower()
    return kind in ("", "ship") and guard not in ("standard", "exempt-p12") and ev != "standard" and hk != "standard"


def _scan_state_dir_for_worktree(st_dir, repo_real, allow_same_home_tid=""):
    """Return ([(st_dir, tid, meta_path, vals)], error)."""
    if not st_dir or os.path.islink(str(st_dir)) or not os.path.isdir(str(st_dir)) or not repo_real:
        return [], None
    matches = []
    first_unreadable_other = None
    for fn in sorted(os.listdir(str(st_dir))):
        if not fn.endswith(".meta"):
            continue
        tid = fn[:-5]
        cand_m = Path(st_dir) / fn
        is_probe = bool(allow_same_home_tid and tid == allow_same_home_tid)
        if os.path.islink(str(cand_m)):
            if is_probe:
                return [], f"task metadata {cand_m} must not be a symlink"
            try:
                raw_txt = cand_m.read_text(encoding="utf-8", errors="replace")
            except OSError:
                raw_txt = ""
            if any(ln.startswith("worktree=") and _canon_path(ln.split("=", 1)[1].strip()) == repo_real for ln in raw_txt.splitlines()):
                return [], f"task metadata {cand_m} must not be a symlink"
            continue
        vals, verr = _read_meta_scopes_strict(cand_m)
        if verr or not vals:
            if verr:
                if is_probe:
                    return [], verr
                try:
                    raw, _ = read_regular_file(cand_m)
                    for ln in raw.decode("utf-8", errors="replace").splitlines():
                        if ln.startswith("worktree=") and os.path.realpath(ln.split("=", 1)[1].strip()) == repo_real:
                            return [], verr
                except OSError:
                    if first_unreadable_other is None:
                        first_unreadable_other = verr
            continue
        mw = vals.get("worktree", "")
        if mw and os.path.realpath(mw) == repo_real:
            matches.append((Path(st_dir), tid, cand_m, vals))
    if not allow_same_home_tid:
        if first_unreadable_other is not None:
            return [], first_unreadable_other
        if len(matches) > 1:
            return [], f"multiple state/*.meta entries claim worktree {repo_real}"
        return matches, None
    probe_match = next((m for m in matches if m[1] == allow_same_home_tid), None)
    if probe_match is None:
        if first_unreadable_other is not None:
            return [], first_unreadable_other
        if len(matches) > 1:
            return [], f"multiple state/*.meta entries claim worktree {repo_real}"
        return matches, None
    if first_unreadable_other is not None and not _is_unrelaxed_ship_meta(probe_match[3]):
        return [], first_unreadable_other
    if len(matches) > 1:
        dw_err = _co_resident_downgrade_error(repo_real, probe_match, matches)
        if dw_err:
            return [], dw_err
    return [probe_match], None


def _resolve_state_context(args):
    """Resolve (state_dir, config_dir, task_id, seal_path, meta_path, receipt_path, require_seal, error)."""
    rdir_raw = str(getattr(args, "record_dir", "") or "").strip()
    rdir = Path(rdir_raw)
    arg_tid = (getattr(args, "task_id", "") or "").strip()
    env_tid = (os.environ.get("FM_TASK_ID") or "").strip()
    explicit_state = (getattr(args, "state_dir", "") or "").strip()
    explicit_meta = (getattr(args, "meta_file", "") or "").strip()
    explicit_seal = (getattr(args, "seal_file", "") or "").strip()
    explicit_receipt = (getattr(args, "trusted_eval_receipt", "") or "").strip()
    req_seal_flag = bool(getattr(args, "require_seal", False))
    require_scope = bool(getattr(args, "require_scope", False))
    repo_dir_str = (getattr(args, "repo_dir", "") or "").strip()
    repo_real = os.path.realpath(repo_dir_str) if repo_dir_str and os.path.exists(repo_dir_str) else ""
    in_confined_wt = bool(os.environ.get("FM_WRITE_CONFINEMENT", "").strip()) or (
        bool(repo_real) and any(seg in (".pool", ".treehouse") for seg in Path(repo_real).parts)
    )

    state_ovr = (os.environ.get("FM_STATE_OVERRIDE") or "").strip()
    fm_home = (os.environ.get("FM_HOME") or "").strip()
    data_ovr = (os.environ.get("FM_DATA_OVERRIDE") or "").strip()
    cfg_ovr = (os.environ.get("FM_CONFIG_OVERRIDE") or "").strip()
    fm_home_st = str(Path(fm_home) / "state") if fm_home else ""
    env_st = state_ovr or fm_home_st
    derived_from_record = rdir.parent.name[:-len(".readiness-verified")] if rdir.parent.name.endswith(".readiness-verified") else (
        rdir.name if rdir.parent.name == "data" else ""
    )
    probe_tid = arg_tid or env_tid or derived_from_record
    rec_sib_st = rdir.parent.parent if rdir.parent.name.endswith(".readiness-verified") else (
        rdir.parent.parent / "state" if rdir.parent.name == "data" else None
    )

    context_error = None
    state_dir = None
    auth_tid = ""
    auth_meta = None
    auth_state = None
    auth_home = None

    if not require_scope:
        enc_states, rep_states, has_pool_seg, drv_err = _derive_repo_state_groups(repo_dir_str, repo_real)
        if drv_err:
            context_error = drv_err
        existing_state_keys = set()
        for c in (
            explicit_state,
            state_ovr,
            fm_home_st,
            str(rec_sib_st) if rec_sib_st is not None else "",
            *(str(s) for s in rep_states),
        ):
            if not c:
                continue
            c_abs = os.path.abspath(str(c))
            if os.path.islink(c_abs):
                existing_state_keys.add(f"symlink:{c_abs}")
            elif os.path.isdir(c_abs):
                existing_state_keys.add(_canon_path(c_abs))
        same_home_tid = probe_tid if (not has_pool_seg and not enc_states and probe_tid and len(existing_state_keys) <= 1) else ""
        enc_matches, rep_matches = [], []
        if not context_error:
            for st in enc_states:
                ms, merr = _scan_state_dir_for_worktree(st, repo_real, allow_same_home_tid="")
                if merr:
                    context_error = merr
                    break
                enc_matches.extend(ms)
        if not context_error:
            for st in rep_states:
                ms, merr = _scan_state_dir_for_worktree(st, repo_real, allow_same_home_tid=same_home_tid)
                if merr:
                    context_error = merr
                    break
                rep_matches.extend(ms)
        if not context_error and len({(_canon_path(m[0]), m[1]) for m in (enc_matches + rep_matches)}) > 1:
            context_error = f"conflicting state/*.meta entries claim worktree {repo_real}"

        if not context_error:
            if enc_states:
                auth_state = enc_matches[0][0] if enc_matches else enc_states[0]
                auth_home = auth_state.parent
                if enc_matches:
                    auth_tid, auth_meta = enc_matches[0][1], enc_matches[0][2]
                elif rep_matches:
                    context_error = f"repository state metadata conflicts with enclosing worker state {auth_state}"
            elif has_pool_seg:
                context_error = f"enclosing worker worktree {repo_real} lacks authoritative supervisor state directory"
            elif rep_matches:
                auth_state = rep_matches[0][0]
                auth_home = auth_state.parent
                auth_tid, auth_meta = rep_matches[0][1], rep_matches[0][2]

        if not context_error and auth_state is not None:
            auth_st_real = _canon_path(auth_state)
            auth_home_real = _canon_path(auth_home)
            auth_data_real = _canon_path(auth_home / "data")
            auth_cfg_real = _canon_path(auth_home / "config")
            if explicit_state and _canon_path(explicit_state) != auth_st_real:
                context_error = f"--state-dir {explicit_state!r} mismatches authoritative supervisor state {auth_state}"
            elif state_ovr and _canon_path(state_ovr) != auth_st_real:
                context_error = f"FM_STATE_OVERRIDE {state_ovr!r} mismatches authoritative supervisor state {auth_state}"
            elif fm_home and _canon_path(fm_home) != auth_home_real:
                context_error = f"FM_HOME {fm_home!r} mismatches authoritative supervisor home {auth_home}"
            elif data_ovr and _canon_path(data_ovr) != auth_data_real:
                context_error = f"FM_DATA_OVERRIDE {data_ovr!r} mismatches authoritative supervisor data {auth_home / 'data'}"
            elif cfg_ovr and _canon_path(cfg_ovr) != auth_cfg_real:
                context_error = f"FM_CONFIG_OVERRIDE {cfg_ovr!r} mismatches authoritative supervisor config {auth_home / 'config'}"
            elif env_tid and arg_tid and env_tid != arg_tid:
                context_error = f"FM_TASK_ID {env_tid!r} mismatches --task-id {arg_tid!r}"
            elif auth_tid and arg_tid and arg_tid != auth_tid:
                context_error = f"--task-id {arg_tid!r} mismatches authoritative worktree task {auth_tid!r}"
            elif auth_tid and env_tid and env_tid != auth_tid:
                context_error = f"FM_TASK_ID {env_tid!r} mismatches authoritative worktree task {auth_tid!r}"
            elif explicit_meta:
                em_real = _canon_path(explicit_meta)
                if str(Path(em_real).parent) != auth_st_real or (auth_meta is not None and em_real != _canon_path(auth_meta)):
                    context_error = f"--meta-file {explicit_meta!r} is outside authoritative supervisor state {auth_state}"
            elif explicit_seal:
                es_real = _canon_path(explicit_seal)
                eff_t = auth_tid or arg_tid or env_tid
                if str(Path(es_real).parent) != auth_st_real or (eff_t and Path(es_real).name != f"{eff_t}.pre-code-seal.json"):
                    context_error = f"--seal-file {explicit_seal!r} is outside authoritative supervisor state {auth_state}"
            elif explicit_receipt:
                er_real = _canon_path(explicit_receipt)
                eff_t = auth_tid or arg_tid or env_tid
                if str(Path(er_real).parent) != auth_st_real or (eff_t and Path(er_real).name != f"{eff_t}.eval-runner-receipt.json"):
                    context_error = f"--trusted-eval-receipt {explicit_receipt!r} is outside authoritative supervisor state {auth_state}"
            if not context_error and rdir_raw:
                eff_t = auth_tid or arg_tid or env_tid
                rdir_real = _canon_path(rdir)
                rdir_p = Path(rdir_real)
                sentinel_real = _canon_path(Path(repo_real) / ".git" / "fm-nonexistent-design-gate-record") if repo_real else ""
                is_data_child = (rdir_p.parent == Path(auth_data_real)) and (not eff_t or rdir_p.name == eff_t)
                is_rv_pack = (
                    rdir_p.parent == (Path(auth_st_real) / f"{eff_t}.readiness-verified")
                    if eff_t else (rdir_p.parent.parent == Path(auth_st_real) and rdir_p.parent.name.endswith(".readiness-verified"))
                )
                is_sentinel = bool(sentinel_real) and rdir_real == sentinel_real and not os.path.lexists(str(rdir))
                if not (is_data_child or is_rv_pack or is_sentinel):
                    context_error = f"--record-dir {args.record_dir!r} is outside authoritative supervisor home {auth_home}"
                elif rec_sib_st is not None and _canon_path(rec_sib_st) != auth_st_real:
                    context_error = f"--record-dir sibling state {rec_sib_st} mismatches authoritative supervisor state {auth_state}"
            state_dir = auth_state
        elif not context_error:
            if explicit_state and state_ovr and _canon_path(explicit_state) != _canon_path(state_ovr):
                context_error = f"--state-dir {explicit_state!r} mismatches FM_STATE_OVERRIDE {state_ovr!r}"
            elif rep_states:
                rep_key_set = {_canon_path(s) for s in rep_states}
                for label, sval in (("--state-dir", explicit_state), ("FM_STATE_OVERRIDE", state_ovr), ("FM_HOME state", fm_home_st), ("--record-dir sibling state", str(rec_sib_st) if rec_sib_st else "")):
                    if sval and os.path.isdir(sval) and _canon_path(sval) not in rep_key_set:
                        context_error = f"{label} {sval!r} conflicts with repository state {rep_states[0]}"
                        break
            if not context_error and repo_real and not explicit_meta:
                cand_dirs, seen_keys = [], set()
                for cand in (explicit_state, state_ovr, fm_home_st, str(rec_sib_st) if rec_sib_st is not None else "", *(str(s) for s in rep_states)):
                    if not cand:
                        continue
                    if os.path.islink(os.path.abspath(cand)):
                        context_error = f"state directory {cand!r} must not be a symlink"
                        break
                    k = _canon_path(cand)
                    if k not in seen_keys:
                        seen_keys.add(k)
                        cand_dirs.append(Path(cand))
                if not context_error:
                    wt_matches = []
                    for st_cand in cand_dirs:
                        ms, merr = _scan_state_dir_for_worktree(st_cand, repo_real, allow_same_home_tid=same_home_tid)
                        if merr:
                            context_error = merr
                            break
                        wt_matches.extend(ms)
                    if not context_error:
                        if len(wt_matches) > 1:
                            context_error = f"multiple state/*.meta entries claim worktree {repo_real}"
                        elif len(wt_matches) == 1:
                            matched_st, auth_tid, auth_meta = wt_matches[0][0], wt_matches[0][1], wt_matches[0][2]
                            m_key = _canon_path(matched_st)
                            if explicit_state and _canon_path(explicit_state) != m_key:
                                context_error = f"--state-dir {explicit_state!r} mismatches authoritative worktree state {matched_st}"
                            elif state_ovr and _canon_path(state_ovr) != m_key:
                                context_error = f"FM_STATE_OVERRIDE {state_ovr!r} mismatches authoritative worktree state {matched_st}"
                            elif rec_sib_st is not None and os.path.isdir(str(rec_sib_st)) and _canon_path(rec_sib_st) != m_key:
                                context_error = f"--record-dir sibling state {rec_sib_st} mismatches authoritative worktree state {matched_st}"
                            elif arg_tid and arg_tid != auth_tid:
                                context_error = f"--task-id {arg_tid!r} mismatches authoritative worktree task {auth_tid!r}"
                            elif env_tid and env_tid != auth_tid:
                                context_error = f"FM_TASK_ID {env_tid!r} mismatches authoritative worktree task {auth_tid!r}"
                            state_dir = matched_st

    if state_dir is None:
        state_dir = Path(explicit_state) if explicit_state else None
        if state_dir is None:
            if rdir.parent.name.endswith(".readiness-verified"):
                state_dir = rdir.parent.parent
            elif rdir.parent.name == "data":
                sib_st = rdir.parent.parent / "state"
                if env_st and any(
                    os.path.lexists(str(Path(env_st) / f"{probe_tid}{suf}"))
                    for suf in (".meta", ".pre-code-seal.json", ".eval-runner-receipt.json", ".readiness-verified")
                ):
                    state_dir = Path(env_st)
                elif os.path.isdir(str(sib_st)):
                    state_dir = sib_st
                elif env_st and (req_seal_flag or arg_tid or env_tid or os.path.isdir(env_st)):
                    state_dir = Path(env_st)
            elif env_st and (os.path.isdir(env_st) or req_seal_flag or arg_tid or env_tid):
                state_dir = Path(env_st)
            else:
                repo_cands = _derive_repo_state_candidates(repo_dir_str, repo_real)
                if repo_cands:
                    state_dir = repo_cands[0]

    if not context_error and env_tid and arg_tid and env_tid != arg_tid and not explicit_meta and not require_scope:
        context_error = f"FM_TASK_ID {env_tid!r} mismatches --task-id {arg_tid!r}"

    task_id = auth_tid or arg_tid or env_tid or derived_from_record
    meta_path = Path(explicit_meta) if explicit_meta else (
        auth_meta if auth_meta is not None else (state_dir / f"{task_id}.meta" if state_dir and task_id else None)
    )
    if (
        not context_error
        and not explicit_meta
        and not require_scope
        and auth_meta is None
        and (arg_tid or env_tid)
        and meta_path is not None
        and os.path.lexists(str(meta_path))
        and repo_real
    ):
        vals, verr = _read_meta_scopes_strict(meta_path)
        if verr:
            context_error = verr
        elif vals and vals.get("worktree") and os.path.realpath(vals["worktree"]) != repo_real:
            context_error = f"task {task_id!r} metadata belongs to worktree {vals['worktree']!r}, not {repo_real!r}"

    seal_path = Path(explicit_seal) if explicit_seal else (state_dir / f"{task_id}.pre-code-seal.json" if state_dir and task_id else None)
    receipt_path = Path(explicit_receipt) if explicit_receipt else (state_dir / f"{task_id}.eval-runner-receipt.json" if state_dir and task_id else None)
    config_dir = Path(cfg_ovr) if cfg_ovr else (
        state_dir.parent / "config" if state_dir is not None else (
            Path(fm_home) / "config" if fm_home else None
        )
    )
    seal_needed = bool(
        req_seal_flag
        or explicit_seal
        or explicit_meta
        or bool(arg_tid)
        or bool(env_tid)
        or in_confined_wt
        or (state_dir is not None and os.path.isdir(str(state_dir)))
        or (meta_path is not None and os.path.lexists(str(meta_path)))
        or (seal_path is not None and os.path.lexists(str(seal_path)))
    )
    return {
        "task_id": task_id,
        "state_dir": state_dir,
        "config_dir": config_dir,
        "meta_path": meta_path,
        "seal_path": seal_path,
        "receipt_path": receipt_path,
        "require_seal": seal_needed,
        "error": context_error,
    }


def _read_meta_scopes_strict(meta_path):
    """Read guard/eval/hook scope and pre_code_seal/pr keys from regular non-symlink state/<id>.meta."""
    if meta_path is None or not os.path.lexists(str(meta_path)):
        return {}, None
    try:
        raw, _ = read_regular_file(meta_path)
        lines = raw.decode("utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        return None, f"task metadata {meta_path} unavailable: {exc}"
    vals = {}
    for key in ("guard_design_scope", "eval_design_scope", "hook_design_scope", "pre_code_seal", "pr", "kind", "mode", "worktree"):
        matches = [ln.split("=", 1)[1].strip() for ln in lines if ln.startswith(f"{key}=")]
        if key in ("guard_design_scope", "eval_design_scope", "hook_design_scope", "pre_code_seal", "pr"):
            if len(matches) > 1:
                return None, f"task metadata {meta_path} has duplicate or conflicting {key} entries"
        if matches:
            vals[key] = matches[-1]
    return vals, None


def resolve_active_rows(args, record_dir, repo_dir, merge_base, head, snap_fn, meta_vals=None, precomputed_diff=None):
    """Reconcile Row 1-3 scope declarations, P12 exemptions, scope conflicts, and diff-triggered rows."""
    scope_token, scope_err = parse_scope_token(getattr(args, "scope", "") or (meta_vals or {}).get("guard_design_scope", ""))
    if scope_err:
        return False, True, set(), {}, [scope_err]
    eval_raw = getattr(args, "eval_scope", "") or (meta_vals or {}).get("eval_design_scope", "")
    eval_token, eval_err = parse_row_scope_token(eval_raw, "eval_design_scope", VALID_EVAL_HOOK_SCOPES)
    if eval_err:
        return False, True, set(), {}, [eval_err]
    hook_raw = getattr(args, "hook_scope", "") or (meta_vals or {}).get("hook_design_scope", "")
    hook_token, hook_err = parse_row_scope_token(hook_raw, "hook_design_scope", VALID_EVAL_HOOK_SCOPES)
    if hook_err:
        return False, True, set(), {}, [hook_err]

    diff_info = precomputed_diff if precomputed_diff is not None else classify_diff_paths(repo_dir, merge_base, head)
    if not diff_info.get("ok"):
        return False, True, set(), {}, [diff_info.get("error") or "diff classification failed"]
    diff_rows = set(diff_info["rows"])
    strict_reg_diff = bool(diff_info.get("strict_registry_diff"))

    if scope_token == "standard" and ("guard" in diff_rows or strict_reg_diff):
        return False, True, set(), {}, [
            "conflicting scope: guard_design_scope declares standard while diff adds, modifies, or deletes a Row 1 strict guard, workflow, or gate"
        ]
    if eval_token == "standard" and "eval" in diff_rows:
        return False, True, set(), {}, [
            "conflicting scope: eval_design_scope declares standard while diff touches Row 2 eval/benchmark/scorer surface"
        ]
    if hook_token == "standard" and "hook" in diff_rows:
        return False, True, set(), {}, [
            "conflicting scope: hook_design_scope declares standard while diff touches Row 3 harness hook surface"
        ]

    eval_plan_exists = os.path.lexists(str(Path(record_dir) / "eval-plan.json"))
    active = set()
    if (scope_token != "exempt-p12" or strict_reg_diff) and (scope_token == "strict" or "guard" in diff_rows or strict_reg_diff):
        active.add("guard")
    if eval_token == "strict" or "eval" in diff_rows or eval_plan_exists:
        active.add("eval")
    if hook_token == "strict" or "hook" in diff_rows:
        active.add("hook")

    if args.auto and scope_token == "exempt-p12" and not active and not strict_reg_diff:
        return True, False, set(), {"guard": scope_token, "eval": eval_token, "hook": hook_token, "diff": diff_info}, []

    readiness_snap = snap_fn("readiness")
    has_readiness = readiness_snap[0]
    require_scope = bool(getattr(args, "require_scope", False))
    if require_scope and not has_readiness and scope_token not in VALID_SCOPES and eval_token != "strict" and hook_token != "strict":
        return False, True, set(), {}, [
            "cross-home landing requires originating readiness_dir with readiness.json or explicit guard_design_scope=standard|exempt-p12"
        ]

    if has_readiness and not active:
        active.add("guard")

    if args.auto and not active:
        return True, False, set(), {"guard": scope_token, "eval": eval_token, "hook": hook_token, "diff": diff_info}, []
    if not args.auto and not active:
        active.add("guard")
    return True, True, active, {"guard": scope_token, "eval": eval_token, "hook": hook_token, "diff": diff_info}, []

