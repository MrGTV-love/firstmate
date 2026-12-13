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
                if snap_sha != m.group(1) or snap_sha != head_sha:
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
        _, blob, head_sha = _read_verified_primary_blobs(
            primary_top, ("bin/fm-guard-readiness.py",), repo_info=p_info
        )["bin/fm-guard-readiness.py"]
    except (OSError, ObjectIntegrityError):
        res = Path(__file__).resolve()
        return (res, False) if return_verified else res
    if _blob_is_v2_engine(blob):
        same_primary = not info["is_linked"]
        snap = info["common_dir"] / "hooks" / f"fm-guard-readiness.{head_sha}.trusted.py"
        if os.path.lexists(str(snap)):
            try:
                raw, st = _read_no_follow_bytes(snap)
                if st.st_nlink == 1 and (st.st_mode & 0o777) == 0o444 and hashlib.sha256(raw).hexdigest() == head_sha:
                    return (snap, same_primary) if return_verified else snap
            except OSError:
                pass
        anchored = primary_top / "bin" / "fm-guard-readiness.py"
        raw, st = _read_no_follow_bytes(anchored)
        if st.st_nlink != 1 or (st.st_mode & 0o022) != 0 or hashlib.sha256(raw).hexdigest() != head_sha:
            raise ObjectIntegrityError(f"primary readiness engine {anchored} is dirty or tampered")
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


def load_runner_module():
    _load_extended_stdlib()
    if not _RUNNER_MODULE:
        bdir = _resolve_fm_bin_dir("fm-review-runner.py")
        spec = importlib.util.spec_from_file_location("fm_review_runner", bdir / "fm-review-runner.py")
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
    mod = load_record_module()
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


class YamlParseError(ValueError):
    pass


def _yaml_strip_comment(s):
    in_sq = False
    in_dq = False
    i = 0
    n = len(s)
    while i < n:
        ch = s[i]
        if in_sq:
            if ch == "'":
                if i + 1 < n and s[i + 1] == "'":
                    i += 2
                    continue
                in_sq = False
        elif in_dq:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_dq = False
        else:
            if ch == "'":
                in_sq = True
            elif ch == '"':
                in_dq = True
            elif ch == "#" and (i == 0 or s[i - 1] in (" ", "\t")):
                return s[:i].rstrip()
        i += 1
    return s.rstrip()


def _yaml_split_key_val(line):
    in_sq = False
    in_dq = False
    depth = 0
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if in_sq:
            if ch == "'":
                if i + 1 < n and line[i + 1] == "'":
                    i += 2
                    continue
                in_sq = False
        elif in_dq:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_dq = False
        else:
            if ch == "'":
                in_sq = True
            elif ch == '"':
                in_dq = True
            elif ch in "[{":
                depth += 1
            elif ch in "]}":
                depth -= 1
            elif ch == ":" and depth == 0 and (i + 1 == n or line[i + 1] in (" ", "\t")):
                return line[:i].strip(), line[i + 1:].strip()
        i += 1
    return None, None


def _yaml_deep_clone(val, seen=None):
    if seen is None:
        seen = set()
    oid = id(val)
    if isinstance(val, (dict, list)):
        if oid in seen:
            raise YamlParseError("circular YAML anchor reference")
        seen = seen | {oid}
        if isinstance(val, dict):
            return {k: _yaml_deep_clone(v, seen) for k, v in val.items()}
        return [_yaml_deep_clone(v, seen) for v in val]
    return val


def _yaml_parse_flow(text, anchors, source_name):
    s = text.strip()
    n = len(s)
    pos = [0]

    def skip_ws():
        while pos[0] < n and s[pos[0]] in (" ", "\t", "\r", "\n"):
            pos[0] += 1

    def parse_val():
        skip_ws()
        if pos[0] >= n:
            raise YamlParseError(f"{source_name}: unexpected end of flow value")
        ch = s[pos[0]]
        if ch == "!":
            raise YamlParseError(f"{source_name}: unsupported explicit YAML tag in flow value")
        anchor_name = None
        if ch == "&":
            m = re.match(r"&([A-Za-z0-9_-]+)\s*", s[pos[0]:])
            if not m:
                raise YamlParseError(f"{source_name}: invalid YAML anchor")
            anchor_name = m.group(1)
            pos[0] += m.end()
            skip_ws()
            if pos[0] >= n:
                raise YamlParseError(f"{source_name}: anchor missing value")
            ch = s[pos[0]]
        if ch == "*":
            m = re.match(r"\*([A-Za-z0-9_-]+)", s[pos[0]:])
            if not m:
                raise YamlParseError(f"{source_name}: invalid YAML alias")
            aname = m.group(1)
            if aname not in anchors:
                raise YamlParseError(f"{source_name}: unresolved YAML alias *{aname}")
            pos[0] += m.end()
            return _yaml_deep_clone(anchors[aname])
        if ch == "{":
            pos[0] += 1
            out = {}
            skip_ws()
            if pos[0] < n and s[pos[0]] == "}":
                pos[0] += 1
            else:
                while True:
                    skip_ws()
                    k = parse_flow_key()
                    skip_ws()
                    if pos[0] >= n or s[pos[0]] != ":":
                        raise YamlParseError(f"{source_name}: expected ':' in flow mapping")
                    pos[0] += 1
                    v = parse_val()
                    if k == "<<":
                        if isinstance(v, dict):
                            for mk, mv in v.items():
                                out.setdefault(mk, _yaml_deep_clone(mv))
                        elif isinstance(v, list):
                            for item in v:
                                if not isinstance(item, dict):
                                    raise YamlParseError(f"{source_name}: merge key expects mapping")
                                for mk, mv in item.items():
                                    out.setdefault(mk, _yaml_deep_clone(mv))
                        else:
                            raise YamlParseError(f"{source_name}: merge key expects mapping")
                    else:
                        out[k] = v
                    skip_ws()
                    if pos[0] < n and s[pos[0]] == ",":
                        pos[0] += 1
                        skip_ws()
                        if pos[0] < n and s[pos[0]] == "}":
                            pos[0] += 1
                            break
                        continue
                    if pos[0] < n and s[pos[0]] == "}":
                        pos[0] += 1
                        break
                    raise YamlParseError(f"{source_name}: unterminated flow mapping")
            if anchor_name:
                anchors[anchor_name] = out
            return out
        if ch == "[":
            pos[0] += 1
            out = []
            skip_ws()
            if pos[0] < n and s[pos[0]] == "]":
                pos[0] += 1
            else:
                while True:
                    out.append(parse_val())
                    skip_ws()
                    if pos[0] < n and s[pos[0]] == ",":
                        pos[0] += 1
                        skip_ws()
                        if pos[0] < n and s[pos[0]] == "]":
                            pos[0] += 1
                            break
                        continue
                    if pos[0] < n and s[pos[0]] == "]":
                        pos[0] += 1
                        break
                    raise YamlParseError(f"{source_name}: unterminated flow sequence")
            if anchor_name:
                anchors[anchor_name] = out
            return out
        if ch == "'":
            val = parse_sq()
        elif ch == '"':
            val = parse_dq()
        else:
            start = pos[0]
            while pos[0] < n and s[pos[0]] not in (",", "]", "}", "\n"):
                pos[0] += 1
            val = _yaml_parse_scalar(s[start:pos[0]].strip(), anchors, source_name)
        if anchor_name:
            anchors[anchor_name] = val
        return val

    def parse_flow_key():
        skip_ws()
        if pos[0] >= n:
            raise YamlParseError(f"{source_name}: missing flow mapping key")
        if s[pos[0]] == "'":
            return parse_sq()
        if s[pos[0]] == '"':
            return parse_dq()
        start = pos[0]
        while pos[0] < n and s[pos[0]] not in (":", ",", "}", "]"):
            pos[0] += 1
        k = s[start:pos[0]].strip()
        if not k:
            raise YamlParseError(f"{source_name}: empty flow mapping key")
        return k

    def parse_sq():
        pos[0] += 1
        chars = []
        while pos[0] < n:
            if s[pos[0]] == "'":
                if pos[0] + 1 < n and s[pos[0] + 1] == "'":
                    chars.append("'")
                    pos[0] += 2
                    continue
                pos[0] += 1
                return "".join(chars)
            chars.append(s[pos[0]])
            pos[0] += 1
        raise YamlParseError(f"{source_name}: unterminated single-quoted string")

    def parse_dq():
        pos[0] += 1
        chars = []
        esc = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "/": "/"}
        while pos[0] < n:
            c = s[pos[0]]
            if c == "\\":
                if pos[0] + 1 >= n:
                    raise YamlParseError(f"{source_name}: unterminated escape in double-quoted string")
                nxt = s[pos[0] + 1]
                chars.append(esc.get(nxt, nxt))
                pos[0] += 2
                continue
            if c == '"':
                pos[0] += 1
                return "".join(chars)
            chars.append(c)
            pos[0] += 1
        raise YamlParseError(f"{source_name}: unterminated double-quoted string")

    result = parse_val()
    skip_ws()
    if pos[0] != n:
        raise YamlParseError(f"{source_name}: trailing tokens in flow expression: {s[pos[0]:]!r}")
    return result


def _yaml_parse_scalar(raw, anchors, source_name):
    s = raw.strip()
    if not s:
        return None
    if s.startswith("!"):
        raise YamlParseError(f"{source_name}: unsupported explicit YAML tag {s.split()[0]!r}")
    if s.startswith("&"):
        m = re.match(r"^&([A-Za-z0-9_-]+)(?:\s+(.*))?$", s)
        if not m:
            raise YamlParseError(f"{source_name}: invalid YAML anchor {s!r}")
        aname, rest = m.group(1), (m.group(2) or "").strip()
        val = _yaml_parse_scalar(rest, anchors, source_name) if rest else None
        anchors[aname] = val
        return val
    if s.startswith("*"):
        m = re.fullmatch(r"\*([A-Za-z0-9_-]+)", s)
        if not m:
            raise YamlParseError(f"{source_name}: invalid YAML alias {s!r}")
        aname = m.group(1)
        if aname not in anchors:
            raise YamlParseError(f"{source_name}: unresolved YAML alias *{aname}")
        return _yaml_deep_clone(anchors[aname])
    if s[0] in ("{", "["):
        return _yaml_parse_flow(s, anchors, source_name)
    if s[0] == "'":
        return _yaml_parse_flow(s, anchors, source_name)
    if s[0] == '"':
        return _yaml_parse_flow(s, anchors, source_name)
    low = s.lower()
    if low in ("null", "~"):
        return None
    if low == "true":
        return True
    if low == "false":
        return False
    if re.fullmatch(r"-?[0-9]+", s):
        return int(s)
    return s


def _parse_yaml_strict(text, source_name="<yaml>"):
    if "\x00" in text:
        raise YamlParseError(f"{source_name}: NUL byte forbidden in YAML")
    raw_lines = text.splitlines()
    for idx, ln in enumerate(raw_lines, 1):
        if "\t" in ln[:len(ln) - len(ln.lstrip(" \t"))]:
            raise YamlParseError(f"{source_name}:{idx}: tab indentation forbidden in YAML")

    lines = []
    for idx, ln in enumerate(raw_lines, 1):
        lines.append((idx, ln))
    anchors = {}
    n = len(lines)

    def next_nonempty(i):
        while i < n:
            _, raw = lines[i]
            stripped = _yaml_strip_comment(raw)
            if stripped.strip() and stripped.strip() not in ("---", "..."):
                return i
            i += 1
        return n

    def line_indent(raw):
        return len(raw) - len(raw.lstrip(" "))

    def parse_block_scalar(i, parent_indent, header):
        style = header[0]
        chomp = "clip"
        if len(header) > 1 and header[1] in ("-", "+"):
            chomp = "strip" if header[1] == "-" else "keep"
        body = []
        block_indent = None
        while i < n:
            _, raw = lines[i]
            if not raw.strip():
                body.append("")
                i += 1
                continue
            ind = line_indent(raw)
            if ind <= parent_indent:
                break
            if block_indent is None:
                block_indent = ind
            body.append(raw[block_indent:] if len(raw) >= block_indent else "")
            i += 1
        while body and body[-1] == "" and chomp != "keep":
            body.pop()
        if style == ">":
            out_parts = []
            for idx_b, ln_b in enumerate(body):
                if idx_b == 0:
                    out_parts.append(ln_b)
                elif not ln_b or not body[idx_b - 1] or ln_b.startswith((" ", "\t")) or body[idx_b - 1].startswith((" ", "\t")):
                    out_parts.append("\n" + ln_b)
                else:
                    out_parts.append(" " + ln_b)
            joined = "".join(out_parts)
        else:
            joined = "\n".join(body)
        if chomp != "strip" and body:
            joined += "\n"
        return joined, i

    def collect_multiline_flow(first_part, i):
        buf = [first_part]
        def balanced(txt):
            in_sq = in_dq = False
            sq_d = br_d = 0
            k = 0
            while k < len(txt):
                c = txt[k]
                if in_sq:
                    if c == "'":
                        if k + 1 < len(txt) and txt[k + 1] == "'":
                            k += 2
                            continue
                        in_sq = False
                elif in_dq:
                    if c == "\\" and k + 1 < len(txt):
                        k += 2
                        continue
                    if c == '"':
                        in_dq = False
                else:
                    if c == "'":
                        in_sq = True
                    elif c == '"':
                        in_dq = True
                    elif c == "[":
                        sq_d += 1
                    elif c == "]":
                        sq_d -= 1
                    elif c == "{":
                        br_d += 1
                    elif c == "}":
                        br_d -= 1
                k += 1
            return not in_sq and not in_dq and sq_d == 0 and br_d == 0
        while not balanced("\n".join(buf)) and i < n:
            _, nxt = lines[i]
            buf.append(_yaml_strip_comment(nxt).strip())
            i += 1
        return " ".join(buf), i

    def parse_node(i, min_indent):
        i = next_nonempty(i)
        if i >= n:
            return None, i
        lineno, raw = lines[i]
        ind = line_indent(raw)
        if ind < min_indent:
            return None, i
        stripped = _yaml_strip_comment(raw).lstrip(" ")
        if stripped.startswith("!"):
            raise YamlParseError(f"{source_name}:{lineno}: unsupported explicit YAML tag")
        if stripped == "-" or stripped.startswith("- "):
            return parse_seq(i, ind)
        if stripped.startswith(("{", "[")):
            flow_txt, i2 = collect_multiline_flow(stripped, i + 1)
            return _yaml_parse_flow(flow_txt, anchors, f"{source_name}:{lineno}"), i2
        k, v = _yaml_split_key_val(stripped)
        if k is not None:
            return parse_map(i, ind)
        return _yaml_parse_scalar(stripped, anchors, f"{source_name}:{lineno}"), i + 1

    def parse_seq(i, seq_indent):
        items = []
        while i < n:
            i = next_nonempty(i)
            if i >= n:
                break
            lineno, raw = lines[i]
            ind = line_indent(raw)
            if ind < seq_indent:
                break
            if ind > seq_indent:
                raise YamlParseError(f"{source_name}:{lineno}: unexpected sequence indentation")
            stripped = _yaml_strip_comment(raw).lstrip(" ")
            if not (stripped == "-" or stripped.startswith("- ")):
                break
            after = stripped[1:].lstrip(" ") if len(stripped) > 1 else ""
            item_anchor = None
            if after.startswith("&"):
                am = re.match(r"^&([A-Za-z0-9_-]+)(?:\s+(.*))?$", after)
                if not am:
                    raise YamlParseError(f"{source_name}:{lineno}: invalid YAML anchor")
                item_anchor = am.group(1)
                after = (am.group(2) or "").strip()
            if after.startswith("!"):
                raise YamlParseError(f"{source_name}:{lineno}: unsupported explicit YAML tag")
            if not after:
                val, i = parse_node(i + 1, seq_indent + 1)
            elif after in ("|", "|-", "|+", ">", ">-", ">+"):
                val, i = parse_block_scalar(i + 1, seq_indent, after)
            elif after.startswith(("{", "[")):
                flow_txt, i = collect_multiline_flow(after, i + 1)
                val = _yaml_parse_flow(flow_txt, anchors, f"{source_name}:{lineno}")
            else:
                k, v = _yaml_split_key_val(after)
                if k is not None:
                    item_col = ind + 2
                    val, i = parse_map_entry_inline(i, lineno, item_col, k, v)
                else:
                    val = _yaml_parse_scalar(after, anchors, f"{source_name}:{lineno}")
                    i += 1
            if item_anchor:
                anchors[item_anchor] = val
            items.append(val)
        return items, i

    def _merge_into_map(mapping, merge_val, lineno):
        if isinstance(merge_val, dict):
            for mk, mv in merge_val.items():
                mapping.setdefault(mk, _yaml_deep_clone(mv))
        elif isinstance(merge_val, list):
            for item in merge_val:
                if not isinstance(item, dict):
                    raise YamlParseError(f"{source_name}:{lineno}: merge key expects mapping")
                for mk, mv in item.items():
                    mapping.setdefault(mk, _yaml_deep_clone(mv))
        else:
            raise YamlParseError(f"{source_name}:{lineno}: merge key expects mapping")

    def _parse_map_value(i, lineno, map_indent, v):
        val_anchor = None
        if v.startswith("&"):
            am = re.match(r"^&([A-Za-z0-9_-]+)(?:\s+(.*))?$", v)
            if not am:
                raise YamlParseError(f"{source_name}:{lineno}: invalid YAML anchor")
            val_anchor = am.group(1)
            v = (am.group(2) or "").strip()
        if v.startswith("!"):
            raise YamlParseError(f"{source_name}:{lineno}: unsupported explicit YAML tag")
        if v in ("|", "|-", "|+", ">", ">-", ">+"):
            val, i = parse_block_scalar(i + 1, map_indent, v)
        elif not v:
            nxt = next_nonempty(i + 1)
            if nxt < n:
                nxt_ind = line_indent(lines[nxt][1])
                nxt_st = _yaml_strip_comment(lines[nxt][1]).lstrip(" ")
                if nxt_ind > map_indent or (nxt_ind == map_indent and (nxt_st == "-" or nxt_st.startswith("- "))):
                    val, i = parse_node(nxt, nxt_ind)
                else:
                    val, i = None, i + 1
            else:
                val, i = None, i + 1
        elif v.startswith(("{", "[")):
            flow_txt, i = collect_multiline_flow(v, i + 1)
            val = _yaml_parse_flow(flow_txt, anchors, f"{source_name}:{lineno}")
        else:
            val = _yaml_parse_scalar(v, anchors, f"{source_name}:{lineno}")
            i += 1
        if val_anchor:
            anchors[val_anchor] = val
        return val, i

    def parse_map_entry_inline(i, lineno, map_indent, first_k, first_v):
        out = {}
        k_norm = _yaml_unquote_key(first_k, source_name, lineno)
        val, i = _parse_map_value(i, lineno, map_indent, first_v)
        if k_norm == "<<":
            _merge_into_map(out, val, lineno)
        else:
            out[k_norm] = val
        return parse_map(i, map_indent, existing=out)

    def _yaml_unquote_key(raw_k, src_name, lineno):
        if raw_k.startswith(("'", '"')):
            return str(_yaml_parse_flow(raw_k, anchors, f"{src_name}:{lineno}"))
        return raw_k

    def parse_map(i, map_indent, existing=None):
        out = {} if existing is None else existing
        while i < n:
            i = next_nonempty(i)
            if i >= n:
                break
            lineno, raw = lines[i]
            ind = line_indent(raw)
            if ind < map_indent:
                break
            if ind > map_indent:
                raise YamlParseError(f"{source_name}:{lineno}: unexpected mapping indentation")
            stripped = _yaml_strip_comment(raw).lstrip(" ")
            if stripped == "-" or stripped.startswith("- "):
                break
            k, v = _yaml_split_key_val(stripped)
            if k is None:
                raise YamlParseError(f"{source_name}:{lineno}: expected mapping key: value, got {stripped!r}")
            k_norm = _yaml_unquote_key(k, source_name, lineno)
            val, i = _parse_map_value(i, lineno, map_indent, v)
            if k_norm == "<<":
                _merge_into_map(out, val, lineno)
            else:
                out[k_norm] = val
        return out, i

    root, idx_end = parse_node(0, 0)
    if next_nonempty(idx_end) < n:
        bad_ln = lines[next_nonempty(idx_end)][0]
        raise YamlParseError(f"{source_name}:{bad_ln}: unexpected trailing YAML content")
    return root


def _is_hook_manifest_path(norm_path):
    if norm_path in HOOK_MANIFEST_EXACT:
        return True
    return any(p.match(norm_path) for p in HOOK_MANIFEST_RE)


def _strip_script_comments(text, parent_norm):
    low = parent_norm.lower()
    if low.endswith((".sh", ".bash", ".py", ".yaml", ".yml", ".toml", ".conf")):
        return "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))
    if low.endswith((".mjs", ".js", ".ts")):
        return "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("//"))
    return text


def _join_repo_rel(parent_norm, rel_tok):
    _load_extended_stdlib()
    parent_dir = str(PurePosixPath(parent_norm).parent)
    tok = rel_tok.replace("\\", "/")
    if tok.startswith(("./", "../")):
        joined = f"{parent_dir}/{tok}" if parent_dir not in ("", ".") else tok
    else:
        joined = tok
    parts = []
    for seg in joined.split("/"):
        if seg in ("", "."):
            continue
        if seg == "..":
            if parts:
                parts.pop()
            else:
                return ""
        else:
            parts.append(seg)
    return normalize_repo_path("/".join(parts)) if parts else ""


def _extract_script_tokens(text, parent_norm, include_tests=True):
    _load_extended_stdlib()
    text = _strip_script_comments(text, parent_norm)
    cleaned_lines = []
    for ln in text.splitlines():
        if "fm-test-run.sh" in ln:
            ln = re.sub(r"\btests/[A-Za-z0-9_./-]+\.(?:test\.sh|sh|py)\b", "", ln)
        cleaned_lines.append(ln)
    text = "\n".join(cleaned_lines)
    out = set()
    parent_dir = str(PurePosixPath(parent_norm).parent)
    for m in re.finditer(r"(?:\$\{?(?:ROOT|FM_ROOT|SCRIPT_DIR|BIN|FM_HOME|CLAUDE_PROJECT_DIR|GITHUB_WORKSPACE)[^/\"'\s]*\}?/)?(bin/[A-Za-z0-9_./-]+\.(?:sh|bash|py|mjs|js|ts|pl))", text):
        out.add(normalize_repo_path(m.group(1)))
    for m in re.finditer(r"(?:\$\{?(?:SCRIPT_DIR|BIN)\}?|dirname[^)]*\))[)\"'\s]*/([A-Za-z0-9_.-]+\.(?:sh|bash|py|mjs|js|ts|pl))", text):
        cand = f"{parent_dir}/{m.group(1)}" if parent_dir != "." else m.group(1)
        out.add(normalize_repo_path(cand))
    for m in re.finditer(r"(?:^|[\s\"'=(,;])(\.(?:/|\.\./)[A-Za-z0-9_./-]+\.(?:sh|bash|py|mjs|js|ts|pl))", text):
        cand = _join_repo_rel(parent_norm, m.group(1))
        if cand:
            out.add(cand)
    for m in re.finditer(r"(?:^|[\s\"'=(,;])([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+\.(?:sh|bash|py|mjs|js|ts|pl))", text):
        cand = normalize_repo_path(m.group(1))
        if include_tests or not cand.startswith(("tests/", "ci/tests/")):
            out.add(cand)
    return out


def _collect_json_strings(obj, out):
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, list):
        for item in obj:
            _collect_json_strings(item, out)
    elif isinstance(obj, dict):
        for v in obj.values():
            _collect_json_strings(v, out)


SAFE_RUN_LITERAL_RE = re.compile(r"^[A-Za-z0-9_./:-]+$")
SAFE_CI_SCALAR_EXPRS = frozenset({
    "github.repository", "github.sha", "github.workspace", "github.ref",
    "github.run_id", "github.run_attempt", "runner.os", "runner.arch", "runner.temp",
})
SAFE_SEG_GUARD_RE = re.compile(r"\[\^A-Za-z0-9_.-|\^\[A-Za-z0-9_\]\[A-Za-z0-9\._-\]\*\$|\[A-Za-z0-9_\]")


ROW3_STOP_ENTRYPOINTS = frozenset({
    "bin/fm-session-start.sh",
    "bin/fm-bootstrap.sh",
    "bin/fm-watch.sh",
    "bin/fm-spawn.sh",
    "bin/fm-supervision-host.sh",
    "bin/fm-wake-drain.sh",
    "bin/fm-control.sh",
    "bin/fm-teardown.sh",
})


def _strip_non_shell_heredocs(text):
    if "<<" not in text:
        return text
    out = []
    end_delim = None
    for ln in text.splitlines():
        if end_delim is not None:
            if ln.strip() == end_delim:
                end_delim = None
                out.append(ln)
            continue
        out.append(ln)
        m = re.search(r"""(?:perl|python3?|awk|cat)\b[^\n]*<<-?\s*['"]?([A-Za-z0-9_]+)['"]?""", ln)
        if m:
            end_delim = m.group(1)
    return "\n".join(out)


def _extract_inline_bodies(text):
    bodies = []
    for m in re.finditer(r"""(?:^|[\s;&|])(?:(?:/usr/bin/|/bin/)?(?:python3?|bash|sh|node|perl))\b[^\n]*?(?:-[a-zA-Z]*[ce])\s+('(?:[^']*)'|"(?:[^"\\]|\\.)*")""", text):
        raw_q = m.group(1)
        code = raw_q[1:-1]
        if raw_q[0] == '"':
            code = code.replace('\\"', '"').replace("\\\\", "\\")
        kind = "py" if "python" in m.group(0) else ("sh" if ("bash" in m.group(0) or " sh " in f" {m.group(0)} ") else "other")
        bodies.append((kind, code))
    if "<<" in text:
        end_delim = None
        cur_kind = None
        buf = []
        for ln in text.splitlines():
            if end_delim is not None:
                if ln.strip() == end_delim:
                    bodies.append((cur_kind, "\n".join(buf)))
                    end_delim = None
                    cur_kind = None
                    buf = []
                else:
                    buf.append(ln)
                continue
            m = re.search(r"""(?:(?:/usr/bin/|/bin/)?(python3?|bash|sh))\b[^\n]*<<-?\s*['"]?([A-Za-z0-9_]+)['"]?""", ln)
            if m:
                cur_kind = "py" if m.group(1).startswith("python") else "sh"
                end_delim = m.group(2)
                buf = []
    return bodies


def _expand_single_level_globs(text, parent_norm, tree):
    if parent_norm in TEST_CATALOG_FILES or parent_norm.startswith("bin/fm-lint"):
        return set()
    found = set()
    for raw_ln in text.splitlines():
        ln = raw_ln.strip()
        if not ln or ln.startswith("#"):
            continue
        if re.search(r"\b(?:git\b[^\n]*\b(?:diff|ls-files|log|show|status)|find|shellcheck|fm-lint)\b", ln):
            continue
        for m in re.finditer(r"""(?:^|[\s"'=(])(\.?/?[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*)/\*([A-Za-z0-9_.-]*)""", ln):
            raw_dir = m.group(1)
            suffix = m.group(2).lower()
            norm_dir = _join_repo_rel(parent_norm, raw_dir) if raw_dir.startswith("./") else normalize_repo_path(raw_dir)
            if norm_dir in ("tests", "ci/tests", "docs", "skills"):
                continue
            prefix = norm_dir.rstrip("/") + "/"
            for tp in tree:
                if tp.startswith(prefix) and "/" not in tp[len(prefix):]:
                    if not suffix or tp.endswith(suffix):
                        found.add(tp)
    return found


def _validate_shell_var_guards(text, env_data_vars):
    guarded = set()
    reassigned = set()
    lines = text.splitlines()
    for idx, raw_ln in enumerate(lines):
        ln = raw_ln.strip()
        if not ln or ln.startswith("#"):
            continue
        m_asgn = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=", ln)
        if m_asgn:
            v = m_asgn.group(1)
            if v in guarded:
                reassigned.add(v)
                guarded.discard(v)
        m_case = re.match(r'^case\s+"?\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?"?\s+in\b', ln)
        if m_case:
            var = m_case.group(1)
            block_lines = [ln]
            j = idx + 1
            while j < len(lines) and "esac" not in block_lines[-1]:
                block_lines.append(lines[j].strip())
                j += 1
            block = "\n".join(block_lines)
            has_term = bool(re.search(r"\b(?:exit|return)\s+[1-9][0-9]*\b", block))
            allows_dotdot = bool(re.search(r"\.\.", block) and not re.search(r"\*\.\.\*", block))
            rejects_bad = bool(
                re.search(r"\*\[[!^]A-Za-z0-9._-\]\*|\*\[[!^]A-Za-z0-9_-\]\*|\*/\*", block)
                or re.search(r"^\s*\[A-Za-z0-9_\]", block, re.M)
            )
            neg_classes = re.findall(r"\[[!^]([^\]]*)\]", block)
            bad_char_class_dot = bool(neg_classes and "." in neg_classes[0] and "*..*" not in block)
            if has_term and rejects_bad and not allows_dotdot and var not in reassigned:
                if "*..*" in block or not bad_char_class_dot:
                    guarded.add(var)
        m_rx = re.search(r"""\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?.*?(?:=~|fullmatch).*?\^\[A-Za-z0-9_\]\[A-Za-z0-9\._-\]\*\$""", ln)
        if m_rx and re.search(r"\b(?:exit|return)\s+[1-9][0-9]*\b", ln):
            var = m_rx.group(1)
            if var not in reassigned and ".." not in ln:
                guarded.add(var)
    return guarded


def _check_eval_generator_source(gen_text, gen_norm):
    stripped = _strip_script_comments(gen_text, gen_norm)
    if re.search(r"""export\s+[A-Za-z_][A-Za-z0-9_]*=\$\(""", stripped):
        return f"eval generator {gen_norm} emits executable command substitution"
    if re.search(r"""printf\s+["'](?:export\s+)?%s='%s'""", stripped):
        return f"eval generator {gen_norm} emits unescaped single-quoted value"
    has_quoting = bool(
        "shlex.quote" in stripped
        or "%q" in stripped
        or r"'\''" in stripped
        or r"'\\''" in stripped
        or r"'\\\\''" in stripped
    )
    if not has_quoting:
        return f"eval generator {gen_norm} does not demonstrably shell-escape emitted values"
    return None


def _is_benign_bash32_eval_idiom(expr):
    e = expr.strip()
    if e.startswith("{"):
        return True
    if re.match(r'^"exec\s+', e):
        return True
    if re.match(r'^"set\s+--', e):
        return True
    if re.match(r'^"[A-Za-z_][A-Za-z0-9_]*=\\?\$\{', e):
        return True
    if re.match(r'^"\\"\$@\\"\s+\$', e):
        return True
    return False


TEST_CATALOG_FILES = frozenset({
    "bin/fm-test-run.sh",
    "bin/fm-lint.sh",
    "bin/fm-lint-cache.pl",
    "bin/fm-test-isolation-proof.sh",
    "tests/fm-test-run-helpers.sh",
    "tests/fm-test-run-splits.test.sh",
    "ci/pr-gate.py",
})


def _extract_py_ast_targets(text, parent_norm, tree, strict_dynamic=True):
    targets = set()
    try:
        ptree = ast.parse(text, filename=parent_norm)
    except SyntaxError:
        return targets, None
    parent_dir = str(PurePosixPath(parent_norm).parent)

    def _add_path_literal(val):
        if not isinstance(val, str):
            return
        for tok in _extract_script_tokens(val, parent_norm, include_tests=True):
            if tok in tree:
                targets.add(tok)

    def _join_const_path(node):
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            return node.value
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            rhs = _join_const_path(node.right)
            lhs = _join_const_path(node.left)
            if rhs:
                if lhs:
                    return f"{lhs}/{rhs}"
                return rhs
        return None

    for node in ast.walk(ptree):
        if isinstance(node, ast.Call):
            fname = ""
            if isinstance(node.func, ast.Attribute):
                fname = node.func.attr
            elif isinstance(node.func, ast.Name):
                fname = node.func.id
            if fname in ("run", "check_output", "check_call", "Popen", "call", "system"):
                if node.args:
                    arg0 = node.args[0]
                    if isinstance(arg0, (ast.List, ast.Tuple)) and arg0.elts:
                        const_items = []
                        dynamic_target = False
                        for elt in arg0.elts:
                            jp = _join_const_path(elt)
                            if jp is not None:
                                const_items.append(jp)
                            else:
                                dynamic_target = True
                        before = len(targets)
                        for ci in const_items:
                            _add_path_literal(ci)
                        if strict_dynamic and dynamic_target and len(targets) == before:
                            if (
                                (const_items and const_items[0] in ("bash", "sh", "/bin/bash", "/bin/sh", "python", "python3", "/usr/bin/python3"))
                                or (not const_items and parent_norm.endswith(".inline.py"))
                            ):
                                return None, f"{parent_norm} invokes dynamic subprocess target"
                    elif isinstance(arg0, ast.Constant) and isinstance(arg0.value, str):
                        _add_path_literal(arg0.value)
                    elif strict_dynamic and (fname == "system" or parent_norm.endswith(".inline.py")):
                        return None, f"{parent_norm} invokes dynamic subprocess target"
            elif fname == "spec_from_file_location" and len(node.args) >= 2:
                jp = _join_const_path(node.args[1])
                if jp:
                    cand = f"{parent_dir}/{jp}" if "/" not in jp and parent_dir != "." else jp
                    _add_path_literal(cand)
        elif isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            if isinstance(node.right, ast.Constant) and isinstance(node.right.value, str):
                rv = node.right.value
                if rv.endswith((".sh", ".py", ".mjs", ".js", ".ts", ".json", ".yml", ".yaml")):
                    if "/" in rv:
                        _add_path_literal(rv)
                    elif isinstance(node.left, ast.Name) and node.left.id in ("BIN", "SCRIPT_DIR"):
                        _add_path_literal(f"bin/{rv}")
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            if isinstance(node, ast.ImportFrom) and node.module:
                mod_rel = node.module.replace(".", "/") + ".py"
                pkg_rel = node.module.replace(".", "/") + "/__init__.py"
                for cand in (mod_rel, pkg_rel):
                    np = normalize_repo_path(cand)
                    if np in tree:
                        targets.add(np)
            elif isinstance(node, ast.Import):
                for alias in node.names:
                    mod_rel = alias.name.replace(".", "/") + ".py"
                    pkg_rel = alias.name.replace(".", "/") + "/__init__.py"
                    for cand in (mod_rel, pkg_rel):
                        np = normalize_repo_path(cand)
                        if np in tree:
                            targets.add(np)
    return targets, None


def _analyze_script_body(text, parent_norm, tree, store, ref, env_data_vars=(), strict_dynamic=True):
    if parent_norm.endswith(".py"):
        targets, err = _extract_py_ast_targets(text, parent_norm, tree, strict_dynamic=strict_dynamic)
        if err:
            return None, None, err
        return targets, set(), None

    targets = set()
    eval_generators = set()
    stripped = _strip_script_comments(text, parent_norm)
    shell_only = _strip_non_shell_heredocs(stripped)
    inc_tests = parent_norm not in TEST_CATALOG_FILES
    targets.update(_extract_script_tokens(shell_only, parent_norm, include_tests=inc_tests))
    targets.update(_expand_single_level_globs(shell_only, parent_norm, tree))

    guarded_vars = _validate_shell_var_guards(shell_only, env_data_vars)

    for m_eval in re.finditer(r"""(?:^|[\s;&|])eval\s+([^\n;&|]+)""", shell_only):
        expr = m_eval.group(1).strip()
        if _is_benign_bash32_eval_idiom(expr):
            continue
        m_sub = re.match(r'^"?\$\((.+)\)"?$', expr)
        if not m_sub:
            if strict_dynamic:
                return None, None, f"{parent_norm} uses unanchored dynamic eval: {expr!r}"
            continue
        inner = m_sub.group(1).strip()
        gen_toks = _extract_script_tokens(inner, parent_norm, include_tests=inc_tests)
        if not gen_toks:
            if strict_dynamic and not re.search(r"python3?.*-.*<<", inner):
                return None, None, f"{parent_norm} eval command substitution names no concrete generator script: {inner!r}"
            continue
        for gt in gen_toks:
            targets.add(gt)
            eval_generators.add(gt)

    for m_tpl in re.finditer(r"""(?:^|[\s;&|("'])(?:(?:bash|sh|/bin/bash|/bin/sh|python3?|/usr/bin/python3)\s+)?("?)(\.?/?[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*)/\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?([A-Za-z0-9_.-]*)\1""", shell_only):
        _, raw_dir, var_name, suffix = m_tpl.group(1), m_tpl.group(2), m_tpl.group(3), m_tpl.group(4)
        if var_name in ("ROOT", "FM_ROOT", "SCRIPT_DIR", "BIN", "FM_HOME", "GITHUB_WORKSPACE", "TMPDIR", "PWD"):
            continue
        norm_dir = _join_repo_rel(parent_norm, raw_dir) if raw_dir.startswith("./") else normalize_repo_path(raw_dir)
        if var_name not in guarded_vars:
            if strict_dynamic and (var_name in env_data_vars or any(tp.startswith(norm_dir + "/") for tp in tree)):
                return None, None, f"{parent_norm} expands unvalidated variable ${var_name} into path template {raw_dir}/${var_name}{suffix}"
        else:
            prefix = norm_dir.rstrip("/") + "/"
            suf_low = suffix.lower()
            for tp in tree:
                if tp.startswith(prefix) and "/" not in tp[len(prefix):]:
                    if not suf_low or tp.endswith(suf_low):
                        targets.add(tp)

    if strict_dynamic:
        for raw_ln in shell_only.splitlines():
            ln = raw_ln.strip()
            if not ln or ln.startswith("#"):
                continue
            m_dyn_interp = re.match(r"""^(?:bash|sh|/bin/bash|/bin/sh|python3?|/usr/bin/python3)\s+["']?\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?["']?(?:\s|$)""", ln)
            if m_dyn_interp:
                v = m_dyn_interp.group(1)
                if v in env_data_vars or not re.search(rf"""\b{re.escape(v)}=["']?[A-Za-z0-9_./-]+\.(?:sh|py)["']?""", shell_only):
                    return None, None, f"{parent_norm} executes unanchored dynamic variable ${v}"

    for kind, body in _extract_inline_bodies(text):
        sub_norm = f"{parent_norm}.inline.{'py' if kind == 'py' else 'sh'}"
        sub_t, sub_ev, sub_err = _analyze_script_body(body, sub_norm, tree, store, ref, env_data_vars=env_data_vars, strict_dynamic=strict_dynamic)
        if sub_err:
            return None, None, sub_err
        targets.update(sub_t)
        eval_generators.update(sub_ev)

    return targets, eval_generators, None


def _check_run_github_expressions(run_text, wf_path, with_bindings, input_defaults, is_external_trigger, audited_sha_outputs):
    resolved_text = run_text
    for m in re.finditer(r"\$\{\{\s*(.*?)\s*\}\}", run_text, re.S):
        expr = m.group(1).strip()
        if expr in SAFE_CI_SCALAR_EXPRS:
            continue
        if re.fullmatch(r"matrix\.[A-Za-z_][A-Za-z0-9_.-]*", expr):
            continue
        if expr in audited_sha_outputs:
            continue
        m_in = re.fullmatch(r"inputs\.([A-Za-z0-9_-]+)", expr)
        if m_in:
            iname = m_in.group(1)
            if is_external_trigger:
                return None, f"{wf_path}: untrusted external ${{{{ {expr} }}}} interpolated directly into run: block"
            vals = set()
            if iname in with_bindings:
                vals.update(with_bindings[iname])
            elif iname in input_defaults:
                vals.add(input_defaults[iname])
            if not vals:
                return None, f"{wf_path}: unresolved ${{{{ {expr} }}}} interpolated directly into run: block"
            for val in vals:
                if not isinstance(val, str) or not SAFE_RUN_LITERAL_RE.fullmatch(val):
                    return None, f"{wf_path}: unsafe caller with: value {val!r} for ${{{{ {expr} }}}} in run: block"
            if len(vals) == 1:
                resolved_text = resolved_text.replace(m.group(0), next(iter(vals)))
            else:
                resolved_text = resolved_text.replace(m.group(0), " ".join(sorted(vals)))
            continue
        return None, f"{wf_path}: untrusted GitHub expression ${{{{ {expr} }}}} interpolated directly into run: block"
    return resolved_text, None


def _check_yaml_env_hostile(env_map, source_name):
    if not isinstance(env_map, dict):
        return None
    for k, v in env_map.items():
        ks = str(k)
        if ks.startswith("BASH_FUNC_") or ks.endswith("%%") or ks.endswith("()"):
            return f"{source_name}: forbidden BASH_FUNC environment key {ks!r}"
        if isinstance(v, str) and v.lstrip().startswith("() {"):
            return f"{source_name}: forbidden shell-function value for env key {ks!r}"
    return None


def _collect_audited_sha_outputs(steps):
    out = set()
    if not isinstance(steps, list):
        return out
    for step in steps:
        if not isinstance(step, dict):
            continue
        sid = step.get("id")
        run_s = step.get("run")
        if isinstance(sid, str) and sid.strip() and isinstance(run_s, str):
            if "GITHUB_OUTPUT" in run_s and ("rev-parse" in run_s or "merge-base" in run_s):
                for m in re.finditer(r"([A-Za-z0-9_]*sha[A-Za-z0-9_]*)=", run_s, re.I):
                    out.add(f"steps.{sid.strip()}.outputs.{m.group(1)}")
    return out


def _walk_workflow_or_action(repo_dir, ref, tree, store, norm_path, with_bindings, visited_calls, row1, row2, eval_gens):
    call_key = (norm_path, tuple(sorted((k, tuple(sorted(v))) for k, v in with_bindings.items())))
    if call_key in visited_calls:
        return None
    visited_calls.add(call_key)
    entry = tree.get(norm_path)
    if entry is None:
        return f"{ref}:{norm_path} referenced by workflow/action does not exist"
    raw, berr = _read_blob_from_entry(repo_dir, ref, entry, store=store)
    if berr:
        return berr
    try:
        doc = _parse_yaml_strict(raw.decode("utf-8"), f"{ref}:{norm_path}")
    except (UnicodeError, YamlParseError) as exc:
        return f"{ref}:{norm_path} invalid YAML: {exc}"
    if not isinstance(doc, dict):
        return f"{ref}:{norm_path} YAML root must be a mapping"
    row1.add(norm_path)

    is_action = norm_path.endswith(("/action.yml", "/action.yaml")) or norm_path in ("action.yml", "action.yaml")
    env_err = _check_yaml_env_hostile(doc.get("env"), f"{ref}:{norm_path}")
    if env_err:
        return env_err

    on_block = doc.get("on")
    if on_block is None and True in doc:
        on_block = doc[True]
    input_defaults = {}
    is_external = False
    if is_action:
        in_map = doc.get("inputs")
        if isinstance(in_map, dict):
            for iname, icfg in in_map.items():
                if isinstance(icfg, dict) and isinstance(icfg.get("default"), str):
                    input_defaults[str(iname)] = icfg["default"]
    else:
        if isinstance(on_block, dict):
            if "workflow_dispatch" in on_block:
                wd = on_block.get("workflow_dispatch")
                if isinstance(wd, dict) and isinstance(wd.get("inputs"), dict):
                    is_external = True
                    for iname, icfg in wd["inputs"].items():
                        if isinstance(icfg, dict) and isinstance(icfg.get("default"), str):
                            input_defaults[str(iname)] = icfg["default"]
            if "workflow_call" in on_block:
                wc = on_block.get("workflow_call")
                if isinstance(wc, dict) and isinstance(wc.get("inputs"), dict):
                    if not with_bindings:
                        is_external = True
                    for iname, icfg in wc["inputs"].items():
                        if isinstance(icfg, dict) and isinstance(icfg.get("default"), str):
                            input_defaults[str(iname)] = icfg["default"]

    def process_steps(steps, parent_env):
        if not isinstance(steps, list):
            return None
        audited_outputs = _collect_audited_sha_outputs(steps)
        for step in steps:
            if not isinstance(step, dict):
                continue
            s_env = step.get("env")
            eerr = _check_yaml_env_hostile(s_env, f"{ref}:{norm_path}")
            if eerr:
                return eerr
            merged_env = dict(parent_env)
            if isinstance(s_env, dict):
                merged_env.update(s_env)
            env_data_vars = {
                str(ek) for ek, ev in merged_env.items()
                if isinstance(ev, str) and "${{" in ev
            }
            uses = step.get("uses")
            if isinstance(uses, str) and uses.strip().startswith("./"):
                use_target = normalize_repo_path(uses.strip())
                if use_target in tree:
                    child_path = use_target
                elif f"{use_target}/action.yml" in tree:
                    child_path = f"{use_target}/action.yml"
                elif f"{use_target}/action.yaml" in tree:
                    child_path = f"{use_target}/action.yaml"
                else:
                    return f"{ref}:{norm_path}: local uses target {uses!r} missing action.yml"
                child_with = {}
                sw = step.get("with")
                if isinstance(sw, dict):
                    for wk, wv in sw.items():
                        if isinstance(wv, str):
                            m_in = re.fullmatch(r"\$\{\{\s*inputs\.([A-Za-z0-9_-]+)\s*\}\}", wv.strip())
                            if m_in:
                                iname = m_in.group(1)
                                if iname in with_bindings:
                                    child_with[str(wk)] = set(with_bindings[iname])
                                elif not is_external and iname in input_defaults:
                                    child_with[str(wk)] = {input_defaults[iname]}
                                else:
                                    child_with[str(wk)] = {wv}
                            else:
                                child_with[str(wk)] = {wv}
                        elif wv is not None:
                            child_with[str(wk)] = {str(wv)}
                cerr = _walk_workflow_or_action(repo_dir, ref, tree, store, child_path, child_with, visited_calls, row1, row2, eval_gens)
                if cerr:
                    return cerr
            run_s = step.get("run")
            if isinstance(run_s, str):
                res_run, rerr = _check_run_github_expressions(
                    run_s, f"{ref}:{norm_path}", with_bindings, input_defaults, is_external, audited_outputs
                )
                if rerr:
                    return rerr
                targets, ev_gens, aerr = _analyze_script_body(res_run, norm_path, tree, store, ref, env_data_vars=env_data_vars)
                if aerr:
                    return aerr
                for t in targets:
                    if t in tree:
                        row1.add(t)
                        if re.search(r"(^|/)(eval|evals|benchmark|benchmarks|scorer|scorers)(/|_|-|\.)", t):
                            row2.add(t)
                eval_gens.update(ev_gens)
        return None

    root_env = doc.get("env") if isinstance(doc.get("env"), dict) else {}
    if is_action:
        runs = doc.get("runs")
        if isinstance(runs, dict) and isinstance(runs.get("steps"), list):
            return process_steps(runs["steps"], root_env)
        return None

    jobs = doc.get("jobs")
    if isinstance(jobs, dict):
        for _, job in jobs.items():
            if not isinstance(job, dict):
                continue
            j_env = job.get("env")
            eerr = _check_yaml_env_hostile(j_env, f"{ref}:{norm_path}")
            if eerr:
                return eerr
            merged_env = dict(root_env)
            if isinstance(j_env, dict):
                merged_env.update(j_env)
            j_uses = job.get("uses")
            if isinstance(j_uses, str) and j_uses.strip().startswith("./"):
                callee = normalize_repo_path(j_uses.strip())
                child_with = {}
                jw = job.get("with")
                if isinstance(jw, dict):
                    for wk, wv in jw.items():
                        if isinstance(wv, str):
                            m_in = re.fullmatch(r"\$\{\{\s*inputs\.([A-Za-z0-9_-]+)\s*\}\}", wv.strip())
                            if m_in and m_in.group(1) in with_bindings:
                                child_with[str(wk)] = set(with_bindings[m_in.group(1)])
                            else:
                                child_with[str(wk)] = {wv}
                        elif wv is not None:
                            child_with[str(wk)] = {str(wv)}
                cerr = _walk_workflow_or_action(repo_dir, ref, tree, store, callee, child_with, visited_calls, row1, row2, eval_gens)
                if cerr:
                    return cerr
            serr = process_steps(job.get("steps"), merged_env)
            if serr:
                return serr
    return None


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
                and not norm_p.startswith(("bin/fm-", "tests/fm-"))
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


def _leading_indent_cols(s):
    col = 0
    for ch in s:
        if ch == " ":
            col += 1
        elif ch == "\t":
            col += 4 - (col % 4)
        else:
            break
    return col


def _parse_single_header_block(lines, start_idx):
    header_re = re.compile(r"^\s*(Model|Verdict|Plan-SHA256|Eval-Plan-SHA256|Design-SHA256|Round):\s*(.+?)\s*$", re.IGNORECASE)
    heading_re = re.compile(r"^[ ]{0,3}#{1,6}(?:[ \t]+.*|[ \t]*)$")
    idx = start_idx
    started = False
    fields = {"model": [], "verdict": [], "plan-sha256": [], "eval-plan-sha256": [], "design-sha256": [], "round": []}
    while idx < len(lines):
        raw_line = lines[idx]
        s = raw_line.strip()
        if not s:
            idx += 1
            if started:
                break
            continue
        if not started and _leading_indent_cols(raw_line) >= 4:
            break
        if not started and heading_re.match(raw_line):
            idx += 1
            continue
        m = header_re.match(raw_line)
        if not m:
            break
        started = True
        idx += 1
        key = m.group(1).lower()
        val = m.group(2).strip()
        fields[key].append(val)
    return fields, idx, started


def parse_pre_code_headers(
    pre_check_path,
    expected_plan_sha,
    design_path,
    check_snap=None,
    design_snap=None,
    expected_eval_sha=None,
    return_meta=False,
):
    """Parse 1-round or append-only 2-round (Round 1/2 -> Round 2/2) pre-code-check.md."""
    _load_extended_stdlib()
    def _ret(reasons_list, models_list, mtime_val, extra=None):
        if return_meta:
            return reasons_list, models_list, mtime_val, extra or {}
        return reasons_list, models_list, mtime_val

    try:
        if check_snap is not None:
            exists, raw, check_mtime, exc, _ = check_snap
            if not exists:
                raise FileNotFoundError(str(pre_check_path))
            if exc is not None or raw is None:
                raise exc or OSError("unreadable")
        else:
            raw, check_mtime = read_regular_file(pre_check_path)
        text = raw.decode("utf-8")
    except (OSError, UnicodeError) as exc:
        return _ret([f"pre-code-check.md unavailable: {exc}"], [], None)

    lines = text.splitlines()
    r1_fields, r1_body_start, r1_started = _parse_single_header_block(lines, 0)
    fence_re = re.compile(r"^\s*(?:```|~~~)")
    col0_round_re = re.compile(r"^Round:\s*([0-9]+)\s*/\s*([0-9]+)\s*$", re.IGNORECASE)
    any_round_re = re.compile(r"^\s*Round:\s*([0-9]+)\s*/\s*([0-9]+)\s*$", re.IGNORECASE)
    body_verdict_re = re.compile(r"^Verdict:\s*(.+?)\s*$", re.IGNORECASE)

    # Reject fenced Round headers anywhere after r1_body_start or before.
    in_fence = False
    round_markers = []
    for i, raw_line in enumerate(lines):
        if fence_re.match(raw_line):
            in_fence = not in_fence
            continue
        if i >= r1_body_start:
            rm_any = any_round_re.match(raw_line)
            if rm_any:
                if in_fence or not col0_round_re.match(raw_line):
                    return _ret([f"pre-code-check.md has indented or fenced Round header at line {i + 1}"], [], check_mtime)
                round_markers.append((i, int(rm_any.group(1)), int(rm_any.group(2))))

    reasons = []
    rounds_to_check = []
    if r1_started and r1_fields["round"]:
        if len(r1_fields["round"]) != 1:
            return _ret(["pre-code-check.md Round 1 header has duplicate Round: lines"], [], check_mtime)
        rm1 = col0_round_re.match(f"Round: {r1_fields['round'][0]}")
        if not rm1 or int(rm1.group(1)) != 1 or int(rm1.group(2)) != 2:
            return _ret([f"pre-code-check.md initial Round header must be 'Round: 1/2', got {r1_fields['round'][0]!r}"], [], check_mtime)
        if not round_markers:
            rounds_to_check.append((1, r1_fields, lines[r1_body_start:], True))
        else:
            if len(round_markers) > 1 or round_markers[0][1] != 2 or round_markers[0][2] != 2:
                return _ret(["pre-code-check.md only permits append-only Round 1/2 followed by Round 2/2"], [], check_mtime)
            r2_marker = round_markers[0][0]
            header_re = re.compile(r"^\s*(Model|Verdict|Plan-SHA256|Eval-Plan-SHA256|Design-SHA256|Round):\s*(.+?)\s*$", re.IGNORECASE)
            r2_start = r2_marker
            while r2_start > r1_body_start and lines[r2_start - 1].strip() and header_re.match(lines[r2_start - 1]):
                r2_start -= 1
            rounds_to_check.append((1, r1_fields, lines[r1_body_start:r2_start], False))
            r2_fields, r2_body_start, r2_started = _parse_single_header_block(lines, r2_start)
            if not r2_started or len(r2_fields["round"]) != 1:
                return _ret(["pre-code-check.md Round 2/2 header block malformed"], [], check_mtime)
            rounds_to_check.append((2, r2_fields, lines[r2_body_start:], True))
    else:
        if round_markers:
            return _ret(["pre-code-check.md cannot append Round 2/2 without leading Round: 1/2 header"], [], check_mtime)
        rounds_to_check.append((1, r1_fields, lines[r1_body_start:], True))

    auth_models = []
    auth_verdict = None
    auth_round = 1
    for rnum, fields, body_lines, is_final in rounds_to_check:
        models = fields["model"]
        h_verdicts = [v.upper() for v in fields["verdict"]]
        b_verdicts = []
        for ln in body_lines:
            vm = body_verdict_re.match(ln.strip())
            if vm:
                b_verdicts.append(vm.group(1).strip().upper())
        p_shas = [v.lower() for v in fields["plan-sha256"]]
        e_shas = [v.lower() for v in fields["eval-plan-sha256"]]
        d_shas = [v.lower() for v in fields["design-sha256"]]
        if not models:
            reasons.append("pre-code-check.md missing Model: header")
        if not h_verdicts:
            reasons.append("pre-code-check.md missing Verdict: header")
        else:
            all_v = h_verdicts + b_verdicts
            allowed_v = VALID_VERDICTS if is_final else (VALID_VERDICTS | {"FAIL"})
            bad = [v for v in all_v if v not in allowed_v]
            if bad or len(set(all_v)) > 1:
                reasons.append(f"pre-code-check.md has invalid or conflicting Verdict headers: {all_v}")
        if is_final:
            if not p_shas or len(set(p_shas)) != 1 or (expected_plan_sha and p_shas[0] != expected_plan_sha):
                reasons.append("pre-code-check.md Plan-SHA256 header missing or does not match case-plan.json")
            if expected_eval_sha:
                if not e_shas or len(set(e_shas)) != 1 or e_shas[0] != expected_eval_sha:
                    reasons.append("pre-code-check.md Eval-Plan-SHA256 header missing or does not match eval-plan.json")
            design_exists = design_snap[0] if design_snap is not None else os.path.lexists(str(design_path))
            if design_exists:
                try:
                    if design_snap is not None:
                        _, dbytes, _, dexc, _ = design_snap
                        if dexc is not None or dbytes is None:
                            raise dexc or OSError("unreadable")
                    else:
                        dbytes, _ = read_regular_file(design_path)
                    exp_d = hashlib.sha256(dbytes).hexdigest()
                    if not d_shas or len(set(d_shas)) != 1 or d_shas[0] != exp_d:
                        reasons.append("pre-code-check.md Design-SHA256 header missing or does not match design.md")
                except OSError as exc:
                    reasons.append(f"design.md unreadable: {exc}")
            auth_models = models
            auth_verdict = h_verdicts[0] if h_verdicts else None
            auth_round = rnum
        else:
            if not p_shas or any(not SHA256_RE.match(s) for s in p_shas):
                reasons.append("pre-code-check.md Round 1 Plan-SHA256 header missing or invalid")
    return _ret(reasons, auth_models, check_mtime, {"round": auth_round, "verdict": auth_verdict})


def verify_plan_hash(record_dir, readiness, plan_snap=None, sha_snap=None):
    """Check case-plan.json, case-plan.sha256, and readiness.plan_sha256 match exactly."""
    _load_extended_stdlib()
    reasons = []
    plan_path = Path(record_dir) / "case-plan.json"
    sha_path = Path(record_dir) / "case-plan.sha256"
    plan_obj, actual_sha, sha_mtime = None, None, None
    try:
        if plan_snap is not None:
            exists, plan_bytes, _, exc, _ = plan_snap
            if not exists:
                raise FileNotFoundError(str(plan_path))
            if exc is not None or plan_bytes is None:
                raise exc or OSError("unreadable")
        else:
            plan_bytes, _ = read_regular_file(plan_path)
        actual_sha = hashlib.sha256(plan_bytes).hexdigest()
        parsed = strict_json_loads(plan_bytes.decode("utf-8"))
        if not isinstance(parsed, dict):
            reasons.append("case-plan.json top-level value must be a JSON object")
        elif parsed.get("schema") != "fm-case-plan.v1":
            reasons.append(f"case-plan.json schema must be 'fm-case-plan.v1', got {parsed.get('schema')!r}")
        else:
            plan_obj = parsed
    except (OSError, UnicodeError, ValueError) as exc:
        reasons.append(f"case-plan.json unavailable or invalid: {exc}")
    try:
        if sha_snap is not None:
            exists, sha_bytes, sha_mtime, exc, _ = sha_snap
            if not exists:
                raise FileNotFoundError(str(sha_path))
            if exc is not None or sha_bytes is None:
                raise exc or OSError("unreadable")
        else:
            sha_bytes, sha_mtime = read_regular_file(sha_path)
        tokens = sha_bytes.decode("utf-8").split()
        recorded = tokens[0].lower() if tokens else ""
        if not SHA256_RE.match(recorded):
            reasons.append("case-plan.sha256 does not contain a valid 64-hex SHA-256 digest")
        elif actual_sha and recorded != actual_sha:
            reasons.append("case-plan.sha256 does not match case-plan.json bytes")
    except (OSError, UnicodeError) as exc:
        reasons.append(f"case-plan.sha256 unavailable: {exc}")
    declared_sha = readiness.get("plan_sha256")
    if not isinstance(declared_sha, str) or not SHA256_RE.match(declared_sha):
        reasons.append("readiness.json plan_sha256 must be a 64-hex lowercase SHA-256")
    elif actual_sha and declared_sha != actual_sha:
        reasons.append("readiness.json plan_sha256 does not match case-plan.json")
    return reasons, plan_obj, actual_sha, sha_mtime


def verify_config_hash(readiness, config_path, explicit, config_snap=None):
    reasons = []
    declared = readiness.get("config_sha256")
    if not isinstance(declared, str) or not SHA256_RE.match(declared):
        reasons.append("readiness.json config_sha256 must be a 64-hex lowercase SHA-256")
        return reasons
    if config_path is None:
        return reasons
    try:
        if config_snap is not None:
            exists, raw, _, exc, _ = config_snap
            if not exists:
                if not explicit:
                    return reasons
                raise FileNotFoundError(str(config_path))
            if exc is not None or raw is None:
                raise exc or OSError("unreadable")
        else:
            if not explicit and not os.path.lexists(str(config_path)):
                return reasons
            raw, _ = read_regular_file(config_path)
    except OSError as exc:
        if explicit:
            reasons.append(f"effective config file unavailable: {exc}")
        else:
            reasons.append(f"default guard-design config unreadable: {exc}")
        return reasons
    actual = hashlib.sha256(raw).hexdigest()
    if declared != actual:
        reasons.append("readiness.json config_sha256 does not match effective guard-design skill digest")
    return reasons


def verify_head_binding(readiness, head):
    declared = readiness.get("head_sha")
    if not isinstance(declared, str) or declared != head:
        return [f"readiness.json head_sha ({declared!r}) does not match target head {head}"]
    return []


def verify_base_binding(readiness, merge_base):
    declared = readiness.get("base_sha")
    if not isinstance(declared, str) or declared != merge_base:
        return [f"readiness.json base_sha ({declared!r}) does not match merge-base {merge_base}"]
    return []


def verify_plan_timing(sha_mtime, earliest_author_epoch, readiness, plan_obj):
    late_plan = readiness.get("late_plan")
    if late_plan is not None and not isinstance(late_plan, bool):
        return ["readiness.json late_plan must be a boolean"]
    if late_plan is True or (isinstance(plan_obj, dict) and plan_obj.get("late_plan_disclosed") is True):
        return ["late_plan has been retired; complete pre-code design and seal on a clean 0-commit branch before implementing"]
    if sha_mtime is None or earliest_author_epoch is None:
        return []
    if sha_mtime <= earliest_author_epoch:
        return []
    return [f"case-plan.sha256 mtime ({int(sha_mtime)}) is after earliest commit author time ({earliest_author_epoch}); late_plan has been retired"]


def verify_pre_code_timing(check_mtime, earliest_author_epoch, readiness, plan_obj):
    if readiness.get("late_plan") is True:
        return ["late_plan has been retired; pre-code check must run on a clean 0-commit branch before first implementation commit"]
    if check_mtime is None or earliest_author_epoch is None or check_mtime <= earliest_author_epoch:
        return []
    return [f"pre-code-check.md mtime ({int(check_mtime)}) is after earliest commit author time ({earliest_author_epoch}); pre-code check must run before first implementation commit"]


def verify_reviewer_independence(reviewer_models, author_models, derived_author_families):
    reasons = []
    if not isinstance(author_models, list) or not author_models:
        return ["readiness.json author_models must be a non-empty list"]
    known_author_families = set()
    has_unknown_author = False
    for am in author_models:
        if not isinstance(am, str) or not am.strip():
            reasons.append("readiness.json author_models contains empty or non-string entry")
            continue
        fam = derive_model_family(am)
        if fam == "unknown":
            has_unknown_author = True
        else:
            known_author_families.add(fam)
    for df in derived_author_families:
        df_clean = df.strip().lower()
        if not df_clean:
            continue
        if df_clean == "unknown":
            has_unknown_author = True
        elif df_clean not in known_author_families:
            reasons.append(f"readiness.json author_models omits derived author family {df_clean!r}")
            known_author_families.add(df_clean)
    if not reviewer_models:
        return reasons
    reviewer_families = set()
    for rm in reviewer_models:
        fam = derive_model_family(rm)
        if fam == "unknown":
            reasons.append(f"pre-code-check.md Model {rm!r} has unknown model family")
        else:
            reviewer_families.add(fam)
    qualifying = reviewer_families - known_author_families
    if has_unknown_author:
        if len(qualifying) < 2:
            reasons.append("unknown author family requires at least two distinct known pre-code reviewer families outside all known author families")
    else:
        if not qualifying:
            reasons.append("pre-code-check.md requires at least one known reviewer family outside all known author families")
    return reasons


def _extract_session_served_models_and_prompts(jsonl_bytes):
    """Parse child session-record.jsonl extracting non-<synthetic> served models and user prompt strings."""
    try:
        text = jsonl_bytes.decode("utf-8")
    except UnicodeError:
        return None, None, "session-record.jsonl is not valid UTF-8"
    entries = []
    for raw_ln in text.splitlines():
        if not raw_ln.strip():
            continue
        try:
            obj = strict_json_loads(raw_ln)
        except ValueError as exc:
            return None, None, f"session-record.jsonl contains malformed line: {exc}"
        if not isinstance(obj, dict):
            return None, None, "session-record.jsonl line is not a JSON object"
        entries.append(obj)
    if not entries:
        return None, None, "session-record.jsonl is empty"

    rr = load_runner_module()
    served = set()
    prompts = []
    saw_model_field = False
    has_missing_model = False

    for entry in entries:
        etype = entry.get("type")
        msg = entry.get("message") if isinstance(entry.get("message"), dict) else {}
        if etype == "user" or msg.get("role") == "user":
            content = msg.get("content")
            if isinstance(content, str):
                prompts.append(content)
            elif isinstance(content, list):
                for blk in content:
                    if isinstance(blk, dict) and isinstance(blk.get("text"), str):
                        prompts.append(blk["text"])
        if etype == "assistant" and not entry.get("isSidechain"):
            saw_model_field = True
            nm = rr.served_name(msg.get("model"))
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
        elif etype == "message" and msg.get("role") == "assistant":
            saw_model_field = True
            nm = rr.served_name(msg.get("model"), msg.get("provider"))
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
        elif etype == "PLANNER_RESPONSE" and entry.get("source") == "MODEL":
            saw_model_field = True
            nm = rr.served_name(entry.get("model"))
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
            if isinstance(entry.get("prompt"), str):
                prompts.append(entry["prompt"])
        elif etype == "assistant/message":
            saw_model_field = True
            src = ((entry.get("data") or {}).get("message") or {}).get("source") or {}
            prov = src.get("provider")
            if prov == "deepseek-official":
                prov = "deepseek"
            nm = rr.served_name(src.get("model"), prov)
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
        if isinstance(entry.get("prompt"), str):
            prompts.append(entry["prompt"])

    if not saw_model_field or has_missing_model or not served:
        return None, None, "session-record.jsonl lacks authenticated non-<synthetic> served model entries"
    return sorted(served), prompts, None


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
    "brief.md", "case-plan.json", "case-plan.md", "case-plan.sha256",
    "eval-plan.json", "eval-plan.sha256", "design.md", "contract.md",
    "pre-code-check.md",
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


def _export_readonly_git_archive(repo_dir, head_sha, dest_dir):
    dest_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    arch = subprocess.run(
        ["git", "-C", str(repo_dir), "archive", "--format=tar", head_sha],
        capture_output=True, check=False, env=clean_git_env(),
    )
    if arch.returncode != 0:
        return f"git archive failed for {head_sha}"
    ext = subprocess.run(["tar", "-xf", "-", "-C", str(dest_dir)], input=arch.stdout, capture_output=True, check=False)
    if ext.returncode != 0:
        return "tar extract failed for git archive"
    for root_p, dirs, files in os.walk(str(dest_dir), followlinks=False):
        for fn in files:
            fp = Path(root_p) / fn
            if not fp.is_symlink():
                os.chmod(fp, 0o444)
        for dn in dirs:
            dp = Path(root_p) / dn
            if not dp.is_symlink():
                os.chmod(dp, 0o555)
    os.chmod(dest_dir, 0o555)
    return None


def _run_confined_candidate(cmd_str, sandbox_in, sandbox_out, source_dir, deny_paths, env_extra):
    sb_profile = sandbox_in.parent / "candidate.sb"
    argv = ["/bin/bash", "-c", cmd_str]
    if sys.platform == "darwin":
        if not os.path.exists("/usr/bin/sandbox-exec"):
            return None, "Darwin sandbox-exec unavailable for Row 2 candidate confinement"

        def _sb_rx(pat):
            return "(regex #" + json.dumps(pat, ensure_ascii=False).replace("\\\\", "\\") + ")"

        rules = [
            "(version 1)",
            "(allow default)",
            "(deny network-outbound)",
            "(deny file-write* (subpath \"/\"))",
            f"(allow file-write* (literal \"/dev/null\") (subpath {json.dumps(os.path.abspath(str(sandbox_out)))}) (subpath {json.dumps(os.path.realpath(str(sandbox_out)))}))",
        ]
        for dp in deny_paths:
            if not dp:
                continue
            for dp_form in dict.fromkeys([os.path.abspath(str(dp)), os.path.realpath(str(dp))]):
                rules.append(f"(deny file-read* (subpath {json.dumps(dp_form)}))")
                dp_p = Path(dp_form)
                if dp_p.name and dp_p.parent != dp_p:
                    ci_tail = "".join(f"[{c.lower()}{c.upper()}]" if c.isalpha() else re.escape(c) for c in dp_p.name)
                    rules.append("(deny file-read* " + _sb_rx("^" + re.escape(str(dp_p.parent)) + "/" + ci_tail + r"(/.*)?$") + ")")
        sb_profile.write_text("\n".join(rules) + "\n", encoding="utf-8")
        run_cmd = ["/usr/bin/sandbox-exec", "-f", str(sb_profile), *argv]
    elif sys.platform.startswith("linux"):
        if not shutil.which("bwrap"):
            return None, "bwrap unavailable on Linux for Row 2 candidate confinement"
        run_cmd = [
            "bwrap", "--unshare-net", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
            "--bind", str(sandbox_out), str(sandbox_out),
        ]
        norm_denies = []
        for dp in deny_paths:
            if not dp:
                continue
            for dp_form in dict.fromkeys([os.path.abspath(str(dp)), os.path.realpath(str(dp))]):
                if os.path.exists(dp_form) and dp_form not in norm_denies:
                    norm_denies.append(dp_form)
        norm_denies.sort(key=lambda p: (len(Path(p).parts), p))
        mounted_denies = []
        for dp_form in norm_denies:
            if any(dp_form == m or dp_form.startswith(m.rstrip("/") + "/") for m in mounted_denies):
                continue
            mounted_denies.append(dp_form)
            run_cmd.extend(["--tmpfs", dp_form])
        run_cmd.extend(argv)
    else:
        return None, f"unsupported platform {sys.platform} for Row 2 candidate confinement"

    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "PYTHONDONTWRITEBYTECODE": "1",
        "FM_EVAL_INPUT_DIR": str(sandbox_in),
        "FM_EVAL_OUTPUT_DIR": str(sandbox_out),
        "FM_EVAL_SOURCE_DIR": str(source_dir),
        **env_extra,
    }
    proc = subprocess.run(run_cmd, cwd=str(source_dir), env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    return proc, None


def run_eval_suite(args):
    """Privilege-separated Row 2 eval runner: confined candidate execution + supervisor custody scoring and receipt minting."""
    _load_extended_stdlib()
    task_id = args.task_id
    record_dir = Path(args.record_dir)
    repo_dir = Path(args.repo_dir)
    state_dir = Path(args.state_dir) if args.state_dir else (record_dir.parent.parent / "state")
    config_dir = Path(args.config_dir) if args.config_dir else (state_dir.parent / "config")

    sup_err = _ensure_unconfined_supervisor(state_dir, task_id)
    if sup_err:
        return {"ok": False, "reason": sup_err}
    hd = git_run(repo_dir, "rev-parse", "--verify", f"{args.head}^{{commit}}")
    if hd.returncode != 0:
        return {"ok": False, "reason": f"head {args.head} unreachable"}
    head_sha = hd.stdout.strip()
    head_tree = git_run(repo_dir, "rev-parse", "--verify", f"{head_sha}^{{tree}}").stdout.strip()

    ep_bytes, _ = read_regular_file(record_dir / "eval-plan.json")
    ep_sha = hashlib.sha256(ep_bytes).hexdigest()
    eval_plan = strict_json_loads(ep_bytes.decode("utf-8"))
    ep_sh, _ = read_regular_file(record_dir / "eval-plan.sha256")
    if ep_sh.decode("utf-8").split()[0].lower() != ep_sha:
        return {"ok": False, "reason": "eval-plan.sha256 mismatch"}

    seal_path = state_dir / f"{task_id}.pre-code-seal.json"
    if not os.path.lexists(str(seal_path)):
        return {"ok": False, "reason": "pre-code seal required before run-eval"}
    seal_obj = strict_json_loads(read_regular_file(seal_path)[0].decode("utf-8"))
    if seal_obj.get("eval_plan_sha256") != ep_sha:
        return {"ok": False, "reason": "eval-plan.json diverges from supervisor pre-code seal"}

    custody_root = Path(args.eval_custody_dir) if args.eval_custody_dir else (config_dir / "eval-custody")
    cinfo, cerr = _load_eval_custody(custody_root, eval_plan["eval_id"], repo_dir, record_dir, head_sha)
    if cerr:
        return {"ok": False, "reason": cerr}
    dig = cinfo["digests"]
    for k in ("held_out_digest", "answer_key_sha256", "rubric_sha256", "calibration_digest"):
        if eval_plan.get(k) != dig[k] or seal_obj.get(k) != dig[k]:
            return {"ok": False, "reason": f"eval custody {k} mismatch against plan or seal"}

    pinned_sha, perr = _load_pinned_checker_sha(config_dir, args.eval_checker_sha256, seal_obj)
    if perr:
        return {"ok": False, "reason": perr}
    checker_path, _, chk_err = _resolve_protected_eval_checker(repo_dir, record_dir, expected_sha=pinned_sha)
    if chk_err:
        return {"ok": False, "reason": chk_err}

    run_id = args.run_id or f"eval-run-{secrets.token_hex(6)}"
    cfg_id = args.config_id or eval_plan.get("expected_config") or "default"
    work_root = Path(tempfile.mkdtemp(prefix=f"fm-eval-run-{task_id}-"))
    source_dir = work_root / "source"
    sandbox_in = work_root / "sandbox-in"
    sandbox_out = work_root / "sandbox-out"
    sandbox_in.mkdir(parents=True, mode=0o755)
    sandbox_out.mkdir(parents=True, mode=0o700)

    try:
        arch_err = _export_readonly_git_archive(repo_dir, head_sha, source_dir)
        if arch_err:
            return {"ok": False, "reason": arch_err}
        strip_keys = {"expected", "answer", "ground_truth", "label", "rubric"}
        unlabeled_cases = []
        for raw_ln in cinfo["raws"]["held_out_digest"].decode("utf-8").splitlines():
            if not raw_ln.strip():
                continue
            obj = strict_json_loads(raw_ln)
            unlabeled_cases.append({k: v for k, v in obj.items() if k not in strip_keys})
        (sandbox_in / "held-out-prompts.jsonl").write_text(
            "".join(json.dumps(c) + "\n" for c in unlabeled_cases), encoding="utf-8"
        )
        os.chmod(sandbox_in / "held-out-prompts.jsonl", 0o444)

        answer_key = strict_json_loads(cinfo["raws"]["answer_key_sha256"].decode("utf-8"))
        cal_cfg = answer_key.get("calibration") or {}
        cal_inputs = []
        cdir = cinfo["dir"] / "calibration"
        for cname in sorted(os.listdir(str(cdir))):
            cp = cdir / cname
            if cp.is_file() and cname.endswith((".json", ".jsonl")):
                txt = read_regular_file(cp)[0].decode("utf-8")
                if cname.endswith(".jsonl"):
                    for ln in txt.splitlines():
                        if ln.strip():
                            row = strict_json_loads(ln)
                            cal_inputs.append({k: v for k, v in row.items() if k not in strip_keys})
        (sandbox_in / "calibration-inputs.jsonl").write_text(
            "".join(json.dumps(c) + "\n" for c in cal_inputs), encoding="utf-8"
        )
        os.chmod(sandbox_in / "calibration-inputs.jsonl", 0o444)

        deny_paths = [custody_root, state_dir, record_dir, record_dir.parent if record_dir.parent.name == "data" else None]
        proc, sb_err = _run_confined_candidate(
            args.candidate_cmd, sandbox_in, sandbox_out, source_dir, deny_paths,
            {"FM_EVAL_REVISION": head_sha, "FM_EVAL_CONFIG": cfg_id, "FM_EVAL_EVAL_ID": eval_plan["eval_id"]},
        )
        if sb_err:
            return {"ok": False, "reason": sb_err}

        cal_out_path = sandbox_out / "calibration-outputs.json"
        ho_out_path = sandbox_out / "held-out-outputs.json"
        cal_outputs = strict_json_loads(read_regular_file(cal_out_path)[0].decode("utf-8")) if os.path.lexists(str(cal_out_path)) else {}
        ho_outputs = strict_json_loads(read_regular_file(ho_out_path)[0].decode("utf-8")) if os.path.lexists(str(ho_out_path)) else {}

        calibration_result = {}
        cal_ok = proc.returncode == 0
        for scorer in eval_plan["scorers"]:
            sc_cal = cal_cfg.get(scorer) or {}
            sc_got = (cal_outputs.get(scorer) if isinstance(cal_outputs, dict) else {}) or {}
            g_ok = sc_got.get("green_ref") == sc_cal.get("green_ref", "pass") and sc_got.get("green_alt_ref") == sc_cal.get("green_alt_ref", "pass")
            r_ok = sc_got.get("red_ref") == sc_cal.get("red_ref", "reject") and sc_got.get("red_superficial_ref") == sc_cal.get("red_superficial_ref", "reject")
            if not (g_ok and r_ok):
                cal_ok = False
            calibration_result[scorer] = {
                "green_status": "pass" if g_ok else "fail",
                "green_ref": f"{run_id}#{scorer}-green-ref",
                "green_alt_ref": f"{run_id}#{scorer}-green-alt-ref",
                "red_status": "reject" if r_ok else "accept",
                "red_ref": f"{run_id}#{scorer}-red-ref",
                "red_superficial_ref": f"{run_id}#{scorer}-red-superficial-ref",
            }
        neg_expected = answer_key.get("calibration_negative_controls") or []
        neg_got = (cal_outputs.get("negative_controls") if isinstance(cal_outputs, dict) else {}) or {}
        neg_failures = [nc for nc in neg_expected if neg_got.get(nc) != "reject"]
        neg_controls_res = {"ok": not neg_failures and proc.returncode == 0, "checked": len(neg_expected), "failures": neg_failures}

        cases_expected = answer_key.get("cases") or {}
        assigned = len(cases_expected)
        completed, passing, errors = 0, 0, 0
        results = {}
        for cid, exp_obj in cases_expected.items():
            got = ho_outputs.get(cid) if isinstance(ho_outputs, dict) else None
            if proc.returncode != 0 or not isinstance(got, dict) or got.get("error") or got.get("status") == "error":
                errors += 1
                results[cid] = {"status": "fail", "observation": f"candidate error or crash (rc={proc.returncode})", "run_ref": f"{run_id}#{cid}"}
                continue
            completed += 1
            want_verdict = exp_obj.get("expected")
            passed_case = got.get("prediction") == want_verdict
            if passed_case:
                passing += 1
            results[cid] = {
                "status": "pass" if passed_case else "fail",
                "observation": str(got.get("observation") or f"prediction={got.get('prediction')!r}, expected={want_verdict!r}"),
                "run_ref": f"{run_id}#{cid}",
            }

        req_ok = all(results.get(rc_id, {}).get("status") == "pass" for rc_id in eval_plan["required_cases"])
        itt_rate = (passing / assigned) if assigned > 0 else 0.0
        promote_ok = bool(cal_ok and neg_controls_res["ok"] and req_ok and assigned > 0 and itt_rate >= float(eval_plan["min_itt_pass_rate"]))
        receipt_doc = {
            "schema": "fm-eval-runner-receipt.v1",
            "eval_id": eval_plan["eval_id"],
            "plan_sha256": ep_sha,
            "revision": head_sha,
            "surface_tree_sha": head_tree,
            "config": cfg_id,
            "held_out_digest": dig["held_out_digest"],
            "answer_key_sha256": dig["answer_key_sha256"],
            "rubric_sha256": dig["rubric_sha256"],
            "calibration_digest": dig["calibration_digest"],
            "run_id": run_id,
            "exit_status": proc.returncode,
            "stderr_tail": (proc.stderr or "")[-500:],
            "contaminated": False,
            "assigned_runs": assigned,
            "completed_runs": completed,
            "passing_runs": passing,
            "error_runs": errors,
            "decision_verdict": "promote" if promote_ok else "reject",
            "calibration": calibration_result,
            "calibration_negative_controls": neg_controls_res,
            "results": results,
        }
        receipt_dest = state_dir / f"{task_id}.eval-runner-receipt.json"
        _atomic_write_readonly(receipt_dest, (json.dumps(receipt_doc, indent=2, sort_keys=True) + "\n").encode("utf-8"), mode=0o444)
        chk = _run_eval_checker_script(
            checker_path, str(record_dir / "eval-plan.json"), str(receipt_dest),
            "--expect-plan", ep_sha, "--expect-revision", head_sha, "--expect-config", cfg_id,
            "--expect-held-out", dig["held_out_digest"], "--expect-run", run_id,
        )
        return {
            "ok": promote_ok and chk.returncode == 0,
            "receipt_path": str(receipt_dest),
            "run_id": run_id,
            "decision_verdict": receipt_doc["decision_verdict"],
            "checker_exit": chk.returncode,
            "checker_output": (chk.stderr or chk.stdout).strip(),
        }
    finally:
        for root_p, dirs, files in os.walk(str(work_root), followlinks=False):
            for dp in dirs:
                try:
                    os.chmod(Path(root_p) / dp, 0o700)
                except OSError:
                    pass
        shutil.rmtree(work_root, ignore_errors=True)


WORKFLOW_ALLOWED_TOP_KEYS = frozenset({"name", "run-name", "on", "permissions", "env", "defaults", "concurrency", "jobs"})
WORKFLOW_ALLOWED_TRIGGERS = frozenset({"push", "pull_request", "workflow_dispatch", "schedule"})
WORKFLOW_ALLOWED_JOB_KEYS = frozenset({"name", "runs-on", "needs", "if", "permissions", "timeout-minutes", "env", "defaults", "concurrency", "continue-on-error", "steps"})
WORKFLOW_ALLOWED_RUNNERS = frozenset({"ubuntu-latest", "ubuntu-24.04", "ubuntu-22.04", "macos-latest", "macos-15", "macos-14"})
WORKFLOW_ALLOWED_STEP_KEYS = frozenset({"name", "id", "if", "run", "uses", "with", "env", "shell", "working-directory", "timeout-minutes", "continue-on-error"})
WORKFLOW_ALLOWED_SHELLS = frozenset({"<default>", "bash", "sh", "python"})
WORKFLOW_ENV_KEY_RE = re.compile(r"^(?:PYTHONDONTWRITEBYTECODE|CI|(?:APP|GATE|CHECK)_[A-Z0-9_]+)$")
SAFE_PRINTF_FMT_RE = re.compile(r"^(?:[^%]|%%|%[-+ #0]*(?:[1-9][0-9]*)?(?:\.[0-9]+)?[sdioxXfeEgGcbq])*$")
SAFE_SHELL_READONLY_CMDS = frozenset({
    "echo", "printf", "true", "false", "exit", "return", "test", "[", "grep", "egrep", "fgrep",
    "awk", "sed", "head", "tail", "wc", "cut", "sort", "uniq", "tr", "cat", "diff", "cmp", "stat",
    "ls", "basename", "dirname", "pwd", "id", "uname", "date", "env", "bash", "/bin/bash", "sh", "/bin/sh",
    "python3", "/usr/bin/python3", "git", "/usr/bin/git", "shellcheck", "jq",
})
SAFE_GIT_READONLY_SUBCMDS = frozenset({"diff", "status", "rev-parse", "merge-base", "ls-files", "ls-tree", "cat-file", "log", "show", "rev-list", "for-each-ref", "show-ref", "check-ref-format"})
FORBIDDEN_BINARY_EXTS = (".so", ".pyd", ".dylib", ".dll", ".pyc", ".pyo", ".pth")
FORBIDDEN_PY_FILES = frozenset({"sitecustomize.py", "usercustomize.py"})


def _load_trusted_checkout_shas(home_dir=None):
    shas = set(TRUSTED_OFFICIAL_CHECKOUT_SHAS)
    if home_dir:
        cfg_file = Path(home_dir) / "config" / "trusted-checkout-shas.json"
        if os.path.lexists(str(cfg_file)):
            raw, st = _read_no_follow_bytes(cfg_file)
            if st.st_uid not in (0, os.geteuid()) or (st.st_mode & 0o002) != 0:
                raise ObjectIntegrityError(f"unsafe trusted-checkout-shas.json permissions at {cfg_file}")
            parsed = strict_json_loads(raw.decode("utf-8"))
            if isinstance(parsed, list):
                for s in parsed:
                    if isinstance(s, str) and re.fullmatch(r"[0-9a-f]{40}", s.lower()):
                        shas.add(s.lower())
    return frozenset(shas)


def _is_repo_governed_at_refs(repo_dir, refs):
    _load_extended_stdlib()
    info = _resolve_git_dirs_pure(repo_dir)
    err = _verify_repo_object_integrity(repo_dir, repo_info=info)
    if err:
        raise ObjectIntegrityError(err)
    markers = []
    with _VerifiedObjectStore(info) as vstore:
        for ref in refs:
            if not ref:
                continue
            r_res = _isolated_git_run(repo_dir, "rev-parse", "--verify", f"{ref}^{{commit}}", repo_info=info)
            if r_res.returncode != 0 or not COMMIT_SHA_RE.match(r_res.stdout.strip()):
                raise ObjectIntegrityError(f"cannot resolve governance ref {ref!r}")
            oid = r_res.stdout.strip().lower()
            t_oid, _, _ = vstore.read_commit(oid)
            files, _ = vstore.walk_tree_closure(t_oid, max_entries=MAX_REPO_TREE_ENTRIES, materialize_blobs=False)
            for k in files:
                if (
                    k in ("docs/guards/registry.json", "docs/defaults/registry.json", "bin/fm-guard-readiness.py")
                    or k.startswith(".github/workflows/")
                ):
                    markers.append(f"{ref}:{k}")
                    break
    return bool(markers), markers


def _parse_projects_md_local_only(projects_md_path, canonical_primary):
    if not os.path.lexists(str(projects_md_path)):
        return False, f"projects registry missing: {projects_md_path}"
    try:
        raw, st = _read_no_follow_bytes(projects_md_path)
    except OSError as exc:
        return False, f"projects registry unreadable: {exc}"
    if (st.st_mode & 0o002) != 0:
        return False, f"projects registry {projects_md_path} is world-writable"
    text = raw.decode("utf-8", errors="replace")
    target_real = os.path.realpath(str(canonical_primary))
    for ln in text.splitlines():
        s = ln.strip()
        if not s.startswith("|") or s.startswith("|---") or "|---" in s:
            continue
        cells = [c.strip().strip("`") for c in s.strip("|").split("|")]
        if len(cells) < 2:
            continue
        matched_path = False
        for c in cells:
            if c.startswith("/") and os.path.exists(c) and os.path.realpath(c) == target_real:
                matched_path = True
                break
        if not matched_path:
            continue
        row_joined = " ".join(cells).lower()
        has_remote_url = bool(re.search(r"https?://|git@|ssh://|file://", row_joined))
        if has_remote_url:
            return False, f"project {target_real} has a remote URL in {projects_md_path}"
        if any(c.lower() == "local-only" or "local-only" in c.lower().split() for c in cells):
            return True, None
        return False, f"project {target_real} is not registered as local-only in {projects_md_path}"
    return False, f"project {target_real} is not registered in {projects_md_path}"


def _is_authoritative_local_only(repo_dir, meta_vals, home_dir, remote_ref="", remote_url=""):
    if remote_ref or remote_url:
        return False, "remote push destination (--remote-ref/--remote-url) disqualifies offline local-only repair-lane"
    if not isinstance(meta_vals, dict) or meta_vals.get("mode") != "local-only":
        return False, "authoritative state/<task_id>.meta does not record mode=local-only"
    if not home_dir:
        return False, "supervisor home directory missing for data/projects.md check"
    try:
        info = _resolve_git_dirs_pure(repo_dir)
    except (OSError, ObjectIntegrityError) as exc:
        return False, str(exc)
    if info["remotes"]:
        return False, f"git config defines remote(s): {', '.join(sorted(info['remotes']))}"
    common = info["common_dir"]
    rem_refs_dir = common / "refs" / "remotes"
    if rem_refs_dir.is_dir():
        for _, _, rfiles in os.walk(str(rem_refs_dir), followlinks=False):
            if rfiles:
                return False, "repository has loose refs/remotes/* entries"
    packed = common / "packed-refs"
    if os.path.lexists(str(packed)):
        pb, _ = _read_no_follow_bytes(packed)
        for ln in pb.decode("utf-8", errors="replace").splitlines():
            if " refs/remotes/" in ln:
                return False, "repository has packed refs/remotes/* entries"
    proj_md = Path(home_dir) / "data" / "projects.md"
    ok_reg, reg_err = _parse_projects_md_local_only(proj_md, info["primary_top"])
    if not ok_reg:
        return False, reg_err
    return True, None


def _verify_pure_readonly_python(text, rel_path, tree, vstore, bytecode_suppressed, visited_py=None):
    _load_extended_stdlib()
    if visited_py is None:
        visited_py = set()
    if rel_path in visited_py:
        return None
    visited_py.add(rel_path)
    stdlib_lower = _build_all_stdlib_lower()
    for tp in tree:
        base = PurePosixPath(tp).name.lower()
        if base in FORBIDDEN_PY_FILES or any(base.endswith(ext) for ext in FORBIDDEN_BINARY_EXTS):
            return f"forbidden Python artifact in tree: {tp}"
    parent_dirs = {""}
    cur = PurePosixPath(rel_path).parent
    while str(cur) not in ("", "."):
        parent_dirs.add(str(cur))
        cur = cur.parent
    for tp in tree:
        tp_p = PurePosixPath(tp)
        tp_dir = "" if str(tp_p.parent) == "." else str(tp_p.parent)
        if tp_dir in parent_dirs and tp.endswith(".py"):
            stem = tp_p.stem.lower()
            if stem in stdlib_lower:
                return f"repo file {tp} shadows Python stdlib module {stem!r}"
        elif tp_dir in parent_dirs and tp_p.name.lower() in stdlib_lower:
            return f"repo entry {tp} shadows Python stdlib module {tp_p.name!r}"

    try:
        ptree = ast.parse(text, filename=rel_path)
    except SyntaxError as exc:
        return f"invalid Python syntax in {rel_path}: {exc}"

    forbidden_calls = {"eval", "exec", "compile", "__import__", "setattr", "delattr", "globals", "locals", "vars", "open"}
    allowed_imports = {"sys", "os", "json", "re", "pathlib", "subprocess", "hashlib", "argparse", "collections", "itertools", "functools", "typing", "shlex", "stat"}

    for node in ast.walk(ptree):
        if isinstance(node, (ast.Assign, ast.AugAssign, ast.AnnAssign)):
            targets = node.targets if isinstance(node, ast.Assign) else [node.target]
            for t in targets:
                if isinstance(t, (ast.Attribute, ast.Subscript)):
                    return f"{rel_path}: attribute/subscript write forbidden in pure readonly Python"
        elif isinstance(node, ast.Delete):
            for t in node.targets:
                if isinstance(t, (ast.Attribute, ast.Subscript)):
                    return f"{rel_path}: attribute/subscript delete forbidden in pure readonly Python"
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            mods = [a.name for a in node.names] if isinstance(node, ast.Import) else ([node.module] if node.module else [])
            for mod in mods:
                top = mod.split(".", 1)[0]
                if top == "importlib":
                    return f"{rel_path}: importlib forbidden in pure readonly Python"
                local_cands = [
                    normalize_repo_path(mod.replace(".", "/") + ".py"),
                    normalize_repo_path(mod.replace(".", "/") + "/__init__.py"),
                ]
                local_hit = next((c for c in local_cands if c in tree), None)
                if local_hit:
                    if not bytecode_suppressed:
                        return f"{rel_path}: repo-local import {mod!r} requires bytecode suppression (-B or PYTHONDONTWRITEBYTECODE=1 without -E/-I)"
                    if top.lower() in stdlib_lower:
                        return f"{rel_path}: local import {mod!r} shadows stdlib"
                    lentry = tree[local_hit]
                    if lentry[0] == "120000" or lentry[1] != "blob":
                        return f"{rel_path}: unsafe local import target {local_hit}"
                    _, lbytes = vstore.get(lentry[2])
                    sub_err = _verify_pure_readonly_python(lbytes.decode("utf-8"), local_hit, tree, vstore, bytecode_suppressed, visited_py=visited_py)
                    if sub_err:
                        return sub_err
                elif top not in allowed_imports:
                    return f"{rel_path}: disallowed import {mod!r} in pure readonly Python"
        elif isinstance(node, ast.Call):
            if isinstance(node.func, ast.Name):
                if node.func.id in forbidden_calls:
                    return f"{rel_path}: forbidden call {node.func.id}()"
            elif isinstance(node.func, ast.Attribute):
                attr = node.func.attr
                if attr in ("system", "popen", "remove", "unlink", "rmdir", "mkdir", "makedirs", "rename", "replace", "chmod", "chown", "write_text", "write_bytes", "open", "putenv", "unsetenv", "execv", "execve", "spawnv"):
                    return f"{rel_path}: forbidden mutating call .{attr}()"
                if attr in ("run", "check_output"):
                    if not node.args or not isinstance(node.args[0], (ast.List, ast.Tuple)):
                        return f"{rel_path}: subprocess.{attr} requires literal argv list"
                    argv_lits = []
                    for elt in node.args[0].elts:
                        if not isinstance(elt, ast.Constant) or not isinstance(elt.value, str):
                            return f"{rel_path}: subprocess.{attr} argv must be constant string literals"
                        argv_lits.append(elt.value)
                    for kw in node.keywords:
                        if kw.arg == "shell" and isinstance(kw.value, ast.Constant) and kw.value.value:
                            return f"{rel_path}: subprocess.{attr}(shell=True) forbidden"
                    serr = _verify_pure_readonly_argv(argv_lits, rel_path, tree, vstore, {})
                    if serr:
                        return serr
    return None


def _verify_pure_readonly_argv(argv, source_name, tree, vstore, yaml_env):
    if not argv:
        return None
    cmd = argv[0]
    if cmd == "/usr/bin/env":
        if len(argv) < 2 or argv[1] not in ("bash", "sh", "python3"):
            return f"{source_name}: /usr/bin/env target {argv[1:2]!r} disallowed"
        return _verify_pure_readonly_argv(argv[1:], source_name, tree, vstore, yaml_env)
    if cmd in ("bash", "/bin/bash", "sh", "/bin/sh"):
        idx = 1
        while idx < len(argv) and argv[idx].startswith("-"):
            if argv[idx] == "-c":
                if idx + 1 >= len(argv):
                    return f"{source_name}: {cmd} -c missing body"
                return _verify_pure_readonly_shell(argv[idx + 1], f"{source_name}:-c", tree, vstore, yaml_env)
            if argv[idx] not in ("-e", "-u", "-p", "-eu", "-euo", "pipefail"):
                return f"{source_name}: disallowed shell flag {argv[idx]!r}"
            idx += 1
        if idx < len(argv):
            target = normalize_repo_path(argv[idx])
            if target not in tree or tree[target][0] == "120000":
                return f"{source_name}: shell target {argv[idx]!r} missing or symlink"
            _, b = vstore.get(tree[target][2])
            return _verify_pure_readonly_shell(b.decode("utf-8"), target, tree, vstore, yaml_env)
        return None
    if cmd in ("python3", "/usr/bin/python3"):
        flags = set()
        idx = 1
        while idx < len(argv) and argv[idx].startswith("-"):
            tok = argv[idx]
            if tok == "-c":
                if idx + 1 >= len(argv):
                    return f"{source_name}: python3 -c missing code"
                bc = ("B" in flags) or (("E" not in flags) and ("I" not in flags) and yaml_env.get("PYTHONDONTWRITEBYTECODE") == "1")
                return _verify_pure_readonly_python(argv[idx + 1], f"{source_name}:-c.py", tree, vstore, bc)
            if not re.fullmatch(r"-[IBEs]+", tok):
                return f"{source_name}: disallowed python3 flag {tok!r}"
            flags.update(tok[1:])
            idx += 1
        if idx < len(argv):
            target = normalize_repo_path(argv[idx])
            if target not in tree or tree[target][0] == "120000":
                return f"{source_name}: python3 target {argv[idx]!r} missing or symlink"
            bc = ("B" in flags) or (("E" not in flags) and ("I" not in flags) and yaml_env.get("PYTHONDONTWRITEBYTECODE") == "1")
            _, b = vstore.get(tree[target][2])
            return _verify_pure_readonly_python(b.decode("utf-8"), target, tree, vstore, bc)
        return None
    if cmd in ("git", "/usr/bin/git"):
        idx = 1
        while idx < len(argv) and argv[idx].startswith("-"):
            if argv[idx] in ("--no-replace-objects", "--no-pager"):
                idx += 1
            elif argv[idx] == "-C" and idx + 1 < len(argv):
                idx += 2
            else:
                return f"{source_name}: disallowed git pre-option {argv[idx]!r}"
        if idx >= len(argv) or argv[idx] not in SAFE_GIT_READONLY_SUBCMDS:
            return f"{source_name}: disallowed git subcommand {argv[idx:idx+1]!r}"
        for arg in argv[idx + 1:]:
            if arg.startswith("--output"):
                return f"{source_name}: mutating git option {arg!r} forbidden"
        return None
    if cmd == "printf":
        if len(argv) < 2:
            return f"{source_name}: printf missing format"
        if argv[1].startswith("-"):
            return f"{source_name}: printf options ({argv[1]!r}) forbidden"
        if not SAFE_PRINTF_FMT_RE.fullmatch(argv[1]):
            return f"{source_name}: unsafe printf format {argv[1]!r}"
        return None
    if cmd.startswith("./") or "/" in cmd:
        target = normalize_repo_path(cmd)
        if target in tree and tree[target][0] != "120000":
            _, b = vstore.get(tree[target][2])
            if target.endswith(".py"):
                bc = yaml_env.get("PYTHONDONTWRITEBYTECODE") == "1"
                return _verify_pure_readonly_python(b.decode("utf-8"), target, tree, vstore, bc)
            return _verify_pure_readonly_shell(b.decode("utf-8"), target, tree, vstore, yaml_env)
    if cmd not in SAFE_SHELL_READONLY_CMDS:
        return f"{source_name}: disallowed command {cmd!r} in pure readonly shell"
    return None


def _verify_pure_readonly_shell(text, source_name, tree, vstore, yaml_env):
    for pat, label in (
        (r"\$\(\(", "arithmetic expansion $((...))"),
        (r"\$\[", "arithmetic expansion $[...]"),
        (r"(?:^|[\s;&|])\(\(", "arithmetic compound ((...))"),
        (r"(?:^|[\s;&|])\[\[", "bash [[ ... ]] conditional"),
        (r"\$\{!", "indirect variable expansion ${!...}"),
        (r"\$\{[A-Za-z_][A-Za-z0-9_]*\[", "array subscript expansion ${x[...]}"),
        (r"\$\{[A-Za-z_][A-Za-z0-9_]*[:?+-]", "parameter expansion modifier"),
        (r"`", "backtick command substitution"),
        (r"\$'", "ANSI-C quoting"),
        (r'\$"', "localized string quoting"),
        (r"(?:^|[\s;&|])(?:eval|source|\.|exec|trap|declare|export|local|unset|read|let|command|builtin|alias|cd|pushd|popd)\b", "disallowed shell builtin"),
        (r"(?:^|[\s;&|])printf\s+-v\b", "printf -v assignment"),
        (r"(?<!2)>(?!&2)", "file output redirection"),
    ):
        if re.search(pat, text, re.M):
            return f"{source_name}: forbidden shell construct ({label})"
    for m_sub in re.finditer(r"\$\(([^()]+)\)", text):
        serr = _verify_pure_readonly_shell(m_sub.group(1), f"{source_name}:$(...)", tree, vstore, yaml_env)
        if serr:
            return serr
    const_scalars = {}
    for raw_ln in text.splitlines():
        ln = raw_ln.strip()
        if not ln or ln.startswith("#"):
            continue
        if ln in ("set -e", "set -u", "set -eu", "set -euo pipefail", "set -o pipefail"):
            continue
        m_asgn = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", ln)
        if m_asgn and not m_asgn.group(2).startswith("("):
            vname, vraw = m_asgn.group(1), m_asgn.group(2).strip()
            if (vraw.startswith("'") and vraw.endswith("'")) or (vraw.startswith('"') and vraw.endswith('"')):
                vval = vraw[1:-1]
            else:
                vval = vraw
            if vval.startswith("-"):
                const_scalars[vname] = (vval, False)
            else:
                const_scalars[vname] = (vval, True)
            continue
        in_sq = in_dq = False
        i = 0
        while i < len(ln):
            c = ln[i]
            if in_sq:
                if c == "'":
                    in_sq = False
            elif in_dq:
                if c == "\\" and i + 1 < len(ln):
                    i += 2
                    continue
                if c == '"':
                    in_dq = False
            else:
                if c == "'":
                    in_sq = True
                elif c == '"':
                    in_dq = True
                elif c == "$":
                    return f"{source_name}: unquoted $ expansion forbidden: {ln!r}"
                elif c in "*?[":
                    if not (c == "[" and (i == 0 or ln[i - 1] in " \t;&|") and i + 1 < len(ln) and ln[i + 1] == " "):
                        return f"{source_name}: unquoted glob forbidden: {ln!r}"
            i += 1
        stmts = re.split(r"\s*(?:&&|\|\||;)\s*", ln)
        for st in stmts:
            st = st.strip()
            if not st:
                continue
            try:
                toks = shlex.split(st, posix=True)
            except ValueError as exc:
                return f"{source_name}: shell parse error: {exc}"
            if not toks:
                continue
            if "$" in toks[0]:
                return f"{source_name}: dynamic command name {toks[0]!r} forbidden"
            after_dd = False
            resolved_argv = []
            for tidx, tok in enumerate(toks):
                if tok == "--":
                    after_dd = True
                    resolved_argv.append(tok)
                    continue
                if "$" in tok:
                    m_v = re.fullmatch(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", tok)
                    if m_v:
                        vname = m_v.group(1)
                        if vname in const_scalars:
                            val, non_dash = const_scalars[vname]
                            if not after_dd and not non_dash and toks[0] not in ("echo", "printf", "["):
                                return f"{source_name}: option-injecting variable ${vname}={val!r} before --"
                            resolved_argv.append(val)
                            continue
                    if not after_dd and toks[0] not in ("echo", "printf", "["):
                        return f"{source_name}: unvalidated variable {tok!r} in option-bearing position"
                resolved_argv.append(tok)
            aerr = _verify_pure_readonly_argv(resolved_argv, source_name, tree, vstore, yaml_env)
            if aerr:
                return aerr
    return None


def _verify_closed_workflow_env(env_map, source_name):
    if env_map is None:
        return {}, None
    if not isinstance(env_map, dict):
        return None, f"{source_name}: env must be a mapping"
    out = {}
    for k, v in env_map.items():
        ks = str(k)
        if not WORKFLOW_ENV_KEY_RE.fullmatch(ks):
            return None, f"{source_name}: disallowed YAML env key {ks!r}"
        if v is None or isinstance(v, (dict, list)):
            return None, f"{source_name}: YAML env {ks!r} must be scalar"
        vs = "true" if v is True else ("false" if v is False else str(v))
        if any(ord(ch) < 32 for ch in vs) or vs.lstrip().startswith("() {"):
            return None, f"{source_name}: unsafe YAML env value for {ks!r}"
        if ks == "PYTHONDONTWRITEBYTECODE" and vs != "1":
            return None, f"{source_name}: PYTHONDONTWRITEBYTECODE must be '1'"
        if ks == "CI" and vs not in ("1", "true"):
            return None, f"{source_name}: CI must be '1' or 'true'"
        out[ks] = vs
    return out, None


def _verify_closed_workflow_tree(wf_doc, wf_path, tree, vstore, affected_jobs, committed_required, trusted_shas):
    if not isinstance(wf_doc, dict):
        return f"{wf_path}: workflow must be a mapping"
    extra_top = set(wf_doc.keys()) - WORKFLOW_ALLOWED_TOP_KEYS - {True}
    if extra_top:
        return f"{wf_path}: disallowed workflow keys {sorted(str(k) for k in extra_top)}"
    on_blk = wf_doc.get("on", wf_doc.get(True))
    if isinstance(on_blk, dict):
        extra_tr = set(on_blk.keys()) - WORKFLOW_ALLOWED_TRIGGERS
        if extra_tr:
            return f"{wf_path}: disallowed triggers {sorted(str(k) for k in extra_tr)}"
    elif isinstance(on_blk, list):
        extra_tr = set(on_blk) - WORKFLOW_ALLOWED_TRIGGERS
        if extra_tr:
            return f"{wf_path}: disallowed triggers {sorted(str(k) for k in extra_tr)}"
    elif isinstance(on_blk, str) and on_blk not in WORKFLOW_ALLOWED_TRIGGERS:
        return f"{wf_path}: disallowed trigger {on_blk!r}"
    wf_env, eerr = _verify_closed_workflow_env(wf_doc.get("env"), wf_path)
    if eerr:
        return eerr
    wf_def_run = ((wf_doc.get("defaults") or {}).get("run") or {}) if isinstance(wf_doc.get("defaults"), dict) else {}
    if wf_def_run.get("working-directory") not in (None, "."):
        return f"{wf_path}: disallowed workflow working-directory"
    wf_shell = wf_def_run.get("shell") or "<default>"
    if wf_shell not in WORKFLOW_ALLOWED_SHELLS:
        return f"{wf_path}: disallowed workflow shell {wf_shell!r}"

    jobs = wf_doc.get("jobs") or {}
    if not isinstance(jobs, dict):
        return f"{wf_path}: jobs must be a mapping"
    closure = set(affected_jobs)
    changed = True
    while changed:
        changed = False
        for jid, jcfg in jobs.items():
            if not isinstance(jcfg, dict) or jid in closure:
                continue
            needs = jcfg.get("needs")
            nlist = [needs] if isinstance(needs, str) else (needs if isinstance(needs, list) else [])
            if any(n in closure for n in nlist):
                closure.add(jid)
                changed = True
    for jid in sorted(closure):
        jcfg = jobs.get(jid)
        if jcfg is None:
            continue
        if not isinstance(jcfg, dict):
            return f"{wf_path}: job {jid} must be a mapping"
        jname = str(jcfg.get("name") or jid)
        if jid in committed_required or jname in committed_required:
            return f"{wf_path}: affected job {jid!r} ({jname!r}) is in committed required-checks"
        extra_jk = set(jcfg.keys()) - WORKFLOW_ALLOWED_JOB_KEYS
        if extra_jk:
            return f"{wf_path}: job {jid} has disallowed keys {sorted(str(k) for k in extra_jk)}"
        if jcfg.get("runs-on") not in WORKFLOW_ALLOWED_RUNNERS:
            return f"{wf_path}: job {jid} has disallowed runs-on {jcfg.get('runs-on')!r}"
        j_env, jerr = _verify_closed_workflow_env(jcfg.get("env"), f"{wf_path}:{jid}")
        if jerr:
            return jerr
        merged_j_env = {**wf_env, **j_env}
        j_def_run = ((jcfg.get("defaults") or {}).get("run") or {}) if isinstance(jcfg.get("defaults"), dict) else {}
        if j_def_run.get("working-directory") not in (None, "."):
            return f"{wf_path}:{jid}: disallowed working-directory"
        j_shell = j_def_run.get("shell") or wf_shell
        if j_shell not in WORKFLOW_ALLOWED_SHELLS:
            return f"{wf_path}:{jid}: disallowed shell {j_shell!r}"
        for idx, step in enumerate(jcfg.get("steps") or []):
            if not isinstance(step, dict):
                return f"{wf_path}:{jid}[{idx}]: step must be a mapping"
            extra_sk = set(step.keys()) - WORKFLOW_ALLOWED_STEP_KEYS
            if extra_sk:
                return f"{wf_path}:{jid}[{idx}]: disallowed step keys {sorted(str(k) for k in extra_sk)}"
            if step.get("if") in (False, "false", "False"):
                return f"{wf_path}:{jid}[{idx}]: if: false gate bypass forbidden"
            if step.get("working-directory") not in (None, "."):
                return f"{wf_path}:{jid}[{idx}]: disallowed step working-directory"
            s_env, serr = _verify_closed_workflow_env(step.get("env"), f"{wf_path}:{jid}[{idx}]")
            if serr:
                return serr
            eff_env = {**merged_j_env, **s_env}
            uses = step.get("uses")
            run_s = step.get("run")
            if uses is not None and run_s is not None:
                return f"{wf_path}:{jid}[{idx}]: uses and run are mutually exclusive"
            if uses is not None:
                if not isinstance(uses, str) or not uses.startswith("actions/checkout@"):
                    return f"{wf_path}:{jid}[{idx}]: disallowed uses {uses!r}"
                ref_part = uses.split("@", 1)[1].strip()
                if ref_part not in ("v4", "v5", "v6") and ref_part.lower() not in trusted_shas:
                    return f"{wf_path}:{jid}[{idx}]: untrusted actions/checkout ref {ref_part!r}"
                sw = step.get("with")
                if not isinstance(sw, dict) or not (set(sw.keys()) <= {"persist-credentials", "fetch-depth"}):
                    return f"{wf_path}:{jid}[{idx}]: actions/checkout requires explicit with: {{persist-credentials: false}}"
                if sw.get("persist-credentials") is not False:
                    return f"{wf_path}:{jid}[{idx}]: actions/checkout must set persist-credentials: false"
                if "fetch-depth" in sw:
                    fd = sw["fetch-depth"]
                    if not (isinstance(fd, int) and not isinstance(fd, bool) and fd >= 0):
                        return f"{wf_path}:{jid}[{idx}]: fetch-depth must be non-negative int"
            elif run_s is not None:
                if not isinstance(run_s, str):
                    return f"{wf_path}:{jid}[{idx}]: run must be string"
                eff_shell = step.get("shell") or j_shell
                if eff_shell not in WORKFLOW_ALLOWED_SHELLS:
                    return f"{wf_path}:{jid}[{idx}]: disallowed effective_shell {eff_shell!r}"
                if eff_shell == "python":
                    bc = eff_env.get("PYTHONDONTWRITEBYTECODE") == "1"
                    perr = _verify_pure_readonly_python(run_s, f"{wf_path}:{jid}[{idx}].py", tree, vstore, bc)
                    if perr:
                        return perr
                else:
                    sh_err = _verify_pure_readonly_shell(run_s, f"{wf_path}:{jid}[{idx}]", tree, vstore, eff_env)
                    if sh_err:
                        return sh_err
    return None


def _load_committed_required_checks(tree, vstore):
    req = set()
    entry = tree.get(".github/required-checks.json")
    if entry is None:
        return req, None
    if entry[0] == "120000" or entry[1] != "blob":
        return None, ".github/required-checks.json is symlink or non-blob"
    _, raw = vstore.get(entry[2])
    try:
        parsed = strict_json_loads(raw.decode("utf-8"))
    except (ValueError, UnicodeError) as exc:
        return None, f".github/required-checks.json invalid JSON: {exc}"
    if isinstance(parsed, list):
        req.update(str(x) for x in parsed)
    elif isinstance(parsed, dict):
        for k in ("required", "checks", "contexts"):
            if isinstance(parsed.get(k), list):
                req.update(str(x) for x in parsed[k])
    return req, None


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
            matched_st, auth_tid, meta_file, kv = all_matches[0]
            if env_tid and env_tid != auth_tid:
                raise ValueError(f"FM_TASK_ID={env_tid!r} mismatches authoritative worktree task {auth_tid!r} ({meta_file})")
            if exp_rec:
                rp = Path(rec_dir)
                if rp.parent.name == "data" and rp.name != auth_tid:
                    raise ValueError(f"--record-dir task {rp.name!r} mismatches authoritative worktree task {auth_tid!r}")
            task_id = auth_tid
            state_dir = matched_st
            home_dir = str(Path(matched_st).parent)
            data_dir = data_ovr or str(Path(matched_st).parent / "data")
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
