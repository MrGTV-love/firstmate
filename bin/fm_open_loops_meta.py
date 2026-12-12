#!/usr/bin/env python3
"""Confined metadata, descriptor pinning, ledger I/O, and read-only custody checks for bin/fm_open_loops.py."""
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import weakref

_O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
_O_NONBLOCK = getattr(os, "O_NONBLOCK", 0)
_DARWIN_ROOT_LINKS = ("etc", "tmp", "var")
_SAFE_ENV_KEYS = ("PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TZ")
_OID_RE = re.compile(r"^[0-9a-f]{40}(?:[0-9a-f]{24})?$")
_REF_LINE_BYTES = 4096
_UNSAFE_CFG_RE = re.compile(
    r"(?im)^\s*(?:\[\s*(?:include|includeif|filter(?:\s+[^]]*)?)\s*\]|"
    r"(?:worktree|hookspath|fsmonitor|uploadpack|driver|clean|smudge|process)\s*=)"
)


class MetaPathError(ValueError):
    """Raised when a metadata path, identifier, or repository violates confinement."""


def valid_task_id(ident):
    return (isinstance(ident, str) and bool(ident) and ident not in (".", "..")
            and not ident.startswith(".") and "/" not in ident and "\\" not in ident and "\0" not in ident)


def safe_state_name(ident, suffix=""):
    if not valid_task_id(ident):
        raise MetaPathError(f"invalid task metadata identifier: {ident!r}")
    return f"{ident}{suffix}"


def _positive_env_int(name):
    raw = os.environ.get(name, "").strip()
    if not raw:
        return None
    if not raw.isdigit() or int(raw) <= 0:
        raise MetaPathError(f"{name} must be a positive integer")
    return int(raw)


def _avail_bytes(fd_or_path):
    sv = os.fstatvfs(fd_or_path) if type(fd_or_path) is int else os.statvfs(str(fd_or_path))
    return sv.f_frsize * sv.f_bavail


def fd_realpath(fd):
    if sys.platform == "darwin" and hasattr(fcntl, "F_GETPATH"):
        raw = fcntl.fcntl(fd, fcntl.F_GETPATH, b"\0" * 1024)
        return raw.split(b"\0", 1)[0].decode("utf-8", "surrogateescape")
    proc_fd = f"/proc/self/fd/{fd}"
    if os.path.exists(proc_fd):
        return os.readlink(proc_fd)
    raise MetaPathError("fd_realpath unsupported on this platform")


def _normalize_raw_segments(raw_path):
    raw = str(raw_path)
    if not raw or "\0" in raw or "\\" in raw:
        raise MetaPathError(f"invalid path: {raw_path!r}")
    if ".." in raw.split("/"):
        raise MetaPathError(f"parent traversal ('..') prohibited in path: {raw_path!r}")
    if not raw.startswith("/"):
        raw = os.path.join(os.getcwd(), raw)
        if ".." in raw.split("/"):
            raise MetaPathError(f"parent traversal ('..') prohibited in path: {raw_path!r}")
    return [seg for seg in raw.split("/") if seg and seg != "."]


def _step_dir_nofollow(parent_fd, seg, allow_search=False):
    if not seg or seg in (".", "..") or "/" in seg or "\\" in seg or "\0" in seg:
        raise MetaPathError(f"invalid directory segment: {seg!r}")
    try:
        return os.open(seg, os.O_RDONLY | os.O_DIRECTORY | _O_NOFOLLOW, dir_fd=parent_fd)
    except OSError as exc:
        if exc.errno == errno.EACCES and allow_search:
            o_search = getattr(os, "O_SEARCH", 0) or getattr(os, "O_PATH", 0)
            if o_search:
                return os.open(seg, o_search | os.O_DIRECTORY | _O_NOFOLLOW, dir_fd=parent_fd)
        if exc.errno in (errno.ELOOP, errno.ENOTDIR):
            try:
                st = os.lstat(seg, dir_fd=parent_fd)
                if stat.S_ISLNK(st.st_mode):
                    raise MetaPathError(f"symbolic link in path: {seg}") from exc
                if not stat.S_ISDIR(st.st_mode):
                    raise MetaPathError(f"not a directory: {seg}") from exc
            except OSError:
                pass
            raise MetaPathError(f"untraversable directory segment: {seg}") from exc
        raise


def _walk_literal_dirs(segs, verify_pairs=None, allow_search=False):
    cur_fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    pairs = []
    phys = []
    try:
        st0 = os.fstat(cur_fd)
        pairs.append((st0.st_dev, st0.st_ino))
        if verify_pairs is not None and pairs[0] != verify_pairs[0]:
            raise MetaPathError("root directory identity changed during verification walk")
        for idx, seg in enumerate(segs):
            if verify_pairs is None and idx == 0 and sys.platform == "darwin" and seg in _DARWIN_ROOT_LINKS:
                try:
                    st = os.lstat(seg, dir_fd=cur_fd)
                    if stat.S_ISLNK(st.st_mode):
                        target = os.readlink(seg, dir_fd=cur_fd)
                        if target in (f"private/{seg}", f"/private/{seg}"):
                            for sub in ("private", seg):
                                nxt = _step_dir_nofollow(cur_fd, sub, allow_search=allow_search)
                                os.close(cur_fd)
                                cur_fd = nxt
                                sub_st = os.fstat(cur_fd)
                                pairs.append((sub_st.st_dev, sub_st.st_ino))
                                phys.append(sub)
                            continue
                except OSError:
                    pass
            nxt = _step_dir_nofollow(cur_fd, seg, allow_search=allow_search)
            os.close(cur_fd)
            cur_fd = nxt
            st = os.fstat(cur_fd)
            pair = (st.st_dev, st.st_ino)
            step_i = len(pairs)
            if verify_pairs is not None:
                if step_i >= len(verify_pairs) or pair != verify_pairs[step_i]:
                    raise MetaPathError(f"concurrent path reparent detected at {seg!r}")
            pairs.append(pair)
            phys.append(seg)
        if verify_pairs is not None and len(pairs) != len(verify_pairs):
            raise MetaPathError("path depth changed during verification walk")
        fd_out = cur_fd
        cur_fd = None
        return fd_out, pairs, phys
    finally:
        if cur_fd is not None:
            os.close(cur_fd)


def open_dir_nofollow(path, allow_search=False):
    segs = _normalize_raw_segments(path)
    fd1 = fd2 = None
    try:
        fd1, pairs1, phys_segs = _walk_literal_dirs(segs, allow_search=allow_search)
        fd2, _, _ = _walk_literal_dirs(phys_segs, verify_pairs=pairs1, allow_search=allow_search)
        os.close(fd1)
        fd1 = None
        expected = "/" + "/".join(phys_segs) if phys_segs else "/"
        real = fd_realpath(fd2)
        if real != expected:
            raise MetaPathError(f"post-walk path reparent detected for {path!r}: got {real!r}")
        out = fd2
        fd2 = None
        return out, real
    finally:
        for fd in (fd1, fd2):
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass


def open_state_dir(state_path, create=False):
    try:
        return open_dir_nofollow(state_path, allow_search=True)
    except FileNotFoundError:
        if not create:
            raise
    raw = str(state_path)
    segs = _normalize_raw_segments(raw)
    if not segs:
        raise MetaPathError("cannot create root directory")
    parent = os.path.dirname(raw.rstrip("/")) or "/"
    leaf = segs[-1]
    pfd, _ = open_dir_nofollow(parent, allow_search=True)
    try:
        try:
            os.mkdir(leaf, 0o700, dir_fd=pfd)
        except FileExistsError:
            pass
    finally:
        os.close(pfd)
    return open_dir_nofollow(state_path, allow_search=True)


def close_roots(roots):
    for key in ("home_fd", "state_fd", "data_fd", "projects_fd"):
        fd = roots.get(key)
        if fd is not None:
            roots[key] = None
            try:
                os.close(fd)
            except OSError:
                pass


def pin_collector_roots(home_path, state_path, data_path, projects_path, create_state=False):
    roots = {
        "home_fd": None, "home_phys": None, "home_err": None,
        "state_fd": None, "state_phys": None, "state_err": None,
        "data_fd": None, "data_phys": None, "data_err": None,
        "projects_fd": None, "projects_phys": None, "projects_err": None,
    }
    try:
        roots["home_fd"], roots["home_phys"] = open_dir_nofollow(home_path)
    except (OSError, MetaPathError) as exc:
        roots["home_err"] = str(exc)
    for key, p, allow_create, allow_absent in (
        ("state", state_path, create_state, False),
        ("data", data_path, False, True),
        ("projects", projects_path, False, True),
    ):
        try:
            if allow_create:
                roots[f"{key}_fd"], roots[f"{key}_phys"] = open_state_dir(p, create=True)
            else:
                roots[f"{key}_fd"], roots[f"{key}_phys"] = open_dir_nofollow(p)
        except FileNotFoundError as exc:
            if not allow_absent:
                roots[f"{key}_err"] = str(exc)
        except (OSError, MetaPathError) as exc:
            roots[f"{key}_err"] = str(exc)
    return roots


def read_regular_text(name, dir_fd, limit=None, content=True, encoding="utf-8", errors="strict"):
    if not isinstance(name, str) or not name or name in (".", "..") or "/" in name or "\\" in name or "\0" in name:
        raise MetaPathError(f"invalid relative filename: {name!r}")
    fd = None
    try:
        try:
            fd = os.open(name, os.O_RDONLY | _O_NOFOLLOW | _O_NONBLOCK, dir_fd=dir_fd)
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                raise MetaPathError(f"symbolic link not allowed: {name}") from exc
            if exc.errno == errno.ENXIO:
                raise MetaPathError(f"non-regular file: {name}") from exc
            raise
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise MetaPathError(f"non-regular file: {name}")
        if not content:
            return ""
        if limit is not None and st.st_size > limit:
            raise MetaPathError(f"file exceeds byte limit ({st.st_size} > {limit}): {name}")
        chunks = []
        total = 0
        cap = (limit + 1) if limit is not None else None
        while True:
            to_read = 65536 if cap is None else min(65536, cap - total)
            if to_read <= 0:
                break
            chunk = os.read(fd, to_read)
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        raw = b"".join(chunks)
        if limit is not None and len(raw) > limit:
            raise MetaPathError(f"file exceeds byte limit ({len(raw)} > {limit}): {name}")
        return raw.decode(encoding, errors)
    finally:
        if fd is not None:
            os.close(fd)


def open_lock_fd(state_fd):
    name = ".open-loops.lock"
    try:
        st = os.lstat(name, dir_fd=state_fd)
        if not stat.S_ISREG(st.st_mode):
            raise MetaPathError("lock path must be a regular file")
    except FileNotFoundError:
        pass
    try:
        fd = os.open(name, os.O_CREAT | os.O_RDWR | _O_NOFOLLOW | _O_NONBLOCK, 0o600, dir_fd=state_fd)
    except OSError as exc:
        if exc.errno in (errno.ELOOP, errno.ENXIO):
            raise MetaPathError("lock path must be a regular file") from exc
        raise
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise MetaPathError("lock path must be a regular file")
        flags = fcntl.fcntl(fd, fcntl.F_GETFL)
        if flags & _O_NONBLOCK:
            fcntl.fcntl(fd, fcntl.F_SETFL, flags & ~_O_NONBLOCK)
        out = fd
        fd = None
        return out
    finally:
        if fd is not None:
            os.close(fd)


def validate_ledger_report(report):
    handling = report.get("handling", {}) if isinstance(report, dict) else None
    if (not isinstance(report, dict) or report.get("schema") != "fm-open-loops.v1"
            or type(report.get("generated_epoch")) is not int or not isinstance(report.get("rows"), list)
            or any(not isinstance(row, dict) or not isinstance(row.get("id"), str) for row in report["rows"])
            or not isinstance(handling, dict) or handling and (
                type(handling.get("sequence")) is not int
                or not isinstance(handling.get("actions"), dict) or not isinstance(handling.get("presentations"), dict)
                or not isinstance(handling.get("presented_at", {}), dict)
                or not isinstance(handling.get("episodes", {}), dict)
                or any(not isinstance(v, dict) for v in handling.get("episodes", {}).values())
                or not isinstance(handling.get("completed", {}), dict)
                or any(type(v) is not int for v in handling.get("completed", {}).values())
                or any(not isinstance(v, dict) for v in handling.get("presented_at", {}).values())
                or any(not isinstance(v, dict) for v in [*handling["actions"].values(),
                                                         *handling["presentations"].values()]))):
        raise ValueError("unsupported open-loop ledger")


def read_ledger_fd(state_fd):
    name = "open-loops.json"
    try:
        st = os.lstat(name, dir_fd=state_fd)
    except FileNotFoundError:
        return None
    if stat.S_ISLNK(st.st_mode):
        raise ValueError("open-loop ledger must not be a symbolic link")
    if not stat.S_ISREG(st.st_mode):
        raise ValueError("open-loop ledger must be a regular file")
    report = json.loads(read_regular_text(name, state_fd))
    validate_ledger_report(report)
    return report


def write_ledger_fd(state_fd, report, receipt=False):
    name = "open-loops.json"
    pub_st = None
    try:
        st = os.lstat(name, dir_fd=state_fd)
        if stat.S_ISLNK(st.st_mode):
            raise ValueError("open-loop ledger must not be a symbolic link")
        if receipt:
            pub_st = st
    except FileNotFoundError:
        pass
    payload = json.dumps(report).encode("utf-8")
    tmp_name = None
    fd = None
    try:
        for _ in range(32):
            cand = f".open-loops-{os.getpid()}-{os.urandom(6).hex()}.tmp"
            try:
                fd = os.open(cand, os.O_CREAT | os.O_EXCL | os.O_RDWR | _O_NOFOLLOW, 0o600, dir_fd=state_fd)
                tmp_name = cand
                break
            except FileExistsError:
                continue
        if fd is None:
            raise OSError("could not create unique ledger temp file")
        view = memoryview(payload)
        while view:
            written = os.write(fd, view)
            view = view[written:]
        os.fsync(fd)
        if pub_st is not None:
            os.utime(fd, ns=(pub_st.st_atime_ns, pub_st.st_mtime_ns))
        os.close(fd)
        fd = None
        os.rename(tmp_name, name, src_dir_fd=state_fd, dst_dir_fd=state_fd)
        tmp_name = None
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass
        if tmp_name is not None:
            try:
                os.unlink(tmp_name, dir_fd=state_fd)
            except OSError:
                pass


def probe_teardown_marker(name, state_fd):
    try:
        st = os.lstat(name, dir_fd=state_fd)
    except OSError:
        return "missing"
    if stat.S_ISLNK(st.st_mode):
        return "symlink"
    if stat.S_ISREG(st.st_mode):
        return "reg"
    return "other"


def _walk_rel_from_anchor(anchor_fd, anchor_phys, subdirs, verify_pairs=None):
    cur = os.dup(anchor_fd)
    pairs = []
    try:
        st0 = os.fstat(cur)
        pairs.append((st0.st_dev, st0.st_ino))
        if verify_pairs is not None and pairs[0] != verify_pairs[0]:
            raise MetaPathError("anchor changed during walk")
        for idx, seg in enumerate(subdirs, 1):
            nxt = _step_dir_nofollow(cur, seg)
            os.close(cur)
            cur = nxt
            st = os.fstat(cur)
            pair = (st.st_dev, st.st_ino)
            if verify_pairs is not None and (idx >= len(verify_pairs) or pair != verify_pairs[idx]):
                raise MetaPathError("intermediate directory changed during linked walk")
            pairs.append(pair)
        out = cur
        cur = None
        return out, pairs
    finally:
        if cur is not None:
            os.close(cur)


def read_linked_record(marker_name, task_id, home_fd, home_phys, state_fd, state_phys, limit):
    try:
        raw_link = os.readlink(marker_name, dir_fd=state_fd)
    except OSError:
        return ""
    if not raw_link or "\0" in raw_link or "\\" in raw_link or len(raw_link) > limit:
        return ""
    raw_parts = raw_link.split("/")
    if ".." in raw_parts:
        return ""
    anchor_fd, anchor_phys, rel_raw = state_fd, state_phys, raw_link
    if raw_link.startswith("/"):
        norm = _normalize_raw_segments(raw_link)
        phys_cand = "/" + "/".join(norm)
        # Accept literal /private/... or Darwin top-level /var, /tmp, /etc -> /private/...
        home_parts = [p for p in home_phys.split("/") if p]
        if (sys.platform == "darwin" and norm and norm[0] in _DARWIN_ROOT_LINKS
                and len(home_parts) >= 2 and home_parts[0] == "private" and home_parts[1] == norm[0]):
            phys_cand = "/" + "/".join(["private"] + norm)
        prefix = home_phys.rstrip("/") + "/"
        if not phys_cand.startswith(prefix):
            return ""
        rel_raw = phys_cand[len(prefix):]
        anchor_fd, anchor_phys = home_fd, home_phys
    segs = [s for s in rel_raw.split("/") if s and s != "."]
    if not segs or len(segs) > 16:
        return ""
    leaf = segs[-1]
    own = task_id + ".teardown-return-pending"
    if leaf.endswith(".teardown-return-pending") and leaf != own:
        return ""
    prefix = leaf.split(".", 1)[0]
    if prefix != task_id and valid_task_id(prefix):
        try:
            os.lstat(prefix + ".meta", dir_fd=state_fd)
            return ""
        except FileNotFoundError:
            pass
        except OSError:
            return ""
    fd1 = fd2 = None
    try:
        fd1, pairs1 = _walk_rel_from_anchor(anchor_fd, anchor_phys, segs[:-1])
        fd2, _ = _walk_rel_from_anchor(anchor_fd, anchor_phys, segs[:-1], verify_pairs=pairs1)
        os.close(fd1)
        fd1 = None
        real_dir = fd_realpath(fd2)
        home_prefix = home_phys.rstrip("/") + "/"
        if real_dir != home_phys.rstrip("/") and not real_dir.startswith(home_prefix):
            return ""
        return read_regular_text(leaf, fd2, limit=limit, errors="replace")
    except (OSError, ValueError, RuntimeError, MetaPathError):
        return ""
    finally:
        for fd in (fd1, fd2):
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass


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
        raise MetaPathError("git config contains unsafe include/driver/hook/worktree directive")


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
    has_home_git = False
    if checkout_fd is None and not collector.lane and h_fd is not None and repo_name in ("firstmate", collector.home.name):
        try:
            os.lstat(".git", dir_fd=h_fd)
            checkout_fd = os.dup(h_fd)
            checkout_phys = h_phys
            has_home_git = True
        except FileNotFoundError:
            has_home_git = False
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


def _copy_fd_to_file(src_fd, dst_path):
    with os.fdopen(src_fd, "rb", closefd=False) as src:
        dst_fd = os.open(dst_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        try:
            while True:
                buf = src.read(65536)
                if not buf:
                    break
                mv = memoryview(buf)
                while mv:
                    n = os.write(dst_fd, mv)
                    mv = mv[n:]
        finally:
            os.close(dst_fd)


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
        if max_bytes is None or headroom < max_bytes:
            byte_cap = headroom
        else:
            byte_cap = max_bytes
        totals = [0, 0]  # [bytes, files]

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
                                alt_fd = None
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
    allowed = []
    for base in (collector._roots.get("projects_phys"), collector._roots.get("home_phys")):
        if base:
            allowed.append(base.rstrip("/"))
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
    permitted = (
        (proj_p and cand.startswith(proj_p + "/"))
        or (home_p and (cand.startswith(home_p + "/.repair-worktrees/") or cand.startswith(home_p + "/.pool/")))
    )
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
                raise MetaPathError(f"malformed worktree .git pointer")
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

        # Mutual repo + task ownership binding (prevent sibling-worktree substitution).
        lease_owner = None
        try:
            leases_fd = _step_dir_nofollow(git_fd, "vernant-worktree-leases")
            try:
                key_hash = hashlib.sha256(("worktree:" + wt_phys).encode("utf-8")).hexdigest()[:16]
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


def readonly_custody_check(collector, item, task, allow_forge=True):
    ident = item["id"]
    repo_name = item.get("repo") or collector.home.name
    project_hint = task.get("project") if isinstance(task, dict) else None
    wt_hint = (task or {}).get("paths", {}).get("worktree", {}).get("path") if isinstance(task, dict) else None
    resolved = resolve_confined_repo(collector, repo_name, project_hint, wt_hint)
    if resolved is None:
        return None
    checkout_phys, git_fd, git_phys, git_dev, git_ino = resolved
    try:
        staged_objs = stage_copy_objects(collector, git_fd, git_dev, git_ino)
        with tempfile.TemporaryDirectory(prefix="fm-openloops-git-") as stage_root:
            os.chmod(stage_root, 0o700)
            stage_git = os.path.join(stage_root, "gitdir")
            tmp_objs = os.path.join(stage_root, "tmpobjs")
            os.mkdir(stage_git, 0o700)
            os.mkdir(tmp_objs, 0o700)
            os.mkdir(os.path.join(stage_git, "objects"), 0o700)
            os.mkdir(os.path.join(stage_git, "refs"), 0o700)
            packed = _read_packed_refs(git_fd, stage_root)

            # Validate & stage checkout HEAD (repo/default integrity ONLY, never attributed to orphans).
            co_head_raw = read_regular_text("HEAD", git_fd, limit=_REF_LINE_BYTES).strip()
            wanted = {}
            if co_head_raw.startswith("ref:"):
                co_target = co_head_raw[4:].strip()
                if not _safe_refname(co_target):
                    raise MetaPathError(f"unsafe checkout HEAD target: {co_target!r}")
                try:
                    _, co_oid = _resolve_ref_value(git_fd, packed, co_target)
                    wanted[co_target] = co_oid
                    _write_staged_ref(stage_git, "HEAD", f"ref: {co_target}")
                except FileNotFoundError as exc:
                    raise MetaPathError(f"missing checkout HEAD target: {co_target!r}") from exc
            elif _OID_RE.fullmatch(co_head_raw):
                _write_staged_ref(stage_git, "HEAD", co_head_raw)
            else:
                raise MetaPathError(f"malformed checkout HEAD: {co_head_raw!r}")

            # Stage refs/remotes/origin/HEAD (if present) and base branches cleanly.
            origin_head_target = None
            try:
                oh_target, oh_oid = _resolve_ref_value(git_fd, packed, "refs/remotes/origin/HEAD")
                if oh_target:
                    if not oh_target.startswith("refs/remotes/origin/"):
                        raise MetaPathError(f"unsafe origin/HEAD target: {oh_target!r}")
                    origin_head_target = oh_target
                    wanted[oh_target] = oh_oid
                    _write_staged_ref(stage_git, "refs/remotes/origin/HEAD", f"ref: {oh_target}")
                else:
                    wanted["refs/remotes/origin/HEAD"] = oh_oid
            except FileNotFoundError:
                pass
            for std_ref in ("refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master"):
                if std_ref not in wanted:
                    try:
                        _, oid = _resolve_ref_value(git_fd, packed, std_ref)
                        wanted[std_ref] = oid
                    except FileNotFoundError:
                        pass

            # Task custody, anchor, and archive refs ONLY.
            loose_task = {}
            _collect_loose_refs_under(git_fd, ["refs", "fm", "custody", ident], loose_task)
            _collect_loose_refs_under(git_fd, ["refs", "fm", "anchor"], loose_task)
            _collect_loose_refs_under(git_fd, ["refs", "heads", "archive"], loose_task)
            task_refs = {}
            for source_map in (packed, loose_task):
                for rname, roid in source_map.items():
                    if (rname.startswith(f"refs/fm/custody/{ident}/")
                            or rname.startswith(f"refs/fm/anchor/{ident}-")
                            or rname.startswith(f"refs/heads/archive/{ident}-")):
                        task_refs[rname] = roid
                        wanted[rname] = roid

            # Retained confined worktree HEAD (optional, only if task record exists and passes mutual binding).
            wt_head_path = None
            wt_head_oid = None
            wt_branch = None
            raw_wt = (task or {}).get("paths", {}).get("worktree", {}).get("path") if isinstance(task, dict) else None
            if raw_wt:
                wt_phys, wt_ref, wt_oid = _resolve_owned_worktree(collector, raw_wt, ident, git_fd, git_phys, git_dev, git_ino)
                wt_head_path = wt_phys
                if wt_ref:
                    wt_branch = wt_ref[len("refs/heads/"):] if wt_ref.startswith("refs/heads/") else wt_ref
                    try:
                        _, wt_oid = _resolve_ref_value(git_fd, packed, wt_ref)
                    except FileNotFoundError as exc:
                        raise MetaPathError(f"missing worktree HEAD target: {wt_ref!r}") from exc
                wt_head_oid = wt_oid
                wanted[f"refs/fm/custody-wt/{ident}"] = wt_oid

            with open(os.path.join(stage_git, "config"), "w", encoding="utf-8") as fh:
                fh.write("[core]\n\trepositoryformatversion = 0\n\tbare = false\n")
            if wanted:
                pr_lines = [f"{oid} {ref}\n" for ref, oid in sorted(wanted.items())]
                with open(os.path.join(stage_git, "packed-refs"), "w", encoding="utf-8") as fh:
                    fh.writelines(pr_lines)

            if not task_refs and wt_head_oid is None:
                return None

            env = stripped_git_env(stage_git, tmp_objs, staged_objs)
            # Determine default base ref identically to Collector.default_ref.
            mode = (task.get("mode") if isinstance(task, dict) else None) or item.get("mode")
            base_candidates = (
                ([origin_head_target.replace("refs/remotes/origin/", "refs/heads/", 1)] if origin_head_target else [])
                + ["refs/heads/main", "refs/heads/master"]
            ) if mode == "local-only" else (
                ([origin_head_target] if origin_head_target else ["refs/remotes/origin/HEAD"])
                + ["refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master"]
            )
            base_ref = base_commit = base_tree = None
            for cand in dict.fromkeys(base_candidates):
                rv = _git(stage_git, env, "rev-parse", "--verify", "--quiet", cand + "^{commit}")
                if rv.returncode == 0:
                    tv = _git(stage_git, env, "rev-parse", "--verify", "--quiet", cand + "^{tree}")
                    if tv.returncode == 0:
                        base_ref = cand
                        base_commit = rv.stdout.splitlines()[0].strip()
                        base_tree = tv.stdout.splitlines()[0].strip()
                        break
            if base_ref is None:
                raise MetaPathError("default branch is unknown")

            held_refs = []
            for rname, oid in sorted(task_refs.items()):
                if not _is_landed(stage_git, env, oid, base_commit, base_tree):
                    held_refs.append((rname, oid))

            wt_unlanded = False
            if wt_head_oid is not None and not _is_landed(stage_git, env, wt_head_oid, base_commit, base_tree):
                wt_unlanded = True

            if not held_refs and not wt_unlanded:
                return None

            # Evaluate PR coverage (open self.prs / recorded merged self.pr_state).
            pr_urls = set()
            for u in [item.get("pr_url"), *(item.get("links") or []), (task or {}).get("pr", {}).get("url")]:
                if isinstance(u, str) and u:
                    pr_urls.add(u)
            branches = {f"fm/{ident}", ident}
            if wt_branch:
                branches.add(wt_branch)
            if isinstance(task, dict) and isinstance(task.get("branch"), str) and task["branch"]:
                branches.add(task["branch"])
            candidate_prs = []
            seen_urls = set()
            for u in sorted(pr_urls):
                pr_obj = collector.prs.get(u)
                if pr_obj is None and allow_forge:
                    pr_obj = collector.pr_state(u)
                if pr_obj and pr_obj.get("html_url") not in seen_urls:
                    seen_urls.add(pr_obj.get("html_url"))
                    candidate_prs.append(pr_obj)
            for pr_obj in list(collector.prs.values()):
                if not isinstance(pr_obj, dict):
                    continue
                if pr_obj.get("html_url") in seen_urls:
                    continue
                if collector.owns_pr(pr_obj) and ((pr_obj.get("head") or {}).get("ref") in branches):
                    seen_urls.add(pr_obj.get("html_url"))
                    candidate_prs.append(pr_obj)

            pr_heads = []
            coverage_note = ""
            for pr_obj in candidate_prs:
                if not (pr_obj.get("merged_at") or pr_obj.get("state") == "open"):
                    continue
                p_sha = (pr_obj.get("head") or {}).get("sha")
                if not p_sha or not _OID_RE.fullmatch(str(p_sha)):
                    continue
                chk = _git(stage_git, env, "rev-parse", "--verify", "--quiet", p_sha + "^{commit}")
                if chk.returncode != 0:
                    collector.missing_heads[ident] = str(p_sha)
                    coverage_note = f"; PR head {str(p_sha)[:8]} is not in this copy, so PR coverage was not applied"
                else:
                    ptree = _git(stage_git, env, "rev-parse", "--verify", "--quiet", p_sha + "^{tree}")
                    if ptree.returncode != 0 or not ptree.stdout.splitlines():
                        raise MetaPathError(f"missing PR head tree for {p_sha}")
                    pr_heads.append((chk.stdout.splitlines()[0].strip(), ptree.stdout.splitlines()[0].strip()))

            def covered_by_prs(tip_oid, commit_list):
                if not pr_heads:
                    return commit_list
                rem = list(commit_list)
                for p_oid, p_tree in pr_heads:
                    if _is_landed(stage_git, env, tip_oid, p_oid, p_tree):
                        return []
                    diff = _git(stage_git, env, "rev-list", "--reverse", "--cherry-pick", "--right-only",
                                "--no-merges", f"{p_oid}...{tip_oid}")
                    if diff.returncode == 0:
                        uncov = set(diff.stdout.splitlines())
                        rem = [c for c in rem if c in uncov]
                return rem

            pending_wt = []
            if wt_unlanded:
                rl = _git(stage_git, env, "rev-list", "--reverse", "--cherry-pick", "--right-only",
                          "--no-merges", f"{base_commit}...{wt_head_oid}")
                raw_wt_commits = rl.stdout.splitlines() if rl.returncode == 0 else [wt_head_oid]
                pending_wt = covered_by_prs(wt_head_oid, raw_wt_commits or [wt_head_oid])

            remaining_held = []
            unlanded_custody_commits = []
            for rname, oid in held_refs:
                rl = _git(stage_git, env, "rev-list", "--reverse", "--cherry-pick", "--right-only",
                          "--no-merges", f"{base_commit}...{oid}")
                raw_c = rl.stdout.splitlines() if rl.returncode == 0 else [oid]
                rem_c = covered_by_prs(oid, raw_c or [oid])
                if rem_c:
                    remaining_held.append((rname, oid))
                    unlanded_custody_commits.extend(rem_c)

            if not pending_wt and not remaining_held:
                return None

            listed = list(dict.fromkeys(pending_wt + unlanded_custody_commits + [oid for _, oid in remaining_held]))
            ct_done = _git(stage_git, env, "show", "-s", "--format=%ct", *listed)
            epochs = [int(x) for x in ct_done.stdout.splitlines() if x.strip().isdigit()]
            oldest = min(epochs) if epochs else None
            newest_oid = (pending_wt or listed)[-1]
            sub_done = _git(stage_git, env, "show", "-s", "--format=%s", newest_oid)
            title = sub_done.stdout.splitlines()[0].strip() if sub_done.stdout else ""
            if pending_wt:
                evidence = f"{len(pending_wt)} commit(s) not on {base_ref}{coverage_note}; newest: {title}"
            else:
                evidence = f"{len(remaining_held)} custody tip(s) not on {base_ref}{coverage_note}; newest: {title}"
            if remaining_held:
                evidence += f"; held in custody by {len(remaining_held)} ref(s)"
            custody_fp = hashlib.sha256(
                json.dumps("\n".join(sorted(f"{r} {s}" for r, s in task_refs.items())), sort_keys=True).encode()
            ).hexdigest()
            commits_fp = hashlib.sha256(json.dumps(listed, sort_keys=True).encode()).hexdigest()
            source = {
                "home": collector._roots.get("home_phys") or str(collector.home),
                "state": collector._roots.get("state_phys") or str(collector.state),
                "data": collector._roots.get("data_phys") or str(collector.data),
                "config": str(collector.config),
                "task": ident,
                "generation": None,
                "kind": "commits",
                "worktree": wt_head_path or checkout_phys,
                "head": wt_head_oid,
                "copy_path": raw_wt,
                "copy_present": bool(wt_head_oid),
                "mode": mode,
                "base": base_ref,
                "base_commit": base_commit,
                "commits": commits_fp,
                "custody": custody_fp,
            }
            return {
                "oldest": oldest,
                "evidence": evidence,
                "source": source,
            }
    finally:
        os.close(git_fd)


def is_backlog_captain_hold(row):
    source = row.get("source")
    if isinstance(source, dict) and "kind" in source:
        return source.get("kind") == "captain_hold"
    if isinstance(row.get("opening"), dict):
        return False
    return (row.get("category") == "unanswered_question"
            and str(row.get("subject", "")).endswith(":captain-hold")
            and row.get("owner") == "captain")


def _literal_phys_candidate(raw_path):
    segs = _normalize_raw_segments(raw_path)
    cand = "/" + "/".join(segs)
    if sys.platform == "darwin" and segs and segs[0] in _DARWIN_ROOT_LINKS:
        return cand, "/" + "/".join(["private"] + segs)
    return cand, None


def same_pinned_path(raw_path, phys_path):
    try:
        c1, c2 = _literal_phys_candidate(raw_path)
    except MetaPathError:
        return False
    target = phys_path.rstrip("/") or "/"
    return c1 == target or (c2 is not None and c2 == target)


def live_task_generations_fd(state_fd, spawn_gen_fn):
    generations = {}
    try:
        for name in os.listdir(state_fd):
            if name.startswith(".") or not name.endswith(".meta"):
                continue
            ident = name[:-len(".meta")]
            if not valid_task_id(ident):
                return None
            text = read_regular_text(name, state_fd, limit=_REF_LINE_BYTES * 64)
            generations[ident] = spawn_gen_fn(text)
    except (OSError, ValueError, UnicodeDecodeError):
        return None
    return generations


def verify_cached_home_input(state, data, home, now, max_age, shape_ok_fn, spawn_gen_fn):
    roots = pin_collector_roots(home, state, data, os.path.join(str(home), "projects"), create_state=False)
    try:
        if roots["home_err"] or roots["state_err"] or roots["state_fd"] is None or roots["data_err"]:
            return None
        try:
            raw = read_regular_text(".home-input.json", roots["state_fd"])
            snap = json.loads(raw)
        except (OSError, ValueError, UnicodeDecodeError):
            return None
        if not isinstance(snap, dict) or snap.get("schema") != "fm-fleet-home-input.v1":
            return None
        fm_home = snap.get("fm_home")
        if not isinstance(fm_home, str) or not fm_home or not same_pinned_path(fm_home, roots["home_phys"]):
            return None
        generated_epoch = snap.get("generated_epoch")
        if type(generated_epoch) is not int:
            return None
        age = now - generated_epoch
        if age < 0 or age > max_age:
            return None
        backlog = snap.get("backlog")
        tasks = snap.get("tasks")
        if not isinstance(backlog, dict) or not isinstance(backlog.get("present"), bool) \
                or not isinstance(backlog.get("records"), list):
            return None
        if not backlog["present"] and roots["data_fd"] is not None:
            try:
                os.lstat("backlog.md", dir_fd=roots["data_fd"])
                return None
            except FileNotFoundError:
                pass
            except OSError:
                return None
        if not shape_ok_fn(snap):
            return None
        backlog_path = backlog.get("path")
        if not isinstance(backlog_path, str) or not backlog_path:
            return None
        data_phys = roots["data_phys"]
        if data_phys is None:
            try:
                c1, c2 = _literal_phys_candidate(os.path.join(roots["home_phys"], "data"))
                data_phys = c2 if (c2 and os.path.isdir(c2)) else c1
                if os.path.abspath(str(data)) != os.path.abspath(os.path.join(str(home), "data")):
                    d1, d2 = _literal_phys_candidate(data)
                    data_phys = d2 if (d2 and os.path.isdir(d2)) else d1
            except MetaPathError:
                return None
        if not same_pinned_path(backlog_path, os.path.join(data_phys, "backlog.md")):
            return None
        generations = live_task_generations_fd(roots["state_fd"], spawn_gen_fn)
        if generations is None or len(generations) != len(tasks) \
                or generations != {task["id"]: task.get("spawn_gen") or "" for task in tasks}:
            return None
        return snap
    finally:
        close_roots(roots)


def read_regular_path_text(path):
    p = str(path)
    segs = _normalize_raw_segments(p)
    if not segs:
        raise MetaPathError(f"invalid file path: {path!r}")
    parent = os.path.dirname(p.rstrip("/")) or "/"
    pfd, _ = open_dir_nofollow(parent)
    try:
        return read_regular_text(segs[-1], pfd)
    finally:
        os.close(pfd)


def read_backlog_only_snapshot(collector, bin_dir, err):
    if collector._roots.get("home_err") or collector._roots.get("data_err") or collector._roots.get("state_fd") is not None:
        raise err
    collector.degraded.append(f"fleet snapshot: {str(err)[:160]}")
    collector.snapshot_backlog_complete = False
    collector.tasks = []
    collector.direct_reports = []
    bo = json.loads(collector.run([bin_dir / "fm-fleet-snapshot.sh", "--backlog-only"]))
    if not isinstance(bo, dict) or bo.get("schema") != "fm-fleet-backlog.v1":
        raise ValueError("unsupported backlog snapshot") from err
    if bo["backlog"].get("present") is False:
        raise ValueError("backlog is unavailable") from err
    recs = bo["backlog"]["records"]
    collector.backlog = [r for r in recs if r.get("structured")]
    collector.degraded.extend("unstructured backlog row: " + str(r.get("raw", ""))[:100]
                            for r in recs if not r.get("structured") and r.get("state") != "done")


def load_reply_records(sfd, read_fields_fn):
    grouped = {}
    if sfd is None:
        return grouped
    try:
        pr_fd = _step_dir_nofollow(sfd, "pending-replies")
    except (FileNotFoundError, MetaPathError):
        return grouped
    try:
        for name in sorted(os.listdir(pr_fd)):
            if re.fullmatch(r"[a-fA-F0-9]{16}", name):
                try:
                    rec = read_fields_fn(name, dir_fd=pr_fd)
                    grouped.setdefault(rec.get("task_id"), []).append(rec)
                except (OSError, MetaPathError, UnicodeDecodeError):
                    continue
    finally:
        os.close(pr_fd)
    return grouped


def collect_backlog_rows(collector, epoch_fn, dt_utc_today, local_only=False):
    by_id = {t["id"]: t for t in collector.tasks}
    dispatched = {p.name.rsplit(".", 1)[0] for p in collector.state_files if p.name.endswith((".meta", ".status"))}
    sfd = collector._roots.get("state_fd")
    for record in collector.backlog:
        since = epoch_fn(record.get("since"))
        ident = record["id"]
        if record["state"] == "in_flight":
            held = collector._emit_captain_hold(record)
            reason = None
            if collector._roots.get("state_err") or sfd is None:
                reason = f"unreadable state/{ident}.meta ({collector._roots.get('state_err') or 'state unavailable'})"
            else:
                try:
                    read_regular_text(safe_state_name(ident, ".meta"), sfd, content=False)
                except FileNotFoundError:
                    reason = f"in_flight without state/{ident}.meta"
                except MetaPathError as error:
                    msg = str(error)
                    if "symbolic link" in msg or "non-regular" in msg:
                        reason = f"non-regular state/{ident}.meta ({msg})"
                    else:
                        collector.degraded.append(f"backlog metadata {ident}: {msg[:120]}")
                        reason = f"unreadable state/{ident}.meta ({msg})"
                except OSError as error:
                    msg = error.strerror or str(error)
                    collector.degraded.append(f"backlog metadata {ident}: {msg[:120]}")
                    reason = f"unreadable state/{ident}.meta ({msg})"
            if reason is not None:
                collector.invalid_meta_subjects.add(ident)
                if not held:
                    collector.add("orphan_in_flight", ident,
                                  "reconcile the in-flight item against live state or retire/re-queue it in the backlog",
                                  since, evidence=reason)
                if (record.get("kind") or "ship") == "ship" and not record.get("captain_drop"):
                    collector._invalid_ship_targets.append((record, by_id.get(ident)))
        elif record["state"] == "queued":
            held = collector._emit_captain_hold(record)
            if (not local_only and not held and not record.get("hold_kind")
                    and not record.get("unresolved_blocker_ids")
                    and (not record.get("hold_until") or record["hold_until"] <= dt_utc_today)):
                selected = ident in by_id or ident in dispatched
                collector.add("ready_not_started", ident,
                              "dispatch the dependency-cleared work" if selected
                              else "informational: queued and not selected for dispatch",
                              since, informational=not selected)
    if not local_only:
        collector.backlog_verified = collector.snapshot_backlog_complete


def confined_repo_slugs(collector, gh_pr_re, gh_origin_re, is_local_fn, src_errors):
    paths = {t["project"] for t in collector.tasks
             if t.get("project") and t.get("id") not in collector.invalid_meta_subjects}
    if collector._roots.get("projects_err"):
        collector.degraded.append(f"projects inventory: {collector._roots['projects_err']}")
    if not collector.lane:
        hfd = collector._roots.get("home_fd")
        if hfd is not None:
            try:
                os.lstat(".git", dir_fd=hfd)
                paths.add(collector._roots["home_phys"])
            except OSError:
                pass
        children, proj_err = confined_projects_children(collector._roots.get("projects_fd"))
        paths |= {p for _, p in children}
        for p, err in proj_err:
            collector.degraded.append(f"project origin {p}: {err}")
    invalid_paths = {}
    for record, task in collector._invalid_ship_targets:
        try:
            res = resolve_confined_repo(collector, record.get("repo") or collector.home.name)
            if res is not None:
                cphys, gfd, _, _, _ = res
                os.close(gfd)
                paths.add(cphys)
                invalid_paths.setdefault(cphys, set()).add(record["id"])
                if isinstance(task, dict) and isinstance(task.get("branch"), str) and task["branch"]:
                    invalid_paths[cphys].add(task["branch"])
        except src_errors:
            pass
    slugs = set()
    for url in collector.owned_urls:
        m = gh_pr_re.fullmatch(url)
        if m:
            slugs.add(m[1])
    for task in collector.tasks:
        url = task["pr"].get("url")
        if not url:
            continue
        m = gh_pr_re.fullmatch(url)
        if m:
            slugs.add(m[1])
        else:
            collector.pr_state(url)
    for path in sorted(paths):
        origin = collector.source("project origin " + path, collector.repo_origin, path)
        if not origin:
            continue
        m = gh_origin_re.fullmatch(origin)
        if m:
            slugs.add(m[1])
            collector.owned_branches.update(
                (m[1].casefold(), t["branch"]) for t in collector.tasks
                if t.get("project") == path and t.get("branch") and t.get("id") not in collector.invalid_meta_subjects)
            for ident in invalid_paths.get(path, ()):
                collector.owned_branches.add((m[1].casefold(), ident if "/" in ident else f"fm/{ident}"))
        elif is_local_fn(origin):
            collector.add("coverage", "no forge coverage: " + Path(path).name,
                          "none: this project's origin is a local path, so it has no forge pull requests to collect",
                          None, evidence=f"{path}: local origin {origin}", informational=True)
        else:
            collector.add("coverage", "no forge coverage: " + Path(path).name,
                          "none: this project's origin is not GitHub, so its pull requests are outside this ledger's scope",
                          None, evidence=f"{path}: unsupported non-GitHub origin {origin}", informational=True)
    return sorted(slugs)


def apply_hold_last(collector, reason, read_ledger_fn):
    collector.stale_reason = reason
    verified = collector.backlog_verified
    collector.rows = {}
    collector.degraded = []
    collector.invalid_meta_subjects = set()
    collector._invalid_ship_targets = []
    collector.backlog_rows(local_only=True)
    collector.invalid_ship_custody_rows(allow_forge=False)
    collector.backlog_verified = verified
    local_rows = {rid: row for rid, row in collector.rows.items()
                  if row.get("category") in ("orphan_in_flight", "unlanded_commit")
                  or is_backlog_captain_hold(row)}
    local_ids = set(local_rows)
    collector.rows = {}
    collector.degraded = []
    sfd = collector._roots.get("state_fd")
    if collector._roots.get("state_err") or sfd is None:
        previous = None
    else:
        try:
            previous = read_ledger_fn(sfd)
        except (OSError, ValueError):
            previous = None
    if previous is None:
        collector.rows.update(local_rows)
        collector.degraded.append(reason)
        collector.add("coverage", "ledger degraded", "restore the unreadable sources and rerun the reconciler",
                      None, evidence=reason)
        return
    collector.stale_generated = previous["generated_epoch"]
    for row in previous["rows"]:
        if not isinstance(row, dict) or not isinstance(row.get("id"), str) or row.get("subject") == "ledger stale":
            continue
        if collector._row_obsolete(row, local_ids):
            continue
        collector.rows[row["id"]] = dict(row, stale=True)
    for rid, row in local_rows.items():
        collector.rows.setdefault(rid, row)
    collector.add("coverage", "ledger stale", "wait for the GitHub quota window to reset; the next run refreshes every row",
                  None, evidence=reason, informational=True)


def cli_stage_metas(state_dir, stage_dir, home_dir=""):
    if home_dir:
        hfd, _ = open_dir_nofollow(home_dir)
        os.close(hfd)
    sfd = None
    try:
        sfd, _ = open_dir_nofollow(state_dir)
    except FileNotFoundError:
        segs = _normalize_raw_segments(state_dir)
        parent = os.path.dirname(str(state_dir).rstrip("/")) or "/"
        if segs:
            pfd, _ = open_dir_nofollow(parent)
            os.close(pfd)
        print("missing")
        return 0
    try:
        st = os.fstat(sfd)
        ident_str = f"{st.st_dev}:{st.st_ino}"
        for name in sorted(os.listdir(sfd)):
            if name.startswith(".") or not name.endswith(".meta"):
                continue
            ident = name[:-len(".meta")]
            if not valid_task_id(ident):
                continue
            mfd = None
            try:
                mfd = os.open(name, os.O_RDONLY | _O_NOFOLLOW | _O_NONBLOCK, dir_fd=sfd)
                mst = os.fstat(mfd)
                if not stat.S_ISREG(mst.st_mode):
                    continue
                _copy_fd_to_file(mfd, os.path.join(stage_dir, name))
            except OSError:
                continue
            finally:
                if mfd is not None:
                    os.close(mfd)
        print(ident_str)
        return 0
    finally:
        os.close(sfd)


def _last_spawn_gen(text):
    val = ""
    for line in text.splitlines():
        if line.startswith("spawn_gen="):
            val = line[len("spawn_gen="):]
    return val


def cli_validate_meta(state_dir, expected_ident, captured_meta, ident):
    if not valid_task_id(ident) or not expected_ident or ":" not in expected_ident:
        return 2
    parts = expected_ident.split(":", 1)
    if not (parts[0].isdigit() and parts[1].isdigit()):
        return 2
    exp_pair = (int(parts[0]), int(parts[1]))
    try:
        sfd, _ = open_dir_nofollow(state_dir)
    except (OSError, MetaPathError):
        return 2
    try:
        st = os.fstat(sfd)
        if (st.st_dev, st.st_ino) != exp_pair:
            return 2
        mname = safe_state_name(ident, ".meta")
        cur_txt = read_regular_text(mname, sfd, errors="surrogateescape")
    except (OSError, MetaPathError):
        return 2
    finally:
        os.close(sfd)
    cap_txt = Path(captured_meta).read_text(encoding="utf-8", errors="surrogateescape")
    cap_gen = _last_spawn_gen(cap_txt)
    if cap_gen:
        return 0 if _last_spawn_gen(cur_txt) == cap_gen else 1
    return 0 if cur_txt == cap_txt else 1


def cli_read_backlog(home_dir, data_dir, out_file):
    if home_dir:
        hfd, _ = open_dir_nofollow(home_dir)
        os.close(hfd)
    dfd = None
    try:
        dfd, _ = open_dir_nofollow(data_dir)
    except FileNotFoundError:
        segs = _normalize_raw_segments(data_dir)
        parent = os.path.dirname(str(data_dir).rstrip("/")) or "/"
        if segs:
            pfd, _ = open_dir_nofollow(parent)
            os.close(pfd)
        return 3
    try:
        txt = read_regular_text("backlog.md", dfd, errors="surrogateescape")
    except FileNotFoundError:
        return 3
    finally:
        os.close(dfd)
    with open(out_file, "w", encoding="utf-8", errors="surrogateescape") as fh:
        fh.write(txt)
    return 0


def _cli_main(argv):
    cmd = argv[1] if len(argv) > 1 else ""
    try:
        if cmd == "stage-metas" and len(argv) in (4, 5):
            return cli_stage_metas(argv[2], argv[3], argv[4] if len(argv) == 5 else "")
        if cmd == "validate-meta" and len(argv) == 6:
            return cli_validate_meta(argv[2], argv[3], argv[4], argv[5])
        if cmd == "read-backlog" and len(argv) == 5:
            return cli_read_backlog(argv[2], argv[3], argv[4])
        print("usage: fm_open_loops_meta.py <stage-metas|validate-meta|read-backlog> ...", file=sys.stderr)
        return 2
    except (OSError, MetaPathError, ValueError) as exc:
        print(f"fm-open-loops-meta: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(_cli_main(sys.argv))
