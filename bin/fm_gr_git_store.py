#!/usr/bin/python3 -IB
"""Pure-Python Git directory resolution, isolated Git runner, and VerifiedObjectStore."""
def _parse_git_config_structural(config_path):
    raw, _ = _read_no_follow_bytes(config_path)
    text = raw.decode("utf-8", errors="replace")
    hash_algo = "sha1"
    remotes = {}
    hooks_path = None
    core_flags = {"filemode": "true", "ignorecase": "false", "precomposeunicode": "true"}
    section = ""
    subsection = ""
    allowed_extensions = {"objectformat", "worktreeconfig", "relativeworktrees"}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or line.startswith(";"):
            continue
        if line.startswith("[") and "]" in line:
            header = line[1:line.index("]")].strip()
            m = re.match(r'^([A-Za-z0-9.-]+)(?:\s+"([^"]*)")?$', header)
            if m:
                section = m.group(1).lower()
                subsection = m.group(2) or ""
            else:
                section, subsection = header.lower(), ""
            continue
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        key = k.strip().lower()
        val = v.strip()
        if val.startswith('"') and val.endswith('"') and len(val) >= 2:
            val = val[1:-1]
        if section == "extensions":
            if key == "objectformat":
                fmt = val.lower()
                if fmt not in ("sha1", "sha256"):
                    raise ObjectIntegrityError(f"unsupported git objectformat {val!r}")
                hash_algo = fmt
            elif key not in allowed_extensions:
                raise ObjectIntegrityError(f"unsupported or unsafe git extension extensions.{key}")
        elif section == "core":
            if key in core_flags and val.lower() in ("true", "false"):
                core_flags[key] = val.lower()
            elif key == "hookspath":
                hooks_path = val
        elif section == "remote" and subsection and key == "url":
            remotes[subsection] = val
    return hash_algo, remotes, hooks_path, core_flags


def _resolve_git_dirs_pure(repo_dir):
    start = Path(os.path.realpath(str(repo_dir)))
    if not start.is_dir():
        raise ObjectIntegrityError(f"repo_dir {repo_dir} is not a directory")
    cur = start
    repo_top = None
    dot_git = None
    while True:
        cand = cur / ".git"
        if os.path.lexists(str(cand)):
            repo_top = cur
            dot_git = cand
            break
        if cur.parent == cur:
            break
        cur = cur.parent
    if dot_git is None:
        if (start / "HEAD").is_file() and (start / "objects").is_dir() and (start / "config").is_file():
            gitdir = start
            common_dir = start
            primary_top = start
            is_linked = False
            repo_top = start
        else:
            raise ObjectIntegrityError(f"{repo_dir} is not a git repository")
    else:
        st = os.lstat(str(dot_git))
        if stat.S_ISLNK(st.st_mode):
            raise ObjectIntegrityError(f"{dot_git} must not be a symlink")
        if stat.S_ISDIR(st.st_mode):
            gitdir = Path(os.path.realpath(str(dot_git)))
            common_dir = gitdir
            primary_top = repo_top
            is_linked = False
        elif stat.S_ISREG(st.st_mode):
            raw_gd, _ = _read_no_follow_bytes(dot_git)
            first = raw_gd.decode("utf-8", errors="strict").splitlines()[0].strip()
            if not first.startswith("gitdir:"):
                raise ObjectIntegrityError(f"malformed .git file at {dot_git}")
            rel_gd = first[len("gitdir:"):].strip()
            gd_path = Path(rel_gd) if os.path.isabs(rel_gd) else (repo_top / rel_gd)
            if os.path.islink(str(gd_path)):
                raise ObjectIntegrityError(f"gitdir {gd_path} must not be a symlink")
            gitdir = Path(os.path.realpath(str(gd_path)))
            cm_file = gitdir / "commondir"
            if os.path.lexists(str(cm_file)):
                cm_raw, _ = _read_no_follow_bytes(cm_file)
                cm_rel = cm_raw.decode("utf-8", errors="strict").strip()
                cm_path = Path(cm_rel) if os.path.isabs(cm_rel) else (gitdir / cm_rel)
                if os.path.islink(str(cm_path)):
                    raise ObjectIntegrityError(f"commondir {cm_path} must not be a symlink")
                common_dir = Path(os.path.realpath(str(cm_path)))
            else:
                common_dir = gitdir
            is_linked = gitdir != common_dir
            primary_top = common_dir.parent if common_dir.name == ".git" else repo_top
        else:
            raise ObjectIntegrityError(f"unsupported .git entry at {dot_git}")
    cfg_path = common_dir / "config"
    if not os.path.lexists(str(cfg_path)):
        raise ObjectIntegrityError(f"missing git config at {cfg_path}")
    hash_algo, remotes, hooks_path, core_flags = _parse_git_config_structural(cfg_path)
    return {
        "repo_top": repo_top,
        "gitdir": gitdir,
        "common_dir": common_dir,
        "primary_top": primary_top,
        "is_linked": is_linked,
        "hash_algo": hash_algo,
        "remotes": remotes,
        "hooks_path": hooks_path,
        "core_flags": core_flags,
    }


def _read_shallow_oids(common_dir, hash_algo):
    shallow_path = Path(common_dir) / "shallow"
    if not os.path.lexists(str(shallow_path)):
        return frozenset()
    try:
        raw, _ = _read_no_follow_bytes(shallow_path)
        text = raw.decode("ascii", errors="strict")
    except (OSError, UnicodeDecodeError) as exc:
        raise ObjectIntegrityError(f"unreadable git shallow file {shallow_path}: {exc}") from exc
    oid_len = 64 if hash_algo == "sha256" else 40
    oids = set()
    for raw_line in text.splitlines():
        line = raw_line.strip().lower()
        if not line:
            continue
        if len(line) != oid_len or not COMMIT_SHA_RE.match(line):
            raise ObjectIntegrityError(f"malformed shallow boundary OID {raw_line!r} in {shallow_path}")
        oids.add(line)
    return frozenset(oids)


def _write_minimal_git_config(cfg_dest, hash_algo, core_flags):
    lines = [
        "[core]",
        f"\trepositoryformatversion = {1 if hash_algo == 'sha256' else 0}",
        f"\tfilemode = {core_flags.get('filemode', 'true')}",
        "\tbare = false",
        f"\tignorecase = {core_flags.get('ignorecase', 'false')}",
        f"\tprecomposeunicode = {core_flags.get('precomposeunicode', 'true')}",
        "\tsymlinks = true",
        "\tuseReplaceRefs = false",
        "\thooksPath = /dev/null",
    ]
    if hash_algo == "sha256":
        lines.extend(["[extensions]", "\tobjectFormat = sha256"])
    data = ("\n".join(lines) + "\n").encode("ascii")
    fd = os.open(str(cfg_dest), os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o400)
    try:
        os.write(fd, data)
    finally:
        os.close(fd)


class _IsolatedGitContext:
    def __init__(self, repo_info, private_objects_dir=None, copy_exclude=True):
        self.repo_info = repo_info
        self.private_objects_dir = Path(private_objects_dir) if private_objects_dir else None
        self.copy_exclude = copy_exclude
        self.cg_dir = None

    def __enter__(self):
        _load_extended_stdlib()
        self.cg_dir = Path(tempfile.mkdtemp(prefix="fm-cg-"))
        os.chmod(str(self.cg_dir), 0o700)
        common = self.repo_info["common_dir"]
        gitdir = self.repo_info["gitdir"]
        _write_minimal_git_config(self.cg_dir / "config", self.repo_info["hash_algo"], self.repo_info["core_flags"])
        head_bytes, _ = _read_no_follow_bytes(gitdir / "HEAD")
        (self.cg_dir / "HEAD").write_bytes(head_bytes)
        if self.private_objects_dir is not None:
            os.symlink(str(self.private_objects_dir), str(self.cg_dir / "objects"))
        else:
            os.symlink(str(common / "objects"), str(self.cg_dir / "objects"))
            shallow_oids = _read_shallow_oids(common, self.repo_info["hash_algo"])
            if shallow_oids:
                shallow_dest = self.cg_dir / "shallow"
                fd = os.open(str(shallow_dest), os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o400)
                try:
                    os.write(fd, ("\n".join(sorted(shallow_oids)) + "\n").encode("ascii"))
                finally:
                    os.close(fd)
        for name in ("refs", "packed-refs", "logs"):
            src = common / name
            if os.path.lexists(str(src)):
                os.symlink(str(src), str(self.cg_dir / name))
        if self.copy_exclude:
            excl = common / "info" / "exclude"
            if os.path.isfile(str(excl)) and not os.path.islink(str(excl)):
                (self.cg_dir / "info").mkdir(mode=0o700, exist_ok=True)
                ex_bytes, _ = _read_no_follow_bytes(excl)
                (self.cg_dir / "info" / "exclude").write_bytes(ex_bytes)
        return self

    def __exit__(self, exc_type, exc, tb):
        if self.cg_dir is not None:
            shutil.rmtree(str(self.cg_dir), ignore_errors=True)
            self.cg_dir = None

    def run(self, *args, work_tree=None, index_file=None, text=True, input_bytes=None):
        _load_extended_stdlib()
        git_err = _check_system_binary_path("/usr/bin/git")
        if git_err:
            raise ObjectIntegrityError(git_err)
        extra = {
            "GIT_DIR": str(self.cg_dir),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_SYSTEM": os.devnull,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_NO_REPLACE_OBJECTS": "1",
            "GIT_GRAFT_FILE": os.devnull,
        }
        if work_tree is not None:
            extra["GIT_WORK_TREE"] = str(work_tree)
        if index_file is not None:
            extra["GIT_INDEX_FILE"] = str(index_file)
        cmd = [
            "/usr/bin/git",
            "--no-replace-objects",
            "--no-pager",
            "-c", "core.useReplaceRefs=false",
            "-c", "core.fsmonitor=false",
            "-c", "core.hooksPath=/dev/null",
            "-c", "diff.external=",
            "-c", "core.attributesFile=/dev/null",
            "-c", "core.excludesFile=/dev/null",
            "-c", "core.autocrlf=false",
            "-c", "protocol.ext.allow=never",
            "-c", "advice.graftFileDeprecated=false",
            *args,
        ]
        env = _scrubbed_exec_env(extra)
        if input_bytes is not None:
            return subprocess.run(cmd, input=input_bytes, capture_output=True, text=False, check=False, env=env)
        return subprocess.run(cmd, capture_output=True, text=text, check=False, env=env)


def _isolated_git_run(repo_dir, *args, work_tree=False, index_file=False, text=True, repo_info=None):
    info = repo_info if repo_info is not None else _resolve_git_dirs_pure(repo_dir)
    wt_arg = info["repo_top"] if work_tree else None
    idx_arg = (info["gitdir"] / "index") if index_file else None
    with _IsolatedGitContext(info) as ctx:
        return ctx.run(*args, work_tree=wt_arg, index_file=idx_arg, text=text)


class _VerifiedObjectStore:
    def __init__(self, repo_info, private_objects_dir=None):
        _load_extended_stdlib()
        self.repo_info = repo_info
        self.hash_algo = repo_info["hash_algo"]
        self.oid_len = 64 if self.hash_algo == "sha256" else 40
        self.raw_oid_len = self.oid_len // 2
        self.private_objects_dir = Path(private_objects_dir) if private_objects_dir else None
        if self.private_objects_dir is not None:
            self.private_objects_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        self._cache = {}
        self._ctx = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()

    def close(self):
        if self._ctx is not None:
            self._ctx.__exit__(None, None, None)
            self._ctx = None

    def _ensure_ctx(self):
        if self._ctx is None:
            ctx = _IsolatedGitContext(self.repo_info, copy_exclude=False)
            ctx.__enter__()
            self._ctx = ctx
        return self._ctx

    def _materialize_private(self, oid, otype, data):
        if self.private_objects_dir is None:
            return
        fan = self.private_objects_dir / oid[:2]
        fan.mkdir(mode=0o700, exist_ok=True)
        dest = fan / oid[2:]
        if os.path.lexists(str(dest)):
            return
        raw_obj = f"{otype} {len(data)}\x00".encode("ascii") + data
        zbytes = zlib.compress(raw_obj)
        tmp = fan / f".tmp-{os.getpid()}-{secrets.token_hex(6)}"
        fd = os.open(str(tmp), os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o400)
        try:
            os.write(fd, zbytes)
        finally:
            os.close(fd)
        os.replace(str(tmp), str(dest))

    def fetch_batch(self, oids):
        _load_extended_stdlib()
        missing = []
        seen = set()
        for raw_oid in oids:
            oid = raw_oid.lower()
            if len(oid) != self.oid_len or not re.fullmatch(r"[0-9a-f]+", oid):
                raise ObjectIntegrityError(f"invalid object id {raw_oid!r} for {self.hash_algo}")
            if oid not in self._cache and oid not in seen:
                seen.add(oid)
                missing.append(oid)
        if not missing:
            return
        objects_root = self.repo_info["common_dir"] / "objects"
        packed_missing = []
        for req_oid in missing:
            loose_p = objects_root / req_oid[:2] / req_oid[2:]
            try:
                zbytes, _ = _read_no_follow_bytes(loose_p)
            except FileNotFoundError:
                packed_missing.append(req_oid)
                continue
            except OSError as exc:
                raise ObjectIntegrityError(f"unreadable loose object {req_oid}: {exc}") from exc
            try:
                raw_obj = zlib.decompress(zbytes)
            except zlib.error as exc:
                raise ObjectIntegrityError(f"corrupt loose object {req_oid}: {exc}") from exc
            nul = raw_obj.find(b"\x00")
            if nul < 0:
                raise ObjectIntegrityError(f"malformed loose object header for {req_oid}")
            hdr = raw_obj[:nul].decode("ascii", errors="replace").split(" ")
            if len(hdr) != 2 or not hdr[1].isdigit():
                raise ObjectIntegrityError(f"malformed loose object header for {req_oid}: {hdr!r}")
            otype, size = hdr[0], int(hdr[1])
            data = raw_obj[nul + 1:]
            if len(data) != size:
                raise ObjectIntegrityError(f"truncated loose object payload for {req_oid}")
            computed = hashlib.new(self.hash_algo, raw_obj).hexdigest()
            if computed != req_oid:
                raise ObjectIntegrityError(f"cryptographic OID mismatch for {req_oid}: computed {computed}")
            self._cache[req_oid] = (otype, data)
            self._materialize_private(req_oid, otype, data)
        if not packed_missing:
            return
        payload = ("\n".join(packed_missing) + "\n").encode("ascii")
        ctx = self._ensure_ctx()
        proc = ctx.run("cat-file", "--batch", input_bytes=payload)
        if proc.returncode != 0:
            err = proc.stderr.decode("utf-8", errors="replace").strip()
            raise ObjectIntegrityError(f"cat-file --batch failed: {err or f'exit {proc.returncode}'}")
        buf = proc.stdout
        pos = 0
        for req_oid in packed_missing:
            nl = buf.find(b"\n", pos)
            if nl < 0:
                raise ObjectIntegrityError(f"truncated cat-file header for {req_oid}")
            header_line = buf[pos:nl].decode("ascii", errors="replace")
            pos = nl + 1
            parts = header_line.split(" ")
            if len(parts) < 3 or parts[1] == "missing":
                raise ObjectIntegrityError(f"missing git object {req_oid}")
            resp_oid, otype, size_s = parts[0].lower(), parts[1], parts[2]
            if resp_oid != req_oid or not size_s.isdigit():
                raise ObjectIntegrityError(f"malformed cat-file header for {req_oid}: {header_line!r}")
            size = int(size_s)
            if pos + size + 1 > len(buf):
                raise ObjectIntegrityError(f"truncated git object payload for {req_oid}")
            data = buf[pos:pos + size]
            pos += size + 1
            computed = hashlib.new(self.hash_algo, f"{otype} {size}\x00".encode("ascii") + data).hexdigest()
            if computed != req_oid:
                raise ObjectIntegrityError(f"cryptographic OID mismatch for {req_oid}: computed {computed}")
            self._cache[req_oid] = (otype, data)
            self._materialize_private(req_oid, otype, data)

    def get(self, oid):
        oid_l = oid.lower()
        if oid_l not in self._cache:
            self.fetch_batch([oid_l])
        return self._cache[oid_l]

    def read_commit(self, oid):
        otype, data = self.get(oid)
        if otype != "commit":
            raise ObjectIntegrityError(f"expected commit object for {oid}, got {otype}")
        tree_oid = None
        parents = []
        for line in data.decode("utf-8", errors="replace").splitlines():
            if not line:
                break
            if line.startswith("tree "):
                tree_oid = line[5:].strip().lower()
            elif line.startswith("parent "):
                parents.append(line[7:].strip().lower())
        if not tree_oid or len(tree_oid) != self.oid_len:
            raise ObjectIntegrityError(f"malformed commit {oid}: missing tree")
        return tree_oid, parents, data

    def parse_tree_entries(self, tree_oid):
        otype, data = self.get(tree_oid)
        if otype != "tree":
            raise ObjectIntegrityError(f"expected tree object for {tree_oid}, got {otype}")
        entries = []
        pos = 0
        n = len(data)
        while pos < n:
            sp = data.find(b" ", pos)
            nul = data.find(b"\x00", sp + 1) if sp >= 0 else -1
            if sp < 0 or nul < 0 or nul + 1 + self.raw_oid_len > n:
                raise ObjectIntegrityError(f"malformed tree entry in {tree_oid}")
            mode = data[pos:sp].decode("ascii", errors="strict")
            if mode == "40000":
                mode = "040000"
            name = data[sp + 1:nul].decode("utf-8", errors="surrogateescape")
            raw_h = data[nul + 1:nul + 1 + self.raw_oid_len]
            entries.append((mode, name, raw_h.hex()))
            pos = nul + 1 + self.raw_oid_len
        return entries

    def walk_tree_closure(self, root_tree_oid, max_entries=MAX_REPO_TREE_ENTRIES, materialize_blobs=False):
        files = {}
        tree_oids = set()
        queue = [("", root_tree_oid.lower())]
        while queue:
            batch_trees = [tid for _, tid in queue if tid not in self._cache]
            if batch_trees:
                self.fetch_batch(batch_trees)
            next_queue = []
            for prefix, tid in queue:
                tree_oids.add(tid)
                for mode, name, entry_oid in self.parse_tree_entries(tid):
                    rel = f"{prefix}/{name}" if prefix else name
                    if mode == "040000":
                        next_queue.append((rel, entry_oid))
                    elif mode == "160000":
                        files[normalize_repo_path(rel)] = (mode, "commit", entry_oid, rel)
                    else:
                        files[normalize_repo_path(rel)] = (mode, "blob", entry_oid, rel)
                    if len(files) > max_entries:
                        raise ObjectIntegrityError(f"repository tree exceeds MAX_REPO_TREE_ENTRIES ({max_entries})")
            queue = next_queue
        if materialize_blobs:
            blob_oids = [entry[2] for entry in files.values() if entry[1] == "blob"]
            if blob_oids:
                self.fetch_batch(blob_oids)
        return files, tree_oids

    def collect_commit_closure(self, commit_oid):
        tree_oid, _, _ = self.read_commit(commit_oid)
        files, tree_oids = self.walk_tree_closure(tree_oid, materialize_blobs=True)
        closure_oids = {commit_oid.lower()} | tree_oids | {e[2] for e in files.values() if e[1] == "blob"}
        return {oid: self._cache[oid] for oid in closure_oids}, files


def _read_verified_primary_blobs(primary_top, rel_paths, *, integrity_checked=False, repo_info=None):
    _load_extended_stdlib()
    info = repo_info if repo_info is not None else _resolve_git_dirs_pure(primary_top)
    if info["is_linked"]:
        raise ObjectIntegrityError(f"primary_top {primary_top} is a linked worktree, not a primary checkout")
    if not integrity_checked:
        err = _verify_repo_object_integrity(primary_top, repo_info=info)
        if err:
            raise ObjectIntegrityError(err)
    hd = _isolated_git_run(primary_top, "rev-parse", "--verify", "HEAD^{commit}", repo_info=info)
    if hd.returncode != 0 or not COMMIT_SHA_RE.match(hd.stdout.strip()):
        raise ObjectIntegrityError(f"cannot resolve HEAD commit in primary checkout {primary_top}")
    head_oid = hd.stdout.strip().lower()
    out = {}
    with _VerifiedObjectStore(info) as store:
        tree_oid, _, _ = store.read_commit(head_oid)
        for rel_path in rel_paths:
            parts = [p for p in rel_path.replace("\\", "/").split("/") if p and p != "."]
            if not parts:
                raise ObjectIntegrityError(f"empty rel_path {rel_path!r}")
            cur_tree = tree_oid
            for idx, seg in enumerate(parts):
                entries = store.parse_tree_entries(cur_tree)
                matched = [e for e in entries if e[1] == seg]
                if len(matched) != 1:
                    raise ObjectIntegrityError(f"path {rel_path!r} not found at PRIMARY_HEAD {head_oid[:12]}")
                mode, _, e_oid = matched[0]
                if idx < len(parts) - 1:
                    if mode != "040000":
                        raise ObjectIntegrityError(f"path segment {seg!r} in {rel_path!r} is not a tree")
                    cur_tree = e_oid
                else:
                    if mode == "120000":
                        raise ObjectIntegrityError(f"primary blob {rel_path!r} at HEAD is a symlink")
                    if mode not in ("100644", "100755"):
                        raise ObjectIntegrityError(f"primary blob {rel_path!r} has unsupported mode {mode}")
                    otype, blob = store.get(e_oid)
                    if otype != "blob":
                        raise ObjectIntegrityError(f"primary path {rel_path!r} is not a blob")
                    out[rel_path] = (head_oid, blob, hashlib.sha256(blob).hexdigest())
    return out


def _read_verified_primary_blob(primary_top, rel_path):
    return _read_verified_primary_blobs(primary_top, (rel_path,))[rel_path]


def _verify_repo_object_integrity(repo_dir, check_commits=(), repo_info=None):
    _load_extended_stdlib()
    try:
        info = repo_info if repo_info is not None else _resolve_git_dirs_pure(repo_dir)
    except (OSError, ObjectIntegrityError) as exc:
        return f"repository integrity check failed: {exc}"
    common = info["common_dir"]
    gitdir = info["gitdir"]
    for forbidden in (
        common / "info" / "grafts",
        gitdir / "info" / "grafts",
        common / "objects" / "info" / "alternates",
        common / "objects" / "info" / "http-alternates",
    ):
        if os.path.lexists(str(forbidden)):
            return f"forbidden git object-rewriting file present: {forbidden}"
    rep_dir = common / "refs" / "replace"
    if os.path.lexists(str(rep_dir)):
        if os.path.islink(str(rep_dir)):
            return f"refs/replace is a symlink: {rep_dir}"
        for _, _, files in os.walk(str(rep_dir), followlinks=False):
            if files:
                return f"forbidden refs/replace entries present in {rep_dir}"
    packed = common / "packed-refs"
    if os.path.lexists(str(packed)):
        try:
            pb, _ = _read_no_follow_bytes(packed)
            for ln in pb.decode("utf-8", errors="replace").splitlines():
                if " refs/replace/" in ln:
                    return f"forbidden refs/replace entry present in {packed}"
        except OSError as exc:
            return f"cannot read {packed}: {exc}"
    if os.path.lexists(str(common / "reftable")):
        rep_chk = _isolated_git_run(repo_dir, "for-each-ref", "--count=1", "refs/replace/", repo_info=info)
        if rep_chk.returncode != 0:
            return f"cannot verify refs/replace in {repo_dir}"
        if rep_chk.stdout.strip():
            return f"forbidden refs/replace ref present in {repo_dir}"
    try:
        shallow_oids = _read_shallow_oids(common, info["hash_algo"])
    except ObjectIntegrityError as exc:
        return str(exc)
    if check_commits:
        try:
            with _VerifiedObjectStore(info) as store:
                for oid in check_commits:
                    if not oid:
                        continue
                    _, true_parents, _ = store.read_commit(oid)
                    rl = _isolated_git_run(repo_dir, "rev-list", "--parents", "-n", "1", oid, repo_info=info)
                    if rl.returncode != 0 or not rl.stdout.strip():
                        return f"cannot verify parent chain for commit {oid}"
                    rev_parts = rl.stdout.strip().split()
                    rev_parents = [p.lower() for p in rev_parts[1:]]
                    if rev_parts[0].lower() != oid.lower():
                        return f"commit {oid[:12]} parent mismatch (possible graft or object replacement)"
                    if rev_parents != true_parents:
                        if oid.lower() in shallow_oids and not rev_parents:
                            missing_parent = False
                            for p_oid in true_parents:
                                try:
                                    store.get(p_oid)
                                except ObjectIntegrityError:
                                    missing_parent = True
                                    break
                            if missing_parent:
                                continue
                        return f"commit {oid[:12]} parent mismatch (possible graft or object replacement)"
        except (OSError, ObjectIntegrityError) as exc:
            return str(exc)
    return None


def _materialize_verified_closure(common_dir, closure_objs):
    _load_extended_stdlib()
    objs_root = Path(common_dir) / "objects"
    st_objs = os.lstat(str(objs_root))
    if stat.S_ISLNK(st_objs.st_mode) or not stat.S_ISDIR(st_objs.st_mode):
        raise ObjectIntegrityError(f"objects root {objs_root} is not a real directory")
    objs_fd = os.open(str(objs_root), os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_NOFOLLOW", 0))
    stage_fd = None
    try:
        stage_dir = objs_root / ".fm-sup-stage"
        if not os.path.lexists(str(stage_dir)):
            os.mkdir(str(stage_dir), 0o700)
            os.fsync(objs_fd)
        st_stage = os.lstat(str(stage_dir))
        if stat.S_ISLNK(st_stage.st_mode) or not stat.S_ISDIR(st_stage.st_mode):
            raise ObjectIntegrityError(f"staging dir {stage_dir} is not a real directory")
        os.chmod(str(stage_dir), 0o700)
        stage_fd = os.open(str(stage_dir), os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_NOFOLLOW", 0))
        for stale in os.listdir(str(stage_dir)):
            if stale.startswith(".fm-sup-"):
                try:
                    os.unlink(stale, dir_fd=stage_fd)
                except OSError:
                    pass
        fanout_fds = {}
        try:
            for oid, (otype, data) in sorted(closure_objs.items()):
                fan_name = oid[:2]
                leaf_name = oid[2:]
                if fan_name not in fanout_fds:
                    fan_path = objs_root / fan_name
                    created_fan = False
                    if not os.path.lexists(str(fan_path)):
                        os.mkdir(str(fan_path), 0o755)
                        created_fan = True
                    st_f = os.lstat(str(fan_path))
                    if stat.S_ISLNK(st_f.st_mode) or not stat.S_ISDIR(st_f.st_mode):
                        raise ObjectIntegrityError(f"fanout dir {fan_path} is not a real directory")
                    if created_fan:
                        os.fsync(objs_fd)
                    fanout_fds[fan_name] = os.open(str(fan_path), os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_NOFOLLOW", 0))
                raw_obj = f"{otype} {len(data)}\x00".encode("ascii") + data
                zbytes = zlib.compress(raw_obj)
                tmp_name = f".fm-sup-{os.getpid()}-{secrets.token_hex(8)}.tmp"
                tfd = os.open(tmp_name, os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o400, dir_fd=stage_fd)
                try:
                    view = memoryview(zbytes)
                    written = 0
                    while written < len(zbytes):
                        written += os.write(tfd, view[written:])
                    os.fchmod(tfd, 0o444)
                    os.fsync(tfd)
                except Exception:
                    try:
                        os.unlink(tmp_name, dir_fd=stage_fd)
                    except OSError:
                        pass
                    raise
                finally:
                    os.close(tfd)
                os.replace(tmp_name, leaf_name, src_dir_fd=stage_fd, dst_dir_fd=fanout_fds[fan_name])
                os.fsync(fanout_fds[fan_name])
        finally:
            for ffd in fanout_fds.values():
                os.close(ffd)
    finally:
        if stage_fd is not None:
            os.close(stage_fd)
        os.close(objs_fd)


def _verify_closure_on_disk(common_dir, closure_objs, hash_algo="sha1"):
    _load_extended_stdlib()
    objs_root = Path(common_dir) / "objects"
    for oid, (exp_type, _) in sorted(closure_objs.items()):
        obj_path = objs_root / oid[:2] / oid[2:]
        try:
            zbytes, st = _read_no_follow_bytes(obj_path)
        except OSError as exc:
            return f"loose object {oid} missing or unreadable: {exc}"
        if st.st_nlink != 1:
            return f"loose object {oid} has unexpected link count {st.st_nlink}"
        if (st.st_mode & 0o222) != 0:
            return f"loose object {oid} is writable (mode={oct(st.st_mode & 0o777)})"
        try:
            raw_obj = zlib.decompress(zbytes)
        except zlib.error as exc:
            return f"loose object {oid} corrupt zlib stream: {exc}"
        nul = raw_obj.find(b"\x00")
        if nul < 0:
            return f"loose object {oid} malformed header"
        hdr = raw_obj[:nul].decode("ascii", errors="replace").split(" ")
        if len(hdr) != 2 or hdr[0] != exp_type or not hdr[1].isdigit() or int(hdr[1]) != len(raw_obj) - nul - 1:
            return f"loose object {oid} header mismatch"
        computed = hashlib.new(hash_algo, raw_obj).hexdigest()
        if computed != oid:
            return f"loose object {oid} hash mismatch (computed {computed})"
    return None

