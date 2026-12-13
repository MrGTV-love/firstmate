#!/usr/bin/python3 -IB
"""Deterministic readiness, custody, and verification gate for Rows 1-3 design gates.

Usage:
  fm-guard-readiness.py check --record-dir DIR --repo-dir REPO --base SHA --head SHA
      [--scope SCOPE] [--eval-scope SCOPE] [--hook-scope SCOPE] [--require-scope]
      [--config-file PATH] [--derived-author-families CSV] [--meta-file PATH]
      [--seal-file PATH] [--state-dir DIR] [--task-id ID] [--require-seal] [--pre-push]
      [--trusted-eval-receipt PATH] [--expect-eval-run ID] [--eval-custody-dir DIR]
      [--eval-checker-sha256 HEX] [--freeze-snapshot PATH] [--pr-url URL]
      [--base-tip SHA] [--snapshot-nonce NONCE] [--live-data-dir DIR]
      [--auto] [--json]
  fm-guard-readiness.py check-worktree --repo-dir REPO --base REF [--head REF]
      [--pushed-ref REF] [--pushed-branch NAME] [--remote-ref REF]
      [--remote-name NAME] [--remote-url URL] [--record-dir DIR]
      [--task-id ID] [--state-dir DIR] [--home DIR] [--config-file PATH]
      [--repair-lane] [--json]
  fm-guard-readiness.py classify-diff --repo-dir REPO --base SHA --head SHA [--json]
  fm-guard-readiness.py classify-intake --brief PATH [--contract PATH]
      [--repo-dir REPO] [--owned-path PATH]...
      [--reconcile --task-id ID --guard-scope SCOPE --eval-scope SCOPE --hook-scope SCOPE]
      [--json]
  fm-guard-readiness.py run-pre-code-check --task-id ID --record-dir DIR --repo-dir REPO
      --base SHA [--head REF] [--state-dir DIR] [--config-dir DIR]
      [--author-models CSV] [--model MODEL] [--round N]
      [--eval-custody-dir DIR] [--eval-checker-sha256 HEX] [--json]
  fm-guard-readiness.py run-eval --task-id ID --record-dir DIR --repo-dir REPO
      --head SHA [--base SHA] [--config-dir DIR] [--state-dir DIR]
      --candidate-cmd CMD [--config-id CFG] [--run-id RUN]
      [--eval-custody-dir DIR] [--eval-checker-sha256 HEX] [--json]
  fm-guard-readiness.py check-repo-governed --repo-dir REPO --ref REF [--ref REF...] [--json]
  fm-guard-readiness.py resolve-engine --repo-dir REPO [--primary-top DIR]
  fm-guard-readiness.py local-merge-land --repo-dir REPO --home DIR --state-dir DIR
      --task-id ID --branch BRANCH --default-branch DEFAULT [--repair-lane] [--json]

Exit codes:
  0  ready / passed (or out of scope under --auto)
  1  blocked, refused, or unreadable/malformed evidence
  2  usage, removed flag/subcommand, caller provenance failure, or invalid CLI input
"""
import argparse
import ctypes
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import stat
import struct
import sys
import sysconfig
import zlib

ENGINE_POLICY_VERSION = 2
MIN_PYTHON_VERSION = (3, 9)
MAX_REPO_TREE_ENTRIES = 100000
BIN = Path(__file__).resolve().parent
TRIGGERS_JSON = BIN.parent / ".agents" / "skills" / "agent-skill-trigger-index" / "triggers.json"
DEFAULT_GUARD_DESIGN_SKILL = Path.home() / ".agents" / "skills" / "guard-design" / "SKILL.md"
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_SHA_RE = re.compile(r"^[0-9a-f]{40}$|^[0-9a-f]{64}$")
ID_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.-]*$")
LOCATION_RE = re.compile(r"^([^:\s][^:]*)::([A-Za-z_][A-Za-z0-9_]*)$")
PR_URL_RE = re.compile(r"^https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/pull/([1-9][0-9]*)/?$")
VALID_SCOPES = {"strict", "standard", "exempt-p12"}
VALID_EVAL_HOOK_SCOPES = {"strict", "standard"}
VALID_FAULT_KINDS = {"absent", "unreadable", "failed", "stale", "malformed", "forged"}
VALID_VERDICTS = {"PASS", "PASS WITH NOTES"}
HOOK_MODES_REQ = ("intended_event", "nearby_non_event", "failure_and_interruption", "repeat_and_composition", "cost_and_side_effects")
ROUTINE_REGISTRY_FIELDS = frozenset({"sites", "test", "layer_note", "telemetry_note", "fail_direction_note", "budget_reason", "remedy_verified", "emitters", "version"})
HOOK_MANIFEST_EXACT = frozenset({
    ".claude/settings.json",
    ".claude/settings.local.json",
    ".agents/hooks.json",
    ".codex/hooks.json",
    ".cursor/hooks.json",
    ".gemini/settings.json",
    ".pre-commit-config.yaml",
    ".pre-commit-config.yml",
    ".pre-commit-hooks.yaml",
})
HOOK_MANIFEST_RE = (
    re.compile(r"^\.claude/mods/.+/hooks/hooks\.json$"),
    re.compile(r"^\.grok/hooks/[^/]+\.json$"),
)
TRUSTED_OFFICIAL_CHECKOUT_SHAS = frozenset({
    "11bd71901bbe5b1630ceea73d27597364c9af683",
    "08eba0b27e820071cde6df949e0beb9ba4906955",
    "1af3b93b6815bc44a9784bd300feb67ff0d1eeb3",
})
FROZEN_STDLIB_39_TO_314 = frozenset({
    "__future__", "_abc", "_aix_support", "_android_support", "_apple_support", "_ast",
    "_asyncio", "_bisect", "_blake2", "_bootsubprocess", "_bz2", "_codecs", "_codecs_cn",
    "_codecs_hk", "_codecs_iso2022", "_codecs_jp", "_codecs_kr", "_codecs_tw", "_collections",
    "_collections_abc", "_colorize", "_compat_pickle", "_compression", "_contextvars", "_crypt",
    "_csv", "_ctypes", "_curses", "_curses_panel", "_datetime", "_dbm", "_decimal", "_elementtree",
    "_frozen_importlib", "_frozen_importlib_external", "_functools", "_gdbm", "_hashlib", "_heapq",
    "_imp", "_interpchannels", "_interpqueues", "_interpreters", "_io", "_ios_support", "_json",
    "_locale", "_lsprof", "_lzma", "_markupbase", "_md5", "_msi", "_multibytecodec", "_multiprocessing",
    "_opcode", "_opcode_metadata", "_operator", "_osx_support", "_overlapped", "_pickle", "_posixshmem",
    "_posixsubprocess", "_py_abc", "_pydatetime", "_pydecimal", "_pyio", "_pylong", "_pyrepl", "_queue",
    "_random", "_scproxy", "_sha1", "_sha2", "_sha256", "_sha3", "_sha512", "_signal", "_sitebuiltins",
    "_socket", "_sqlite3", "_sre", "_ssl", "_stat", "_statistics", "_string", "_strptime", "_struct",
    "_suggestions", "_symtable", "_sysconfig", "_thread", "_threading_local", "_tkinter", "_tokenize",
    "_tracemalloc", "_typing", "_uuid", "_warnings", "_weakref", "_weakrefset", "_winapi", "_wmi",
    "_zoneinfo", "abc", "aifc", "antigravity", "argparse", "array", "ast", "asynchat", "asyncio",
    "asyncore", "atexit", "audioop", "base64", "bdb", "binascii", "binhex", "bisect", "builtins",
    "bz2", "calendar", "cgi", "cgitb", "chunk", "cmath", "cmd", "code", "codecs", "codeop",
    "collections", "colorsys", "compileall", "concurrent", "configparser", "contextlib", "contextvars",
    "copy", "copyreg", "cprofile", "crypt", "csv", "ctypes", "curses", "dataclasses", "datetime",
    "dbm", "decimal", "difflib", "dis", "distutils", "doctest", "email", "encodings", "ensurepip",
    "enum", "errno", "faulthandler", "fcntl", "filecmp", "fileinput", "fnmatch", "formatter",
    "fractions", "ftplib", "functools", "gc", "genericpath", "getopt", "getpass", "gettext", "glob",
    "graphlib", "grp", "gzip", "hashlib", "heapq", "hmac", "html", "http", "idlelib", "imaplib",
    "imghdr", "imp", "importlib", "inspect", "io", "ipaddress", "itertools", "json", "keyword",
    "lib2to3", "linecache", "locale", "logging", "lzma", "mailbox", "mailcap", "marshal", "math",
    "mimetypes", "mmap", "modulefinder", "msilib", "msvcrt", "multiprocessing", "netrc", "nis",
    "nntplib", "nt", "ntpath", "nturl2path", "numbers", "opcode", "operator", "optparse", "os",
    "ossaudiodev", "parser", "pathlib", "pdb", "pickle", "pickletools", "pipes", "pkgutil",
    "platform", "plistlib", "poplib", "posix", "posixpath", "pprint", "profile", "pstats", "pty",
    "pwd", "py_compile", "pyclbr", "pydoc", "pydoc_data", "pyexpat", "queue", "quopri", "random",
    "re", "readline", "reprlib", "resource", "rlcompleter", "runpy", "sched", "secrets", "select",
    "selectors", "shelve", "shlex", "shutil", "signal", "site", "smtpd", "smtplib", "sndhdr",
    "socket", "socketserver", "spwd", "sqlite3", "sre_compile", "sre_constants", "sre_parse",
    "ssl", "stat", "statistics", "string", "stringprep", "struct", "subprocess", "sunau",
    "symbol", "symtable", "sys", "sysconfig", "syslog", "tabnanny", "tarfile", "telnetlib",
    "tempfile", "termios", "test", "textwrap", "this", "threading", "time", "timeit", "tkinter",
    "token", "tokenize", "tomllib", "trace", "traceback", "tracemalloc", "tty", "turtle",
    "turtledemo", "types", "typing", "unicodedata", "unittest", "urllib", "uu", "uuid", "venv",
    "warnings", "wave", "weakref", "webbrowser", "winreg", "winsound", "wsgiref", "xdrlib", "xml",
    "xmlrpc", "zipapp", "zipfile", "zipimport", "zlib", "zoneinfo",
})
HOSTILE_ENV_EXACT = frozenset({
    "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "CDPATH", "GLOBIGNORE", "IFS",
    "EXECIGNORE", "GREP_OPTIONS", "SHELLCHECK_OPTS",
    "GIT_GRAFT_FILE", "GIT_REPLACE_REF_BASE", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_OBJECT_DIRECTORY", "GIT_NO_REPLACE_OBJECTS", "GIT_EXTERNAL_DIFF",
    "GIT_SSH_COMMAND", "GIT_ASKPASS",
})
HOSTILE_ENV_PREFIXES = ("PYTHON", "BASH_FUNC_", "LD_", "DYLD_")
SCRUB_ENV_EXACT = HOSTILE_ENV_EXACT | frozenset({
    "GIT_EXEC_PATH", "DEVELOPER_DIR",
    "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
    "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
})
SCRUB_ENV_PREFIXES = HOSTILE_ENV_PREFIXES + ("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_")
ENV_IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
HARNESS_BENIGN_BASH_FUNCS = frozenset({
    "BASH_FUNC_fm_test_process_read%%",
    "BASH_FUNC_fm_test_process_start%%",
    "BASH_FUNC_fm_test_record_process%%",
    "BASH_FUNC_fm_test_process_read()",
    "BASH_FUNC_fm_test_process_start()",
    "BASH_FUNC_fm_test_record_process()",
})
TRUSTED_SNAPSHOT_NAME_RE = re.compile(r"^fm-guard-readiness\.([0-9a-f]{64})\.trusted\.py$")
ALLOWED_ISOLATED_FLAGS = frozenset({"-I", "-B", "-IB", "-BI"})
BENIGN_PHYSICAL_SHELLOPTS = frozenset({
    "physical", "braceexpand", "hashall", "interactive-comments", "monitor", "emacs", "vi", "histexpand",
})

_RECORD_MODULE = []
_RUNNER_MODULE = []
_EMPTY_SET = frozenset()
_EXTENDED_STDLIB_LOADED = False
_ALL_STDLIB_CACHE = None
PurePosixPath = ast = hashlib = importlib = pwd = secrets = shutil = subprocess = tempfile = time = unicodedata = None


def _load_extended_stdlib():
    """Defer heavy stdlib imports outside classify-intake cold starts."""
    global _EXTENDED_STDLIB_LOADED, PurePosixPath, ast, hashlib, importlib, pwd, secrets, shutil, subprocess, tempfile, time, unicodedata
    if _EXTENDED_STDLIB_LOADED:
        return
    from pathlib import PurePosixPath as _PurePosixPath
    import ast as _ast
    import hashlib as _hashlib
    import importlib as _importlib
    import importlib.util  # noqa: F401
    import pwd as _pwd
    import secrets as _secrets
    import shutil as _shutil
    import subprocess as _subprocess
    import tempfile as _tempfile
    import time as _time
    import unicodedata as _unicodedata

    PurePosixPath = _PurePosixPath
    ast = _ast
    hashlib = _hashlib
    importlib = _importlib
    pwd = _pwd
    secrets = _secrets
    shutil = _shutil
    subprocess = _subprocess
    tempfile = _tempfile
    time = _time
    unicodedata = _unicodedata
    _EXTENDED_STDLIB_LOADED = True


class ObjectIntegrityError(RuntimeError):
    pass


def check_min_python_version(ver=None):
    cur = tuple(ver) if ver is not None else sys.version_info[:3]
    if cur < MIN_PYTHON_VERSION:
        return f"Python >= {MIN_PYTHON_VERSION[0]}.{MIN_PYTHON_VERSION[1]} required (got {cur[0]}.{cur[1]})"
    return None


_ROOT_PATH_OK_CACHE = set()
_APPLE_XCODE_TRUSTED_RE = re.compile(
    r"^(/Applications/Xcode(?:_[0-9A-Za-z.+-]+)?\.app)/Contents/Developer/"
    r"(?:Library/Frameworks/Python3\.framework|usr/libexec/git-core)(?:/|$)"
)


def _check_root_owned_path(path_str, allow_final_symlink=False):
    cache_key = (path_str, allow_final_symlink)
    if cache_key in _ROOT_PATH_OK_CACHE:
        return None
    cur = Path(os.path.abspath(str(path_str)))
    chain = [cur] + list(cur.parents)
    for idx, node in enumerate(chain):
        try:
            st = os.lstat(str(node))
        except OSError as exc:
            return f"trusted path {node} unreachable: {exc}"
        if stat.S_ISLNK(st.st_mode):
            if idx == 0 and allow_final_symlink:
                continue
            return f"trusted path ancestor {node} is a symlink"
        if st.st_uid != 0 or (st.st_mode & 0o022) != 0:
            return f"trusted path {node} must be root-owned and non-group/world-writable (uid={st.st_uid} mode={oct(st.st_mode & 0o777)})"
    _ROOT_PATH_OK_CACHE.add(cache_key)
    return None


def _check_system_binary_path(path_str):
    """Verify a system binary path (allowing root-owned OS symlinks like Ubuntu /usr/bin/python3 -> python3.12)."""
    cache_key = ("sysbin", path_str)
    if cache_key in _ROOT_PATH_OK_CACHE:
        return None
    for candidate in (Path(os.path.abspath(str(path_str))), Path(os.path.realpath(str(path_str)))):
        for node in (candidate,) + tuple(candidate.parents):
            try:
                lst = os.lstat(str(node))
            except OSError as exc:
                return f"trusted path {node} unreachable: {exc}"
            if lst.st_uid != 0 or (not stat.S_ISLNK(lst.st_mode) and (lst.st_mode & 0o022) != 0):
                return f"trusted path {node} must be root-owned and non-group/world-writable (uid={lst.st_uid} mode={oct(lst.st_mode & 0o777)})"
            if stat.S_ISLNK(lst.st_mode):
                try:
                    st = os.stat(str(node))
                except OSError as exc:
                    return f"trusted symlink target {node} unreachable: {exc}"
                if st.st_uid != 0 or (st.st_mode & 0o022) != 0:
                    return f"trusted symlink target {node} must be root-owned and non-group/world-writable (uid={st.st_uid} mode={oct(st.st_mode & 0o777)})"
    try:
        final_st = os.stat(os.path.realpath(str(path_str)))
    except OSError as exc:
        return f"trusted binary {path_str} unreachable: {exc}"
    if not stat.S_ISREG(final_st.st_mode) or (final_st.st_mode & 0o111) == 0:
        return f"trusted binary {path_str} must be an executable regular file"
    _ROOT_PATH_OK_CACHE.add(cache_key)
    return None


def _is_trusted_apple_xcode_path(real_path):
    """Allow Apple /Applications/Xcode*.app toolchains when root-owned or selected by root /private/var/db/xcode_select_link."""
    if sys.platform != "darwin":
        return False
    m = _APPLE_XCODE_TRUSTED_RE.match(real_path)
    if not m:
        return False
    xcode_app = m.group(1)
    try:
        st_root = os.lstat("/")
        st_apps = os.lstat("/Applications")
    except OSError:
        return False
    if stat.S_ISLNK(st_root.st_mode) or st_root.st_uid != 0 or (st_root.st_mode & 0o022) != 0:
        return False
    if (
        stat.S_ISLNK(st_apps.st_mode)
        or not stat.S_ISDIR(st_apps.st_mode)
        or st_apps.st_uid != 0
        or st_apps.st_gid not in (0, 80)
        or (st_apps.st_mode & 0o002) != 0
    ):
        return False
    my_uid = os.geteuid()
    cur = Path(real_path)
    app_path = Path(xcode_app)
    all_root = True
    for node in (cur,) + tuple(cur.parents):
        if str(node) in ("/Applications", "/"):
            break
        try:
            st = os.lstat(str(node))
        except OSError:
            return False
        if stat.S_ISLNK(st.st_mode):
            return False
        if st.st_uid not in (0, my_uid) or (st.st_mode & 0o022) != 0:
            return False
        if st.st_uid != 0:
            all_root = False
        if node == app_path:
            break
    if all_root:
        return True
    if _check_root_owned_path("/private/var/db") is not None:
        return False
    try:
        xst = os.lstat("/private/var/db/xcode_select_link")
    except OSError:
        return False
    if not stat.S_ISLNK(xst.st_mode) or xst.st_uid != 0:
        return False
    return os.path.realpath("/private/var/db/xcode_select_link") == xcode_app + "/Contents/Developer"


def _check_trusted_sys_or_xcode_path(real_path):
    err = _check_root_owned_path(real_path)
    if err is None:
        return None
    if _is_trusted_apple_xcode_path(real_path):
        return None
    return err


def _get_kernel_exec_and_argv():
    if sys.platform == "darwin":
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        mib = (ctypes.c_int * 3)(1, 49, os.getpid())
        size = ctypes.c_size_t(0)
        if libc.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0 or size.value < 8:
            raise OSError("sysctl KERN_PROCARGS2 size query failed")
        buf = ctypes.create_string_buffer(size.value + 64)
        size.value = len(buf)
        if libc.sysctl(mib, 3, buf, ctypes.byref(size), None, 0) != 0:
            raise OSError("sysctl KERN_PROCARGS2 read failed")
        raw = buf.raw[:size.value]
        argc = struct.unpack_from("i", raw, 0)[0]
        if argc <= 0 or argc > 4096:
            raise OSError(f"unexpected KERN_PROCARGS2 argc={argc}")
        pos = 4
        nul = raw.find(b"\x00", pos)
        if nul < 0:
            raise OSError("malformed KERN_PROCARGS2 exec_path")
        exec_path = raw[pos:nul].decode("utf-8", errors="surrogateescape")
        pos = nul
        while pos < len(raw) and raw[pos] == 0:
            pos += 1
        argv = []
        for _ in range(argc):
            end = raw.find(b"\x00", pos)
            if end < 0:
                raise OSError("truncated KERN_PROCARGS2 argv")
            argv.append(raw[pos:end].decode("utf-8", errors="surrogateescape"))
            pos = end + 1
        return exec_path, argv
    if sys.platform.startswith("linux"):
        exec_path = os.readlink("/proc/self/exe")
        raw = Path("/proc/self/cmdline").read_bytes()
        parts = [p.decode("utf-8", errors="surrogateescape") for p in raw.split(b"\x00")]
        if parts and parts[-1] == "":
            parts.pop()
        if not parts:
            raise OSError("empty /proc/self/cmdline")
        return exec_path, parts
    raise OSError(f"unsupported platform for kernel argv provenance: {sys.platform}")


def _verify_trusted_system_python_exec(exec_path):
    if not exec_path or not os.path.isabs(exec_path):
        return f"interpreter exec_path {exec_path!r} is not absolute"
    sys_err = _check_system_binary_path("/usr/bin/python3")
    if sys_err:
        return f"untrusted system /usr/bin/python3: {sys_err}"
    real_exec = os.path.realpath(exec_path)
    err = _check_trusted_sys_or_xcode_path(real_exec)
    if err:
        return f"untrusted interpreter {real_exec!r}: {err}"
    if sys.platform == "darwin":
        allowed_roots = (
            "/usr/bin/python3",
            "/System/",
            "/Library/Developer/CommandLineTools/",
            "/Applications/Xcode.app/",
        )
        if not (
            real_exec == "/usr/bin/python3"
            or real_exec.startswith(allowed_roots[1:])
            or bool(_APPLE_XCODE_TRUSTED_RE.match(real_exec))
        ):
            return f"untrusted Darwin interpreter {real_exec!r}; must execute system /usr/bin/python3"
    else:
        sys_py = os.path.realpath("/usr/bin/python3")
        if real_exec != sys_py:
            return f"untrusted interpreter {real_exec!r}; expected {sys_py!r}"
    return None


def _check_hostile_env(env=None, allow_shell_startup_env=False, allow_physical_shellopts=False):
    src = os.environ if env is None else env
    for key, val in src.items():
        if key in HARNESS_BENIGN_BASH_FUNCS:
            continue
        if allow_shell_startup_env and key in ("BASH_ENV", "ENV"):
            continue
        if allow_physical_shellopts and key == "SHELLOPTS" and isinstance(val, str):
            opts = [tok for tok in val.split(":") if tok]
            if opts and all(tok in BENIGN_PHYSICAL_SHELLOPTS for tok in opts):
                continue
        if key == "GIT_EXEC_PATH":
            if not isinstance(val, str) or not val or not os.path.isabs(val) or not os.path.isdir(val):
                return f"forbidden environment variable {key!r}"
            ep_err = _check_trusted_sys_or_xcode_path(os.path.realpath(val))
            if ep_err:
                return f"untrusted GIT_EXEC_PATH {val!r}: {ep_err}"
            continue
        if key in HOSTILE_ENV_EXACT or key.startswith(HOSTILE_ENV_PREFIXES):
            return f"forbidden environment variable {key!r}"
        if key.endswith("%%") or key.endswith("()"):
            return f"forbidden shell-function environment variable {key!r}"
        if not ENV_IDENT_RE.fullmatch(key):
            return f"non-identifier environment variable {key!r}"
        if isinstance(val, str) and val.lstrip().startswith("() {"):
            return f"forbidden shell-function value in environment variable {key!r}"
    return None


def _scrubbed_exec_env(extra=None):
    out = {}
    for key, val in os.environ.items():
        if key in SCRUB_ENV_EXACT or key.startswith(SCRUB_ENV_PREFIXES):
            continue
        if key.endswith("%%") or key.endswith("()") or not ENV_IDENT_RE.fullmatch(key):
            continue
        if isinstance(val, str) and val.lstrip().startswith("() {"):
            continue
        out[key] = val
    old_path = out.get("PATH", "")
    parts = [p for p in old_path.split(":") if p and p not in ("/usr/bin", "/bin")]
    out["PATH"] = ":".join(["/usr/bin", "/bin"] + parts)
    out["LC_ALL"] = "C"
    if extra:
        out.update(extra)
    return out


def _read_no_follow_bytes(path_obj):
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(str(path_obj), flags)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise OSError(f"{path_obj} is not a regular file")
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks), st
    finally:
        os.close(fd)


ENGINE_SLICE_FILES = (
    "fm_gr_git_store.py",
    "fm_gr_yaml.py",
    "fm_gr_graph_scan.py",
    "fm_gr_intake_state.py",
    "fm_gr_precode_headers.py",
    "fm_gr_custody_checks.py",
    "fm_gr_snapshot_verify.py",
    "fm_gr_candidate_runner.py",
    "fm_gr_repair_purity.py",
    "fm_gr_worktree_ctx.py",
    "fm_gr_runner_bridge.py",
)
ENGINE_COMPONENT_PATHS = ("bin/fm-guard-readiness.py",) + tuple(f"bin/{n}" for n in ENGINE_SLICE_FILES)


def _load_gr_slice(slice_name):
    if globals().get("_FM_GR_BUNDLED"):
        return
    sp = Path(os.path.realpath(str(BIN / slice_name)))
    try:
        raw, st = _read_no_follow_bytes(sp)
    except OSError as exc:
        print(f"REFUSED: cannot read readiness engine module {sp}: {exc}", file=sys.stderr)
        raise SystemExit(2)
    if st.st_nlink != 1 or (st.st_mode & 0o022) != 0:
        print(f"REFUSED: unsafe links or permissions on readiness engine module {sp}", file=sys.stderr)
        raise SystemExit(2)
    exec(compile(raw, str(sp), "exec"), globals())


_load_gr_slice("fm_gr_git_store.py")


def assemble_bundled_engine_bytes(blobs_by_rel):
    _load_extended_stdlib()
    main_raw = blobs_by_rel["bin/fm-guard-readiness.py"]
    if b"_load_gr_slice(" not in main_raw:
        return main_raw, hashlib.sha256(main_raw).hexdigest()
    text = main_raw.decode("utf-8")
    marker = "ENGINE_POLICY_VERSION = 2\n"
    if marker not in text:
        raise ObjectIntegrityError("cannot locate ENGINE_POLICY_VERSION marker in bin/fm-guard-readiness.py")
    text = text.replace(marker, "_FM_GR_BUNDLED = True\n" + marker, 1)
    for sname in ENGINE_SLICE_FILES:
        rel = f"bin/{sname}"
        if rel not in blobs_by_rel:
            raise ObjectIntegrityError(f"missing engine slice blob {rel}")
        call_line = f'_load_gr_slice("{sname}")\n'
        if call_line not in text:
            raise ObjectIntegrityError(f"missing slice loader marker for {sname}")
        slice_text = blobs_by_rel[rel].decode("utf-8")
        if slice_text.startswith("#!"):
            slice_text = slice_text.split("\n", 1)[1]
        text = text.replace(call_line, slice_text + ("\n" if not slice_text.endswith("\n") else ""), 1)
    out = text.encode("utf-8")
    return out, hashlib.sha256(out).hexdigest()


def read_bundled_engine_from_primary(primary_top, *, integrity_checked=False, repo_info=None, check_disk=False):
    _load_extended_stdlib()
    _, main_blob, main_sha = _read_verified_primary_blobs(
        primary_top,
        ("bin/fm-guard-readiness.py",),
        integrity_checked=integrity_checked,
        repo_info=repo_info,
    )["bin/fm-guard-readiness.py"]
    need_paths = ENGINE_COMPONENT_PATHS if b"_load_gr_slice(" in main_blob else ("bin/fm-guard-readiness.py",)
    if len(need_paths) == 1:
        blobs_map = {"bin/fm-guard-readiness.py": (None, main_blob, main_sha)}
    else:
        blobs_map = _read_verified_primary_blobs(
            primary_top,
            need_paths,
            integrity_checked=True,
            repo_info=repo_info,
        )
    raw_by_rel = {}
    p_top = Path(primary_top)
    for rel in need_paths:
        _, b_bytes, b_sha = blobs_map[rel]
        raw_by_rel[rel] = b_bytes
        if check_disk:
            disk_p = p_top / rel
            disk_b, st = _read_no_follow_bytes(disk_p)
            if st.st_nlink != 1 or (st.st_mode & 0o022) != 0:
                raise ObjectIntegrityError(f"unsafe links or permissions on {disk_p}")
            if hashlib.sha256(disk_b).hexdigest() != b_sha:
                raise ObjectIntegrityError(
                    f"primary checkout {rel} is dirty relative to primary HEAD; commit or restore before installing hooks"
                )
    return assemble_bundled_engine_bytes(raw_by_rel)


def read_bundled_engine_from_dir(bin_dir):
    _load_extended_stdlib()
    bdir = Path(bin_dir)
    main_p = bdir / "fm-guard-readiness.py"
    main_b, st_m = _read_no_follow_bytes(main_p)
    if st_m.st_nlink != 1 or (st_m.st_mode & 0o022) != 0:
        raise ObjectIntegrityError(f"unsafe links or permissions on {main_p}")
    raw_by_rel = {"bin/fm-guard-readiness.py": main_b}
    if b"_load_gr_slice(" in main_b:
        for sname in ENGINE_SLICE_FILES:
            sp = bdir / sname
            sb, st_s = _read_no_follow_bytes(sp)
            if st_s.st_nlink != 1 or (st_s.st_mode & 0o022) != 0:
                raise ObjectIntegrityError(f"unsafe links or permissions on {sp}")
            raw_by_rel[f"bin/{sname}"] = sb
    return assemble_bundled_engine_bytes(raw_by_rel)

_V2_BLOB_SHA_CACHE = {}
_SELF_SHA256_CACHE = None


def _blob_is_v2_engine(blob):
    global _SELF_SHA256_CACHE
    _load_extended_stdlib()
    bsha = hashlib.sha256(blob).hexdigest()
    cached = _V2_BLOB_SHA_CACHE.get(bsha)
    if cached is not None:
        return cached
    if ENGINE_POLICY_VERSION >= 2:
        if _SELF_SHA256_CACHE is None:
            try:
                sb, _ = _read_no_follow_bytes(Path(__file__))
                _SELF_SHA256_CACHE = hashlib.sha256(sb).hexdigest()
            except OSError:
                _SELF_SHA256_CACHE = ""
        if bsha == _SELF_SHA256_CACHE:
            _V2_BLOB_SHA_CACHE[bsha] = True
            return True
    if b"ENGINE_POLICY_VERSION" not in blob:
        _V2_BLOB_SHA_CACHE[bsha] = False
        return False
    try:
        tree = ast.parse(blob.decode("utf-8"))
    except (UnicodeError, SyntaxError):
        _V2_BLOB_SHA_CACHE[bsha] = False
        return False
    ok = False
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for tgt in node.targets:
                if isinstance(tgt, ast.Name) and tgt.id == "ENGINE_POLICY_VERSION":
                    if isinstance(node.value, ast.Constant) and type(node.value.value) is int and node.value.value >= 2:
                        ok = True
                        break
    _V2_BLOB_SHA_CACHE[bsha] = ok
    return ok


def _is_primary_v2_deployed(primary_top):
    _load_extended_stdlib()
    try:
        _, blob, _ = _read_verified_primary_blob(primary_top, "bin/fm-guard-readiness.py")
    except (OSError, ObjectIntegrityError):
        return False
    return _blob_is_v2_engine(blob)


def _require_trusted_supervisor_caller(
    script_path,
    script_name,
    *,
    allow_hook_snapshot=False,
    allow_handoff=False,
    require_unconfined=False,
    allow_physical_shellopts=False,
    home_hint=None,
    state_dir_hint=None,
    repo_dir_hint=None,
):
    _load_extended_stdlib()
    ver_err = check_min_python_version()
    if ver_err:
        return ver_err
    if not (sys.flags.isolated == 1 and sys.flags.ignore_environment == 1 and sys.flags.no_user_site == 1 and sys.flags.dont_write_bytecode == 1):
        return f"{script_name} must run under /usr/bin/python3 -IB (isolated and no-bytecode flags required)"
    try:
        exec_path, kernel_argv = _get_kernel_exec_and_argv()
    except OSError as exc:
        return f"cannot authenticate kernel exec/argv: {exc}"
    exec_err = _verify_trusted_system_python_exec(exec_path)
    if exec_err:
        return exec_err
    seen_flags = set()
    idx = 1
    while idx < len(kernel_argv):
        tok = kernel_argv[idx]
        if tok in ALLOWED_ISOLATED_FLAGS:
            seen_flags.update(tok[1:])
            idx += 1
            continue
        break
    if seen_flags != {"I", "B"}:
        return f"{script_name} requires strict -IB or -I -B options on /usr/bin/python3 (got {kernel_argv[1:idx]!r})"
    if idx >= len(kernel_argv):
        return f"{script_name} missing script argument in kernel argv"
    handoff_env = os.environ.get("FM_AUTO_REVIEW_HANDOFF", "").strip()
    if allow_handoff and handoff_env:
        if kernel_argv[idx] != "-c":
            return f"FM_AUTO_REVIEW_HANDOFF requires -c verified-FD loader (got {kernel_argv[idx]!r})"
        env_err = _check_hostile_env(allow_physical_shellopts=allow_physical_shellopts)
        if env_err:
            return env_err
    else:
        orig_script = kernel_argv[idx]
        if not orig_script or orig_script.startswith("-") or orig_script.startswith(("/dev/fd/", "/proc/self/fd/")):
            return f"{script_name} forbids non-file script invocation {orig_script!r}"
        try:
            st_orig = os.lstat(orig_script)
            if stat.S_ISLNK(st_orig.st_mode) or not stat.S_ISREG(st_orig.st_mode) or st_orig.st_nlink != 1:
                return f"{script_name} invocation path {orig_script!r} must be a regular non-symlink single-link file"
            if not os.path.samefile(orig_script, str(script_path)):
                return f"{script_name} invoked through unauthorized wrapper {orig_script!r}"
        except OSError as exc:
            return f"cannot verify script path {orig_script!r}: {exc}"
        env_err = _check_hostile_env(allow_physical_shellopts=allow_physical_shellopts)
        if env_err:
            return env_err

    if require_unconfined and (os.environ.get("FM_TASK_ID") or os.environ.get("FM_WRITE_CONFINEMENT")):
        return f"{script_name} refuses confined worker environment"

    script_real = Path(os.path.realpath(str(script_path)))
    is_snap_name = bool(TRUSTED_SNAPSHOT_NAME_RE.fullmatch(script_real.name))
    home_cand = None
    if home_hint:
        home_cand = Path(os.path.realpath(str(home_hint)))
    elif os.environ.get("FM_HOME", "").strip():
        home_cand = Path(os.path.realpath(os.environ["FM_HOME"].strip()))
    elif state_dir_hint:
        home_cand = Path(os.path.realpath(str(state_dir_hint))).parent

    candidate_primary = None
    if home_cand is not None and (home_cand / "bin").is_dir():
        try:
            h_info = _resolve_git_dirs_pure(home_cand)
            if not h_info["is_linked"]:
                candidate_primary = h_info["primary_top"]
        except (OSError, ObjectIntegrityError):
            candidate_primary = None
    if candidate_primary is None:
        for probe_dir in (script_real.parent, repo_dir_hint):
            if not probe_dir:
                continue
            try:
                s_info = _resolve_git_dirs_pure(probe_dir)
                if (s_info["primary_top"] / "bin" / script_name).is_file():
                    candidate_primary = s_info["primary_top"]
                    break
            except (OSError, ObjectIntegrityError):
                continue

    if is_snap_name and candidate_primary is None:
        return f"trusted snapshot {script_real} must reside inside a Firstmate repository hooks directory"

    if candidate_primary is not None and _is_primary_v2_deployed(candidate_primary):
        try:
            p_info = _resolve_git_dirs_pure(candidate_primary)
            _, head_blob, head_sha = _read_verified_primary_blob(candidate_primary, f"bin/{script_name}")
        except (OSError, ObjectIntegrityError) as exc:
            return f"cannot authenticate primary HEAD for bin/{script_name}: {exc}"
        anchored = Path(os.path.realpath(str(candidate_primary / "bin" / script_name)))
        if script_real == anchored:
            if script_name == "fm-guard-readiness.py":
                try:
                    read_bundled_engine_from_primary(candidate_primary, repo_info=p_info, check_disk=True)
                except (OSError, ObjectIntegrityError) as exc:
                    return f"anchored {anchored} verification failed: {exc}"
                return None
            try:
                disk_bytes, st = _read_no_follow_bytes(anchored)
            except OSError as exc:
                return f"cannot read anchored {anchored}: {exc}"
            if st.st_nlink != 1 or (st.st_mode & 0o022) != 0:
                return f"anchored {anchored} has unsafe links or permissions"
            if hashlib.sha256(disk_bytes).hexdigest() != head_sha:
                return f"anchored {anchored} is dirty relative to primary HEAD"
            return None
        if allow_hook_snapshot and script_name == "fm-guard-readiness.py":
            try:
                _, expected_snap_sha = read_bundled_engine_from_primary(candidate_primary, repo_info=p_info, check_disk=False)
            except (OSError, ObjectIntegrityError) as exc:
                return f"cannot authenticate primary HEAD engine bundle: {exc}"
            allowed_hooks_dirs = {Path(os.path.realpath(str(p_info["common_dir"] / "hooks")))}
            if repo_dir_hint:
                try:
                    r_info = _resolve_git_dirs_pure(repo_dir_hint)
                    allowed_hooks_dirs.add(Path(os.path.realpath(str(r_info["common_dir"] / "hooks"))))
                except (OSError, ObjectIntegrityError):
                    pass
            m = TRUSTED_SNAPSHOT_NAME_RE.fullmatch(script_real.name)
            if m and script_real.parent in allowed_hooks_dirs:
                try:
                    snap_bytes, st = _read_no_follow_bytes(script_real)
                except OSError as exc:
                    return f"cannot read trusted snapshot {script_real}: {exc}"
                if st.st_nlink != 1 or (st.st_mode & 0o777) != 0o444:
                    return f"trusted snapshot {script_real} must be single-link mode 0444 (got {oct(st.st_mode & 0o777)})"
                snap_sha = hashlib.sha256(snap_bytes).hexdigest()
                if snap_sha != m.group(1) or snap_sha != expected_snap_sha:
                    return f"trusted snapshot {script_real} is stale or tampered relative to primary HEAD"
                return None
        return f"unanchored {script_name} caller {script_real} outside primary checkout {candidate_primary}"
    if is_snap_name:
        m = TRUSTED_SNAPSHOT_NAME_RE.fullmatch(script_real.name)
        allowed_hooks_dirs = set()
        for probe_dir in (script_real.parent, repo_dir_hint):
            if not probe_dir:
                continue
            try:
                r_info = _resolve_git_dirs_pure(probe_dir)
                allowed_hooks_dirs.add(Path(os.path.realpath(str(r_info["common_dir"] / "hooks"))))
            except (OSError, ObjectIntegrityError):
                continue
        if not (m and script_real.parent in allowed_hooks_dirs):
            return f"trusted snapshot {script_real} must reside inside a repository hooks directory"
        try:
            snap_bytes, st = _read_no_follow_bytes(script_real)
        except OSError as exc:
            return f"cannot read trusted snapshot {script_real}: {exc}"
        if st.st_nlink != 1 or (st.st_mode & 0o777) != 0o444:
            return f"trusted snapshot {script_real} must be single-link mode 0444 (got {oct(st.st_mode & 0o777)})"
        if hashlib.sha256(snap_bytes).hexdigest() != m.group(1):
            return f"trusted snapshot {script_real} SHA-256 mismatch"
    return None


def resolve_trusted_readiness_engine(repo_dir, primary_top=None, *, return_verified=False):
    _load_extended_stdlib()
    if primary_top is None:
        info = _resolve_git_dirs_pure(repo_dir)
        primary_top = info["primary_top"]
    else:
        primary_top = Path(os.path.realpath(str(primary_top)))
        info = _resolve_git_dirs_pure(primary_top)
    p_info = info if not info["is_linked"] else _resolve_git_dirs_pure(primary_top)
    try:
        _, blob, _ = _read_verified_primary_blobs(
            primary_top, ("bin/fm-guard-readiness.py",), repo_info=p_info
        )["bin/fm-guard-readiness.py"]
        _, bundled_sha = read_bundled_engine_from_primary(
            primary_top, integrity_checked=True, repo_info=p_info, check_disk=False
        )
    except (OSError, ObjectIntegrityError):
        res = Path(__file__).resolve()
        return (res, False) if return_verified else res
    if _blob_is_v2_engine(blob):
        same_primary = not info["is_linked"]
        snap = info["common_dir"] / "hooks" / f"fm-guard-readiness.{bundled_sha}.trusted.py"
        if os.path.lexists(str(snap)):
            try:
                raw, st = _read_no_follow_bytes(snap)
                if st.st_nlink == 1 and (st.st_mode & 0o777) == 0o444 and hashlib.sha256(raw).hexdigest() == bundled_sha:
                    return (snap, same_primary) if return_verified else snap
            except OSError:
                pass
        anchored = primary_top / "bin" / "fm-guard-readiness.py"
        try:
            read_bundled_engine_from_primary(primary_top, integrity_checked=True, repo_info=p_info, check_disk=True)
        except (OSError, ObjectIntegrityError) as exc:
            raise ObjectIntegrityError(f"primary readiness engine {anchored} is dirty or tampered: {exc}") from exc
        return (anchored, same_primary) if return_verified else anchored
    res = Path(__file__).resolve()
    return (res, False) if return_verified else res


def _build_all_stdlib_lower():
    global _ALL_STDLIB_CACHE
    if _ALL_STDLIB_CACHE is not None:
        return _ALL_STDLIB_CACHE
    ver_err = check_min_python_version()
    if ver_err:
        raise RuntimeError(ver_err)
    names = {m.lower() for m in sys.builtin_module_names}
    names.update(m.lower() for m in getattr(sys, "stdlib_module_names", ()))
    names.update(FROZEN_STDLIB_39_TO_314)
    scanned = set()
    dirs = []
    for key in ("stdlib", "platstdlib"):
        d = sysconfig.get_path(key)
        if d:
            dirs.append(d)
    plat = sysconfig.get_path("platstdlib")
    if plat:
        dirs.append(os.path.join(plat, "lib-dynload"))
    for d in dict.fromkeys(dirs):
        if not os.path.isdir(d):
            raise RuntimeError(f"stdlib directory missing: {d}")
        err = _check_trusted_sys_or_xcode_path(os.path.realpath(d))
        if err:
            raise RuntimeError(f"unsafe stdlib directory {d}: {err}")
        for entry in os.listdir(d):
            if entry.startswith(".") or entry == "__pycache__":
                continue
            full = os.path.join(d, entry)
            if os.path.isdir(full):
                scanned.add(entry.lower())
            elif entry.endswith(".py"):
                scanned.add(entry[:-3].lower())
            elif ".so" in entry:
                scanned.add(entry.split(".", 1)[0].lower())
    if len(scanned) < 100:
        raise RuntimeError(f"stdlib directory scan returned too few modules ({len(scanned)})")
    names.update(scanned)
    _ALL_STDLIB_CACHE = frozenset(names)
    return _ALL_STDLIB_CACHE


_POLICY_MODULE = []


def _resolve_fm_bin_dir(filename="fm-review-record.py", required_siblings=()):
    def _has_all(d):
        return (d / filename).is_file() and all((d / sib).is_file() for sib in required_siblings)

    if _has_all(BIN):
        return BIN
    cands = []
    for env_key in ("FM_PREPUSH_PRIMARY_TOP", "FM_ROOT_OVERRIDE", "FM_HOME"):
        val = (os.environ.get(env_key) or "").strip()
        if val:
            cands.append(Path(val) / "bin")
    try:
        b_info = _resolve_git_dirs_pure(BIN)
        cands.append(b_info["primary_top"] / "bin")
    except (OSError, ObjectIntegrityError):
        pass
    for c in cands:
        if _has_all(c):
            return c
    if (BIN / filename).is_file():
        return BIN
    for c in cands:
        if (c / filename).is_file():
            return c
    return BIN


def load_policy_module():
    _load_extended_stdlib()
    if not _POLICY_MODULE:
        bdir = _resolve_fm_bin_dir("fm_review_policy.py")
        p_file = bdir / "fm_review_policy.py"
        if p_file.is_file():
            spec = importlib.util.spec_from_file_location("fm_review_policy_gr", p_file)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            _POLICY_MODULE.append(module)
    return _POLICY_MODULE[0] if _POLICY_MODULE else None


def load_record_module():
    _load_extended_stdlib()
    if not _RECORD_MODULE:
        bdir = _resolve_fm_bin_dir("fm-review-record.py", required_siblings=("fm_review_policy.py", "fm_dod_store.py", "fm_slack.py"))
        spec = importlib.util.spec_from_file_location("fm_review_record", bdir / "fm-review-record.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _RECORD_MODULE.append(module)
    return _RECORD_MODULE[0]


_BUILTIN_FAMILIES = {
    "anthropic": "anthropic", "claude": "anthropic",
    "opus": "anthropic", "sonnet": "anthropic", "haiku": "anthropic",
    "openai": "openai", "gpt": "openai", "chatgpt": "openai", "codex": "openai",
    "google": "google", "gemini": "google", "gemma": "google",
    "deepseek": "deepseek", "xai": "xai", "grok": "xai",
    "moonshot": "moonshot", "kimi": "moonshot", "meta": "meta", "llama": "meta",
    "glm": "zhipu",
}
_BUILTIN_PROVIDER_FAMILIES = {
    **{fam: fam for fam in set(_BUILTIN_FAMILIES.values())},
    "zai": "zhipu", "z-ai": "zhipu", "zhipuai": "zhipu",
}


def _builtin_served_name(model, provider=None):
    if model == "<synthetic>":
        return ""
    if not isinstance(model, str) or not model.strip() or not (provider is None or (isinstance(provider, str) and provider.strip())):
        return None
    return f"{provider}/{model}" if provider else model


def _builtin_derive_model_family(value):
    if not isinstance(value, str) or not re.fullmatch(r"[^\s\x00]+", value) or not value.isascii():
        return "unknown"
    segments = value.casefold().split("/")
    prefixes = [re.match(r"[a-z]*", seg).group(0) for seg in segments]
    if any(_BUILTIN_FAMILIES.get(nm) == "zhipu" or _BUILTIN_PROVIDER_FAMILIES.get(nm) == "zhipu" for nm in (*segments, *prefixes)):
        tail = segments[-1]
        if _BUILTIN_FAMILIES.get(re.match(r"([a-z]*)", tail).group(1)) != "zhipu" or not re.fullmatch(r"[a-z0-9]+(?:[._:-][a-z0-9]+)*", tail):
            return "unknown"
    tail = segments[-1]
    match = re.match(r"([a-z]*)(\d*)", tail)
    if match.group(1) == "o" and match.group(2):
        return "openai"
    return _BUILTIN_FAMILIES.get(match.group(1), "unknown")


def load_runner_module():
    _load_extended_stdlib()
    if not _RUNNER_MODULE:
        bdir = _resolve_fm_bin_dir("fm-review-runner.py")
        r_file = bdir / "fm-review-runner.py"
        if not r_file.is_file():
            return None
        spec = importlib.util.spec_from_file_location("fm_review_runner", r_file)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _RUNNER_MODULE.append(module)
    return _RUNNER_MODULE[0]


def derive_model_family(model_id):
    pol = load_policy_module()
    if pol is not None:
        try:
            return pol.derive_model_family(model_id, "model")
        except Exception:
            return "unknown"
    try:
        mod = load_record_module()
    except Exception:
        return _builtin_derive_model_family(model_id)
    try:
        return mod.model(model_id, "model")
    except Exception:
        return "unknown"


def clean_git_env():
    return _scrubbed_exec_env({
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_SYSTEM": os.devnull,
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_NO_REPLACE_OBJECTS": "1",
        "GIT_GRAFT_FILE": os.devnull,
    })


def git_run(repo_dir, *args):
    _load_extended_stdlib()
    try:
        wt_cmds = {"status", "ls-files"}
        need_wt = bool(args and args[0] in wt_cmds)
        return _isolated_git_run(repo_dir, *args, work_tree=need_wt, index_file=need_wt, text=True)
    except (OSError, ObjectIntegrityError):
        return subprocess.CompletedProcess(args=["/usr/bin/git", *args], returncode=128, stdout="", stderr="isolated git failed")


def git_run_bytes(repo_dir, *args):
    _load_extended_stdlib()
    try:
        wt_cmds = {"status", "ls-files"}
        need_wt = bool(args and args[0] in wt_cmds)
        return _isolated_git_run(repo_dir, *args, work_tree=need_wt, index_file=need_wt, text=False)
    except (OSError, ObjectIntegrityError):
        return subprocess.CompletedProcess(args=["/usr/bin/git", *args], returncode=128, stdout=b"", stderr=b"isolated git failed")


def read_regular_file_stat(path):
    """Open a regular, non-symlink file with O_NOFOLLOW|O_NONBLOCK and return (bytes, mtime, mtime_ns)."""
    try:
        fd = os.open(str(path), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    except OSError as exc:
        raise OSError(f"{path} cannot be opened as a regular non-symlink file ({exc.strerror or exc})") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise OSError(f"{path} is not a regular file")
        with os.fdopen(fd, "rb") as stream:
            fd = -1
            data = stream.read()
        return data, info.st_mtime, info.st_mtime_ns
    finally:
        if fd >= 0:
            os.close(fd)


def read_regular_file(path):
    data, mtime, _ = read_regular_file_stat(path)
    return data, mtime


def snapshot_input(path, include_mtime=False):
    """Read one input file ONCE, returning (exists, raw_bytes, mtime, error, digest_marker)."""
    _load_extended_stdlib()
    if path is None:
        return False, None, None, None, "absent"
    p = Path(path)
    if not os.path.lexists(str(p)):
        return False, None, None, None, "absent"
    try:
        data, mtime, mtime_ns = read_regular_file_stat(p)
        digest = hashlib.sha256(data).hexdigest()
        marker = f"{digest}:{mtime_ns}" if include_mtime else digest
        return True, data, mtime, None, marker
    except OSError as exc:
        return True, None, None, exc, "unreadable"


def _reject_nonstandard_json_constant(token):
    raise ValueError(f"non-standard JSON constant {token!r} is not allowed")


def _reject_duplicate_json_keys(pairs):
    obj = {}
    for key, val in pairs:
        if key in obj:
            raise ValueError(f"duplicate JSON object key {key!r}")
        obj[key] = val
    return obj


def strict_json_loads(text):
    """Parse strict RFC 8259 JSON, rejecting duplicate object keys and NaN/Infinity constants."""
    return json.loads(
        text,
        object_pairs_hook=_reject_duplicate_json_keys,
        parse_constant=_reject_nonstandard_json_constant,
    )


def _atomic_write_readonly(path, content_bytes, mode=0o444):
    _load_extended_stdlib()
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.exists() and not path.is_symlink():
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        with os.fdopen(fd, "wb") as handle:
            fd = -1
            handle.write(content_bytes)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        if fd >= 0:
            os.close(fd)
        if tmp.exists():
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _is_symlink_free_dir(path, root_boundary=None):
    """Verify path exists as a directory with zero symlink components from root_boundary (or /)."""
    p = Path(os.path.abspath(str(path)))
    stop = Path(os.path.abspath(str(root_boundary))) if root_boundary else None
    cur = p
    chain = []
    while True:
        chain.append(cur)
        if stop is not None and cur == stop:
            break
        if cur.parent == cur:
            break
        cur = cur.parent
    for comp in reversed(chain):
        try:
            st = os.lstat(str(comp))
        except OSError as exc:
            return False, f"{comp} is unreadable or absent ({exc})"
        if stat.S_ISLNK(st.st_mode):
            if sys.platform == "darwin" and str(comp) in ("/var", "/tmp"):
                continue
            return False, f"{comp} is a symlink"
        if not stat.S_ISDIR(st.st_mode):
            return False, f"{comp} is not a directory"
    return True, None


def _is_under_any(path_real, roots):
    p_str = os.path.realpath(str(path_real))
    for r in roots:
        if not r:
            continue
        r_str = os.path.realpath(str(r))
        if p_str == r_str or p_str.startswith(r_str.rstrip("/") + "/"):
            return True
    return False


def _temp_root_paths(pw_tmp):
    """Return configured and OS temporary root directory paths."""
    return [r for r in ("/tmp", "/private/tmp", "/var/tmp", os.environ.get("TMPDIR", ""), pw_tmp) if r and r != "/"]


def _is_worker_writable_task_temp(path_obj, task_id, temp_roots, pw_tmp):
    """Return True when path_obj resides inside a worker-writable task or harness temp tree."""
    pw_tmp_real = os.path.realpath(pw_tmp) if pw_tmp else ""
    uid_claude_prefix = f"claude-{os.getuid()}"
    for cand_raw in dict.fromkeys([os.path.abspath(str(path_obj)), os.path.realpath(str(path_obj))]):
        cand_p = Path(cand_raw)
        for tr in temp_roots:
            for tr_form in dict.fromkeys([os.path.abspath(str(tr)), os.path.realpath(str(tr))]):
                if tr_form == "/":
                    continue
                if cand_raw != tr_form and not cand_raw.startswith(tr_form.rstrip("/") + "/"):
                    continue
                rel_parts = cand_p.relative_to(tr_form).parts
                if not rel_parts or rel_parts[0] == uid_claude_prefix:
                    return True
                if task_id:
                    if tr_form in (pw_tmp, pw_tmp_real) and task_id in rel_parts[0]:
                        return True
                    if any(seg.startswith(f"fm-{task_id}") for seg in rel_parts):
                        return True
    return False


def _is_isolated_test_home_state_receipt(receipt_path, ctx, record_dir, temp_roots):
    """Permit temp-located receipt only at canonical <home>/state/<task>.eval-runner-receipt.json."""
    state_dir = ctx.get("state_dir")
    task_id = ctx.get("task_id") or ""
    if state_dir is None or not task_id or state_dir.name != "state":
        return False
    rdir = Path(os.path.abspath(str(record_dir)))
    if (
        os.path.islink(str(state_dir))
        or os.path.islink(str(receipt_path))
        or os.path.islink(str(rdir))
        or os.path.islink(str(rdir.parent))
    ):
        return False
    try:
        expected_receipt = state_dir / f"{task_id}.eval-runner-receipt.json"
        if os.path.realpath(str(receipt_path)) != os.path.realpath(str(expected_receipt)):
            return False
        state_parent_real = os.path.realpath(str(state_dir.parent))
        rdir_real = Path(os.path.realpath(str(rdir)))
    except OSError:
        return False
    if state_parent_real in {os.path.realpath(str(t)) for t in temp_roots}:
        return False
    if rdir_real.parent.name == "data":
        return rdir_real.name == task_id and os.path.realpath(str(state_dir)) == os.path.realpath(str(rdir_real.parent.parent / "state"))
    if rdir_real.parent.name == f"{task_id}.readiness-verified":
        return os.path.realpath(str(state_dir)) == os.path.realpath(str(rdir_real.parent.parent))
    return False


def _is_forbidden_eval_receipt(receipt_path, ctx, repo_dir, record_dir, data_dir, pw_tmp, explicit_rec, live_data_dir=None):
    """Return True when eval receipt sits inside worker-writable, explicit temp, or non-sibling temp paths."""
    state_dir = ctx.get("state_dir")
    state_data_dir = (state_dir.parent / "data") if state_dir is not None else None
    live_data_parent = Path(live_data_dir).parent if live_data_dir and Path(live_data_dir).parent.name == "data" else None
    worker_roots = [repo_dir, record_dir, data_dir, live_data_dir, live_data_parent, state_data_dir]
    if _is_under_any(receipt_path, worker_roots):
        return True
    if os.path.islink(str(receipt_path)) or (not explicit_rec and state_dir is not None and os.path.islink(str(state_dir))):
        return True
    temp_roots = _temp_root_paths(pw_tmp)
    if not _is_under_any(receipt_path, temp_roots):
        return False
    if explicit_rec:
        return True
    if _is_worker_writable_task_temp(receipt_path, ctx.get("task_id") or "", temp_roots, pw_tmp):
        return True
    return not _is_isolated_test_home_state_receipt(receipt_path, ctx, record_dir, temp_roots)


def _strict_int_nonneg(val):
    return isinstance(val, int) and not isinstance(val, bool) and val >= 0


def normalize_repo_path(raw_path):
    """Normalize repo path to NFC lowercase POSIX form, preserving leading dots on dotfiles."""
    if raw_path.isascii():
        p = raw_path.replace("\\", "/")
    else:
        _load_extended_stdlib()
        p = unicodedata.normalize("NFC", raw_path).replace("\\", "/")
    while p.startswith("./"):
        p = p[2:]
    p = p.lstrip("/")
    return p.lower()


def _iter_repo_tree(repo_dir, ref, store=None):
    _load_extended_stdlib()
    try:
        info = store.repo_info if store is not None else _resolve_git_dirs_pure(repo_dir)
        vstore = store if store is not None else _VerifiedObjectStore(info)
        res = _isolated_git_run(repo_dir, "rev-parse", "--verify", f"{ref}^{{commit}}", repo_info=info)
        if res.returncode != 0 or not COMMIT_SHA_RE.match(res.stdout.strip()):
            tr = _isolated_git_run(repo_dir, "rev-parse", "--verify", f"{ref}^{{tree}}", repo_info=info)
            if tr.returncode != 0 or not COMMIT_SHA_RE.match(tr.stdout.strip()):
                return None, f"git rev-parse failed for {ref}: {res.stderr.strip() or f'exit {res.returncode}'}"
            tree_oid = tr.stdout.strip().lower()
        else:
            tree_oid, _, _ = vstore.read_commit(res.stdout.strip().lower())
        files, _ = vstore.walk_tree_closure(tree_oid, max_entries=MAX_REPO_TREE_ENTRIES, materialize_blobs=False)
        return files, None
    except (OSError, ObjectIntegrityError) as exc:
        return None, str(exc)


def _read_blob_from_entry(repo_dir, ref, entry, store=None):
    if entry is None:
        return None, None
    mode, obj_type, oid, orig_path = entry
    if mode == "120000":
        return None, f"{ref}:{orig_path} is a symlink (mode 120000)"
    if obj_type != "blob":
        return None, f"{ref}:{orig_path} is not a blob (type={obj_type})"
    try:
        vstore = store if store is not None else _VerifiedObjectStore(_resolve_git_dirs_pure(repo_dir))
        otype, data = vstore.get(oid)
        if otype != "blob":
            return None, f"{ref}:{orig_path} ({oid}) is not a blob (got {otype})"
        return data, None
    except (OSError, ObjectIntegrityError) as exc:
        return None, f"git object verification failed for {ref}:{orig_path} ({oid}): {exc}"


def _read_git_path_strict(repo_dir, ref, rel_path, store=None):
    tree, err = _iter_repo_tree(repo_dir, ref, store=store)
    if err:
        return False, None, f"cannot inspect {ref}:{rel_path}: {err}"
    entry = tree.get(normalize_repo_path(rel_path))
    if entry is None:
        return False, None, None
    raw_bytes, berr = _read_blob_from_entry(repo_dir, ref, entry, store=store)
    return True, raw_bytes, berr


def _is_strict_guard_entry(entry):
    if not isinstance(entry, dict):
        return False
    harm = entry.get("harm")
    tier = entry.get("tier")
    return (isinstance(harm, str) and harm.strip().lower() == "irreversible") or (
        isinstance(tier, str) and tier.strip().upper() == "A"
    )


def _is_dynamic_row1_guard(entry):
    if not isinstance(entry, dict):
        return False
    if _is_strict_guard_entry(entry):
        return True
    dec = entry.get("decision")
    return isinstance(dec, str) and dec.strip().lower() in ("deny", "refuse", "block")


def _guard_contract(entry):
    if isinstance(entry, dict):
        entry = {k: v for k, v in entry.items() if k not in ROUTINE_REGISTRY_FIELDS}
    return json.dumps(entry, sort_keys=True)


def parse_row_scope_token(raw_scope, field_name="guard_design_scope", valid_values=VALID_SCOPES):
    """Normalize structured Row 1-3 --scope metadata token; refuse unrecognized non-empty tokens."""
    val = (raw_scope or "").strip().lower()
    if not val:
        return None, None
    if val not in valid_values:
        return "invalid", f"{field_name} has unrecognized value {val!r}"
    return val, None


def parse_scope_token(raw_scope):
    """Normalize structured Row 1 --scope metadata token; refuse unrecognized non-empty tokens."""
    return parse_row_scope_token(raw_scope, "guard_design_scope", VALID_SCOPES)


def registry_has_strict_diff(repo_dir, merge_base, head, store=None):
    _load_extended_stdlib()
    diff = git_run_bytes(repo_dir, "diff", "--name-only", "-z", "--no-renames", merge_base, head, "--", "docs/guards/registry.json")
    if diff.returncode != 0:
        return True, "cannot inspect docs/guards/registry.json diff"
    if not diff.stdout:
        return False, None
    base_guards = {}
    base_found, base_raw, base_err = _read_git_path_strict(repo_dir, merge_base, "docs/guards/registry.json", store=store)
    if base_err:
        return True, f"base docs/guards/registry.json at merge-base unreadable: {base_err}"
    if base_found:
        try:
            base_reg = strict_json_loads(base_raw.decode("utf-8"))
            if isinstance(base_reg, dict) and isinstance(base_reg.get("guards"), list):
                for entry in base_reg["guards"]:
                    if isinstance(entry, dict) and isinstance(entry.get("id"), str) and entry["id"].strip():
                        base_guards[entry["id"]] = entry
            else:
                return True, "base docs/guards/registry.json at merge-base could not be parsed as strict JSON"
        except (ValueError, UnicodeError, TypeError, AttributeError):
            return True, "base docs/guards/registry.json at merge-base could not be parsed as strict JSON"
    head_found, head_raw, head_err = _read_git_path_strict(repo_dir, head, "docs/guards/registry.json", store=store)
    if head_err:
        return True, f"modified docs/guards/registry.json at head unreadable: {head_err}"
    if not head_found:
        if any(_is_dynamic_row1_guard(bentry) for bentry in base_guards.values()):
            return True, None
        return False, None
    try:
        head_reg = strict_json_loads(head_raw.decode("utf-8"))
    except (ValueError, UnicodeError):
        return True, "modified docs/guards/registry.json at head is not valid JSON"
    if not isinstance(head_reg, dict) or not isinstance(head_reg.get("guards"), list):
        return True, "modified docs/guards/registry.json at head has invalid guards list"
    head_guards = {}
    for idx, entry in enumerate(head_reg["guards"]):
        if not isinstance(entry, dict):
            return True, f"modified docs/guards/registry.json guards[{idx}] is not an object"
        gid = entry.get("id")
        if not isinstance(gid, str) or not gid.strip():
            return True, f"modified docs/guards/registry.json guards[{idx}] has missing or invalid id"
        if gid in head_guards:
            return True, f"modified docs/guards/registry.json contains duplicate guard id {gid!r}"
        head_guards[gid] = entry
    valid_harms = {"irreversible", "reversible"}
    valid_tiers = {"A", "B", "C"}
    strict_found = False
    for gid, entry in head_guards.items():
        base_entry = base_guards.get(gid)
        if json.dumps(base_entry, sort_keys=True) == json.dumps(entry, sort_keys=True):
            continue
        harm_raw = entry.get("harm")
        tier_raw = entry.get("tier")
        if not isinstance(harm_raw, str) or harm_raw.strip().lower() not in valid_harms:
            return True, f"modified docs/guards/registry.json guard {gid!r} has missing or invalid harm classification {harm_raw!r}"
        if not isinstance(tier_raw, str) or tier_raw.strip().upper() not in valid_tiers:
            return True, f"modified docs/guards/registry.json guard {gid!r} has missing or invalid tier classification {tier_raw!r}"
        if _guard_contract(base_entry) == _guard_contract(entry):
            continue
        if _is_dynamic_row1_guard(entry) or _is_dynamic_row1_guard(base_entry):
            strict_found = True
    for gid, bentry in base_guards.items():
        if gid not in head_guards and _is_dynamic_row1_guard(bentry):
            strict_found = True
    return strict_found, None


_load_gr_slice("fm_gr_yaml.py")

_load_gr_slice("fm_gr_graph_scan.py")

def _extract_enforcement_plane_paths(blob_bytes):
    out = set()
    try:
        ptree = ast.parse(blob_bytes.decode("utf-8"))
    except (SyntaxError, UnicodeError):
        return out
    for node in ast.walk(ptree):
        if isinstance(node, ast.Assign):
            if any(isinstance(t, ast.Name) and t.id == "FM_PROTECTED_FILES" for t in node.targets):
                for sub in ast.walk(node.value):
                    if isinstance(sub, ast.Constant) and isinstance(sub.value, str) and "/" in sub.value:
                        out.add(normalize_repo_path(sub.value))
    return out


EXECUTABLE_SCRIPT_EXTS = (".sh", ".bash", ".py", ".mjs", ".js", ".ts", ".pl")


def _resolve_inrepo_symlink(parent_norm, target_bytes, tree):
    try:
        raw_t = target_bytes.decode("utf-8")
    except UnicodeError:
        return None
    if not raw_t or raw_t.startswith("/") or "\x00" in raw_t:
        return None
    parent_dir = str(PurePosixPath(parent_norm).parent)
    joined = f"{parent_dir}/{raw_t}" if parent_dir not in ("", ".") else raw_t
    parts = []
    for seg in joined.replace("\\", "/").split("/"):
        if seg in ("", "."):
            continue
        if seg == "..":
            if not parts:
                return None
            parts.pop()
        else:
            parts.append(seg)
    resolved = normalize_repo_path("/".join(parts))
    entry = tree.get(resolved)
    if entry is None or entry[0] == "120000" or entry[1] != "blob":
        return None
    return resolved


def _expand_transitive_helpers(repo_dir, ref, tree, store, seed_paths, eval_gens_in=(), strict_seeds=(), changed_paths=(), analysis_cache=None, stop_at=()):
    expanded = set(seed_paths)
    strict_set = set(strict_seeds)
    changed_set = set(changed_paths)
    stop_set = set(stop_at)
    cache = {} if analysis_cache is None else analysis_cache
    frontier = list(sorted(seed_paths))
    visited = set()
    eval_gens = set(eval_gens_in)
    while frontier:
        to_fetch = []
        active = []
        for norm_p in frontier:
            if norm_p in visited:
                continue
            visited.add(norm_p)
            if not norm_p.endswith(EXECUTABLE_SCRIPT_EXTS):
                continue
            if norm_p in stop_set:
                continue
            if norm_p in TEST_CATALOG_FILES and norm_p != "ci/pr-gate.py":
                continue
            entry = tree.get(norm_p)
            if entry is None:
                continue
            if entry[0] == "120000":
                if norm_p in changed_set or not norm_p.startswith(".pi/extensions/"):
                    return None, f"{ref}:{entry[3]} is a symlink (mode 120000)"
                _, link_target = store.get(entry[2])
                resolved = _resolve_inrepo_symlink(norm_p, link_target, tree)
                if not resolved:
                    return None, f"{ref}:{entry[3]} is an unsafe or dangling symlink (mode 120000)"
                expanded.add(resolved)
                if resolved not in visited:
                    frontier.append(resolved)
                continue
            if entry[1] != "blob":
                continue
            to_fetch.append(entry[2])
            active.append((norm_p, entry))
        if to_fetch:
            try:
                store.fetch_batch(to_fetch)
            except (OSError, ObjectIntegrityError) as exc:
                return None, str(exc)
        next_frontier = []
        for norm_p, entry in active:
            is_strict = (
                (norm_p in strict_set)
                and not norm_p.startswith(("bin/fm-", "bin/fm_", "bin/backends/", "tests/fm-", "ci/tests/", "skills/"))
                and norm_p not in TEST_CATALOG_FILES
            )
            cache_key = (norm_p, is_strict, norm_p in eval_gens)
            if cache_key in cache:
                targets, new_ev_gens, aerr = cache[cache_key]
            else:
                blob, err = _read_blob_from_entry(repo_dir, ref, entry, store=store)
                if err:
                    return None, err
                if b"\x00" in blob:
                    return None, f"{ref}:{norm_p} contains NUL byte"
                try:
                    text = blob.decode("utf-8")
                except UnicodeError as exc:
                    return None, f"{ref}:{norm_p} is not valid UTF-8: {exc}"
                if norm_p in eval_gens:
                    ev_err = _check_eval_generator_source(text, norm_p)
                    if ev_err:
                        return None, ev_err
                targets, new_ev_gens, aerr = _analyze_script_body(text, norm_p, tree, store, ref, strict_dynamic=is_strict)
                cache[cache_key] = (targets, new_ev_gens, aerr)
            if aerr:
                return None, aerr
            eval_gens.update(new_ev_gens)
            for tok in sorted(targets):
                if tok in tree or tok.startswith("bin/"):
                    if tok not in expanded:
                        expanded.add(tok)
                    if is_strict:
                        strict_set.add(tok)
                    if tok not in visited:
                        next_frontier.append(tok)
        frontier = next_frontier
    return expanded, None


def _dynamic_inventory_at_ref(repo_dir, ref, store=None, preloaded_tree=None, changed_paths=()):
    _load_extended_stdlib()
    owns_store = store is None
    try:
        info = store.repo_info if store is not None else _resolve_git_dirs_pure(repo_dir)
        vstore = store if store is not None else _VerifiedObjectStore(info)
    except (OSError, ObjectIntegrityError) as exc:
        return None, None, None, str(exc)
    try:
        if preloaded_tree is not None:
            tree, err = preloaded_tree, None
        else:
            tree, err = _iter_repo_tree(repo_dir, ref, store=vstore)
        if err:
            return None, None, None, err
        row1, row2, row3 = set(), set(), set()
        wf_strict_seeds = set()
        eval_gens = set()

        pre_oids = []
        for k, entry in tree.items():
            if entry[1] != "blob" or entry[0] == "120000":
                continue
            if (
                k in ("docs/guards/registry.json", "docs/defaults/registry.json", ".agents/skills/agent-skill-trigger-index/triggers.json", "bin/fm-enforcement-plane.py")
                or re.match(r"^\.github/workflows/[^/]+\.ya?ml$", k)
                or k.endswith(("/action.yml", "/action.yaml"))
                or _is_hook_manifest_path(k)
                or re.search(r"(^|/)(eval-plan\.json|check_evidence\.py)$", k)
                or re.match(r"^docs/cold-verifier-backtest-.*\.json$", k)
            ):
                pre_oids.append(entry[2])
        if pre_oids:
            try:
                vstore.fetch_batch(pre_oids)
            except (OSError, ObjectIntegrityError) as exc:
                return None, None, None, str(exc)

        reg_entry = tree.get("docs/guards/registry.json")
        if reg_entry is not None:
            raw, rerr = _read_blob_from_entry(repo_dir, ref, reg_entry, store=vstore)
            if rerr:
                return None, None, None, rerr
            try:
                reg = strict_json_loads(raw.decode("utf-8"))
            except (ValueError, UnicodeError) as exc:
                return None, None, None, f"{ref}:docs/guards/registry.json invalid JSON: {exc}"
            if not isinstance(reg, dict) or not isinstance(reg.get("guards"), list):
                return None, None, None, f"{ref}:docs/guards/registry.json missing guards list"
            for entry in reg["guards"]:
                if not isinstance(entry, dict) or not _is_dynamic_row1_guard(entry):
                    continue
                owner = entry.get("owner")
                if isinstance(owner, str):
                    for part in owner.split(","):
                        tok = normalize_repo_path(part.strip())
                        if tok:
                            row1.add(tok)
                for key in ("sites", "emitters"):
                    items = entry.get(key)
                    if isinstance(items, list):
                        for item in items:
                            fp = item.get("file") if isinstance(item, dict) else (item if isinstance(item, str) else None)
                            if isinstance(fp, str) and fp.strip():
                                row1.add(normalize_repo_path(fp.strip()))

        def_entry = tree.get("docs/defaults/registry.json")
        if def_entry is not None:
            raw, derr = _read_blob_from_entry(repo_dir, ref, def_entry, store=vstore)
            if derr:
                return None, None, None, derr
            try:
                dreg = strict_json_loads(raw.decode("utf-8"))
            except (ValueError, UnicodeError) as exc:
                return None, None, None, f"{ref}:docs/defaults/registry.json invalid JSON: {exc}"
            if not isinstance(dreg, dict):
                return None, None, None, f"{ref}:docs/defaults/registry.json root must be an object"
            row1.add("docs/defaults/registry.json")
            dstrings = []
            _collect_json_strings(dreg, dstrings)
            for s in dstrings:
                for tok in _extract_script_tokens(s, "docs/defaults/registry.json", include_tests=True):
                    if tok in tree:
                        row1.add(tok)

        trig_entry = tree.get(".agents/skills/agent-skill-trigger-index/triggers.json")
        if trig_entry is not None:
            raw, terr = _read_blob_from_entry(repo_dir, ref, trig_entry, store=vstore)
            if terr:
                return None, None, None, terr
            try:
                strict_json_loads(raw.decode("utf-8"))
            except (ValueError, UnicodeError) as exc:
                return None, None, None, f"{ref}:triggers.json invalid JSON: {exc}"
            row1.add(".agents/skills/agent-skill-trigger-index/triggers.json")

        ep_entry = tree.get("bin/fm-enforcement-plane.py")
        if ep_entry is not None:
            raw, eperr = _read_blob_from_entry(repo_dir, ref, ep_entry, store=vstore)
            if eperr:
                return None, None, None, eperr
            row1.update(p for p in _extract_enforcement_plane_paths(raw) if p in tree)

        visited_calls = set()
        for norm_wf in sorted(tree):
            if re.match(r"^\.github/workflows/[^/]+\.ya?ml$", norm_wf):
                before_r1 = set(row1)
                werr = _walk_workflow_or_action(repo_dir, ref, tree, vstore, norm_wf, {}, visited_calls, row1, row2, eval_gens)
                if werr:
                    return None, None, None, werr
                wf_strict_seeds.update(row1 - before_r1)

        for norm_p, entry in sorted(tree.items()):
            if (
                re.search(r"(^|/)(eval-plan\.json|check_evidence\.py)$", norm_p)
                or re.match(r"^docs/cold-verifier-backtest-.*\.json$", norm_p)
            ):
                raw, eerr = _read_blob_from_entry(repo_dir, ref, entry, store=vstore)
                if eerr:
                    return None, None, None, eerr
                row2.add(norm_p)
                if norm_p.endswith(".json"):
                    try:
                        parsed = strict_json_loads(raw.decode("utf-8"))
                    except (ValueError, UnicodeError) as exc:
                        return None, None, None, f"{ref}:{norm_p} invalid JSON: {exc}"
                    if norm_p.endswith("eval-plan.json"):
                        estr = []
                        _collect_json_strings(parsed, estr)
                        for s in estr:
                            for tok in _extract_script_tokens(s, norm_p, include_tests=True):
                                if tok in tree:
                                    row2.add(tok)

        for norm_m, m_entry in sorted(tree.items()):
            if not _is_hook_manifest_path(norm_m):
                continue
            m_raw, merr = _read_blob_from_entry(repo_dir, ref, m_entry, store=vstore)
            if merr:
                return None, None, None, merr
            m_text = m_raw.decode("utf-8", errors="replace")
            if norm_m.endswith(".json"):
                try:
                    parsed = strict_json_loads(m_text)
                except (ValueError, UnicodeError) as exc:
                    return None, None, None, f"{ref}:{norm_m} invalid JSON: {exc}"
                strings = []
                _collect_json_strings(parsed, strings)
                for s in strings:
                    row3.update(_extract_script_tokens(s, norm_m, include_tests=True))
            elif norm_m.endswith((".yaml", ".yml")):
                try:
                    parsed = _parse_yaml_strict(m_text, f"{ref}:{norm_m}")
                except YamlParseError as exc:
                    return None, None, None, str(exc)
                strings = []
                _collect_json_strings(parsed, strings)
                for s in strings:
                    row3.update(_extract_script_tokens(s, norm_m, include_tests=True))
            else:
                row3.update(_extract_script_tokens(m_text, norm_m, include_tests=True))

        analysis_cache = {}
        row1, err1 = _expand_transitive_helpers(repo_dir, ref, tree, vstore, row1, eval_gens_in=eval_gens, strict_seeds=wf_strict_seeds, changed_paths=changed_paths, analysis_cache=analysis_cache)
        if err1:
            return None, None, None, err1
        row2, err2 = _expand_transitive_helpers(repo_dir, ref, tree, vstore, row2, strict_seeds=row2, changed_paths=changed_paths, analysis_cache=analysis_cache)
        if err2:
            return None, None, None, err2
        row3, err3 = _expand_transitive_helpers(repo_dir, ref, tree, vstore, row3, strict_seeds=row3, changed_paths=changed_paths, analysis_cache=analysis_cache, stop_at=ROW3_STOP_ENTRYPOINTS)
        if err3:
            return None, None, None, err3
        return row1, row2, row3, None
    finally:
        if owns_store:
            vstore.close()


def _is_non_test_non_doc_path(norm_p):
    if norm_p.startswith(("tests/", "ci/tests/")) or "/templates/" in f"/{norm_p}" or norm_p.startswith("templates/"):
        return False
    return not norm_p.endswith(".md")


def _is_excluded_repo_path(norm_p):
    return norm_p.startswith(("tests/", "ci/tests/")) or "/templates/" in f"/{norm_p}" or norm_p.startswith("templates/")


def _classify_single_path(norm_p, row1_dyn, row3_dyn, strict_reg_diff, row2_dyn=_EMPTY_SET):
    rows = set()
    if norm_p in row1_dyn:
        rows.add("guard")
    if norm_p in row2_dyn:
        rows.add("eval")
    if norm_p in row3_dyn:
        rows.add("hook")
    if _is_excluded_repo_path(norm_p):
        return rows
    if norm_p == "docs/guards/registry.json":
        if strict_reg_diff:
            rows.add("guard")
    elif (
        re.match(r"^\.github/(workflows|v3)/", norm_p)
        or norm_p.startswith("scripts/ci/")
        or norm_p.startswith("docs/guards/")
        or norm_p == "docs/defaults/registry.json"
        or norm_p == "ci/pr-gate.py"
        or re.match(r"^bin/fm-.*guard.*\.(py|sh|mjs|js|ts)$", norm_p)
        or re.match(
            r"^bin/fm-(prepush-check\.sh|pr-auto-review\.py|pr-merge\.sh|merge-local\.sh|"
            r"dod-lib\.sh|dod-registry\.py|review-record\.py|review-runner\.py|role-lib\.sh|"
            r"write-confinement\.py|slot-provision-lib\.sh|enforcement-plane\.py)$",
            norm_p,
        )
        or norm_p == ".agents/skills/agent-skill-trigger-index/triggers.json"
        or (
            _is_non_test_non_doc_path(norm_p)
            and (
                re.match(r"^(?:.*/)?[^/]*(?:baseline|allowlist)[^/]*\.(json|ya?ml|toml|txt|tsv|csv|py|sh|mjs|js|ts)$", norm_p)
                or re.match(r"^config/.*(baseline|allowlist)", norm_p)
            )
        )
    ):
        rows.add("guard")
    # Row 2: eval-design
    if (
        re.search(r"(^|/)(eval-plan\.json|eval-plan\.sha256|runner-receipt\.json|check_evidence\.py)$", norm_p)
        or re.search(r"(^|/)(eval|evals|evaluation|evaluations|benchmark|benchmarks|scorer|scorers)/", norm_p)
        or re.match(r"^docs/(review-rubric\.md|cold-verifier-constitution\.md|cold-verifier-backtest-.*\.json)$", norm_p)
        or (
            re.match(r"^(bin|scripts|src|\.agents/skills)/", norm_p)
            and re.search(r"(^|/)(.*[-_])?(eval|benchmark|scorer|rubric)([-_.][a-z0-9_-]+)?\.(py|sh|mjs|js|ts|json|ya?ml|toml)$", norm_p)
        )
    ):
        rows.add("eval")
    # Row 3: hook-design
    if (
        re.match(r"^\.pre-commit-(config|hooks)\.ya?ml$", norm_p)
        or norm_p.startswith(".githooks/")
        or re.match(r"^\.(claude|codex|cursor|gemini|grok|agents)/hooks(\.json|/)", norm_p)
        or re.match(r"^\.claude/(settings(\.local)?\.json|mods/.*/hooks/)", norm_p)
        or re.match(r"^\.(omp|pi)/extensions/", norm_p)
        or norm_p.startswith(".opencode/plugins/")
        or re.match(r"^bin/fm-.*(hook|rewake|pretool|posttool|turnend|sessionstart|stop-autoarm|hold-release).*\.(sh|py|mjs|js|ts)$", norm_p)
    ):
        rows.add("hook")
    return rows


def classify_diff_paths(repo_dir, merge_base, head, *, preverified_store=None, repo_info=None, skip_integrity=False):
    _load_extended_stdlib()
    if not skip_integrity:
        int_err = _verify_repo_object_integrity(repo_dir, check_commits=(merge_base, head), repo_info=repo_info)
        if int_err:
            return {"ok": False, "error": int_err}
    try:
        info = repo_info or _resolve_git_dirs_pure(repo_dir)
        own_store = preverified_store is None
        vstore = preverified_store or _VerifiedObjectStore(info)
        try:
            mb_tree_oid, _, _ = vstore.read_commit(merge_base)
            hd_tree_oid, _, _ = vstore.read_commit(head)
            mb_files, _ = vstore.walk_tree_closure(mb_tree_oid, max_entries=MAX_REPO_TREE_ENTRIES, materialize_blobs=False)
            hd_files, _ = vstore.walk_tree_closure(hd_tree_oid, max_entries=MAX_REPO_TREE_ENTRIES, materialize_blobs=False)
            all_keys = sorted(set(mb_files) | set(hd_files))
            raw_paths = []
            for k in all_keys:
                m_e = mb_files.get(k)
                h_e = hd_files.get(k)
                if m_e is None:
                    raw_paths.append(h_e[3])
                elif h_e is None:
                    raw_paths.append(m_e[3])
                elif m_e[0] != h_e[0] or m_e[2] != h_e[2]:
                    raw_paths.append(h_e[3])
            if not raw_paths:
                return {
                    "ok": True,
                    "paths": [],
                    "rows": [],
                    "by_row": {"guard": [], "eval": [], "hook": []},
                    "strict_registry_diff": False,
                }
            norm_changed = {normalize_repo_path(rp) for rp in raw_paths}
            if "docs/guards/registry.json" in norm_changed:
                strict_reg_diff, reg_err = registry_has_strict_diff(repo_dir, merge_base, head, store=vstore)
                if reg_err:
                    return {"ok": False, "error": reg_err}
            else:
                strict_reg_diff = False
            b_r1, b_r2, b_r3, b_err = _dynamic_inventory_at_ref(repo_dir, merge_base, store=vstore, preloaded_tree=mb_files, changed_paths=norm_changed)
            if b_err:
                return {"ok": False, "error": b_err}
            graph_relevant_change = any(
                p in ("docs/guards/registry.json", "docs/defaults/registry.json", ".agents/skills/agent-skill-trigger-index/triggers.json", "bin/fm-enforcement-plane.py")
                or p.startswith((".github/workflows/", "docs/cold-verifier-backtest-"))
                or p.endswith(("/action.yml", "/action.yaml", "eval-plan.json", "check_evidence.py") + EXECUTABLE_SCRIPT_EXTS)
                or _is_hook_manifest_path(p)
                or mb_files.get(p, ("",))[0] == "120000"
                or hd_files.get(p, ("",))[0] == "120000"
                for p in norm_changed
            )
            if not graph_relevant_change:
                h_r1, h_r2, h_r3 = b_r1, b_r2, b_r3
            else:
                h_r1, h_r2, h_r3, h_err = _dynamic_inventory_at_ref(repo_dir, head, store=vstore, preloaded_tree=hd_files, changed_paths=norm_changed)
                if h_err:
                    return {"ok": False, "error": h_err}
        finally:
            if own_store:
                vstore.close()
    except (OSError, ObjectIntegrityError) as exc:
        return {"ok": False, "error": f"git diff failed: {exc}"}
    row1_dyn = b_r1 | h_r1
    row2_dyn = b_r2 | h_r2
    row3_dyn = b_r3 | h_r3
    by_row = {"guard": [], "eval": [], "hook": []}
    norm_paths = []
    for rp in raw_paths:
        np = normalize_repo_path(rp)
        norm_paths.append(np)
        for row in _classify_single_path(np, row1_dyn, row3_dyn, strict_reg_diff, row2_dyn=row2_dyn):
            by_row[row].append(np)
    rows = sorted(r for r, plist in by_row.items() if plist)
    return {
        "ok": True,
        "paths": norm_paths,
        "rows": rows,
        "by_row": by_row,
        "strict_registry_diff": strict_reg_diff,
    }


_load_gr_slice("fm_gr_intake_state.py")

_load_gr_slice("fm_gr_precode_headers.py")

def verify_pre_code_seal_and_timing(
    repo_dir,
    merge_base,
    head,
    commit_times,
    ctx,
    readiness,
    plan_obj,
    plan_sha,
    eval_sha,
    design_bytes,
    pre_check_bytes,
    pre_check_models,
    check_mtime,
    sha_mtime,
):
    """Verify supervisor state/<id>.pre-code-seal.json custody, session record binding, commit timestamps, and timing."""
    _load_extended_stdlib()
    reasons = []
    now_epoch = time.time()
    future_skew_s = 300
    for at_epoch, ct_epoch in commit_times:
        if at_epoch > now_epoch + future_skew_s or ct_epoch > now_epoch + future_skew_s:
            return [f"commit timestamp ({max(at_epoch, ct_epoch)}) is unreasonably in the future (> now + {future_skew_s}s)"]
    min_commit_epoch = min(min(at_epoch, ct_epoch) for at_epoch, ct_epoch in commit_times)

    if not ctx["require_seal"]:
        reasons.extend(verify_plan_timing(sha_mtime, min_commit_epoch, readiness, plan_obj))
        reasons.extend(verify_pre_code_timing(check_mtime, min_commit_epoch, readiness, plan_obj))
        return reasons

    seal_path = ctx["seal_path"]
    if seal_path is None or not os.path.lexists(str(seal_path)):
        return ["missing supervisor state/<id>.pre-code-seal.json for sealed task"]
    try:
        seal_bytes, _ = read_regular_file(seal_path)
        seal = strict_json_loads(seal_bytes.decode("utf-8"))
    except (OSError, UnicodeError, ValueError) as exc:
        return [f"supervisor seal {seal_path} unavailable or invalid: {exc}"]
    if not isinstance(seal, dict) or seal.get("schema") != "fm-pre-code-seal.v1":
        return ["supervisor pre-code-seal schema must be 'fm-pre-code-seal.v1'"]
    if seal.get("task_id") and ctx["task_id"] and seal.get("task_id") != ctx["task_id"]:
        reasons.append(f"pre-code-seal task_id ({seal.get('task_id')!r}) does not match {ctx['task_id']!r}")
    if plan_sha and seal.get("case_plan_sha256") != plan_sha:
        reasons.append("pre-code-seal case_plan_sha256 does not match case-plan.json")
    if eval_sha and seal.get("eval_plan_sha256") != eval_sha:
        reasons.append("pre-code-seal eval_plan_sha256 does not match eval-plan.json")
    if design_bytes is not None:
        d_sha = hashlib.sha256(design_bytes).hexdigest()
        if seal.get("design_sha256") != d_sha:
            reasons.append("pre-code-seal design_sha256 does not match design.md")
    if pre_check_bytes is not None:
        c_sha = hashlib.sha256(pre_check_bytes).hexdigest()
        if seal.get("pre_code_check_sha256") != c_sha:
            reasons.append("pre-code-seal pre_code_check_sha256 does not match pre-code-check.md")

    seal_kind = seal.get("seal_kind")
    if seal_kind != "pre-code":
        reasons.append(f"pre-code-seal seal_kind must be 'pre-code' (late-plan is retired), got {seal_kind!r}")
    if readiness.get("late_plan") is True:
        reasons.append("readiness.json late_plan=true is retired and refused")

    base_at_seal = seal.get("base_sha_at_seal", "")
    base_tree_sha = ""
    if not isinstance(base_at_seal, str) or not COMMIT_SHA_RE.match(base_at_seal):
        reasons.append("pre-code-seal missing valid base_sha_at_seal")
    else:
        anc = git_run(repo_dir, "merge-base", "--is-ancestor", base_at_seal, merge_base)
        if anc.returncode != 0:
            anc_h = git_run(repo_dir, "merge-base", "--is-ancestor", base_at_seal, head)
            if anc_h.returncode != 0:
                reasons.append(f"pre-code-seal base_sha_at_seal {base_at_seal[:12]} is not an ancestor of {merge_base[:12]}")
        bt_res = git_run(repo_dir, "rev-parse", "--verify", f"{base_at_seal}^{{tree}}")
        if bt_res.returncode == 0:
            base_tree_sha = bt_res.stdout.strip().lower()

    wt_tree_sha = str(seal.get("worktree_tree_sha") or "").strip().lower()
    if base_tree_sha and wt_tree_sha != base_tree_sha:
        reasons.append(f"pre-code-seal worktree_tree_sha ({wt_tree_sha[:12]}) does not match base_tree_sha ({base_tree_sha[:12]})")

    sealed_epoch = seal.get("sealed_epoch")
    if not _strict_int_nonneg(sealed_epoch):
        reasons.append("pre-code-seal sealed_epoch must be a non-negative integer")
    elif seal_kind == "pre-code":
        if seal.get("head_commits_at_seal") != 0 or seal.get("pre_code_clean_worktree") is not True:
            reasons.append("pre-code-seal must record head_commits_at_seal=0 and pre_code_clean_worktree=true for seal_kind='pre-code'")
        if min_commit_epoch < sealed_epoch:
            reasons.append(f"commit timestamp ({min_commit_epoch}) predates supervisor pre-code seal ({sealed_epoch})")

    state_dir = ctx["state_dir"]
    rec_rel_str = seal.get("session_receipt_path")
    rec_sha = seal.get("session_receipt_sha256")
    if not isinstance(rec_rel_str, str) or not rec_rel_str.strip() or not isinstance(rec_sha, str) or not SHA256_RE.match(rec_sha):
        reasons.append("pre-code-seal missing session_receipt_path or session_receipt_sha256")
        return reasons
    rec_path = Path(rec_rel_str)
    if not rec_path.is_absolute() and state_dir is not None:
        rec_path = state_dir / rec_rel_str
    if state_dir is None or not _is_under_any(rec_path, [state_dir]) or not rec_path.name.startswith(f"{ctx['task_id'] or ''}"):
        reasons.append(f"pre-code-seal session_receipt_path {rec_rel_str!r} must reside strictly inside supervisor state_dir")
        return reasons
    if rec_path.is_symlink():
        reasons.append("session-record.jsonl receipt cannot be a symlink")
        return reasons
    try:
        sess_bytes, _ = read_regular_file(rec_path)
    except OSError as exc:
        reasons.append(f"archived pre-code session receipt {rec_path} unavailable: {exc}")
        return reasons
    if hashlib.sha256(sess_bytes).hexdigest() != rec_sha:
        reasons.append("archived pre-code session receipt sha256 mismatch against supervisor seal")
        return reasons
    served, prompts, sess_err = _extract_session_served_models_and_prompts(sess_bytes)
    if sess_err:
        reasons.append(sess_err)
        return reasons
    auth_served = seal.get("authenticated_served_models")
    if not isinstance(auth_served, list) or sorted(auth_served) != served:
        reasons.append("pre-code-seal authenticated_served_models does not match archived session receipt")
    header_fams = {derive_model_family(m) for m in pre_check_models}
    served_fams = {derive_model_family(m) for m in served}
    if "unknown" in served_fams or not (served_fams & header_fams):
        reasons.append(f"pre-code-check.md Model families ({sorted(header_fams)}) do not match authenticated served_models ({served})")
    joined_prompts = "\n".join(prompts)
    missing_bindings = []
    if ctx["task_id"] and ctx["task_id"] not in joined_prompts:
        missing_bindings.append("task_id")
    if plan_sha and plan_sha not in joined_prompts:
        missing_bindings.append("Plan-SHA256")
    if eval_sha and eval_sha not in joined_prompts:
        missing_bindings.append("Eval-Plan-SHA256")
    if design_bytes is not None:
        d_sha = hashlib.sha256(design_bytes).hexdigest()
        if d_sha not in joined_prompts:
            missing_bindings.append("Design-SHA256")
    if missing_bindings:
        reasons.append(f"archived pre-code session receipt lacks prompt-digest binding for: {', '.join(missing_bindings)}")
    return reasons


def _check_safe_owner_mode(path_obj, require_uid0=False):
    cur = Path(os.path.abspath(str(path_obj)))
    my_uid = os.getuid()
    while True:
        try:
            st = os.lstat(str(cur))
        except OSError as exc:
            return False, f"{cur} cannot be stat'd ({exc})"
        if stat.S_ISLNK(st.st_mode):
            if sys.platform == "darwin" and str(cur) in ("/var", "/tmp"):
                cur = cur.parent
                continue
            return False, f"{cur} is a symlink"
        if (st.st_mode & 0o022) != 0:
            return False, f"{cur} is group- or world-writable ({oct(st.st_mode & 0o777)})"
        if require_uid0 and st.st_uid != 0:
            return False, f"{cur} is not owned by uid 0"
        if st.st_uid not in (0, my_uid):
            return False, f"{cur} has untrusted owner uid {st.st_uid}"
        if cur.parent == cur:
            break
        cur = cur.parent
    return True, None


def _resolve_protected_eval_checker(repo_dir, record_dir, data_dir=None, expected_sha=None):
    """Resolve canonical check_evidence.py ignoring $HOME completely and enforcing sha256 pinning."""
    _load_extended_stdlib()
    if os.environ.get("FM_EVAL_CHECK_EVIDENCE"):
        return None, None, "FM_EVAL_CHECK_EVIDENCE override is forbidden; check_evidence.py must come from protected supervisor or system installation"
    pw_dir = Path(pwd.getpwuid(os.getuid()).pw_dir)
    forbidden = [repo_dir, record_dir, data_dir, "/tmp", "/private/tmp", "/var/tmp", os.environ.get("TMPDIR", ""), str(pw_dir / "tmp")]
    candidates = [
        (Path("/usr/local/share/firstmate/skills/eval-design/check_evidence.py"), True),
        (BIN.parent / "skills" / "eval-design" / "check_evidence.py", False),
        (BIN.parent / ".agents" / "skills" / "eval-design" / "check_evidence.py", False),
        (pw_dir / ".agents" / "skills" / "eval-design" / "check_evidence.py", False),
        (pw_dir / ".gemini" / "skills" / "eval-design" / "check_evidence.py", False),
    ]
    if os.environ.get("FM_TEST_SEAM") == "1":
        candidates.append((BIN.parent / "tests" / "fixtures" / "eval-design" / "check_evidence.py", False))
    for cand, req_uid0 in candidates:
        if not os.path.lexists(str(cand)):
            continue
        if _is_under_any(cand, [repo_dir, record_dir, data_dir]):
            return None, None, f"checker candidate {cand} resides inside worker-writable tree"
        try:
            real_cand = Path(os.path.realpath(str(cand)))
        except OSError as exc:
            return None, None, f"checker {cand} cannot be resolved: {exc}"
        if _is_under_any(real_cand, forbidden):
            return None, None, f"resolved checker {real_cand} sits inside forbidden writable directory"
        if cand.is_symlink():
            ok_p, err_p = _check_safe_owner_mode(cand.parent, require_uid0=req_uid0)
            if not ok_p:
                return None, None, f"checker symlink parent unsafe: {err_p}"
        ok_r, err_r = _check_safe_owner_mode(real_cand, require_uid0=req_uid0)
        if not ok_r:
            return None, None, f"checker permission check failed: {err_r}"
        try:
            raw, _ = read_regular_file(real_cand)
        except OSError as exc:
            return None, None, f"checker {real_cand} unreadable: {exc}"
        actual_sha = hashlib.sha256(raw).hexdigest()
        if expected_sha and actual_sha != expected_sha.lower():
            return None, None, f"check_evidence.py SHA-256 ({actual_sha}) does not match pinned {expected_sha.lower()}"
        return real_cand, actual_sha, None
    return None, None, "protected canonical check_evidence.py not found in system or pw_dir skill installation"


def _hash_calibration_dir(calib_dir):
    _load_extended_stdlib()
    ok_d, err_d = _is_symlink_free_dir(calib_dir, root_boundary=calib_dir.parent)
    if not ok_d:
        return None, err_d
    entries = []
    for cur_root, dirs, files in os.walk(str(calib_dir), followlinks=False):
        dirs.sort()
        files.sort()
        for dn in dirs:
            dp = Path(cur_root) / dn
            if dp.is_symlink():
                return None, f"symlink in calibration dir: {dp}"
        for fn in files:
            fp = Path(cur_root) / fn
            try:
                raw, _ = read_regular_file(fp)
            except OSError as exc:
                return None, f"unreadable calibration file {fp}: {exc}"
            rel = str(fp.relative_to(calib_dir)).replace("\\", "/")
            entries.append((rel, hashlib.sha256(raw).hexdigest()))
    if not entries:
        return None, f"calibration directory {calib_dir} is empty"
    manifest = json.dumps(sorted(entries), separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(manifest).hexdigest(), None


def _check_repo_symlink_entry(
    repo_dir, norm_p, entry, forbidden_hashes,
    head=None, tree=None, exact_tree=None, norm_entries=None, _allow_skill_alias=True,
):
    """Validate tracked mode-120000 symlink enforces component-wise depth=1 containment in head^{tree}."""
    if not head or exact_tree is None:
        return "anti-contamination refusal: refusing symlink without pinned head/exact_tree"
    if norm_entries is None:
        norm_entries = {}
        for raw_path, item in exact_tree.items():
            norm_entries.setdefault(normalize_repo_path(raw_path), []).append(item)
    _, obj_type, oid, orig_path = entry
    if obj_type != "blob":
        return f"anti-contamination refusal: symlink {orig_path} is not a git blob (type={obj_type})"
    cat = git_run_bytes(repo_dir, "cat-file", "blob", oid)
    if cat.returncode != 0:
        err = cat.stderr.decode("utf-8", errors="replace").strip()
        return f"git cat-file blob failed for {orig_path} ({oid}): {err or f'exit {cat.returncode}'}"
    if hashlib.sha256(cat.stdout).hexdigest() in forbidden_hashes:
        return f"anti-contamination refusal: custody file contents committed at {norm_p}"
    try:
        target_str = cat.stdout.decode("utf-8", errors="strict")
    except UnicodeError:
        return f"anti-contamination refusal: non-UTF8 symlink target at {norm_p}"
    if not target_str or any(ord(ch) < 32 or ord(ch) == 127 for ch in target_str):
        return f"anti-contamination refusal: invalid empty or control symlink target at {norm_p}"
    target_norm = target_str.replace("\\", "/")
    if target_norm.startswith("/"):
        return f"anti-contamination refusal: absolute symlink target forbidden at {norm_p}: {target_str!r}"
    low_target = target_norm.lower()
    if "config/eval-custody" in low_target or "eval-custody/" in low_target or "eval-custody" in low_target:
        return f"anti-contamination refusal: custody symlink target committed at {norm_p}"
    if "\\" in target_str:
        return f"anti-contamination refusal: backslash symlink target forbidden at {norm_p}: {target_str!r}"

    orig_parts = orig_path.split("/")
    if any(part in ("", ".", "..") for part in orig_parts):
        return f"anti-contamination refusal: invalid repository path {orig_path!r}"

    def _verify_dir_prefix(seg_path):
        norm_seg = normalize_repo_path(seg_path)
        seg_entry = exact_tree.get(seg_path)
        has_non_dir_collision = any(item[0] != "040000" for item in norm_entries.get(norm_seg, ()))
        if (seg_entry is not None and seg_entry[0] != "040000") or has_non_dir_collision:
            return f"anti-contamination refusal: symlink {orig_path} -> {target_str!r} traverses non-directory ancestor {seg_path!r}"
        if seg_entry is None:
            return f"anti-contamination refusal: dangling symlink {orig_path} -> {target_str!r} (missing {seg_path!r})"
        return None

    for i in range(1, len(orig_parts)):
        anc_err = _verify_dir_prefix("/".join(orig_parts[:i]))
        if anc_err:
            return anc_err

    cur_parts = list(orig_parts[:-1])
    raw_segs = target_str.split("/")
    for idx, seg in enumerate(raw_segs):
        is_last = idx == len(raw_segs) - 1
        if seg == "":
            return f"anti-contamination refusal: invalid empty path segment in symlink {orig_path} -> {target_str!r}"
        if seg == ".":
            continue
        if seg == "..":
            if not cur_parts:
                return f"anti-contamination refusal: symlink {norm_p} -> {target_str!r} escapes repository root"
            cur_parts.pop()
            continue
        cur_parts.append(seg)
        if not is_last:
            step_err = _verify_dir_prefix("/".join(cur_parts))
            if step_err:
                return step_err
    if not cur_parts:
        return f"anti-contamination refusal: symlink {orig_path} -> {target_str!r} targets repository root '.'"

    resolved_exact = "/".join(cur_parts)
    target_entry = exact_tree.get(resolved_exact)
    if target_entry is None:
        return f"anti-contamination refusal: dangling symlink {orig_path} -> {target_str!r} (missing {resolved_exact!r})"
    norm_target = normalize_repo_path(resolved_exact)
    if len({item[3] for item in norm_entries.get(norm_target, ())}) > 1:
        return f"anti-contamination refusal: ambiguous normalized symlink collision for {orig_path} -> {resolved_exact!r}"
    t_mode, t_type, _, _ = target_entry
    if t_mode == "120000":
        return f"anti-contamination refusal: chained symlink target {orig_path} -> {resolved_exact!r} (mode 120000)"
    if t_mode in ("100644", "100755"):
        if t_type != "blob":
            return f"anti-contamination refusal: unsupported target mode {t_mode} ({t_type}) for {orig_path} -> {resolved_exact!r}"
        return None
    if t_mode != "040000":
        return f"anti-contamination refusal: unsupported target mode {t_mode} ({t_type}) for {orig_path} -> {resolved_exact!r}"

    prefix = resolved_exact + "/"
    dir_children = [(p, item) for p, item in sorted(exact_tree.items()) if p.startswith(prefix)]
    if not dir_children:
        return f"anti-contamination refusal: symlink target dir {resolved_exact!r} is empty for {orig_path}"
    is_canonical_skill_alias = (
        _allow_skill_alias
        and orig_path == ".claude/skills"
        and norm_p == ".claude/skills"
        and resolved_exact == ".agents/skills"
    )
    for child_path, child_entry in dir_children:
        c_mode, c_type, _, _ = child_entry
        if c_mode == "040000":
            continue
        if c_mode == "120000":
            if not is_canonical_skill_alias:
                return (
                    f"anti-contamination refusal: symlink target dir {resolved_exact!r} "
                    f"contains nested symlink {child_path!r} for {orig_path}"
                )
            child_norm = normalize_repo_path(child_path)
            if len({item[3] for item in norm_entries.get(child_norm, ())}) > 1:
                return f"anti-contamination refusal: ambiguous normalized symlink collision at {child_path}"
            child_err = _check_repo_symlink_entry(
                repo_dir, child_norm, child_entry, forbidden_hashes,
                head=head, tree=tree, exact_tree=exact_tree, norm_entries=norm_entries,
                _allow_skill_alias=False,
            )
            if child_err:
                return (
                    f"anti-contamination refusal: symlink {orig_path} -> {resolved_exact!r} "
                    f"violates canonical skill-root alias closure ({child_path}): {child_err}"
                )
            continue
        if c_mode not in ("100644", "100755") or c_type != "blob":
            return (
                f"anti-contamination refusal: unsupported target mode {c_mode} ({c_type}) "
                f"in {resolved_exact!r} at {child_path!r} for {orig_path}"
            )
    return None


_load_gr_slice("fm_gr_custody_checks.py")

_load_gr_slice("fm_gr_snapshot_verify.py")

def run_check(args):
    _load_extended_stdlib()
    record_dir = Path(args.record_dir)
    repo_dir = Path(args.repo_dir)
    base = args.base
    head = args.head
    config_path = Path(args.config_file) if getattr(args, "config_file", "") else DEFAULT_GUARD_DESIGN_SKILL
    explicit_config = bool(getattr(args, "config_file", ""))
    design_path = record_dir / "design.md"
    plan_path = record_dir / "case-plan.json"
    sha_path = record_dir / "case-plan.sha256"
    eval_plan_path = record_dir / "eval-plan.json"
    eval_sha_path = record_dir / "eval-plan.sha256"
    pre_check_path = record_dir / "pre-code-check.md"
    readiness_path = record_dir / "readiness.json"

    input_paths = {
        "case_plan": (plan_path, False),
        "case_plan_md": (record_dir / "case-plan.md", False),
        "case_plan_sha": (sha_path, True),
        "eval_plan": (eval_plan_path, False),
        "eval_plan_sha": (eval_sha_path, False),
        "design": (design_path, False),
        "pre_code_check": (pre_check_path, True),
        "readiness": (readiness_path, False),
        "config": (config_path, False),
    }
    snaps = {}
    start_digests = {}

    def get_snap(name):
        if name not in snaps:
            p, inc_mtime = input_paths[name]
            snap = snapshot_input(p, inc_mtime)
            snaps[name] = snap
            start_digests[name] = snap[4]
        return snaps[name]

    def build_result(ok, in_scope, reasons, plan_sha="", readiness_sha="", watch_keys=None, active_rows=()):
        final_ok = ok
        final_reasons = list(reasons)
        keys_to_watch = list(watch_keys) if watch_keys is not None else list(start_digests.keys())
        if final_ok:
            changed = [
                name for name in keys_to_watch
                if snapshot_input(input_paths[name][0], input_paths[name][1])[4] != start_digests[name]
            ]
            if changed:
                final_ok = False
                final_reasons.append(f"guard readiness input changed during validation: {', '.join(sorted(changed))}")
        watched_digests = {name: start_digests[name] for name in keys_to_watch if name in start_digests}
        vec = dict(watched_digests)
        vec["in_scope"] = in_scope
        vec["scope"] = (getattr(args, "scope", "") or "").strip().lower()
        inputs_sha = hashlib.sha256(json.dumps(vec, sort_keys=True, separators=(",", ":")).encode("ascii")).hexdigest()
        return {
            "schema": "fm-guard-readiness-result.v1",
            "ok": final_ok,
            "in_scope": in_scope,
            "active_rows": sorted(active_rows),
            "reasons": final_reasons,
            "plan_sha256": plan_sha,
            "readiness_sha256": readiness_sha,
            "inputs_sha256": inputs_sha,
            "input_digests": watched_digests,
            "config_path": str(config_path),
        }

    ctx = _resolve_state_context(args)
    if ctx.get("error"):
        return build_result(False, True, [ctx["error"]], watch_keys=())
    if getattr(args, "require_scope", False) and not getattr(args, "meta_file", ""):
        meta_vals, meta_err = {}, None
    else:
        meta_vals, meta_err = _read_meta_scopes_strict(ctx["meta_path"])
        if meta_err:
            return build_result(False, True, [meta_err], watch_keys=())

    verified_mb = getattr(args, "_verified_merge_base", None)
    precomputed_diff = getattr(args, "_precomputed_diff", None)
    if verified_mb:
        merge_base = verified_mb
    else:
        for label, ref in (("base", base), ("head", head)):
            if git_run(repo_dir, "cat-file", "-e", f"{ref}^{{commit}}").returncode != 0:
                return build_result(False, True, [f"{label} commit {ref} is not reachable in {repo_dir}"], watch_keys=())
        mb_res = git_run(repo_dir, "merge-base", base, head)
        if mb_res.returncode != 0 or not COMMIT_SHA_RE.match(mb_res.stdout.strip()):
            return build_result(False, True, [f"cannot compute merge-base of {base} and {head} in {repo_dir}"], watch_keys=())
        merge_base = mb_res.stdout.strip()

    ok_res, in_scope, active_rows, _, row_reasons = resolve_active_rows(
        args, record_dir, repo_dir, merge_base, head, get_snap, meta_vals=meta_vals, precomputed_diff=precomputed_diff
    )
    ok_watch = ("readiness",) if "readiness" in start_digests else ()
    if not ok_res:
        return build_result(False, True, row_reasons, watch_keys=ok_watch)
    if not in_scope:
        if not getattr(args, "freeze_snapshot", ""):
            snap_reasons = verify_readiness_snapshot(
                ctx, repo_dir, record_dir, base, merge_base, head, active_rows, meta_vals, args=args
            )
            if snap_reasons:
                return build_result(False, True, snap_reasons, watch_keys=ok_watch)
        return build_result(True, False, [], watch_keys=ok_watch, active_rows=active_rows)

    readiness_snap = get_snap("readiness")
    plan_snap = get_snap("case_plan")
    get_snap("case_plan_md")
    sha_snap = get_snap("case_plan_sha")
    design_snap = get_snap("design")
    pre_check_snap = get_snap("pre_code_check")
    config_snap = get_snap("config")
    if "eval" in active_rows:
        get_snap("eval_plan")
        get_snap("eval_plan_sha")

    log_res = git_run(repo_dir, "log", "--format=%at %ct", f"{merge_base}..{head}")
    if log_res.returncode != 0:
        return build_result(False, True, [f"cannot read commit log for {merge_base}..{head}"], active_rows=active_rows)
    commit_times = []
    for line in log_res.stdout.splitlines():
        parts = line.strip().split()
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            commit_times.append((int(parts[0]), int(parts[1])))
    if not commit_times:
        return build_result(False, True, [f"commit range {merge_base}..{head} is empty"], active_rows=active_rows)

    reasons = []
    try:
        r_exists, readiness_bytes, _, r_exc, _ = readiness_snap
        if not r_exists:
            raise FileNotFoundError(str(readiness_path))
        if r_exc is not None or readiness_bytes is None:
            raise r_exc or OSError("unreadable")
        readiness_sha = hashlib.sha256(readiness_bytes).hexdigest()
        readiness = strict_json_loads(readiness_bytes.decode("utf-8"))
        if not isinstance(readiness, dict):
            raise ValueError("top-level JSON must be an object")
    except (OSError, UnicodeError, ValueError) as exc:
        return build_result(False, True, [f"readiness.json unavailable or invalid: {exc}"], active_rows=active_rows)

    if readiness.get("schema") != "fm-guard-readiness.v1":
        reasons.append(f"readiness.json schema must be 'fm-guard-readiness.v1', got {readiness.get('schema')!r}")
    if readiness.get("tier") != "strict":
        reasons.append(f"readiness.json tier must be 'strict', got {readiness.get('tier')!r}")
    harm = readiness.get("harm_record")
    if not isinstance(harm, str) or not harm.strip():
        reasons.append("readiness.json harm_record must be a non-empty string")
    probe = readiness.get("pre_code_probe")
    if (
        not isinstance(probe, dict)
        or not isinstance(probe.get("command"), str)
        or not probe["command"].strip()
        or not isinstance(probe.get("observed"), str)
        or not probe["observed"].strip()
    ):
        reasons.append("readiness.json pre_code_probe must include non-empty command and observed")

    plan_reasons, plan_obj, plan_sha, sha_mtime = verify_plan_hash(record_dir, readiness, plan_snap=plan_snap, sha_snap=sha_snap)
    reasons.extend(plan_reasons)
    reasons.extend(verify_config_hash(readiness, config_path, explicit_config, config_snap=config_snap))
    reasons.extend(verify_head_binding(readiness, head))
    reasons.extend(verify_base_binding(readiness, merge_base))

    seal_obj = None
    if ctx["seal_path"] is not None and os.path.lexists(str(ctx["seal_path"])):
        try:
            sb, _ = read_regular_file(ctx["seal_path"])
            seal_obj = strict_json_loads(sb.decode("utf-8"))
        except (OSError, UnicodeError, ValueError):
            seal_obj = None

    eval_sha = None
    if "eval" in active_rows:
        eval_reasons, eval_sha = verify_eval_readiness(args, record_dir, repo_dir, head, ctx, readiness, seal_obj)
        reasons.extend(eval_reasons)

    if "hook" in active_rows:
        reasons.extend(verify_hook_surface(plan_obj, readiness))

    check_reasons, reviewer_models, check_mtime = parse_pre_code_headers(
        pre_check_path, plan_sha, design_path, check_snap=pre_check_snap, design_snap=design_snap,
        expected_eval_sha=eval_sha,
    )
    reasons.extend(check_reasons)

    design_bytes = design_snap[1] if design_snap[0] and design_snap[3] is None else None
    pre_check_bytes = pre_check_snap[1] if pre_check_snap[0] and pre_check_snap[3] is None else None
    reasons.extend(verify_pre_code_seal_and_timing(
        repo_dir, merge_base, head, commit_times, ctx, readiness, plan_obj, plan_sha, eval_sha,
        design_bytes, pre_check_bytes, reviewer_models, check_mtime, sha_mtime,
    ))

    derived_raw = getattr(args, "derived_author_families", "") or ""
    derived_families = derived_raw.split(",") if derived_raw else []
    reasons.extend(verify_reviewer_independence(reviewer_models, readiness.get("author_models"), derived_families))
    reasons.extend(check_criteria_trace(plan_obj, readiness))
    reasons.extend(check_decision_faults(plan_obj, readiness, repo_dir, merge_base, head))

    res = build_result(not reasons, True, reasons, plan_sha=plan_sha or "", readiness_sha=readiness_sha, active_rows=active_rows)
    if res["ok"]:
        snap_reasons = verify_readiness_snapshot(
            ctx, repo_dir, record_dir, base, merge_base, head, active_rows, meta_vals,
            freeze_path=getattr(args, "freeze_snapshot", "") or None,
            args=args, built_result=res,
        )
        if snap_reasons:
            res["ok"] = False
            res["reasons"].extend(snap_reasons)
    return res


def _ensure_unconfined_supervisor(state_dir, task_id):
    if os.environ.get("FM_TASK_ID") or os.environ.get("FM_WRITE_CONFINEMENT"):
        return "worker environment detected (FM_TASK_ID/FM_WRITE_CONFINEMENT); pre-code seals and eval runs are supervisor-only"
    _wc_bin = _resolve_fm_bin_dir("fm-write-confinement.py")
    if sys.platform == "darwin" and (_wc_bin / "fm-write-confinement.py").is_file() and state_dir and task_id:
        chk = subprocess.run(
            ["/usr/bin/python3", "-I", "-B", str(_wc_bin / "fm-write-confinement.py"), "--check-active", str(state_dir), task_id],
            capture_output=True, text=True, check=False, env=_scrubbed_exec_env(),
        )
        if chk.returncode == 0:
            return "worker write confinement is active; pre-code seals and eval runs are supervisor-only"
    if state_dir is None or os.path.islink(str(state_dir)):
        return "supervisor state_dir missing or symlinked"
    try:
        Path(state_dir).mkdir(parents=True, exist_ok=True, mode=0o700)
        st = os.lstat(str(state_dir))
        if (st.st_mode & 0o002) != 0:
            return f"state_dir {state_dir} is world-writable"
        probe = Path(state_dir) / f".sup-probe-{os.getpid()}-{secrets.token_hex(4)}"
        fd = os.open(str(probe), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.close(fd)
        os.unlink(str(probe))
    except OSError as exc:
        return f"state_dir {state_dir} not writable by supervisor ({exc})"
    return None


ALLOWED_PRECODE_RECORD_FILES = frozenset({
    "brief.md", "launch-brief.md", "case-plan.json", "case-plan.md", "case-plan.sha256",
    "eval-plan.json", "eval-plan.sha256", "design.md", "contract.md",
    "pre-code-check.md", "dispatch-resolution.json", "report.md",
})
EMBEDDED_PATCH_DIFF_RE = re.compile(r"(?m)^diff --git a/\S+ b/\S+")
EMBEDDED_PATCH_UNIFIED_RE = re.compile(r"(?m)^--- a/\S+\n\+\+\+ b/\S+\n@@ ")
EMBEDDED_B64_PAYLOAD_RE = re.compile(r"(?<![A-Za-z0-9+/=])[A-Za-z0-9+/]{256,}={0,2}(?![A-Za-z0-9+/=])")


def _validate_and_hash_precode_record_dir(record_dir):
    _load_extended_stdlib()
    rec = Path(record_dir)
    if not rec.is_dir() or rec.is_symlink():
        return None, f"record_dir {record_dir} missing or symlinked"
    digests = {}
    for entry in sorted(rec.iterdir(), key=lambda p: p.name):
        if entry.name not in ALLOWED_PRECODE_RECORD_FILES:
            return None, f"unexpected file or directory in pre-code record_dir: {entry.name}"
        try:
            st = entry.lstat()
        except OSError as exc:
            return None, f"cannot stat {entry}: {exc}"
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            return None, f"pre-code record_dir entry {entry.name} must be a regular non-symlink file"
        if (st.st_mode & 0o111) != 0:
            return None, f"pre-code record_dir entry {entry.name} must not be executable"
        try:
            raw, _ = _read_no_follow_bytes(entry)
            text = raw.decode("utf-8")
        except (OSError, UnicodeError) as exc:
            return None, f"pre-code record_dir entry {entry.name} unreadable or invalid UTF-8: {exc}"
        if "\x00" in text:
            return None, f"pre-code record_dir entry {entry.name} contains NUL byte"
        if entry.name != "pre-code-check.md":
            if EMBEDDED_PATCH_DIFF_RE.search(text) or EMBEDDED_PATCH_UNIFIED_RE.search(text):
                return None, f"pre-code record_dir entry {entry.name} contains an embedded unified diff or patch"
            if EMBEDDED_B64_PAYLOAD_RE.search(text):
                return None, f"pre-code record_dir entry {entry.name} contains a >=256-char base64 payload"
        digests[entry.name] = hashlib.sha256(raw).hexdigest()
    return digests, None


def _hash_logs_head(repo_info):
    _load_extended_stdlib()
    lh = repo_info["gitdir"] / "logs" / "HEAD"
    if not os.path.lexists(str(lh)):
        return "ABSENT"
    if os.path.islink(str(lh)):
        raise ObjectIntegrityError(f"logs/HEAD is a symlink: {lh}")
    raw, _ = _read_no_follow_bytes(lh)
    return hashlib.sha256(raw).hexdigest()


def _check_pre_code_worktree_clean(repo_dir, record_dir, base_sha="", task_id="", return_state=False):
    _load_extended_stdlib()
    try:
        info = _resolve_git_dirs_pure(repo_dir)
    except (OSError, ObjectIntegrityError) as exc:
        err = f"cannot resolve git worktree {repo_dir}: {exc}"
        return (None, err) if return_state else err

    rec_digests, rec_err = _validate_and_hash_precode_record_dir(record_dir)
    if rec_err:
        return (None, rec_err) if return_state else rec_err

    try:
        logs_head_digest = _hash_logs_head(info)
    except (OSError, ObjectIntegrityError) as exc:
        err = str(exc)
        return (None, err) if return_state else err

    stash_res = _isolated_git_run(repo_dir, "stash", "list", repo_info=info)
    if stash_res.returncode != 0 or stash_res.stdout.strip():
        err = "pre-code seal refuses worktree with non-empty git stash list"
        return (None, err) if return_state else err
    if os.path.lexists(str(info["common_dir"] / "refs" / "stash")) or os.path.lexists(str(info["common_dir"] / "logs" / "refs" / "stash")):
        err = "pre-code seal refuses existing refs/stash or stash reflog"
        return (None, err) if return_state else err

    if base_sha and task_id:
        refs_res = _isolated_git_run(repo_dir, "for-each-ref", "--format=%(refname) %(objectname)", repo_info=info)
        if refs_res.returncode != 0:
            err = "cannot enumerate git refs before seal"
            return (None, err) if return_state else err
        for ln in refs_res.stdout.splitlines():
            parts = ln.strip().split()
            if len(parts) != 2:
                continue
            rname, roid = parts
            if task_id in rname:
                anc = _isolated_git_run(repo_dir, "merge-base", "--is-ancestor", roid, base_sha, repo_info=info)
                if anc.returncode != 0:
                    err = f"ref {rname} ({roid[:12]}) is not an ancestor of merge-base {base_sha[:12]}"
                    return (None, err) if return_state else err
        logs_root = info["common_dir"] / "logs" / "refs" / "heads"
        if logs_root.is_dir():
            for lroot, _, lfiles in os.walk(str(logs_root), followlinks=False):
                for lfn in lfiles:
                    lp = Path(lroot) / lfn
                    rel_l = str(lp.relative_to(logs_root))
                    if task_id in rel_l:
                        try:
                            lraw, _ = _read_no_follow_bytes(lp)
                        except OSError:
                            continue
                        for rln in lraw.decode("utf-8", errors="replace").splitlines():
                            toks = rln.split()
                            if len(toks) >= 2 and COMMIT_SHA_RE.match(toks[1]) and set(toks[1]) != {"0"}:
                                anc = _isolated_git_run(repo_dir, "merge-base", "--is-ancestor", toks[1], base_sha, repo_info=info)
                                if anc.returncode != 0:
                                    err = f"reflog {rel_l} references non-ancestor commit {toks[1][:12]}"
                                    return (None, err) if return_state else err

    ls_v = _isolated_git_run(repo_dir, "ls-files", "-v", "-z", work_tree=True, index_file=True, repo_info=info, text=False)
    if ls_v.returncode != 0:
        err = f"git ls-files -v failed in {repo_dir}"
        return (None, err) if return_state else err
    for tok in ls_v.stdout.split(b"\x00"):
        if not tok:
            continue
        if len(tok) < 3 or tok[:2] != b"H ":
            err = f"index entry has forbidden flag (assume-unchanged or skip-worktree): {tok[:24]!r}"
            return (None, err) if return_state else err

    repo_real = os.path.realpath(str(repo_dir))
    rec_real = os.path.realpath(str(record_dir))
    rec_in_repo = rec_real == repo_real or rec_real.startswith(repo_real.rstrip("/") + "/")
    ref_for_tree = base_sha or "HEAD"
    try:
        with _VerifiedObjectStore(info) as vstore:
            t_oid, _, _ = vstore.read_commit(ref_for_tree) if COMMIT_SHA_RE.match(ref_for_tree) else (
                vstore.read_commit(_isolated_git_run(repo_dir, "rev-parse", "--verify", f"{ref_for_tree}^{{commit}}", repo_info=info).stdout.strip())[0],
                None, None
            )
            tree_files, _ = vstore.walk_tree_closure(t_oid, max_entries=MAX_REPO_TREE_ENTRIES, materialize_blobs=False)
    except (OSError, ObjectIntegrityError) as exc:
        err = f"cannot verify base tree before seal: {exc}"
        return (None, err) if return_state else err

    stage_res = _isolated_git_run(repo_dir, "ls-files", "--stage", "-z", work_tree=True, index_file=True, repo_info=info, text=False)
    if stage_res.returncode != 0:
        err = f"git ls-files --stage failed in {repo_dir}"
        return (None, err) if return_state else err
    stage_map = {}
    for entry in stage_res.stdout.split(b"\x00"):
        if not entry:
            continue
        meta_b, sep, path_b = entry.partition(b"\t")
        if not sep:
            err = "malformed ls-files --stage entry"
            return (None, err) if return_state else err
        parts = meta_b.decode("ascii", errors="replace").split()
        if len(parts) != 3 or parts[2] != "0":
            err = f"conflicted or malformed index stage entry: {meta_b!r}"
            return (None, err) if return_state else err
        rel_p = path_b.decode("utf-8", errors="surrogateescape")
        stage_map[rel_p] = (parts[0], parts[1].lower())
    expected_map = {e[3]: (e[0], e[2].lower()) for e in tree_files.values()}
    if stage_map != expected_map:
        err = "git index does not match base tree 1-to-1 before seal"
        return (None, err) if return_state else err

    def _allowed_ignored_file(rel_posix):
        abs_p = Path(repo_real) / rel_posix
        try:
            st = os.lstat(str(abs_p))
        except OSError:
            return False
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            return False
        p_obj = PurePosixPath(rel_posix)
        if p_obj.name == ".DS_Store":
            return True
        if p_obj.parent.name == "__pycache__" and p_obj.suffix in (".pyc", ".pyo"):
            return True
        if rec_in_repo and _is_under_any(abs_p, [rec_real]) and (st.st_mode & 0o111) == 0 and p_obj.name in ALLOWED_PRECODE_RECORD_FILES:
            return True
        return False

    st_proc = _isolated_git_run(
        repo_dir, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching", "--ignore-submodules=none",
        work_tree=True, index_file=True, repo_info=info, text=False,
    )
    if st_proc.returncode != 0:
        err = f"git status failed in {repo_dir}"
        return (None, err) if return_state else err
    for token in st_proc.stdout.split(b"\x00"):
        if not token:
            continue
        line = token.decode("utf-8", errors="surrogateescape")
        if len(line) < 4:
            err = f"unexpected git status token: {line!r}"
            return (None, err) if return_state else err
        code = line[:2]
        rel = line[3:]
        if code != "!!":
            abs_p = Path(repo_real) / rel
            if code == "??" and rec_in_repo and _is_under_any(abs_p, [rec_real]) and _allowed_ignored_file(rel):
                continue
            err = f"worktree has uncommitted or untracked changes before seal: {line!r}"
            return (None, err) if return_state else err
        target = Path(repo_real) / rel
        if os.path.islink(str(target)):
            err = f"ignored symlink forbidden in pre-seal worktree: {rel}"
            return (None, err) if return_state else err
        if target.is_dir():
            for cur_root, dirs, files in os.walk(str(target), followlinks=False):
                for dn in dirs:
                    if (Path(cur_root) / dn).is_symlink():
                        err = f"symlink directory inside ignored path {rel}/{dn}"
                        return (None, err) if return_state else err
                for fn in files:
                    rel_child = str((Path(cur_root) / fn).relative_to(repo_real)).replace("\\", "/")
                    if not _allowed_ignored_file(rel_child):
                        err = f"non-bytecode ignored file inside {rel}: {rel_child}"
                        return (None, err) if return_state else err
        elif not _allowed_ignored_file(rel):
            err = f"disallowed ignored file in pre-seal worktree: {rel}"
            return (None, err) if return_state else err

    hash_algo = info["hash_algo"]
    seen_disk = set()
    walk_err = []

    def _on_walk_err(exc):
        walk_err.append(str(exc))

    for cur_root, dirs, files in os.walk(repo_real, followlinks=False, onerror=_on_walk_err):
        dirs[:] = [d for d in dirs if not (cur_root == repo_real and d == ".git")]
        for d in list(dirs):
            dp = os.path.join(cur_root, d)
            if os.path.islink(dp):
                rel_d = os.path.relpath(dp, repo_real).replace("\\", "/")
                if rel_d not in expected_map or expected_map[rel_d][0] != "120000":
                    err = f"unexpected symlink directory in pre-seal worktree: {rel_d}"
                    return (None, err) if return_state else err
                seen_disk.add(rel_d)
                raw_d = os.readlink(dp).encode("utf-8", errors="surrogateescape")
                blob_oid = hashlib.new(hash_algo, f"blob {len(raw_d)}\x00".encode("ascii") + raw_d).hexdigest()
                if blob_oid != expected_map[rel_d][1]:
                    err = f"on-disk symlink {rel_d} diverges from base tree (possible assume-unchanged or skip-worktree)"
                    return (None, err) if return_state else err
                dirs.remove(d)
        for fn in files:
            fp = os.path.join(cur_root, fn)
            rel_f = os.path.relpath(fp, repo_real).replace("\\", "/")
            if rel_f == ".git":
                continue
            if rel_f not in expected_map:
                if _allowed_ignored_file(rel_f):
                    continue
                err = f"untracked or excluded file on disk before seal: {rel_f}"
                return (None, err) if return_state else err
            seen_disk.add(rel_f)
            exp_mode, exp_oid = expected_map[rel_f]
            if exp_mode == "160000":
                continue
            try:
                st = os.lstat(fp)
            except OSError as exc:
                err = f"cannot stat {rel_f}: {exc}"
                return (None, err) if return_state else err
            if exp_mode == "120000":
                if not stat.S_ISLNK(st.st_mode):
                    err = f"expected symlink at {rel_f}"
                    return (None, err) if return_state else err
                raw_b = os.readlink(fp).encode("utf-8", errors="surrogateescape")
            else:
                if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                    err = f"expected regular file at {rel_f}"
                    return (None, err) if return_state else err
                try:
                    raw_b, _ = _read_no_follow_bytes(fp)
                except OSError as exc:
                    err = f"cannot read {rel_f}: {exc}"
                    return (None, err) if return_state else err
            blob_oid = hashlib.new(hash_algo, f"blob {len(raw_b)}\x00".encode("ascii") + raw_b).hexdigest()
            if blob_oid != exp_oid:
                err = f"on-disk file {rel_f} diverges from base tree (possible assume-unchanged or skip-worktree)"
                return (None, err) if return_state else err
    if walk_err:
        err = f"cannot walk worktree {repo_dir}: {walk_err[0]}"
        return (None, err) if return_state else err
    missing_disk = {p for p, (m, _) in expected_map.items() if m != "160000"} - seen_disk
    if missing_disk:
        err = f"tracked file(s) missing from disk before seal: {', '.join(sorted(missing_disk)[:5])}"
        return (None, err) if return_state else err
    state_snap = {"record_digests": rec_digests, "logs_head": logs_head_digest}
    return (state_snap, None) if return_state else None


def _select_pre_code_reviewer(config_dir, author_models, explicit_model=""):
    rr = load_runner_module()
    if config_dir is None:
        return None, "missing supervisor config_dir"
    try:
        rules = strict_json_loads((config_dir / "crew-dispatch.json").read_text(encoding="utf-8")).get("rules", [])
    except (OSError, UnicodeError, ValueError) as exc:
        return None, f"config/crew-dispatch.json unreadable: {exc}"
    matching = [r for r in rules if isinstance(r, dict) and str(r.get("when", "")).startswith("Isolated independent quality review")]
    if len(matching) != 1:
        return None, f"config/crew-dispatch.json missing unique isolated quality review rule"
    entries = [e for tier in ("use", "fallback") for e in (matching[0].get(tier) or []) if isinstance(e, dict) and isinstance(e.get("model"), str)]
    author_fams = {derive_model_family(m) for m in author_models if m}
    for entry in entries:
        m = entry["model"]
        if explicit_model and m != explicit_model:
            continue
        fam = derive_model_family(m)
        if fam == "unknown" or fam in author_fams:
            continue
        if entry.get("harness") in rr.HARNESSES:
            return entry, None
    return None, "no cross-family reviewer entry in config/crew-dispatch.json"


def _copy_if_regular(src, dest, mode=0o444):
    if not os.path.lexists(str(src)):
        return None, None
    raw, _ = read_regular_file(src)
    _atomic_write_readonly(dest, raw, mode=mode)
    return raw, hashlib.sha256(raw).hexdigest()


def run_pre_code_check(args):
    """Sole supervisor producer of authenticated pre-code-check.md and state/<id>.pre-code-seal.json."""
    _load_extended_stdlib()
    task_id = args.task_id
    record_dir = Path(args.record_dir)
    repo_dir = Path(args.repo_dir)
    state_dir = Path(args.state_dir) if args.state_dir else (record_dir.parent.parent / "state")
    config_dir = Path(args.config_dir) if args.config_dir else (state_dir.parent / "config")

    err = _ensure_unconfined_supervisor(state_dir, task_id)
    if err:
        return {"ok": False, "reason": err}
    meta_path = state_dir / f"{task_id}.meta"
    if os.path.lexists(str(meta_path)):
        mvals, merr = _read_meta_scopes_strict(meta_path)
        if merr:
            return {"ok": False, "reason": merr}
        if (mvals or {}).get("kind", "ship") != "scout":
            return {"ok": False, "reason": f"pre-code seal must precede kind=ship spawn; {meta_path} already exists"}
    if not os.path.isdir(str(repo_dir)) or os.path.islink(str(repo_dir)):
        return {"ok": False, "reason": f"repo_dir {repo_dir} unavailable"}
    int_err = _verify_repo_object_integrity(repo_dir)
    if int_err:
        return {"ok": False, "reason": int_err}
    mb = git_run(repo_dir, "merge-base", args.base, args.head)
    hd = git_run(repo_dir, "rev-parse", "--verify", f"{args.head}^{{commit}}")
    if mb.returncode != 0 or hd.returncode != 0:
        return {"ok": False, "reason": f"cannot resolve base {args.base} or head {args.head}"}
    merge_base, head_sha = mb.stdout.strip(), hd.stdout.strip()
    cnt_res = git_run(repo_dir, "rev-list", "--count", f"{merge_base}..{head_sha}")
    commit_count = int(cnt_res.stdout.strip()) if cnt_res.returncode == 0 and cnt_res.stdout.strip().isdigit() else -1
    if commit_count != 0:
        return {"ok": False, "reason": f"pre-code seal requires 0 commits between {merge_base[:12]} and {head_sha[:12]} (found {commit_count})"}
    base_tree = git_run(repo_dir, "rev-parse", "--verify", f"{merge_base}^{{tree}}").stdout.strip()
    head_tree = git_run(repo_dir, "rev-parse", "--verify", f"{head_sha}^{{tree}}").stdout.strip()
    if not base_tree or base_tree != head_tree:
        return {"ok": False, "reason": "HEAD tree must equal merge-base tree before pre-code seal"}

    pre_snap, dirty_err = _check_pre_code_worktree_clean(repo_dir, record_dir, base_sha=merge_base, task_id=task_id, return_state=True)
    if dirty_err:
        return {"ok": False, "reason": dirty_err}

    plan_bytes, _ = read_regular_file(record_dir / "case-plan.json")
    plan_sha = hashlib.sha256(plan_bytes).hexdigest()
    plan_obj = strict_json_loads(plan_bytes.decode("utf-8"))
    if not isinstance(plan_obj, dict) or plan_obj.get("schema") != "fm-case-plan.v1":
        return {"ok": False, "reason": "case-plan.json invalid or wrong schema"}
    sha_bytes, _ = read_regular_file(record_dir / "case-plan.sha256")
    if sha_bytes.decode("utf-8").split()[0].lower() != plan_sha:
        return {"ok": False, "reason": "case-plan.sha256 mismatch"}

    eval_bytes = eval_sha = eval_plan_obj = None
    eval_fields = {}
    if os.path.lexists(str(record_dir / "eval-plan.json")):
        eval_bytes, _ = read_regular_file(record_dir / "eval-plan.json")
        eval_sha = hashlib.sha256(eval_bytes).hexdigest()
        eval_plan_obj = strict_json_loads(eval_bytes.decode("utf-8"))
        ep_sh, _ = read_regular_file(record_dir / "eval-plan.sha256")
        if ep_sh.decode("utf-8").split()[0].lower() != eval_sha:
            return {"ok": False, "reason": "eval-plan.sha256 mismatch"}
        custody_root = Path(args.eval_custody_dir) if args.eval_custody_dir else (config_dir / "eval-custody")
        cinfo, cerr = _load_eval_custody(custody_root, eval_plan_obj.get("eval_id"), repo_dir, record_dir, head_sha)
        if cerr:
            return {"ok": False, "reason": cerr}
        pinned_sha, perr = _load_pinned_checker_sha(config_dir, args.eval_checker_sha256, None)
        if perr:
            return {"ok": False, "reason": perr}
        _, checker_sha, chk_err = _resolve_protected_eval_checker(repo_dir, record_dir, expected_sha=pinned_sha)
        if chk_err:
            return {"ok": False, "reason": chk_err}
        eval_fields = {**cinfo["digests"], "eval_checker_sha256": checker_sha, "expected_config": eval_plan_obj.get("expected_config", "")}

    authors = [a.strip() for a in (args.author_models or "").split(",") if a.strip()]
    if not authors:
        authors = ["claude-opus-4-6"]
    rev_entry, rerr = _select_pre_code_reviewer(config_dir, authors, explicit_model=args.model)
    if rerr:
        return {"ok": False, "reason": rerr}

    round_num = args.round
    if round_num not in (1, 2):
        return {"ok": False, "reason": "--round must be 1 or 2"}
    existing_pre = record_dir / "pre-code-check.md"
    existing_pre_text = ""
    if round_num == 2:
        if not os.path.lexists(str(existing_pre)):
            return {"ok": False, "reason": "--round 2 requires existing Round 1/2 pre-code-check.md"}
        raw_ep, _ = read_regular_file(existing_pre)
        existing_pre_text = raw_ep.decode("utf-8")

    staging = state_dir / f"{task_id}.pre-code-staging-{os.getpid()}"
    if os.path.lexists(str(staging)):
        shutil.rmtree(staging, ignore_errors=True)
    staging.mkdir(parents=True, mode=0o700)
    rr = load_runner_module()
    scratch = Path(tempfile.mkdtemp(prefix=f"fm-precode-{task_id}-"))
    try:
        _copy_if_regular(record_dir / "case-plan.json", staging / "case-plan.json")
        _copy_if_regular(record_dir / "case-plan.sha256", staging / "case-plan.sha256")
        design_bytes, design_sha = _copy_if_regular(record_dir / "design.md", staging / "design.md")
        _copy_if_regular(record_dir / "contract.md", staging / "contract.md")
        if eval_bytes is not None:
            _copy_if_regular(record_dir / "eval-plan.json", staging / "eval-plan.json")
            _copy_if_regular(record_dir / "eval-plan.sha256", staging / "eval-plan.sha256")
        for sf in staging.iterdir():
            shutil.copy2(sf, scratch / sf.name)
            os.chmod(scratch / sf.name, 0o444)

        prompt_lines = [
            f"Pre-code review for task_id: {task_id} (Round: {round_num}/2)",
            f"Plan-SHA256: {plan_sha}",
            f"Eval-Plan-SHA256: {eval_sha}" if eval_sha else "",
            f"Design-SHA256: {design_sha}" if design_sha else "",
            "Review staged case-plan.json, eval-plan.json (if present), design.md, and contract.md.",
            "Write pre-code-check.md in this directory with leading headers:",
            f"Model: {rev_entry['model']}",
            f"Round: {round_num}/2",
            "Verdict: PASS | PASS WITH NOTES | FAIL",
            f"Plan-SHA256: {plan_sha}",
            f"Eval-Plan-SHA256: {eval_sha}" if eval_sha else "",
            f"Design-SHA256: {design_sha}" if design_sha else "",
        ]
        prompt_text = "\n".join(ln for ln in prompt_lines if ln)
        harness_cls = rr.HARNESSES[rev_entry["harness"]]
        home_ns = argparse.Namespace(home=state_dir.parent, config=config_dir, state=state_dir, data=record_dir.parent)
        harness = harness_cls(home_ns, scratch)
        cmd, env = harness.command(scratch, rev_entry["model"], rev_entry.get("effort", ""), prompt_text)
        proc = subprocess.run(cmd, cwd=str(scratch), env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
        rec_file = harness.record(proc.stdout or "")
        if rec_file is None or not os.path.lexists(str(rec_file)) or Path(rec_file).is_symlink():
            return {"ok": False, "reason": f"pre-code reviewer child left no valid session record (rc={proc.returncode})"}
        sess_bytes, _ = read_regular_file(rec_file)
        served, prompts, sess_err = _extract_session_served_models_and_prompts(sess_bytes)
        if sess_err:
            return {"ok": False, "reason": sess_err}
        if verify_reviewer_independence(served, authors, []):
            return {"ok": False, "reason": f"child served_models {served} failed cross-family independence against {authors}"}
        joined_p = "\n".join(prompts)
        if task_id not in joined_p or plan_sha not in joined_p or (design_sha and design_sha not in joined_p) or (eval_sha and eval_sha not in joined_p):
            return {"ok": False, "reason": "child session transcript missing prompt-digest binding"}

        cand_md = None
        for cname in ("pre-code-check.md", "review.md"):
            if os.path.lexists(str(scratch / cname)):
                raw_c, _ = read_regular_file(scratch / cname)
                cand_md = raw_c.decode("utf-8")
                break
        if cand_md is None:
            return {"ok": False, "reason": "pre-code reviewer produced no pre-code-check.md"}

        combined_md = cand_md if round_num == 1 else (existing_pre_text.rstrip() + "\n\n" + cand_md.lstrip())
        tmp_check = staging / "pre-code-check.md"
        _atomic_write_readonly(tmp_check, combined_md.encode("utf-8"), mode=0o600)
        p_reasons, p_models, _, p_meta = parse_pre_code_headers(
            tmp_check, plan_sha, staging / "design.md", expected_eval_sha=eval_sha, return_meta=True
        )
        if p_reasons and p_meta.get("verdict") != "FAIL":
            return {"ok": False, "reason": "; ".join(p_reasons)}
        if p_meta.get("verdict") in VALID_VERDICTS and ({derive_model_family(m) for m in p_models} != {derive_model_family(m) for m in served}):
            return {"ok": False, "reason": "pre-code-check.md Model header family mismatches child served_models"}

        post_snap, dirty_after = _check_pre_code_worktree_clean(repo_dir, record_dir, base_sha=merge_base, task_id=task_id, return_state=True)
        if dirty_after:
            return {"ok": False, "reason": f"worktree dirtied during pre-code review: {dirty_after}"}
        if post_snap["record_digests"] != pre_snap["record_digests"]:
            return {"ok": False, "reason": "record_dir artifacts changed between t_pre and t_post during pre-code review"}
        if post_snap["logs_head"] != pre_snap["logs_head"]:
            return {"ok": False, "reason": "HEAD reflog mutated between t_pre and t_post during pre-code review"}
        cnt2 = git_run(repo_dir, "rev-list", "--count", f"{merge_base}..{head_sha}")
        if cnt2.returncode != 0 or int(cnt2.stdout.strip() or "-1") != 0:
            return {"ok": False, "reason": "commits landed during pre-code check"}
        tree_at_seal = git_run(repo_dir, "rev-parse", "--verify", "HEAD^{tree}").stdout.strip()
        if tree_at_seal != base_tree:
            return {"ok": False, "reason": "HEAD tree changed during pre-code review"}

        sess_dest = state_dir / f"{task_id}.pre-code-session-r{round_num}.jsonl"
        _atomic_write_readonly(sess_dest, sess_bytes, mode=0o444)
        _atomic_write_readonly(existing_pre, combined_md.encode("utf-8"), mode=0o644)
        seal_doc = {
            "schema": "fm-pre-code-seal.v1",
            "task_id": task_id,
            "seal_kind": "pre-code",
            "late_reason": "",
            "base_sha_at_seal": merge_base,
            "head_commits_at_seal": 0,
            "pre_code_clean_worktree": True,
            "worktree_tree_sha": tree_at_seal,
            "sealed_epoch": int(time.time()),
            "case_plan_sha256": plan_sha,
            "eval_plan_sha256": eval_sha or "",
            "design_sha256": design_sha or "",
            "pre_code_check_sha256": hashlib.sha256(combined_md.encode("utf-8")).hexdigest(),
            "round": round_num,
            "pre_code_verdict": p_meta.get("verdict") or ("FAIL" if p_reasons else "PASS"),
            "authenticated_served_models": served,
            "session_receipt_path": str(sess_dest),
            "session_receipt_sha256": hashlib.sha256(sess_bytes).hexdigest(),
            **eval_fields,
        }
        seal_dest = state_dir / f"{task_id}.pre-code-seal.json"
        _atomic_write_readonly(seal_dest, (json.dumps(seal_doc, indent=2, sort_keys=True) + "\n").encode("utf-8"), mode=0o444)
        return {"ok": True, "seal_path": str(seal_dest), "session_receipt_path": str(sess_dest), "round": round_num, "verdict": seal_doc["pre_code_verdict"]}
    finally:
        shutil.rmtree(staging, ignore_errors=True)
        shutil.rmtree(scratch, ignore_errors=True)


_load_gr_slice("fm_gr_candidate_runner.py")

_load_gr_slice("fm_gr_repair_purity.py")

def verify_repair_lane_diff(repo_dir, merge_base, head, *, meta_vals=None, home_dir=None, remote_ref="", remote_url=""):
    _load_extended_stdlib()
    import difflib
    cls = classify_diff_paths(repo_dir, merge_base, head)
    if not cls.get("ok"):
        return False, cls.get("error") or "diff classification failed"
    if not cls.get("rows"):
        return True, None
    try:
        governed, _ = _is_repo_governed_at_refs(repo_dir, (merge_base, head))
    except (OSError, ObjectIntegrityError) as exc:
        return False, str(exc)
    if not governed:
        return True, None

    ok_local, local_err = _is_authoritative_local_only(repo_dir, meta_vals, home_dir, remote_ref=remote_ref, remote_url=remote_url)
    if not ok_local:
        return False, (
            f"repair-lane refused on remote-backed or unregistered guard/workflow-governed repository "
            f"({local_err}); remote Row 1-3 gate removals must use the normal 0-commit sealed and reviewed path"
        )

    try:
        info = _resolve_git_dirs_pure(repo_dir)
        trusted_shas = _load_trusted_checkout_shas(home_dir)
        with _VerifiedObjectStore(info) as vstore:
            mb_tree_oid, _, _ = vstore.read_commit(merge_base)
            hd_tree_oid, _, _ = vstore.read_commit(head)
            mb_files, _ = vstore.walk_tree_closure(mb_tree_oid, max_entries=MAX_REPO_TREE_ENTRIES, materialize_blobs=False)
            hd_files, _ = vstore.walk_tree_closure(hd_tree_oid, max_entries=MAX_REPO_TREE_ENTRIES, materialize_blobs=False)
            req_b, rerr_b = _load_committed_required_checks(mb_files, vstore)
            if rerr_b:
                return False, rerr_b
            req_h, rerr_h = _load_committed_required_checks(hd_files, vstore)
            if rerr_h:
                return False, rerr_h
            committed_required = req_b | req_h

            changed_keys = sorted(
                k for k in (set(mb_files) | set(hd_files))
                if mb_files.get(k) != hd_files.get(k)
            )
            if not changed_keys:
                return False, "empty repair-lane diff"
            for k in changed_keys:
                mb_e = mb_files.get(k)
                hd_e = hd_files.get(k)
                if k == "docs/guards/retired.json":
                    if hd_e is None or hd_e[0] == "120000":
                        return False, "invalid docs/guards/retired.json"
                    continue
                if mb_e is None:
                    return False, f"repair-lane forbids adding new file {k}"
                if hd_e is None:
                    if k.startswith(".github/workflows/"):
                        _, mb_raw = vstore.get(mb_e[2])
                        wdoc = _parse_yaml_strict(mb_raw.decode("utf-8"), f"base:{k}")
                        jobs = (wdoc or {}).get("jobs") or {}
                        for jid, jcfg in jobs.items():
                            jname = str((jcfg or {}).get("name") or jid)
                            if jid in committed_required or jname in committed_required:
                                return False, f"repair-lane cannot delete required workflow job {jid!r} in {k}"
                    continue
                if mb_e[0] == "120000" or hd_e[0] == "120000":
                    return False, f"repair-lane forbids symlink file {k}"
                _, mb_raw = vstore.get(mb_e[2])
                _, hd_raw = vstore.get(hd_e[2])
                mb_txt = mb_raw.decode("utf-8")
                hd_txt = hd_raw.decode("utf-8")
                if k in ("docs/guards/registry.json", "docs/defaults/registry.json"):
                    b_doc = strict_json_loads(mb_txt)
                    h_doc = strict_json_loads(hd_txt)
                    list_key = "guards" if k == "docs/guards/registry.json" else ("defaults" if "defaults" in b_doc else "entries")
                    b_items = b_doc.get(list_key)
                    h_items = h_doc.get(list_key)
                    if not isinstance(b_items, list) or not isinstance(h_items, list):
                        return False, f"invalid registry list in {k}"
                    b_map = {str(x.get("id")): x for x in b_items if isinstance(x, dict) and x.get("id")}
                    h_map = {str(x.get("id")): x for x in h_items if isinstance(x, dict) and x.get("id")}
                    if set(h_map) - set(b_map):
                        return False, f"repair-lane forbids adding registry entries in {k}"
                    if not (set(b_map) - set(h_map)):
                        return False, f"repair-lane registry edit in {k} must retire at least one entry"
                    for eid, hitem in h_map.items():
                        if json.dumps(b_map[eid], sort_keys=True) != json.dumps(hitem, sort_keys=True):
                            return False, f"repair-lane forbids modifying surviving registry entry {eid!r} in {k}"
                    continue
                if k.startswith(".github/workflows/"):
                    b_wf = _parse_yaml_strict(mb_txt, f"base:{k}")
                    h_wf = _parse_yaml_strict(hd_txt, f"head:{k}")
                    if not isinstance(b_wf, dict) or not isinstance(h_wf, dict):
                        return False, f"invalid workflow YAML in {k}"
                    b_jobs = b_wf.get("jobs") or {}
                    h_jobs = h_wf.get("jobs") or {}
                    if set(h_jobs) - set(b_jobs):
                        return False, f"repair-lane forbids adding jobs in {k}"
                    affected = set()
                    deleted_jobs = set(b_jobs) - set(h_jobs)
                    for dj in deleted_jobs:
                        affected.add(dj)
                        for sj, scfg in h_jobs.items():
                            needs = (scfg or {}).get("needs")
                            nlist = [needs] if isinstance(needs, str) else (needs if isinstance(needs, list) else [])
                            if dj in nlist:
                                return False, f"repair-lane deleted non-leaf job {dj!r} still needed by {sj!r}"
                    for jid, hcfg in h_jobs.items():
                        bcfg = b_jobs[jid]
                        if json.dumps(bcfg, sort_keys=True) == json.dumps(hcfg, sort_keys=True):
                            continue
                        affected.add(jid)
                        b_steps = list((bcfg or {}).get("steps") or [])
                        h_steps = list((hcfg or {}).get("steps") or [])
                        if len(h_steps) >= len(b_steps):
                            return False, f"repair-lane workflow job {jid!r} must remove step(s) with zero additions"
                        b_ser = [json.dumps(s, sort_keys=True) for s in b_steps]
                        h_ser = [json.dumps(s, sort_keys=True) for s in h_steps]
                        it = iter(b_ser)
                        if not all(hs in it for hs in h_ser):
                            return False, f"repair-lane forbids adding or modifying surviving workflow steps in {k}:{jid}"
                        b_meta = {mk: mv for mk, mv in bcfg.items() if mk != "steps"}
                        h_meta = {mk: mv for mk, mv in hcfg.items() if mk != "steps"}
                        if json.dumps(b_meta, sort_keys=True) != json.dumps(h_meta, sort_keys=True):
                            return False, f"repair-lane forbids altering job configuration in {k}:{jid}"
                    if not affected:
                        return False, f"repair-lane workflow edit in {k} changed non-job metadata"
                    for tree_lbl, t_doc, t_files in (("base", b_wf, mb_files), ("head", h_wf, hd_files)):
                        werr = _verify_closed_workflow_tree(t_doc, f"{tree_lbl}:{k}", t_files, vstore, affected, committed_required, trusted_shas)
                        if werr:
                            return False, werr
                    continue
                if not k.endswith((".sh", ".bash", ".py")):
                    return False, f"repair-lane unsupported file modification {k}"
                b_lines = mb_txt.splitlines()
                h_lines = hd_txt.splitlines()
                added = []
                removed = []
                for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, b_lines, h_lines).get_opcodes():
                    if tag in ("insert", "replace"):
                        added.extend(h_lines[j1:j2])
                    if tag in ("delete", "replace"):
                        removed.extend(b_lines[i1:i2])
                non_comment_added = [ln.strip() for ln in added if ln.strip() and not ln.strip().startswith("#")]
                if non_comment_added:
                    return False, f"repair-lane forbids adding executable lines in {k}: {non_comment_added[0]!r}"
                if not removed:
                    return False, f"repair-lane edit in {k} removes no lines"
                for rln in removed:
                    rs = rln.strip()
                    if not rs or rs.startswith("#"):
                        continue
                    if re.match(r"^(?:def |function |[A-Za-z_][A-Za-z0-9_]*\s*\(\)\s*\{)", rs):
                        return False, f"repair-lane forbids function-definition edits in {k}"
                    if re.search(r"\b(?:run_check|run_ci_guard)\b", rs):
                        return False, f"repair-lane forbids named wrapper edits in {k}: {rs!r}"
                    is_gate_del = bool(
                        re.match(r"^(?:(?:bash|/bin/bash|sh|/bin/sh|python3|/usr/bin/python3)\s+)?\.?/?(?:bin|scripts|ci|tests)/[A-Za-z0-9_./-]+\.(?:sh|py)\b", rs)
                        or re.match(r"^(?:exit|return)\s+[1-9][0-9]*\b", rs)
                    )
                    if not is_gate_del:
                        return False, f"repair-lane forbids non-gate deletion in {k}: {rs!r}"
                for t_lbl, t_txt, t_files in (("base", mb_txt, mb_files), ("head", hd_txt, hd_files)):
                    if k.endswith(".py"):
                        perr = _verify_pure_readonly_python(t_txt, f"{t_lbl}:{k}", t_files, vstore, True)
                        if perr:
                            return False, perr
                    else:
                        serr = _verify_pure_readonly_shell(t_txt, f"{t_lbl}:{k}", t_files, vstore, {})
                        if serr:
                            return False, serr
        return True, None
    except (OSError, ValueError, UnicodeError, ObjectIntegrityError, YamlParseError) as exc:
        return False, str(exc)


_load_gr_slice("fm_gr_worktree_ctx.py")

def _run_check_worktree_single(args, info, vstore, *, integrity_checked=False):
    repo_dir = Path(args.repo_dir)
    head_ref = args.head or "HEAD"
    base_ref = args.base
    if COMMIT_SHA_RE.match(head_ref):
        head_sha = head_ref.lower()
    else:
        hd_res = _isolated_git_run(repo_dir, "rev-parse", "--verify", f"{head_ref}^{{commit}}", repo_info=info)
        if hd_res.returncode != 0 or not COMMIT_SHA_RE.match(hd_res.stdout.strip()):
            return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [f"cannot resolve head {head_ref!r}"]}
        head_sha = hd_res.stdout.strip().lower()

    remote_ref = (getattr(args, "remote_ref", "") or "").strip()
    remote_name = (getattr(args, "remote_name", "") or "").strip()
    remote_url = (getattr(args, "remote_url", "") or "").strip()
    pushed_branch = (getattr(args, "pushed_branch", "") or "").strip()
    if not pushed_branch:
        pr_ref = (getattr(args, "pushed_ref", "") or "").strip()
        if pr_ref.startswith("refs/heads/"):
            pushed_branch = pr_ref[len("refs/heads/"):]
        else:
            sb = _isolated_git_run(repo_dir, "symbolic-ref", "--quiet", "--short", "HEAD", repo_info=info)
            pushed_branch = sb.stdout.strip() if sb.returncode == 0 else ""

    base_oid_fast = ""
    if not base_ref:
        cands = []
        if remote_name and remote_ref.startswith("refs/heads/"):
            rb = remote_ref[len("refs/heads/"):]
            if rb and rb != pushed_branch:
                cands.append(f"refs/remotes/{remote_name}/{rb}")
        cands.extend(("origin/main", "main", "origin/master", "master"))
        for cand in cands:
            full_cands = (cand,) if cand.startswith("refs/") else (f"refs/remotes/{cand}", f"refs/heads/{cand}")
            for fc in full_cands:
                lp = info["common_dir"] / fc
                if os.path.lexists(str(lp)) and not os.path.islink(str(lp)):
                    try:
                        rb_bytes, _ = _read_no_follow_bytes(lp)
                        oid_c = rb_bytes.decode("ascii", errors="replace").strip().lower()
                        if COMMIT_SHA_RE.match(oid_c):
                            vstore.read_commit(oid_c)
                            base_ref = cand
                            base_oid_fast = oid_c
                            break
                    except (OSError, ObjectIntegrityError):
                        pass
            if base_ref:
                break
            cr = _isolated_git_run(repo_dir, "rev-parse", "--verify", f"{cand}^{{commit}}", repo_info=info)
            if cr.returncode == 0 and COMMIT_SHA_RE.match(cr.stdout.strip()):
                base_ref = cand
                base_oid_fast = cr.stdout.strip().lower()
                break
    if not base_ref:
        return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": ["cannot resolve base ref"]}

    merge_base = ""
    if base_oid_fast and integrity_checked:
        try:
            _, h_parents, _ = vstore.read_commit(head_sha)
            if head_sha == base_oid_fast or base_oid_fast in h_parents:
                merge_base = base_oid_fast
        except (OSError, ObjectIntegrityError):
            merge_base = ""
    if not merge_base:
        mb_res = _isolated_git_run(repo_dir, "merge-base", base_ref, head_sha, repo_info=info)
        if mb_res.returncode != 0 or not COMMIT_SHA_RE.match(mb_res.stdout.strip()):
            return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [f"cannot compute merge-base of {base_ref} and {head_sha[:12]}"]}
        merge_base = mb_res.stdout.strip().lower()

    if not integrity_checked:
        int_err = _verify_repo_object_integrity(repo_dir, check_commits=(merge_base, head_sha), repo_info=info)
        if int_err:
            return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [int_err]}
    else:
        try:
            vstore.read_commit(merge_base)
            vstore.read_commit(head_sha)
        except (OSError, ObjectIntegrityError) as exc:
            return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [str(exc)]}

    cls = classify_diff_paths(repo_dir, merge_base, head_sha, preverified_store=vstore, repo_info=info, skip_integrity=True)
    if not cls.get("ok"):
        return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [cls.get("error") or "diff classification failed"]}

    if cls.get("rows") and remote_ref and not remote_ref.startswith("refs/heads/"):
        return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [f"refusing non-branch remote push destination {remote_ref!r} for Row 1-3 change"]}

    try:
        ctx = _resolve_worktree_supervisor_context(
            repo_dir,
            info,
            pushed_branch=pushed_branch,
            explicit_record_dir=getattr(args, "record_dir", "") or "",
            explicit_task_id=getattr(args, "task_id", "") or "",
            explicit_state_dir=getattr(args, "state_dir", "") or "",
            explicit_home=getattr(args, "home", "") or "",
        )
    except (OSError, ValueError) as exc:
        return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [str(exc)]}

    home_dir = ctx["home_dir"]
    state_dir = ctx["state_dir"]
    task_id = ctx["task_id"]
    meta_file = ctx["meta_file"]
    meta_vals = ctx["meta_vals"]
    rec_dir = ctx["rec_dir"]
    seal_file = ctx["seal_file"]

    if meta_vals.get("kind") == "scout":
        return {"schema": "fm-guard-readiness-result.v1", "ok": True, "in_scope": False, "active_rows": [], "reasons": [], "exempt": "scout"}

    is_repair = bool(getattr(args, "repair_lane", False)) or (os.environ.get("FM_REPAIR_LANE") == "1") or (meta_vals.get("mode") == "repair-lane")
    if is_repair:
        ok_rep, rep_err = verify_repair_lane_diff(
            repo_dir, merge_base, head_sha,
            meta_vals=meta_vals, home_dir=home_dir, remote_ref=remote_ref, remote_url=remote_url,
        )
        if not ok_rep:
            return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "active_rows": cls["rows"], "reasons": [rep_err]}
        return {"schema": "fm-guard-readiness-result.v1", "ok": True, "in_scope": bool(cls["rows"]), "active_rows": cls["rows"], "reasons": [], "repair_lane": True}

    chk_ns = argparse.Namespace(
        record_dir=rec_dir,
        repo_dir=str(repo_dir),
        base=merge_base,
        head=head_sha,
        scope="",
        eval_scope="",
        hook_scope="",
        require_scope=False,
        config_file=getattr(args, "config_file", "") or os.environ.get("FM_GUARD_READINESS_CONFIG", ""),
        derived_author_families="",
        meta_file=meta_file,
        seal_file=seal_file,
        state_dir=state_dir,
        task_id=task_id,
        require_seal=ctx["require_seal"],
        pre_push=getattr(args, "pre_push", False),
        trusted_eval_receipt="",
        expect_eval_run="",
        eval_custody_dir="",
        eval_checker_sha256="",
        freeze_snapshot="",
        pr_url="",
        base_tip="",
        snapshot_nonce="",
        live_data_dir="",
        auto=True,
        json=True,
        _verified_merge_base=merge_base,
        _precomputed_diff=cls,
    )
    return run_check(chk_ns)


def run_check_worktree(args, *, integrity_checked=False, repo_info=None):
    _load_extended_stdlib()
    repo_dir = Path(args.repo_dir)
    if repo_info is not None:
        info = repo_info
    else:
        try:
            info = _resolve_git_dirs_pure(repo_dir)
        except (OSError, ObjectIntegrityError) as exc:
            return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [str(exc)]}
    ref_specs = getattr(args, "ref_spec", None) or []
    if not ref_specs:
        with _VerifiedObjectStore(info) as vstore:
            return _run_check_worktree_single(args, info, vstore, integrity_checked=integrity_checked)
    if not integrity_checked:
        int_err = _verify_repo_object_integrity(repo_dir, repo_info=info)
        if int_err:
            return {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [int_err]}
    with _VerifiedObjectStore(info) as vstore:
        last_res = {"schema": "fm-guard-readiness-result.v1", "ok": True, "in_scope": False, "active_rows": [], "reasons": []}
        for spec in ref_specs:
            parts = spec.split("|", 2)
            l_ref = parts[0] if len(parts) > 0 else ""
            l_sha = parts[1] if len(parts) > 1 else "HEAD"
            r_ref = parts[2] if len(parts) > 2 else ""
            p_branch = l_ref[len("refs/heads/"):] if l_ref.startswith("refs/heads/") else ""
            sub_ns = argparse.Namespace(**vars(args))
            sub_ns.head = l_sha
            sub_ns.pushed_ref = l_ref
            sub_ns.pushed_branch = p_branch
            sub_ns.remote_ref = r_ref
            sub_ns.ref_spec = []
            res = _run_check_worktree_single(sub_ns, info, vstore, integrity_checked=True)
            if not res.get("ok"):
                res["failed_ref"] = l_ref or l_sha
                res["failed_sha"] = l_sha
                return res
            last_res = res
        return last_res


def local_merge_land(
    repo_dir,
    home_dir,
    state_dir,
    task_id,
    branch,
    default_branch,
    *,
    repair_lane=False,
    on_pre_merge=None,
    on_post_merge=None,
):
    _load_extended_stdlib()
    sup_err = _ensure_unconfined_supervisor(state_dir, task_id)
    if sup_err:
        return {"ok": False, "reason": sup_err}
    try:
        info = _resolve_git_dirs_pure(repo_dir)
    except (OSError, ObjectIntegrityError) as exc:
        return {"ok": False, "reason": str(exc)}
    if info["is_linked"]:
        return {"ok": False, "reason": "local-merge-land requires the primary project checkout"}
    proj_path = info["repo_top"]
    common = info["common_dir"]

    b_res = _isolated_git_run(proj_path, "rev-parse", "--verify", f"refs/heads/{default_branch}^{{commit}}", repo_info=info)
    s_res = _isolated_git_run(proj_path, "rev-parse", "--verify", f"refs/heads/{branch}^{{commit}}", repo_info=info)
    if b_res.returncode != 0 or not COMMIT_SHA_RE.match(b_res.stdout.strip()):
        return {"ok": False, "reason": f"cannot resolve default branch refs/heads/{default_branch}"}
    if s_res.returncode != 0 or not COMMIT_SHA_RE.match(s_res.stdout.strip()):
        return {"ok": False, "reason": f"cannot resolve source branch refs/heads/{branch}"}
    base_oid = b_res.stdout.strip().lower()
    src_oid = s_res.stdout.strip().lower()

    cw_args = argparse.Namespace(
        repo_dir=str(proj_path),
        base=base_oid,
        head=src_oid,
        pushed_ref=f"refs/heads/{branch}",
        pushed_branch=branch,
        remote_ref="",
        remote_name="",
        remote_url="",
        record_dir="",
        task_id=task_id,
        state_dir=str(state_dir),
        home=str(home_dir),
        config_file=os.environ.get("FM_GUARD_READINESS_CONFIG", ""),
        repair_lane=bool(repair_lane),
        json=True,
    )
    cw_res = run_check_worktree(cw_args)
    if not cw_res.get("ok"):
        return {"ok": False, "reason": "; ".join(cw_res.get("reasons") or ["readiness refused"])}

    flock_path = common / ".fm-merge-local.flock"
    flock_fd = os.open(str(flock_path), os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
    priv_objs_root = Path(tempfile.mkdtemp(prefix="fm-lmerge-objs-"))
    os.chmod(str(priv_objs_root), 0o700)
    try:
        fcntl.flock(flock_fd, fcntl.LOCK_EX)
        int_err = _verify_repo_object_integrity(proj_path, check_commits=(base_oid, src_oid), repo_info=info)
        if int_err:
            return {"ok": False, "reason": int_err}

        rl_res = _isolated_git_run(proj_path, "rev-list", f"{base_oid}..{src_oid}", repo_info=info)
        if rl_res.returncode != 0:
            return {"ok": False, "reason": f"cannot enumerate commits {base_oid[:12]}..{src_oid[:12]}: {rl_res.stderr.strip()}"}
        in_range = [ln.strip().lower() for ln in rl_res.stdout.splitlines() if ln.strip()]
        in_range_set = set(in_range)
        shallow_roots = {base_oid}
        inter_commits = {}
        with _VerifiedObjectStore(info, private_objects_dir=priv_objs_root) as vstore:
            _, src_parents, _ = vstore.read_commit(src_oid)
            if repair_lane and src_parents != [base_oid]:
                return {"ok": False, "reason": f"repair-lane local merge requires single-parent fast-forward from {base_oid[:12]} (got {src_parents})"}
            base_closure, _ = vstore.collect_commit_closure(base_oid)
            src_closure, _ = vstore.collect_commit_closure(src_oid)
            for c_oid in in_range:
                _, c_parents, c_raw = vstore.read_commit(c_oid)
                inter_commits[c_oid] = ("commit", c_raw)
                for p_oid in c_parents:
                    if p_oid not in in_range_set:
                        vstore.read_commit(p_oid)
                        shallow_roots.add(p_oid)
        combined_closure = {**base_closure, **src_closure, **inter_commits}

        _materialize_verified_closure(common, combined_closure)
        disk_pre_err = _verify_closure_on_disk(common, combined_closure, hash_algo=info["hash_algo"])
        if disk_pre_err:
            return {"ok": False, "reason": f"CORRUPTION_DETECTED pre-merge: {disk_pre_err}"}

        if on_pre_merge is not None:
            on_pre_merge(proj_path, common, base_oid, src_oid)

        disk_pre2_err = _verify_closure_on_disk(common, combined_closure, hash_algo=info["hash_algo"])
        if disk_pre2_err:
            return {"ok": False, "reason": f"CORRUPTION_DETECTED before landing: {disk_pre2_err}"}
        cur_hd = _isolated_git_run(proj_path, "symbolic-ref", "--quiet", "--short", "HEAD", repo_info=info)
        if cur_hd.returncode != 0 or cur_hd.stdout.strip() != default_branch:
            return {"ok": False, "reason": f"HEAD moved off {default_branch!r} before merge (got {cur_hd.stdout.strip()!r})"}
        cur_b = _isolated_git_run(proj_path, "rev-parse", "--verify", f"refs/heads/{default_branch}^{{commit}}", repo_info=info)
        cur_s = _isolated_git_run(proj_path, "rev-parse", "--verify", f"refs/heads/{branch}^{{commit}}", repo_info=info)
        if cur_b.returncode != 0 or cur_b.stdout.strip().lower() != base_oid:
            return {"ok": False, "reason": f"target branch {default_branch} moved before merge"}
        if cur_s.returncode != 0 or cur_s.stdout.strip().lower() != src_oid:
            return {"ok": False, "reason": f"source branch {branch} moved after validation (refusing unvalidated commit)"}
        anc = _isolated_git_run(proj_path, "merge-base", "--is-ancestor", base_oid, src_oid, repo_info=info)
        if anc.returncode != 0:
            return {"ok": False, "reason": f"{branch} is not a fast-forward of {default_branch}"}
        st_chk = _isolated_git_run(proj_path, "status", "--porcelain", work_tree=True, index_file=True, repo_info=info)
        if st_chk.returncode != 0 or st_chk.stdout.strip():
            return {"ok": False, "reason": f"{proj_path} has a dirty working tree; refusing to merge"}

        with _IsolatedGitContext(info, private_objects_dir=priv_objs_root) as mctx:
            (mctx.cg_dir / "shallow").write_text("\n".join(sorted(shallow_roots)) + "\n", encoding="ascii")
            m_res = mctx.run(
                "merge", "--ff-only", "--no-overwrite-ignore", "--no-stat", src_oid,
                work_tree=proj_path,
                index_file=common / "index",
            )
            if m_res.returncode != 0:
                return {"ok": False, "reason": f"fast-forward merge refused: {(m_res.stderr or m_res.stdout).strip()}"}
            post_b = _isolated_git_run(proj_path, "rev-parse", "--verify", f"refs/heads/{default_branch}^{{commit}}", repo_info=info)
            if post_b.returncode != 0 or post_b.stdout.strip().lower() != src_oid:
                return {"ok": False, "reason": f"fast-forward merge did not advance {default_branch} to {src_oid[:12]} (got {post_b.stdout.strip()[:12]!r})"}

            if on_post_merge is not None:
                on_post_merge(proj_path, common, base_oid, src_oid)

            post_err = _verify_closure_on_disk(common, combined_closure, hash_algo=info["hash_algo"])
            if post_err:
                _materialize_verified_closure(common, base_closure)
                rb_chk = _verify_closure_on_disk(common, base_closure, hash_algo=info["hash_algo"])
                if rb_chk:
                    return {"ok": False, "reason": f"CORRUPTION_DETECTED rollback base restoration failed: {rb_chk}"}
                rst = mctx.run("reset", "--hard", base_oid, work_tree=proj_path, index_file=common / "index")
                if rst.returncode != 0:
                    return {"ok": False, "reason": f"CORRUPTION_DETECTED rollback reset failed: {rst.stderr.strip()}"}
                fsck_res = _isolated_git_run(proj_path, "fsck", "--strict", repo_info=info)
                return {
                    "ok": False,
                    "corruption_detected": True,
                    "rolled_back_to": base_oid,
                    "fsck_rc": fsck_res.returncode,
                    "reason": f"CORRUPTION_DETECTED post-merge ({post_err}); restored BASE_OID {base_oid[:12]} cleanly",
                }
        return {"ok": True, "base_oid": base_oid, "src_oid": src_oid, "default_branch": default_branch, "branch": branch}
    except (OSError, ObjectIntegrityError) as exc:
        return {"ok": False, "reason": str(exc)}
    finally:
        shutil.rmtree(str(priv_objs_root), ignore_errors=True)
        try:
            fcntl.flock(flock_fd, fcntl.LOCK_UN)
        finally:
            os.close(flock_fd)


def emit_outcome(result, as_json, record_dir):
    if as_json:
        print(json.dumps(result, separators=(",", ":")))
    elif result["ok"]:
        status = "ready" if result["in_scope"] else "out-of-scope"
        print(f"guard-readiness: {status}")
    else:
        detail = "; ".join(result["reasons"])
        print(f"REFUSED: guard=guard-readiness-gate rule=strict-pre-review-readiness missing={detail}")
        print(f"completing-command: /usr/bin/python3 -IB bin/fm-guard-readiness.py check --record-dir {record_dir} --repo-dir <worktree> --base <base> --head <head>")


def _reject_removed_args(argv):
    removed = {"--eval-checker", "--runner", "--session-record", "--staged-manifest", "--allow-late", "--late-reason"}
    for tok in argv:
        flag = tok.split("=", 1)[0]
        if flag in removed:
            if flag in ("--allow-late", "--late-reason"):
                return f"removed flag {flag} has been retired; create a clean 0-commit branch from base, complete pre-code design, and run run-pre-code-check before committing"
            return f"removed override flag {flag} is forbidden for security custody"
    return None


_load_gr_slice("fm_gr_runner_bridge.py")

def main(argv=None):
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    ver_err = check_min_python_version()
    if ver_err:
        print(f"error: {ver_err}", file=sys.stderr)
        return 2
    if argv is None:
        cmd_tok = raw_argv[0] if raw_argv else ""
        if cmd_tok == "classify-intake":
            env_err = _check_hostile_env(allow_shell_startup_env=True)
            if env_err:
                print(f"error: {env_err}", file=sys.stderr)
                return 2
        else:
            req_unconf = cmd_tok in ("run-pre-code-check", "run-eval", "local-merge-land")
            hint_repo = ""
            hint_home = ""
            hint_state = ""
            for idx_a, tok_a in enumerate(raw_argv):
                if tok_a == "--repo-dir" and idx_a + 1 < len(raw_argv):
                    hint_repo = raw_argv[idx_a + 1]
                elif tok_a.startswith("--repo-dir="):
                    hint_repo = tok_a.split("=", 1)[1]
                elif tok_a == "--home" and idx_a + 1 < len(raw_argv):
                    hint_home = raw_argv[idx_a + 1]
                elif tok_a.startswith("--home="):
                    hint_home = tok_a.split("=", 1)[1]
                elif tok_a == "--state-dir" and idx_a + 1 < len(raw_argv):
                    hint_state = raw_argv[idx_a + 1]
                elif tok_a.startswith("--state-dir="):
                    hint_state = tok_a.split("=", 1)[1]
            prov_err = _require_trusted_supervisor_caller(
                __file__,
                "fm-guard-readiness.py",
                allow_hook_snapshot=True,
                require_unconfined=req_unconf,
                home_hint=hint_home or None,
                state_dir_hint=hint_state or None,
                repo_dir_hint=hint_repo or None,
            )
            if prov_err:
                if "--json" in raw_argv:
                    print(json.dumps({"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [prov_err]}, separators=(",", ":")))
                else:
                    print(f"error: {prov_err}", file=sys.stderr)
                return 2

    if raw_argv and raw_argv[0] == "seal":
        msg = "seal subcommand has been removed; use supervisor run-pre-code-check"
        if "--json" in raw_argv:
            print(json.dumps({"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [msg]}, separators=(",", ":")))
        else:
            print(f"error: {msg}", file=sys.stderr)
        return 2
    rem_err = _reject_removed_args(raw_argv)
    if rem_err:
        if "--json" in raw_argv:
            print(json.dumps({"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [rem_err]}, separators=(",", ":")))
        else:
            print(f"error: {rem_err}", file=sys.stderr)
        return 2

    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    chk = sub.add_parser("check", help="validate Strict-tier Rows 1-3 readiness records")
    chk.add_argument("--record-dir", required=True)
    chk.add_argument("--repo-dir", required=True)
    chk.add_argument("--base", required=True)
    chk.add_argument("--head", required=True)
    chk.add_argument("--scope", default="")
    chk.add_argument("--eval-scope", default="")
    chk.add_argument("--hook-scope", default="")
    chk.add_argument("--require-scope", action="store_true")
    chk.add_argument("--config-file", default="")
    chk.add_argument("--derived-author-families", default="")
    chk.add_argument("--meta-file", default="")
    chk.add_argument("--seal-file", default="")
    chk.add_argument("--state-dir", default="")
    chk.add_argument("--task-id", default="")
    chk.add_argument("--require-seal", action="store_true")
    chk.add_argument("--pre-push", action="store_true",
                     help="before a push: skip frozen-snapshot verification for a head with no review row")
    chk.add_argument("--trusted-eval-receipt", default="")
    chk.add_argument("--expect-eval-run", default="")
    chk.add_argument("--eval-custody-dir", default="")
    chk.add_argument("--eval-checker-sha256", default="")
    chk.add_argument("--freeze-snapshot", default="")
    chk.add_argument("--pr-url", default="")
    chk.add_argument("--base-tip", default="")
    chk.add_argument("--snapshot-nonce", default="")
    chk.add_argument("--live-data-dir", default="")
    chk.add_argument("--auto", action="store_true")
    chk.add_argument("--json", action="store_true")

    cwt = sub.add_parser("check-worktree", help="single-owner worktree and per-ref readiness check")
    cwt.add_argument("--repo-dir", required=True)
    cwt.add_argument("--base", default="")
    cwt.add_argument("--head", default="HEAD")
    cwt.add_argument("--pushed-ref", default="")
    cwt.add_argument("--pushed-branch", default="")
    cwt.add_argument("--remote-ref", default="")
    cwt.add_argument("--remote-name", default="")
    cwt.add_argument("--remote-url", default="")
    cwt.add_argument("--record-dir", default="")
    cwt.add_argument("--task-id", default="")
    cwt.add_argument("--state-dir", default="")
    cwt.add_argument("--home", default="")
    cwt.add_argument("--config-file", default="")
    cwt.add_argument("--ref-spec", action="append", default=[])
    cwt.add_argument("--pre-push", action="store_true")
    cwt.add_argument("--repair-lane", action="store_true")
    cwt.add_argument("--resolve-trusted", action="store_true")
    cwt.add_argument("--json", action="store_true")

    cdiff = sub.add_parser("classify-diff", help="classify git merge_base..head paths into Rows 1-3")
    cdiff.add_argument("--repo-dir", required=True)
    cdiff.add_argument("--base", required=True)
    cdiff.add_argument("--head", required=True)
    cdiff.add_argument("--resolve-trusted", action="store_true")
    cdiff.add_argument("--json", action="store_true")

    cint = sub.add_parser("classify-intake", help="classify brief/contract/owned-paths into Rows 1-3")
    cint.add_argument("--brief", required=True)
    cint.add_argument("--contract", default="")
    cint.add_argument("--repo-dir", default="")
    cint.add_argument("--owned-path", action="append", default=[])
    cint.add_argument("--reconcile", action="store_true")
    cint.add_argument("--task-id", default="")
    cint.add_argument("--guard-scope", default="")
    cint.add_argument("--eval-scope", default="")
    cint.add_argument("--hook-scope", default="")
    cint.add_argument("--json", action="store_true")

    rpc = sub.add_parser("run-pre-code-check", help="run authenticated supervisor pre-code review and write state seal")
    rpc.add_argument("--task-id", required=True)
    rpc.add_argument("--record-dir", required=True)
    rpc.add_argument("--repo-dir", required=True)
    rpc.add_argument("--base", required=True)
    rpc.add_argument("--head", default="HEAD")
    rpc.add_argument("--state-dir", default="")
    rpc.add_argument("--config-dir", default="")
    rpc.add_argument("--author-models", default="")
    rpc.add_argument("--model", default="")
    rpc.add_argument("--round", type=int, default=1)
    rpc.add_argument("--eval-custody-dir", default="")
    rpc.add_argument("--eval-checker-sha256", default="")
    rpc.add_argument("--json", action="store_true")

    reval = sub.add_parser("run-eval", help="run privilege-separated confined Row 2 evaluation suite")
    reval.add_argument("--task-id", required=True)
    reval.add_argument("--record-dir", required=True)
    reval.add_argument("--repo-dir", required=True)
    reval.add_argument("--head", required=True)
    reval.add_argument("--base", default="")
    reval.add_argument("--config-dir", default="")
    reval.add_argument("--state-dir", default="")
    reval.add_argument("--candidate-cmd", required=True)
    reval.add_argument("--config-id", default="")
    reval.add_argument("--run-id", default="")
    reval.add_argument("--eval-custody-dir", default="")
    reval.add_argument("--eval-checker-sha256", default="")
    reval.add_argument("--json", action="store_true")

    cgov = sub.add_parser("check-repo-governed", help="check whether any given ref contains guard/workflow governance markers")
    cgov.add_argument("--repo-dir", required=True)
    cgov.add_argument("--ref", action="append", required=True)
    cgov.add_argument("--json", action="store_true")

    lml = sub.add_parser("local-merge-land", help="verified-closure atomic fast-forward landing for local-only tasks")
    lml.add_argument("--repo-dir", required=True)
    lml.add_argument("--home", required=True)
    lml.add_argument("--state-dir", required=True)
    lml.add_argument("--task-id", required=True)
    lml.add_argument("--branch", required=True)
    lml.add_argument("--default-branch", required=True)
    lml.add_argument("--repair-lane", action="store_true")
    lml.add_argument("--json", action="store_true")

    reng = sub.add_parser("resolve-engine", help="resolve trusted primary-HEAD readiness engine path out-of-tree")
    reng.add_argument("--repo-dir", required=True)
    reng.add_argument("--primary-top", default="")

    args = parser.parse_args(raw_argv)
    if args.command == "classify-intake":
        res = classify_intake(args.brief, contract_path=args.contract or None, repo_dir=args.repo_dir or None, owned_paths=args.owned_path)
        if args.reconcile:
            ok_rec, pipe_out, err_msg, err_stage = reconcile_intake_scopes(
                res,
                task_id=args.task_id,
                guard_scope=args.guard_scope,
                eval_scope=args.eval_scope,
                hook_scope=args.hook_scope,
            )
            if args.json:
                payload = {
                    "ok": ok_rec,
                    "scopes": pipe_out,
                    "rows": res.get("rows", []),
                    "declared_scopes": res.get("declared_scopes", {}),
                    "matched_tokens": res.get("matched_tokens", {}),
                }
                if not ok_rec:
                    payload["error"] = err_msg
                    payload["stage"] = err_stage
                print(json.dumps(payload, separators=(",", ":")))
            elif ok_rec:
                print(pipe_out)
            else:
                print(err_msg, file=sys.stderr)
            return 0 if ok_rec else 1
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        else:
            print(f"rows={','.join(res.get('rows', [])) or 'none'}")
        return 0 if res.get("ok") else 1
    _load_extended_stdlib()
    if args.command == "check":
        if not COMMIT_SHA_RE.match(args.base) or not COMMIT_SHA_RE.match(args.head):
            msg = "base and head must be full 40- or 64-hex commit SHAs"
            if args.json:
                print(json.dumps({"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [msg]}, separators=(",", ":")))
            else:
                print(f"error: {msg}", file=sys.stderr)
            return 2
        result = run_check(args)
        emit_outcome(result, args.json, args.record_dir)
        return 0 if result["ok"] else 1
    if args.command == "check-worktree":
        trusted_verified = False
        if getattr(args, "resolve_trusted", False):
            try:
                eng, eng_verified = resolve_trusted_readiness_engine(args.repo_dir, return_verified=True)
            except (OSError, ObjectIntegrityError) as exc:
                err_res = {"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [str(exc)]}
                emit_outcome(err_res, args.json, args.record_dir or "<record-dir>")
                return 1
            same_file = os.path.realpath(str(eng)) == os.path.realpath(__file__)
            if not same_file:
                try:
                    eng_b, _ = _read_no_follow_bytes(eng)
                    self_b, _ = _read_no_follow_bytes(__file__)
                    same_file = hashlib.sha256(eng_b).hexdigest() == hashlib.sha256(self_b).hexdigest()
                except OSError:
                    same_file = False
            if not same_file:
                fwd = [t for t in raw_argv if t != "--resolve-trusted"]
                os.execv("/usr/bin/python3", ["/usr/bin/python3", "-I", "-B", str(eng), *fwd])
            trusted_verified = eng_verified
        result = run_check_worktree(args, integrity_checked=trusted_verified)
        emit_outcome(result, args.json, args.record_dir or "<record-dir>")
        return 0 if result["ok"] else 1
    if args.command == "classify-diff":
        if getattr(args, "resolve_trusted", False):
            try:
                eng = resolve_trusted_readiness_engine(args.repo_dir)
            except (OSError, ObjectIntegrityError) as exc:
                res = {"ok": False, "error": str(exc)}
                if args.json:
                    print(json.dumps(res, separators=(",", ":")))
                else:
                    print(f"error: {exc}", file=sys.stderr)
                return 1
            same_file = os.path.realpath(str(eng)) == os.path.realpath(__file__)
            if not same_file:
                try:
                    eng_b, _ = _read_no_follow_bytes(eng)
                    self_b, _ = _read_no_follow_bytes(__file__)
                    same_file = hashlib.sha256(eng_b).hexdigest() == hashlib.sha256(self_b).hexdigest()
                except OSError:
                    same_file = False
            if not same_file:
                fwd = [t for t in raw_argv if t != "--resolve-trusted"]
                os.execv("/usr/bin/python3", ["/usr/bin/python3", "-I", "-B", str(eng), *fwd])
        if not COMMIT_SHA_RE.match(args.base) or not COMMIT_SHA_RE.match(args.head):
            print("error: base and head must be full commit SHAs", file=sys.stderr)
            return 2
        mb = git_run(args.repo_dir, "merge-base", args.base, args.head)
        if mb.returncode != 0:
            res = {"ok": False, "error": "cannot compute merge-base"}
        else:
            res = classify_diff_paths(args.repo_dir, mb.stdout.strip(), args.head)
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        else:
            print(f"rows={','.join(res.get('rows', [])) or 'none'}")
        return 0 if res.get("ok") else 1
    if args.command == "run-pre-code-check":
        res = run_pre_code_check(args)
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        elif not res.get("ok"):
            print(f"REFUSED: {res.get('reason')}", file=sys.stderr)
        else:
            print(f"pre-code-seal: {res.get('seal_path')}")
        return 0 if res.get("ok") else 1
    if args.command == "run-eval":
        res = run_eval_suite(args)
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        elif not res.get("ok"):
            print(f"REFUSED: {res.get('reason') or res.get('checker_output')}", file=sys.stderr)
        else:
            print(f"eval-receipt: {res.get('receipt_path')}")
        return 0 if res.get("ok") else 1
    if args.command == "check-repo-governed":
        try:
            gov, markers = _is_repo_governed_at_refs(args.repo_dir, args.ref)
            res = {"ok": True, "governed": gov, "markers": markers}
        except (OSError, ObjectIntegrityError) as exc:
            res = {"ok": False, "governed": True, "error": str(exc)}
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        else:
            print("governed" if res.get("governed") else "non-governed")
        return 0 if res.get("ok") else 1
    if args.command == "local-merge-land":
        res = local_merge_land(
            args.repo_dir, args.home, args.state_dir, args.task_id, args.branch, args.default_branch,
            repair_lane=args.repair_lane,
        )
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        elif not res.get("ok"):
            print(f"REFUSED: {res.get('reason')}", file=sys.stderr)
        else:
            print(f"merged {res['branch']} into local {res['default_branch']} ({res['base_oid'][:7]} -> {res['src_oid'][:7]})")
        return 0 if res.get("ok") else 1
    if args.command == "resolve-engine":
        try:
            eng = resolve_trusted_readiness_engine(args.repo_dir, primary_top=args.primary_top or None)
        except (OSError, ObjectIntegrityError) as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1
        print(str(eng))
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
