#!/usr/bin/python3 -IB
"""Verified-FD review-runner handoff and review-record verification bridge."""
VERIFIED_FD_LOADER = (
    "import hashlib, os, sys\n"
    "anchored, fd_s, exp_sha, bin_dir = sys.argv[1:5]\n"
    "rest = sys.argv[5:]\n"
    "fd = int(fd_s)\n"
    "st = os.fstat(fd)\n"
    "code = os.pread(fd, st.st_size, 0)\n"
    "if hashlib.sha256(code).hexdigest() != exp_sha:\n"
    "    raise SystemExit('verified-fd loader: runner sha256 mismatch')\n"
    "sys.path.insert(0, bin_dir)\n"
    "sys.argv = [anchored, *rest]\n"
    "globs = {'__name__': '__main__', '__file__': anchored, '__package__': None}\n"
    "exec(compile(code, anchored, 'exec'), globs)\n"
)

_HEX_OID_ANY_RE = re.compile(r"[0-9a-fA-F]{40}|[0-9a-fA-F]{64}")


def _write_readonly_atomic_file(path, data_bytes, mode=0o444):
    _load_extended_stdlib()
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    tmp.write_bytes(data_bytes)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def home_primary_top(home_dir):
    _load_extended_stdlib()
    if home_dir is None:
        return None
    hp = Path(home_dir)
    if (hp / ".git").exists() and (hp / "bin" / "fm-review-runner.py").is_file():
        info = _resolve_git_dirs_pure(hp)
        if _is_primary_v2_deployed(info["primary_top"]):
            return info["primary_top"]
    return None


def verify_anchored_primary_runner(home_primary, runner_path=None, expected_sha=None):
    _load_extended_stdlib()
    anchored = Path(home_primary) / "bin" / "fm-review-runner.py"
    if runner_path is not None:
        if os.path.islink(runner_path) or Path(os.path.realpath(runner_path)) != Path(os.path.realpath(str(anchored))):
            raise OSError(f"{runner_path} is outside anchored primary runner {anchored}")
    primary_head, expected_bytes, head_sha = _read_verified_primary_blob(home_primary, "bin/fm-review-runner.py")
    if expected_sha is not None and head_sha != expected_sha:
        raise OSError(f"primary HEAD runner digest {head_sha[:12]} != requested {expected_sha[:12]}")
    disk_bytes, st = _read_no_follow_bytes(anchored)
    if st.st_nlink != 1 or st.st_uid not in (os.geteuid(), 0) or (st.st_mode & 0o022) != 0:
        raise OSError(f"{anchored} has unsafe ownership, links, or permissions")
    if hashlib.sha256(disk_bytes).hexdigest() != head_sha:
        raise OSError(f"{anchored} diverges from primary HEAD")
    return anchored, primary_head, expected_bytes, head_sha


def build_scrubbed_home_env(home_dir, state_dir, config_dir=None, data_dir=None, extra=None):
    _load_extended_stdlib()
    base = {
        "FM_HOME": str(home_dir),
        "FM_STATE_OVERRIDE": str(state_dir),
    }
    if config_dir is not None:
        base["FM_CONFIG_OVERRIDE"] = str(config_dir)
    if data_dir is not None:
        base["FM_DATA_OVERRIDE"] = str(data_dir)
    if extra:
        base.update(extra)
    return _scrubbed_exec_env(base)


def verify_runner_caller_and_handoff(caller_file, home_hint=None, state_dir_hint=None):
    _load_extended_stdlib()
    if sys.version_info < MIN_PYTHON_VERSION:
        return f"Python >= {MIN_PYTHON_VERSION[0]}.{MIN_PYTHON_VERSION[1]} required (got {sys.version_info[:3]})"
    prov_err = _require_trusted_supervisor_caller(
        caller_file,
        "fm-review-runner.py",
        allow_handoff=True,
        home_hint=home_hint,
        state_dir_hint=state_dir_hint,
    )
    if prov_err:
        return prov_err
    handoff_raw = os.environ.get("FM_AUTO_REVIEW_HANDOFF", "").strip()
    if not handoff_raw:
        return None
    parts = handoff_raw.rsplit(":", 3)
    if len(parts) != 4:
        return "malformed FM_AUTO_REVIEW_HANDOFF receipt"
    hpath_s, rfd_s, lfd_s, nonce = parts
    try:
        runner_fd = int(rfd_s)
        lock_fd = int(lfd_s)
    except ValueError:
        return "FM_AUTO_REVIEW_HANDOFF contains non-integer descriptor"
    if runner_fd < 3 or lock_fd < 3 or not nonce or len(nonce) < 32:
        return "FM_AUTO_REVIEW_HANDOFF descriptor or nonce invalid"
    fm_home = os.environ.get("FM_HOME", "").strip()
    state_root = Path(os.environ.get("FM_STATE_OVERRIDE") or (Path(fm_home) / "state" if fm_home else ""))
    if not str(state_root) or not state_root.is_absolute():
        return "FM_AUTO_REVIEW_HANDOFF requires absolute supervisor state directory"
    ar_root = Path(os.path.realpath(str(state_root / ".pr-auto-review")))
    hpath = Path(hpath_s)
    if not hpath.is_absolute() or ".." in hpath.parts:
        return "FM_AUTO_REVIEW_HANDOFF path must be clean absolute path"
    hreal = Path(os.path.realpath(str(hpath)))
    if ar_root not in hreal.parents:
        return f"FM_AUTO_REVIEW_HANDOFF receipt {hpath} lies outside {ar_root}"
    try:
        raw, st_h = _read_no_follow_bytes(hpath)
    except OSError as exc:
        return f"cannot read FM_AUTO_REVIEW_HANDOFF receipt: {exc}"
    if st_h.st_nlink != 1 or st_h.st_uid not in (os.geteuid(), 0) or (st_h.st_mode & 0o077) != 0:
        return "FM_AUTO_REVIEW_HANDOFF receipt has unsafe ownership, links, or permissions"
    try:
        rec = json.loads(raw.decode("utf-8"))
    except (UnicodeError, ValueError):
        return "FM_AUTO_REVIEW_HANDOFF receipt is invalid JSON"
    if not isinstance(rec, dict):
        return "FM_AUTO_REVIEW_HANDOFF receipt must be a JSON object"
    if not secrets.compare_digest(str(rec.get("nonce", "")), nonce):
        return "FM_AUTO_REVIEW_HANDOFF nonce mismatch"
    if os.path.realpath(str(rec.get("anchored_runner", ""))) != os.path.realpath(str(caller_file)):
        return "FM_AUTO_REVIEW_HANDOFF anchored_runner mismatch"
    try:
        st_r = os.fstat(runner_fd)
        st_l = os.fstat(lock_fd)
    except OSError as exc:
        return f"FM_AUTO_REVIEW_HANDOFF inherited descriptor invalid: {exc}"
    if not stat.S_ISREG(st_r.st_mode) or st_r.st_nlink != 1 or (st_r.st_mode & 0o077) != 0:
        return "FM_AUTO_REVIEW_HANDOFF runner_fd must be private single-link regular file"
    if (st_r.st_dev, st_r.st_ino) != (rec.get("fd_dev"), rec.get("fd_ino")):
        return "FM_AUTO_REVIEW_HANDOFF runner_fd identity mismatch"
    if (st_l.st_dev, st_l.st_ino) != (rec.get("lock_dev"), rec.get("lock_ino")):
        return "FM_AUTO_REVIEW_HANDOFF lock_fd identity mismatch"
    runner_bytes = os.pread(runner_fd, st_r.st_size, 0)
    actual_sha = hashlib.sha256(runner_bytes).hexdigest()
    if not secrets.compare_digest(actual_sha, str(rec.get("runner_sha256", ""))):
        return "FM_AUTO_REVIEW_HANDOFF runner_fd sha256 mismatch"
    home_primary = rec.get("home_primary_top") or (
        str(Path(fm_home)) if fm_home and (Path(fm_home) / "bin" / "fm-review-runner.py").is_file() else ""
    )
    if home_primary and _is_primary_v2_deployed(home_primary):
        try:
            _, _, head_sha = _read_verified_primary_blob(home_primary, "bin/fm-review-runner.py")
        except (OSError, ObjectIntegrityError) as exc:
            return f"cannot verify primary HEAD runner digest: {exc}"
        if not secrets.compare_digest(actual_sha, head_sha):
            return "FM_AUTO_REVIEW_HANDOFF runner_fd digest diverges from primary HEAD"
    return None


def check_runner_worktree_readiness(home, repo_root, head, base="", task="", repair_lane=False):
    _load_extended_stdlib()
    if not repo_root or not os.path.isdir(str(repo_root)):
        return None
    if not _HEX_OID_ANY_RE.fullmatch(str(head)):
        return None
    try:
        info = _resolve_git_dirs_pure(repo_root)
    except (OSError, ObjectIntegrityError) as exc:
        if "is not a git repository" in str(exc) and not os.path.lexists(str(Path(repo_root) / ".git")):
            return None
        return f"repository integrity check failed before review launch: {exc}"
    obj_t = _isolated_git_run(repo_root, "cat-file", "-t", head, repo_info=info)
    if obj_t.returncode != 0:
        return f"head object {head} unreadable in {repo_root}: {obj_t.stderr.strip() or f'exit {obj_t.returncode}'}"
    if obj_t.stdout.strip() == "tree":
        return None
    if obj_t.stdout.strip() != "commit":
        return f"unsupported head object type {obj_t.stdout.strip()!r} for {head}"
    home_primary = None
    if home is not None and (home.home / "bin" / "fm-guard-readiness.py").is_file() and (home.home / ".git").exists():
        home_primary = home.home
    try:
        engine_py = resolve_trusted_readiness_engine(repo_root, primary_top=home_primary)
    except (OSError, ObjectIntegrityError) as exc:
        return f"cannot resolve trusted readiness engine: {exc}"
    cmd = [
        "/usr/bin/python3", "-I", "-B", str(engine_py), "check-worktree",
        "--repo-dir", str(repo_root),
        "--head", head,
        "--json",
    ]
    if base:
        cmd.extend(["--base", base])
    if task:
        cmd.extend(["--task-id", task])
    if home is not None:
        cmd.extend(["--home", str(home.home), "--state-dir", str(home.state)])
    if repair_lane:
        cmd.append("--repair-lane")
    cfg_ovr = os.environ.get("FM_GUARD_READINESS_CONFIG", "").strip()
    if cfg_ovr:
        cmd.extend(["--config-file", cfg_ovr])
    extra = {}
    if home is not None:
        extra.update({
            "FM_HOME": str(home.home),
            "FM_STATE_OVERRIDE": str(home.state),
            "FM_DATA_OVERRIDE": str(home.data),
            "FM_CONFIG_OVERRIDE": str(home.config),
        })
    if cfg_ovr:
        extra["FM_GUARD_READINESS_CONFIG"] = cfg_ovr
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False, env=_scrubbed_exec_env(extra))
    try:
        parsed = json.loads(proc.stdout)
    except ValueError:
        detail = (proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}")[:240]
        return f"guard readiness check returned unparseable output: {detail}"
    if not isinstance(parsed, dict) or parsed.get("schema") != "fm-guard-readiness-result.v1":
        return "guard readiness check returned invalid schema"
    if proc.returncode != 0 or parsed.get("ok") is not True:
        reasons = parsed.get("reasons") or [f"exit {proc.returncode}"]
        return f"guard readiness gate failed before review launch: {'; '.join(str(r) for r in reasons)}"
    return None


def verify_task_readiness_for_record(home, st_dir, task, meta, base, head, derived_families, pr="", taskless=False):
    _load_extended_stdlib()
    raw_wt = meta.get("worktree")
    if not isinstance(raw_wt, str) or not raw_wt.strip() or "\x00" in raw_wt:
        return None, "unavailable", "task worktree must be non-empty"
    worktree, kind = Path(raw_wt), meta.get("kind") or "ship"
    explicit_dir = meta.get("readiness_dir", "").strip()
    meta_path = Path(st_dir) / f"{task}.meta"
    try:
        local_scopes = [] if taskless else [l for l in meta_path.read_text().splitlines() if l.startswith("guard_design_scope=")]
    except (OSError, UnicodeError):
        return None, "verification", f"guard readiness gate failed: cannot read task metadata {meta_path}"
    if len(local_scopes) > 1:
        return None, "verification", f"guard readiness gate failed: task metadata {meta_path} has duplicate or conflicting guard_design_scope entries"
    scope_meta, require_scope = meta.get("guard_design_scope", "").strip(), kind != "ship"
    if explicit_dir:
        rdir = Path(explicit_dir)
        if not rdir.is_absolute() or ".." in rdir.parts or rdir.is_symlink() or not rdir.is_dir():
            return None, "verification", f"guard readiness gate failed: readiness_dir {explicit_dir!r} must be a clean absolute non-symlink directory without '..' segments"
        try:
            rdir_real = rdir.resolve(strict=True)
        except OSError as exc:
            return None, "verification", f"guard readiness gate failed: readiness_dir {explicit_dir!r} cannot be resolved ({exc})"
        parts, cur = [c for c in rdir.parts[1:] if c and c != "."], Path(rdir.anchor)
        for i, comp in enumerate(parts):
            if i < len(parts) - 1 and cur != Path(rdir.anchor) and cur.is_symlink():
                cur = cur.resolve(strict=True)
            cur = cur / comp
        origin_candidates, seen_candidates = [], set()
        for cand_rdir in (cur, rdir_real):
            if cand_rdir.parent.name == "data":
                om = cand_rdir.parent.parent / "state" / f"{cand_rdir.name}.meta"
                om_key = os.path.normpath(str(om))
                if om_key not in seen_candidates:
                    seen_candidates.add(om_key)
                    origin_candidates.append(om)
        inherited_non_strict, non_strict_disqualified = None, False
        for origin_meta in origin_candidates:
            try:
                om_st = os.lstat(str(origin_meta))
            except FileNotFoundError:
                continue
            except OSError as exc:
                return None, "verification", f"guard readiness gate failed: originating task metadata {origin_meta} is unreadable ({exc})"
            if stat.S_ISLNK(om_st.st_mode) or not stat.S_ISREG(om_st.st_mode):
                return None, "verification", f"guard readiness gate failed: originating task metadata {origin_meta} is not a regular non-symlink file"
            try:
                origin_lines = origin_meta.read_text(encoding="utf-8").splitlines()
            except (OSError, UnicodeError) as exc:
                return None, "verification", f"guard readiness gate failed: originating task metadata {origin_meta} is unreadable ({exc})"
            origin_scopes, origin_prs = [], []
            for raw_line in origin_lines:
                if "=" in raw_line:
                    k, v = raw_line.split("=", 1)
                    if k == "guard_design_scope":
                        origin_scopes.append(v.strip().lower())
                    elif k == "pr":
                        origin_prs.append(v.strip())
            if len(origin_prs) > 1:
                return None, "verification", f"guard readiness gate failed: originating task metadata {origin_meta} has duplicate pr entries"
            if not (pr and len(origin_prs) == 1 and origin_prs[0] == pr):
                non_strict_disqualified, inherited_non_strict = True, None
            if not origin_scopes:
                continue
            if len(set(origin_scopes)) > 1:
                return None, "verification", f"guard readiness gate failed: originating task metadata {origin_meta} has conflicting guard_design_scope entries"
            origin_scope = origin_scopes[0]
            if not origin_scope:
                continue
            if origin_scope not in ("strict", "standard", "exempt-p12"):
                return None, "verification", f"guard readiness gate failed: originating guard_design_scope has unrecognized value {origin_scope!r}"
            if scope_meta:
                if scope_meta.lower() != origin_scope:
                    return None, "verification", f"guard readiness gate failed: conflicting guard_design_scope between originating task ({origin_scope!r}) and landing record ({scope_meta.lower()!r})"
            elif origin_scope == "strict":
                scope_meta, inherited_non_strict = "strict", None
            elif not non_strict_disqualified:
                if inherited_non_strict is not None and inherited_non_strict != origin_scope:
                    return None, "verification", f"guard readiness gate failed: conflicting originating guard_design_scope ({inherited_non_strict!r} vs {origin_scope!r})"
                inherited_non_strict = origin_scope
        if not scope_meta and inherited_non_strict and not non_strict_disqualified:
            scope_meta = inherited_non_strict
    elif kind == "ship":
        rdir = Path(os.environ.get("FM_DATA_OVERRIDE") or Path(home) / "data") / task
    else:
        rdir = Path(os.devnull) / "nonexistent-cross-home-readiness-dir"
    try:
        home_primary = Path(home) if (Path(home) / "bin" / "fm-guard-readiness.py").is_file() and (Path(home) / ".git").exists() else None
        engine_path = resolve_trusted_readiness_engine(worktree, primary_top=home_primary)
    except Exception as exc:
        return None, "verification", f"guard readiness gate failed: cannot resolve trusted readiness engine ({exc})"
    extra_env = {}
    for k in ("FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_GUARD_READINESS_CONFIG"):
        if os.environ.get(k):
            extra_env[k] = os.environ[k]
    gh_resolved = os.environ.get("FM_PR_GH_BIN") or shutil.which("gh")
    if gh_resolved:
        extra_env["FM_PR_GH_BIN"] = gh_resolved
    clean_env = build_scrubbed_home_env(home, st_dir, extra=extra_env)
    cmd = [
        "/usr/bin/python3", "-I", "-B", str(engine_path), "check",
        "--auto", "--json",
        "--record-dir", str(rdir),
        "--repo-dir", str(worktree),
        "--base", base,
        "--head", head,
        "--task-id", task,
        "--state-dir", str(st_dir),
    ]
    if not taskless and meta_path.is_file():
        cmd.extend(["--meta-file", str(meta_path)])
    if Path(st_dir).is_dir():
        cmd.append("--require-seal")
    if scope_meta:
        cmd.extend(["--scope", scope_meta])
    if require_scope:
        cmd.append("--require-scope")
    if derived_families:
        cmd.extend(["--derived-author-families", ",".join(sorted(derived_families))])
    cfg_override = os.environ.get("FM_GUARD_READINESS_CONFIG")
    if cfg_override:
        cmd.extend(["--config-file", cfg_override])
    result = subprocess.run(cmd, capture_output=True, text=True, check=False, env=clean_env)
    try:
        parsed = json.loads(result.stdout)
    except ValueError:
        detail = (result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}")[:200]
        return None, "verification", f"guard readiness gate failed: unparseable output ({detail})"
    if not isinstance(parsed, dict) or parsed.get("schema") != "fm-guard-readiness-result.v1":
        return None, "verification", "guard readiness gate failed: invalid result schema"
    if result.returncode != 0 or parsed.get("ok") is not True:
        reasons = parsed.get("reasons") or [f"exit {result.returncode}"]
        return None, "verification", f"guard readiness gate failed: {'; '.join(str(r) for r in reasons)}"
    return parsed, None, None


def run_auto_guard_readiness_check(home, task, scopes, worktree, base, sha, author_families, record_dir=None, extra_args=()):
    _load_extended_stdlib()
    scope_meta = scopes.get("guard_design_scope", "")
    eval_meta = scopes.get("eval_design_scope", "")
    hook_meta = scopes.get("hook_design_scope", "")
    rdir = Path(record_dir) if record_dir else (home.data / task)
    try:
        hp = home_primary_top(home.home if home is not None else None)
        engine_py = resolve_trusted_readiness_engine(worktree, primary_top=hp)
    except (OSError, ObjectIntegrityError) as exc:
        return None, scope_meta, f"guard readiness gate failed: cannot resolve trusted engine ({exc})"
    cmd = [
        "/usr/bin/python3", "-I", "-B", str(engine_py), "check",
        "--auto", "--json",
        "--record-dir", str(rdir),
        "--repo-dir", str(worktree),
        "--base", base,
        "--head", sha,
        "--task-id", task,
        "--state-dir", str(home.state),
        "--require-seal",
    ]
    meta_p = home.state / f"{task}.meta"
    if meta_p.is_file():
        cmd.extend(["--meta-file", str(meta_p)])
    if scope_meta:
        cmd.extend(["--scope", scope_meta])
    if eval_meta:
        cmd.extend(["--eval-scope", eval_meta])
    if hook_meta:
        cmd.extend(["--hook-scope", hook_meta])
    if author_families:
        cmd.extend(["--derived-author-families", ",".join(sorted(author_families))])
    cfg_override = os.environ.get("FM_GUARD_READINESS_CONFIG")
    if cfg_override:
        cmd.extend(["--config-file", cfg_override])
    if extra_args:
        cmd.extend(list(extra_args))
    extra_env = {}
    gh_resolved = os.environ.get("FM_PR_GH_BIN") or shutil.which("gh")
    if gh_resolved:
        extra_env["FM_PR_GH_BIN"] = gh_resolved
    env = build_scrubbed_home_env(home.home, home.state, home.config, home.data, extra=extra_env)
    result = subprocess.run(cmd, capture_output=True, text=True, check=False, env=env)
    try:
        parsed = json.loads(result.stdout)
    except ValueError:
        detail = (result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}")[:200]
        return None, scope_meta, f"guard readiness gate failed: unparseable output ({detail})"
    if not isinstance(parsed, dict) or parsed.get("schema") != "fm-guard-readiness-result.v1":
        return None, scope_meta, "guard readiness gate failed: invalid result schema"
    if result.returncode != 0 or parsed.get("ok") is not True:
        reasons = parsed.get("reasons") or [f"exit {result.returncode}"]
        return parsed, scope_meta, f"guard readiness gate failed: {'; '.join(str(r) for r in reasons)[:300]}"
    if not isinstance(parsed.get("inputs_sha256"), str) or not parsed["inputs_sha256"]:
        return None, scope_meta, "guard readiness gate failed: missing inputs_sha256 digest"
    return parsed, scope_meta, None


def prepare_stage1_runner_handoff(home, runner):
    _load_extended_stdlib()
    try:
        hp = home_primary_top(home.home if home is not None else None)
    except (OSError, ObjectIntegrityError) as exc:
        return None, runner, "", "", f"cannot verify git-backed home {home.home}: {exc}"
    if hp is None:
        return None, runner, "", "", None
    try:
        anchored_runner, primary_head, expected_bytes, runner_sha256 = verify_anchored_primary_runner(hp, runner_path=runner)
    except (OSError, ObjectIntegrityError) as exc:
        return None, runner, "", "", f"cannot authenticate primary HEAD runner: {exc}"
    snap_runner = home.root / f".trusted-runner.{runner_sha256}.py"
    _write_readonly_atomic_file(snap_runner, expected_bytes, mode=0o400)
    return hp, str(anchored_runner), primary_head, runner_sha256, None


def run_stage2_verified_runner_handoff(home, run_dir, fd, request):
    _load_extended_stdlib()
    runner_fd = -1
    try:
        home_primary_s = request.get("home_primary_top") or ""
        req_sha = request.get("runner_sha256") or ""
        if home_primary_s and req_sha:
            home_primary = Path(home_primary_s)
            anchored_runner, _, _, _ = verify_anchored_primary_runner(home_primary, expected_sha=req_sha)
            snap_runner = home.root / f".trusted-runner.{req_sha}.py"
            runner_fd = os.open(str(snap_runner), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
            st_r = os.fstat(runner_fd)
            if not stat.S_ISREG(st_r.st_mode) or st_r.st_uid not in (os.geteuid(), 0) or (st_r.st_mode & 0o077) != 0 or st_r.st_nlink != 1:
                raise OSError(f"trusted runner snapshot {snap_runner} has unsafe ownership, mode, or links")
            snap_bytes = os.pread(runner_fd, st_r.st_size, 0)
            if hashlib.sha256(snap_bytes).hexdigest() != req_sha:
                raise OSError(f"trusted runner snapshot {snap_runner} digest mismatch")
            st_l = os.fstat(int(fd))
            nonce = secrets.token_hex(32)
            handoff_path = Path(run_dir) / "runner-handoff.json"
            handoff_doc = {
                "nonce": nonce,
                "anchored_runner": str(anchored_runner),
                "home_primary_top": str(home_primary),
                "runner_sha256": req_sha,
                "fd_dev": st_r.st_dev,
                "fd_ino": st_r.st_ino,
                "lock_dev": st_l.st_dev,
                "lock_ino": st_l.st_ino,
            }
            _write_readonly_atomic_file(handoff_path, (json.dumps(handoff_doc, sort_keys=True) + "\n").encode("utf-8"), mode=0o400)
            runner_env = build_scrubbed_home_env(home.home, home.state, home.config, home.data, {
                "FM_AUTO_REVIEW_HANDOFF": f"{handoff_path}:{runner_fd}:{int(fd)}:{nonce}",
            })
            command = [
                "/usr/bin/python3", "-I", "-B", "-c", VERIFIED_FD_LOADER,
                str(anchored_runner), str(runner_fd), req_sha, str(home_primary / "bin"),
                request["dir"], request["pr"], request["head"], "pr.diff",
                request["root"], request["argv_model"],
            ]
            done = subprocess.run(command, cwd=str(home_primary), stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False,
                                  pass_fds=(int(fd), runner_fd), env=runner_env)
        else:
            runner_env = build_scrubbed_home_env(home.home, home.state, home.config, home.data)
            command = [request["runner"], request["dir"], request["pr"], request["head"], "pr.diff",
                       request["root"], request["argv_model"]]
            done = subprocess.run(command, cwd=str(home.home), stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False,
                                  pass_fds=(int(fd),), env=runner_env)
        return done, None
    except (OSError, ObjectIntegrityError, ValueError) as exc:
        return None, f"runner auth failed: {exc}"
    finally:
        if runner_fd >= 0:
            os.close(runner_fd)

