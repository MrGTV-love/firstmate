#!/usr/bin/env python3
"""Confined metadata, descriptor pinning, ledger I/O, and snapshot CLI helpers."""
import errno
import fcntl
import json
import os
from pathlib import Path
import re
import stat
import sys

_O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
_O_NONBLOCK = getattr(os, "O_NONBLOCK", 0)
_DARWIN_ROOT_LINKS = ("etc", "tmp", "var")
_SAFE_ENV_KEYS = ("PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TZ")
_OID_RE = re.compile(r"^[0-9a-f]{40}(?:[0-9a-f]{24})?$")
_REF_LINE_BYTES = 4096


class MetaPathError(ValueError):
    """Raised when a metadata path, identifier, or repository violates confinement."""


def valid_task_id(ident):
    return (isinstance(ident, str) and bool(ident) and ident not in (".", "..")
            and not ident.startswith(".") and "/" not in ident and "\\" not in ident and "\0" not in ident
            and not any(0xD800 <= ord(ch) <= 0xDFFF for ch in ident))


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
            snap = json.loads(read_regular_text(".home-input.json", roots["state_fd"]))
        except (OSError, ValueError, UnicodeDecodeError):
            return None
        if not isinstance(snap, dict) or snap.get("schema") != "fm-fleet-home-input.v1":
            return None
        fm_home = snap.get("fm_home")
        if not isinstance(fm_home, str) or not fm_home or not same_pinned_path(fm_home, roots["home_phys"]):
            return None
        generated_epoch = snap.get("generated_epoch")
        if type(generated_epoch) is not int or not (0 <= now - generated_epoch <= max_age):
            return None
        backlog, tasks = snap.get("backlog"), snap.get("tasks")
        if not isinstance(backlog, dict) or not isinstance(backlog.get("present"), bool) or not isinstance(backlog.get("records"), list):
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
        if generations is None or len(generations) != len(tasks) or generations != {t["id"]: t.get("spawn_gen") or "" for t in tasks}:
            return None
        return snap
    finally:
        close_roots(roots)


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


def _has_repo_candidates(collector):
    if collector._roots.get("projects_err") or collector._roots.get("home_err"):
        return True
    hfd = collector._roots.get("home_fd")
    if hfd is not None:
        try:
            os.lstat(".git", dir_fd=hfd)
            return True
        except OSError:
            pass
    pfd = collector._roots.get("projects_fd")
    if pfd is not None:
        try:
            if any(not n.startswith(".") for n in os.listdir(pfd)):
                return True
        except OSError:
            return True
    return any(isinstance(t, dict) and t.get("project") for t in collector.tasks)


def _load_extensions():
    here = Path(__file__).resolve().parent
    ns = globals()
    ns["_META"] = ns
    exts = [here / "fm_open_loops_git.py", here / "fm_open_loops_custody.py"]
    if all(p.is_file() for p in exts):
        for fpath in exts:
            exec(compile(fpath.read_text(encoding="utf-8"), str(fpath), "exec"), ns)
        return
    # Standalone 5-file copies omit optional git/custody extensions; fail closed only if repos exist.
    def confined_repo_origin(path):
        raise MetaPathError("custody git extension unavailable (fm_open_loops_git.py)")
    def confined_repo_slugs(collector, gh_pr_re, gh_origin_re, is_local_fn, src_errors):
        if _has_repo_candidates(collector):
            collector.degraded.append("projects inventory: custody extension missing")
        slugs = set()
        for url in [*collector.owned_urls, *(t["pr"].get("url") for t in collector.tasks)]:
            m = gh_pr_re.fullmatch(url) if url else None
            if m:
                slugs.add(m[1])
            elif url:
                collector.pr_state(url)
        return sorted(slugs)
    def readonly_custody_check(collector, item, task, allow_forge=True):
        wt = (task or {}).get("paths", {}).get("worktree", {}).get("path") if isinstance(task, dict) else None
        proj = task.get("project") if isinstance(task, dict) else None
        if not wt and not proj and not _has_repo_candidates(collector):
            return None
        raise MetaPathError("custody extension unavailable (fm_open_loops_custody.py)")
    ns["confined_repo_origin"] = confined_repo_origin
    ns["confined_repo_slugs"] = confined_repo_slugs
    ns["readonly_custody_check"] = readonly_custody_check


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
elif not globals().get("_FM_META_BASE_ONLY"):
    _load_extensions()
