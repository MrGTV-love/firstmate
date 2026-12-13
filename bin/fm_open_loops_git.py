#!/usr/bin/env python3
"""Confined git repository discovery, config validation, and staged object/ref helpers."""
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import stat
import subprocess
import sys
import tempfile
import weakref

if "_META" not in globals():
    _META = runpy.run_path(str(Path(__file__).resolve().parent / "fm_open_loops_meta.py"), init_globals={"_FM_META_BASE_ONLY": True})

_O_NOFOLLOW = _META["_O_NOFOLLOW"]
_O_NONBLOCK = _META["_O_NONBLOCK"]
_DARWIN_ROOT_LINKS = _META["_DARWIN_ROOT_LINKS"]
_SAFE_ENV_KEYS = _META["_SAFE_ENV_KEYS"]
_OID_RE = _META["_OID_RE"]
_REF_LINE_BYTES = _META["_REF_LINE_BYTES"]
MetaPathError = _META["MetaPathError"]
valid_task_id = _META["valid_task_id"]
_positive_env_int = _META["_positive_env_int"]
_avail_bytes = _META["_avail_bytes"]
fd_realpath = _META["fd_realpath"]
_normalize_raw_segments = _META["_normalize_raw_segments"]
_step_dir_nofollow = _META["_step_dir_nofollow"]
open_dir_nofollow = _META["open_dir_nofollow"]
read_regular_text = _META["read_regular_text"]
_copy_fd_to_file = _META["_copy_fd_to_file"]

_UNSAFE_CFG_RE = re.compile(
    r"(?im)(?:^\s*(?:\[\s*(?:include|includeif)(?:\s+[^]]*)?\s*\]|"
    r"(?:commondir|alternates)(?:\s*=|\s*:|\s*$))|\bgitdir:)"
)


def stripped_git_env(stage_git_dir, tmp_obj_dir=None, alt_obj_dir=None):
    env = {k: os.environ[k] for k in _SAFE_ENV_KEYS if k in os.environ}
    env.update({
        "HOME": stage_git_dir,
        "XDG_CONFIG_HOME": stage_git_dir,
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_OPTIONAL_LOCKS": "0",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_ATTR_NOSYSTEM": "1",
        "GIT_DIR": stage_git_dir,
        "GIT_COMMON_DIR": stage_git_dir,
    })
    if tmp_obj_dir is not None:
        env["GIT_OBJECT_DIRECTORY"] = tmp_obj_dir
    if alt_obj_dir is not None:
        env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = alt_obj_dir
    return env


def _validate_git_config_text(text):
    if "\0" in text:
        raise MetaPathError("git config contains NUL bytes")
    if _UNSAFE_CFG_RE.search(text) or "ext::" in text:
        raise MetaPathError("git config contains unsafe include/gitdir/commondir/alternates/ext directive")


def confined_repo_origin(path):
    wt_fd, _ = open_dir_nofollow(path)
    git_fd = None
    try:
        git_fd = _step_dir_nofollow(wt_fd, ".git")
        try:
            os.lstat("commondir", dir_fd=git_fd)
            raise MetaPathError("git repository commondir is not allowed")
        except FileNotFoundError:
            pass
        cfg_cap = _positive_env_int("FM_OPEN_LOOPS_STAGED_META_MAX_BYTES") or (_REF_LINE_BYTES * 64)
        cfg_text = read_regular_text("config", git_fd, limit=cfg_cap, errors="replace")
        _validate_git_config_text(cfg_text)
    finally:
        if git_fd is not None:
            os.close(git_fd)
        os.close(wt_fd)
    with tempfile.TemporaryDirectory(prefix="fm-openloops-cfg-") as tmp:
        cfg_path = os.path.join(tmp, "config")
        with open(os.open(cfg_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w", encoding="utf-8") as fh:
            fh.write(cfg_text)
        env = stripped_git_env(tmp)
        env.pop("GIT_DIR", None)
        env.pop("GIT_COMMON_DIR", None)
        done = subprocess.run(
            ["git", "config", "--file", cfg_path, "--get", "remote.origin.url"],
            cwd=tmp, env=env, stdin=subprocess.DEVNULL, capture_output=True, encoding="utf-8", errors="replace", check=False,
        )
        if done.returncode == 0:
            return done.stdout.strip()
        if done.returncode == 1:
            return ""
        raise ValueError(done.stderr.strip() or f"git config exited {done.returncode}")


def confined_projects_children(projects_fd):
    """Yield (name, full_phys_path) for confined non-symlink children inside projects_fd with .git."""
    if projects_fd is None:
        return [], []
    projects_phys = fd_realpath(projects_fd)
    out = []
    degraded = []
    for name in sorted(os.listdir(projects_fd)):
        if name.startswith(".") or name in (".", "..") or "/" in name or "\\" in name or "\0" in name:
            continue
        p = f"{projects_phys}/{name}"
        try:
            st = os.lstat(name, dir_fd=projects_fd)
            if stat.S_ISLNK(st.st_mode):
                degraded.append((p, f"symbolic link in projects inventory: {name}"))
                continue
            if not stat.S_ISDIR(st.st_mode):
                continue
            try:
                sub_fd = _step_dir_nofollow(projects_fd, name)
                try:
                    os.lstat(".git", dir_fd=sub_fd)
                    out.append((name, p))
                except FileNotFoundError:
                    pass
                finally:
                    os.close(sub_fd)
            except (FileNotFoundError, MetaPathError):
                continue
        except OSError as exc:
            degraded.append((p, str(exc)))
    return out, degraded


def resolve_confined_repo(collector, repo_name, project_hint=None, worktree_hint=None):
    if not valid_task_id(repo_name):
        raise MetaPathError(f"invalid repository identifier: {repo_name!r}")
    p_fd = collector._roots.get("projects_fd")
    p_phys = collector._roots.get("projects_phys")
    h_fd = collector._roots.get("home_fd")
    h_phys = collector._roots.get("home_phys")
    if collector._roots.get("projects_err"):
        raise MetaPathError(f"projects directory unavailable: {collector._roots['projects_err']}")
    if collector._roots.get("home_err"):
        raise MetaPathError(f"home directory unavailable: {collector._roots['home_err']}")
    checkout_fd = None
    checkout_phys = None
    if p_fd is not None:
        try:
            checkout_fd = _step_dir_nofollow(p_fd, repo_name)
            checkout_phys = fd_realpath(checkout_fd)
            if not checkout_phys.startswith(p_phys.rstrip("/") + "/"):
                os.close(checkout_fd)
                checkout_fd = None
                raise MetaPathError(f"repository path escaped projects root: {repo_name}")
        except FileNotFoundError:
            checkout_fd = None
    if checkout_fd is None and not collector.lane and h_fd is not None and repo_name in ("firstmate", collector.home.name):
        try:
            os.lstat(".git", dir_fd=h_fd)
            checkout_fd = os.dup(h_fd)
            checkout_phys = h_phys
        except FileNotFoundError:
            pass
    if checkout_fd is None:
        if project_hint or worktree_hint:
            raise MetaPathError(f"confined repository {repo_name!r} not found")
        return None
    git_fd = None
    try:
        if project_hint:
            hint_segs = _normalize_raw_segments(project_hint)
            hint_phys = "/" + "/".join(hint_segs)
            if (sys.platform == "darwin" and hint_segs and hint_segs[0] in _DARWIN_ROOT_LINKS
                    and checkout_phys.startswith(f"/private/{hint_segs[0]}/")):
                hint_phys = "/" + "/".join(["private"] + hint_segs)
            if hint_phys != checkout_phys:
                raise MetaPathError(f"task project path {project_hint!r} mismatches confined repo {checkout_phys!r}")
        git_fd = _step_dir_nofollow(checkout_fd, ".git")
        try:
            os.lstat("commondir", dir_fd=git_fd)
            raise MetaPathError("git repository commondir is not allowed")
        except FileNotFoundError:
            pass
        cfg_cap = _positive_env_int("FM_OPEN_LOOPS_STAGED_META_MAX_BYTES") or (_REF_LINE_BYTES * 64)
        cfg_text = read_regular_text("config", git_fd, limit=cfg_cap, errors="replace")
        _validate_git_config_text(cfg_text)
        gst = os.fstat(git_fd)
        git_phys = fd_realpath(git_fd)
        if git_phys != f"{checkout_phys.rstrip('/')}/.git":
            raise MetaPathError(f".git escaped checkout: {git_phys!r}")
        out_git = git_fd
        git_fd = None
        return checkout_phys, out_git, git_phys, gst.st_dev, gst.st_ino
    finally:
        if git_fd is not None:
            os.close(git_fd)
        os.close(checkout_fd)


def stage_copy_objects(collector, git_fd, git_dev, git_ino):
    cache = collector._staged_objects_cache
    key = (git_dev, git_ino)
    if key in cache:
        status, val = cache[key]
        if status == "err":
            raise MetaPathError(val)
        return val
    objects_fd = _step_dir_nofollow(git_fd, "objects")
    stage_tmp = None
    try:
        objects_phys = fd_realpath(objects_fd)
        stage_tmp = tempfile.TemporaryDirectory(prefix="fm-openloops-objs-")
        os.chmod(stage_tmp.name, 0o700)
        weakref.finalize(collector, stage_tmp.cleanup)
        max_bytes = _positive_env_int("FM_OPEN_LOOPS_STAGED_OBJECT_MAX_BYTES")
        max_files = _positive_env_int("FM_OPEN_LOOPS_STAGED_OBJECT_MAX_FILES")
        headroom = _avail_bytes(stage_tmp.name) // 2
        byte_cap = headroom if (max_bytes is None or headroom < max_bytes) else max_bytes
        totals = [0, 0]

        def walk_objs(dfd, dst_dir, depth):
            if depth > 2:
                raise MetaPathError("unexpected directory depth under objects/")
            for name in sorted(os.listdir(dfd)):
                if name in (".", "..") or name.startswith(".") or "/" in name or "\\" in name or "\0" in name:
                    continue
                if depth == 1 and os.path.basename(dst_dir) == "info" and name in ("alternates", "http-alternates"):
                    raise MetaPathError("git objects alternates not allowed")
                sub_fd = None
                try:
                    sub_fd = os.open(name, os.O_RDONLY | _O_NOFOLLOW | _O_NONBLOCK, dir_fd=dfd)
                except OSError as exc:
                    if exc.errno == errno.ELOOP:
                        raise MetaPathError(f"symbolic link in objects tree: {name}") from exc
                    if exc.errno == errno.ENXIO:
                        raise MetaPathError(f"non-regular entry in objects tree: {name}") from exc
                    raise
                try:
                    st = os.fstat(sub_fd)
                    real_sub = fd_realpath(sub_fd)
                    if not real_sub.startswith(objects_phys.rstrip("/") + "/"):
                        raise MetaPathError(f"objects entry escaped repository: {real_sub!r}")
                    dst_item = os.path.join(dst_dir, name)
                    if stat.S_ISDIR(st.st_mode):
                        if depth >= 2:
                            raise MetaPathError(f"deep directory under objects: {name}")
                        if depth == 0 and name == "info":
                            for alt in ("alternates", "http-alternates"):
                                try:
                                    alt_fd = os.open(alt, os.O_RDONLY | _O_NOFOLLOW | _O_NONBLOCK, dir_fd=sub_fd)
                                    os.close(alt_fd)
                                    raise MetaPathError("git objects alternates not allowed")
                                except FileNotFoundError:
                                    pass
                                except OSError as exc:
                                    raise MetaPathError(f"unreadable objects/info/{alt}: {exc}") from exc
                        os.mkdir(dst_item, 0o700)
                        walk_objs(sub_fd, dst_item, depth + 1)
                    elif stat.S_ISREG(st.st_mode):
                        totals[1] += 1
                        if max_files is not None and totals[1] > max_files:
                            raise MetaPathError("staged object file count exceeds limit")
                        totals[0] += st.st_size
                        if totals[0] > byte_cap:
                            raise MetaPathError("staged objects exceed available headroom or byte limit")
                        _copy_fd_to_file(sub_fd, dst_item)
                    else:
                        raise MetaPathError(f"non-regular file in objects tree: {name}")
                    st_after = os.fstat(sub_fd)
                    if (st_after.st_dev, st_after.st_ino) != (st.st_dev, st.st_ino) or fd_realpath(sub_fd) != real_sub:
                        raise MetaPathError(f"objects entry replaced mid-copy: {name}")
                finally:
                    os.close(sub_fd)

        walk_objs(objects_fd, stage_tmp.name, 0)
        cache[key] = ("ok", stage_tmp.name)
        collector._staged_temp_dirs.append(stage_tmp)
        stage_tmp = None
        return cache[key][1]
    except Exception as exc:
        if stage_tmp is not None:
            try:
                stage_tmp.cleanup()
            except OSError:
                pass
        cache[key] = ("err", str(exc))
        raise MetaPathError(str(exc)) from exc
    finally:
        os.close(objects_fd)


def _safe_refname(ref):
    if not isinstance(ref, str) or not ref or ref in (".", "..") or ref.endswith(("/", ".lock")):
        return False
    if "\\" in ref or "\0" in ref or "//" in ref or "@{" in ref or any(ch.isspace() or ord(ch) < 32 for ch in ref):
        return False
    parts = ref.split("/")
    if not parts or parts[0] != "refs" or ".." in parts or "." in parts:
        return False
    return all(not seg.startswith(".") for seg in parts[1:])


def _read_packed_refs(git_fd, stage_parent):
    fd = None
    packed = {}
    meta_cap = _positive_env_int("FM_OPEN_LOOPS_STAGED_META_MAX_BYTES") or (_REF_LINE_BYTES * 8192)
    cap = min(meta_cap, _avail_bytes(stage_parent) // 4)
    try:
        try:
            fd = os.open("packed-refs", os.O_RDONLY | _O_NOFOLLOW | _O_NONBLOCK, dir_fd=git_fd)
        except FileNotFoundError:
            return packed
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                raise MetaPathError("packed-refs symlink not allowed") from exc
            raise
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise MetaPathError("packed-refs must be regular")
        if st.st_size > cap:
            raise MetaPathError(f"packed-refs exceeds metadata limit ({st.st_size} > {cap})")
        with os.fdopen(fd, "rb") as stream:
            fd = None
            total = 0
            for raw_line in stream:
                total += len(raw_line)
                if total > cap or len(raw_line) > _REF_LINE_BYTES or b"\0" in raw_line:
                    raise MetaPathError("packed-refs line/size violates metadata bounds")
                line = raw_line.decode("utf-8", "strict").strip()
                if not line or line.startswith(("#", "^")):
                    continue
                parts = line.split(" ", 1)
                if len(parts) != 2 or not _OID_RE.fullmatch(parts[0]) or not _safe_refname(parts[1]):
                    raise MetaPathError("malformed packed-refs entry")
                packed[parts[1]] = parts[0]
        return packed
    finally:
        if fd is not None:
            os.close(fd)


def _read_loose_ref_text(git_fd, rel_parts):
    if len(rel_parts) > 16 or any(not seg or seg in (".", "..") or "/" in seg or "\\" in seg or "\0" in seg for seg in rel_parts):
        raise MetaPathError("invalid loose ref path")
    cur = os.dup(git_fd)
    try:
        for seg in rel_parts[:-1]:
            nxt = _step_dir_nofollow(cur, seg)
            os.close(cur)
            cur = nxt
        return read_regular_text(rel_parts[-1], cur, limit=_REF_LINE_BYTES)
    finally:
        os.close(cur)


def _resolve_ref_value(git_fd, packed, ref_path, depth=0):
    if depth > 4:
        raise MetaPathError(f"symbolic ref depth exceeded for {ref_path}")
    raw = None
    try:
        raw = _read_loose_ref_text(git_fd, ref_path.split("/")).strip()
    except FileNotFoundError:
        pass
    if raw is not None:
        if raw.startswith("ref:"):
            target = raw[4:].strip()
            if not _safe_refname(target):
                raise MetaPathError(f"unsafe symbolic ref target {target!r} in {ref_path}")
            return target, _resolve_ref_value(git_fd, packed, target, depth + 1)[1]
        if _OID_RE.fullmatch(raw):
            return None, raw
        raise MetaPathError(f"invalid ref content in {ref_path}: {raw!r}")
    if ref_path in packed:
        return None, packed[ref_path]
    raise FileNotFoundError(ref_path)


def _collect_loose_refs_under(git_fd, prefix_parts, out):
    cur = os.dup(git_fd)
    try:
        for seg in prefix_parts:
            try:
                nxt = _step_dir_nofollow(cur, seg)
                os.close(cur)
                cur = nxt
            except FileNotFoundError:
                return

        def walk(dfd, rel):
            for name in sorted(os.listdir(dfd)):
                if name in (".", "..") or name.startswith(".") or "/" in name or "\\" in name or "\0" in name:
                    continue
                st = os.lstat(name, dir_fd=dfd)
                if stat.S_ISLNK(st.st_mode):
                    raise MetaPathError(f"symbolic link in refs: {name}")
                sub_rel = rel + [name]
                if stat.S_ISDIR(st.st_mode):
                    if len(sub_rel) > 16:
                        raise MetaPathError("deep refs subtree")
                    sfd = _step_dir_nofollow(dfd, name)
                    try:
                        walk(sfd, sub_rel)
                    finally:
                        os.close(sfd)
                elif stat.S_ISREG(st.st_mode):
                    txt = read_regular_text(name, dfd, limit=_REF_LINE_BYTES).strip()
                    ref_full = "/".join(sub_rel)
                    if not _safe_refname(ref_full) or not _OID_RE.fullmatch(txt):
                        raise MetaPathError(f"invalid loose ref {ref_full}")
                    out[ref_full] = txt
                else:
                    raise MetaPathError(f"non-regular entry in refs: {name}")

        walk(cur, list(prefix_parts))
    finally:
        os.close(cur)


def _write_staged_ref(stage_git_dir, rel_path, content):
    full = os.path.join(stage_git_dir, rel_path)
    os.makedirs(os.path.dirname(full), mode=0o700, exist_ok=True)
    with open(full, "w", encoding="utf-8") as fh:
        fh.write(content.rstrip("\n") + "\n")


def _resolve_owned_worktree(collector, wt_path, ident, git_fd, git_phys, git_dev, git_ino):
    allowed = [b.rstrip("/") for b in (collector._roots.get("projects_phys"), collector._roots.get("home_phys")) if b]
    if not allowed:
        raise MetaPathError("home/projects roots not pinned for worktree check")
    segs = _normalize_raw_segments(wt_path)
    cand = "/" + "/".join(segs)
    if sys.platform == "darwin" and segs and segs[0] in _DARWIN_ROOT_LINKS:
        for base in allowed:
            if base.startswith(f"/private/{segs[0]}/"):
                cand = "/" + "/".join(["private"] + segs)
                break
    home_p = (collector._roots.get("home_phys") or "").rstrip("/")
    proj_p = (collector._roots.get("projects_phys") or "").rstrip("/")
    permitted = ((proj_p and cand.startswith(proj_p + "/"))
                 or (home_p and (cand.startswith(home_p + "/.repair-worktrees/") or cand.startswith(home_p + "/.pool/"))))
    if not permitted:
        raise MetaPathError(f"worktree path outside confined copy roots: {wt_path!r}")
    wt_fd, wt_phys = open_dir_nofollow(wt_path)
    try:
        try:
            st_dotgit = os.lstat(".git", dir_fd=wt_fd)
        except FileNotFoundError as exc:
            raise MetaPathError(f"worktree missing .git: {wt_path!r}") from exc
        if stat.S_ISLNK(st_dotgit.st_mode):
            raise MetaPathError(f"worktree .git symlink not allowed: {wt_path!r}")
        wt_name = None
        wt_head_raw = ""
        if stat.S_ISDIR(st_dotgit.st_mode):
            wgit = _step_dir_nofollow(wt_fd, ".git")
            try:
                wst = os.fstat(wgit)
                if (wst.st_dev, wst.st_ino) != (git_dev, git_ino):
                    raise MetaPathError(f"worktree .git does not match repo {ident}")
                wt_head_raw = read_regular_text("HEAD", wgit, limit=_REF_LINE_BYTES).strip()
            finally:
                os.close(wgit)
        elif stat.S_ISREG(st_dotgit.st_mode):
            dotgit_txt = read_regular_text(".git", wt_fd, limit=_REF_LINE_BYTES).strip()
            if not dotgit_txt.startswith("gitdir:"):
                raise MetaPathError("malformed worktree .git pointer")
            target = dotgit_txt[7:].strip()
            t_segs = _normalize_raw_segments(target)
            t_phys = "/" + "/".join(t_segs)
            if (sys.platform == "darwin" and t_segs and t_segs[0] in _DARWIN_ROOT_LINKS
                    and git_phys.startswith(f"/private/{t_segs[0]}/")):
                t_phys = "/" + "/".join(["private"] + t_segs)
            wt_admin_prefix = git_phys.rstrip("/") + "/worktrees/"
            if not t_phys.startswith(wt_admin_prefix):
                raise MetaPathError(f"worktree gitdir escapes repo worktrees/: {target!r}")
            rel_wt = t_phys[len(wt_admin_prefix):]
            if not rel_wt or "/" in rel_wt or not valid_task_id(rel_wt):
                raise MetaPathError(f"invalid worktree admin name: {rel_wt!r}")
            wt_name = rel_wt
            wtrees_fd = _step_dir_nofollow(git_fd, "worktrees")
            try:
                wadmin = _step_dir_nofollow(wtrees_fd, wt_name)
                try:
                    back = read_regular_text("gitdir", wadmin, limit=_REF_LINE_BYTES).strip()
                    back_segs = _normalize_raw_segments(back)
                    back_phys = "/" + "/".join(back_segs)
                    if (sys.platform == "darwin" and back_segs and back_segs[0] in _DARWIN_ROOT_LINKS
                            and wt_phys.startswith(f"/private/{back_segs[0]}/")):
                        back_phys = "/" + "/".join(["private"] + back_segs)
                    if back_phys != f"{wt_phys.rstrip('/')}/.git":
                        raise MetaPathError("worktree admin gitdir backlink mismatch")
                    wt_head_raw = read_regular_text("HEAD", wadmin, limit=_REF_LINE_BYTES).strip()
                finally:
                    os.close(wadmin)
            finally:
                os.close(wtrees_fd)
        else:
            raise MetaPathError("worktree .git has invalid type")

        wt_ref = wt_oid = None
        if wt_head_raw.startswith("ref:"):
            target = wt_head_raw[4:].strip()
            if not _safe_refname(target):
                raise MetaPathError(f"unsafe worktree HEAD ref target: {target!r}")
            wt_ref = target
        elif _OID_RE.fullmatch(wt_head_raw):
            wt_oid = wt_head_raw
        else:
            raise MetaPathError(f"malformed worktree HEAD: {wt_head_raw!r}")

        lease_owner = None
        try:
            leases_fd = _step_dir_nofollow(git_fd, "vernant-worktree-leases")
            try:
                key_hash = hashlib.sha256(("worktree:" + wt_phys).encode("utf-8", "surrogatepass")).hexdigest()[:16]
                try:
                    lease_cap = _positive_env_int("FM_OPEN_LOOPS_STAGED_META_MAX_BYTES") or (_REF_LINE_BYTES * 16)
                    lraw = read_regular_text(f"lease-{key_hash}.json", leases_fd, limit=lease_cap)
                    lobj = json.loads(lraw)
                    if isinstance(lobj, dict) and isinstance(lobj.get("owner_id"), str):
                        lease_owner = lobj["owner_id"]
                except FileNotFoundError:
                    pass
            finally:
                os.close(leases_fd)
        except FileNotFoundError:
            pass
        if lease_owner is not None and lease_owner != ident:
            raise MetaPathError(f"worktree lease owned by {lease_owner!r}, expected {ident!r}")
        if wt_ref and wt_ref.startswith("refs/heads/fm/") and wt_ref[len("refs/heads/fm/"):] != ident:
            raise MetaPathError(f"worktree branch {wt_ref!r} belongs to another task")
        if wt_name and wt_name != ident and os.path.basename(wt_phys) != ident:
            if lease_owner != ident and wt_ref not in (f"refs/heads/fm/{ident}", f"refs/heads/{ident}"):
                raise MetaPathError(f"worktree {wt_name!r} does not establish ownership by {ident!r}")
        positive_own = (
            lease_owner == ident
            or (wt_ref in (f"refs/heads/fm/{ident}", f"refs/heads/{ident}"))
            or wt_name == ident
            or os.path.basename(wt_phys) == ident
        )
        if not positive_own:
            raise MetaPathError(f"worktree {wt_phys!r} lacks task ownership proof for {ident!r}")
        return wt_phys, wt_ref, wt_oid
    finally:
        os.close(wt_fd)


def _git(stage_git_dir, env, *args):
    cmd = ["git", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", *args]
    return subprocess.run(cmd, cwd=stage_git_dir, env=env, stdin=subprocess.DEVNULL,
                          capture_output=True, encoding="utf-8", errors="replace", check=False)


def _is_landed(stage_git_dir, env, tip_oid, base_commit, base_tree):
    if tip_oid == base_commit:
        return True
    anc = _git(stage_git_dir, env, "merge-base", "--is-ancestor", tip_oid, base_commit)
    if anc.returncode == 0:
        return True
    if anc.returncode > 1:
        raise MetaPathError(anc.stderr.strip() or f"merge-base failed ({anc.returncode})")
    # Parity with bin/fm-task-copy-lib.sh::fm_task_copy_content_in_resolved: disable union & renormalize.
    mt = _git(
        stage_git_dir, env,
        "-c", "merge.renormalize=false", "-c", "merge.union.driver=false",
        "merge-tree", "--write-tree", base_commit, tip_oid,
    )
    if mt.returncode == 1:
        return False
    if mt.returncode != 0:
        raise MetaPathError(mt.stderr.strip() or f"merge-tree failed ({mt.returncode})")
    merged_tree = mt.stdout.splitlines()[0].strip() if mt.stdout else ""
    if not _OID_RE.fullmatch(merged_tree):
        raise MetaPathError(f"malformed merge-tree output: {merged_tree!r}")
    return merged_tree == base_tree
