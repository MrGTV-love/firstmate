#!/bin/bash -p
case ":${SHELLOPTS-}:" in *:privileged:*) ;; *) printf '%s: refused: invoke directly or via /bin/bash -p (privileged mode required)\n' "$0" >&2; exit 2 ;; esac
# Managed Git pre-push hook enforcing Firstmate's Row 1-3 pre-code design-gate
# readiness and fast CI guards locally before any git push reaches a remote.
#
# Usage:
#   fm-prepush-hook.sh check [--repo DIR] [--base REF] [--remote-name NAME] [--remote-url URL] [--engine-py PATH]
#   fm-prepush-hook.sh install [--repo DIR]
#   fm-prepush-hook.sh remove [--repo DIR]
#   fm-prepush-hook.sh status [--repo DIR] [--verify-fresh]
#
# Environment:
#   FM_ALLOW_UNCHECKED_PUSH=1  Emergency override bypassing ONLY local fast CI
#                              guards after Row 1-3 design readiness succeeds
#                              (recorded as a guard event; never bypasses Row 1-3).
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SELF="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"

usage() {
  sed -n '3,15{s/^# \{0,1\}//;p;}' "$0"
}

emit_event() {
  local ev_dir=""
  if [ -n "${FM_PREPUSH_PRIMARY_TOP:-}" ] && [ -x "${FM_PREPUSH_PRIMARY_TOP}/bin/fm-guard-event.sh" ]; then
    ev_dir="${FM_PREPUSH_PRIMARY_TOP}/bin"
  elif [ -x "$SCRIPT_DIR/fm-guard-event.sh" ]; then
    ev_dir="$SCRIPT_DIR"
  fi
  [ -n "$ev_dir" ] || return 0
  "$ev_dir/fm-guard-event.sh" prepush-fast-ci-guards "$@" >/dev/null 2>&1 || true
}

ACTION=${1:-}
case "$ACTION" in
  check|install|remove|status)
    shift
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    printf 'usage: %s check|install|remove|status [--repo DIR] [--base REF] [--verify-fresh]\n' "${0##*/}" >&2
    exit 2
    ;;
esac

REPO_ARG=""
BASE_ARG=""
REMOTE_NAME=""
REMOTE_URL=""
ENGINE_PY=""
VERIFY_FRESH=0

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      [ $# -ge 2 ] || { printf 'usage: %s %s [--repo DIR] [--base REF]\n' "${0##*/}" "$ACTION" >&2; exit 2; }
      REPO_ARG=$2
      shift 2
      ;;
    --base)
      [ $# -ge 2 ] || { printf 'usage: %s %s [--repo DIR] [--base REF]\n' "${0##*/}" "$ACTION" >&2; exit 2; }
      BASE_ARG=$2
      shift 2
      ;;
    --remote-name)
      [ $# -ge 2 ] || { printf 'usage: %s %s --remote-name NAME\n' "${0##*/}" "$ACTION" >&2; exit 2; }
      REMOTE_NAME=$2
      shift 2
      ;;
    --remote-url)
      [ $# -ge 2 ] || { printf 'usage: %s %s --remote-url URL\n' "${0##*/}" "$ACTION" >&2; exit 2; }
      REMOTE_URL=$2
      shift 2
      ;;
    --engine-py)
      [ $# -ge 2 ] || { printf 'usage: %s %s --engine-py PATH\n' "${0##*/}" "$ACTION" >&2; exit 2; }
      ENGINE_PY=$2
      shift 2
      ;;
    --verify-fresh)
      VERIFY_FRESH=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      printf 'usage: %s check|install|remove|status [--repo DIR] [--base REF] [--verify-fresh]\n' "${0##*/}" >&2
      exit 2
      ;;
    *)
      if [ "$ACTION" = "check" ] && [ -z "$REMOTE_NAME" ]; then
        REMOTE_NAME=$1
        shift
      elif [ "$ACTION" = "check" ] && [ -z "$REMOTE_URL" ]; then
        REMOTE_URL=$1
        shift
      else
        printf 'usage: %s check|install|remove|status [--repo DIR] [--base REF] [--verify-fresh]\n' "${0##*/}" >&2
        exit 2
      fi
      ;;
  esac
done

run_hook_manager_py() {
  /usr/bin/python3 -IB - "$ACTION" "$SELF" "$SCRIPT_DIR" "$REPO_ARG" "$VERIFY_FRESH" <<'PY'
import errno
import fcntl
import hashlib
import importlib.util
import os
import re
import stat
import sys
import tempfile
from pathlib import Path

action, self_path, script_dir, repo_arg, verify_fresh_s = sys.argv[1:6]
verify_fresh = verify_fresh_s == "1"

MARKER = "# FIRSTMATE-MANAGED-PREPUSH-HOOK"
BARRIER_MARKER = "# FIRSTMATE-INSTALL-IN-PROGRESS"
HOOK_NAME = "pre-push"
FLOCK_NAME = ".fm-hook.flock"


def die(msg, code=1):
    print(msg, file=sys.stderr)
    sys.exit(code)


def check_root_path(path_str):
    for candidate in (Path(os.path.abspath(path_str)), Path(os.path.realpath(path_str))):
        for p in (candidate,) + tuple(candidate.parents):
            try:
                lst = os.lstat(str(p))
            except OSError as exc:
                return f"cannot stat {p}: {exc}"
            if lst.st_uid != 0 or (not stat.S_ISLNK(lst.st_mode) and (lst.st_mode & 0o022) != 0):
                return f"path {p} is not root-owned non-writable"
            if stat.S_ISLNK(lst.st_mode):
                try:
                    st = os.stat(str(p))
                except OSError as exc:
                    return f"cannot stat symlink target {p}: {exc}"
                if st.st_uid != 0 or (st.st_mode & 0o022) != 0:
                    return f"symlink target {p} is not root-owned non-writable"
    return None


if sys.version_info < (3, 9):
    die(f"fm-prepush-hook: refused: Python >= 3.9 required (got {sys.version_info[:3]})", 2)

for sys_bin in ("/usr/bin/python3", "/usr/bin/git", "/bin/bash"):
    err = check_root_path(sys_bin)
    if err:
        die(f"fm-prepush-hook: refused: unsafe system binary {sys_bin}: {err}", 2)


def load_readiness_module(py_path):
    spec = importlib.util.spec_from_file_location("fm_guard_readiness_mgr", str(py_path))
    if spec is None or spec.loader is None:
        die(f"fm-prepush-hook: refused: cannot load readiness engine {py_path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


engine_cand = Path(script_dir) / "fm-guard-readiness.py"
if not engine_cand.is_file():
    die(f"fm-prepush-hook: refused: readiness engine {engine_cand} is missing")

fmgr = load_readiness_module(engine_cand)

env_err = fmgr._check_hostile_env()
if env_err:
    die(f"fm-prepush-hook: refused: {env_err}", 1)

target_dir = Path(repo_arg) if repo_arg else Path(os.getcwd())
if repo_arg and not target_dir.is_dir():
    die("fm-prepush-hook: refused: cannot resolve target git repository.")

try:
    t_info = fmgr._resolve_git_dirs_pure(target_dir)
except (OSError, fmgr.ObjectIntegrityError) as exc:
    label = "error" if action == "status" else "refused"
    die(f"fm-prepush-hook: {label}: cannot resolve target git repository ({exc}).")

hooks_dir = t_info["common_dir"] / "hooks"
eff_hooks_cfg = t_info.get("hooks_path")
if eff_hooks_cfg is not None:
    if eff_hooks_cfg == "":
        eff_str = "(empty core.hooksPath)"
    else:
        hp = Path(eff_hooks_cfg)
        if not hp.is_absolute():
            hp = (t_info["repo_top"] / hp).resolve()
        else:
            hp = Path(os.path.realpath(str(hp)))
        eff_str = str(hp)
    if eff_str != os.path.realpath(str(hooks_dir)):
        if action == "status":
            print(f"hooks: inactive (core.hooksPath makes Git run hooks from {eff_str}, not {hooks_dir})")
            sys.exit(1)
        if action == "remove":
            die(f"fm-prepush-hook: refused: core.hooksPath makes Git run hooks from {eff_str}, not {hooks_dir}; unset core.hooksPath before running bin/fm-prepush-hook.sh remove.")
        die(f"fm-prepush-hook: refused: core.hooksPath makes Git run hooks from {eff_str}, not {hooks_dir}; unset core.hooksPath or integrate the guard there manually.")


def classify_hook_file(path_obj):
    p = str(path_obj)
    if os.path.islink(p):
        return "symlink"
    if not os.path.exists(p):
        return "absent"
    if not os.path.isfile(p):
        return "unmanaged"
    try:
        raw, _ = fmgr._read_no_follow_bytes(path_obj)
        lines = raw.decode("utf-8", errors="replace").splitlines()
    except OSError:
        return "unmanaged"
    if BARRIER_MARKER in lines:
        return "barrier"
    if MARKER in lines:
        return "installed"
    return "unmanaged"


def resolve_source_artifacts():
    candidates = []
    if (t_info["primary_top"] / "bin" / "fm-prepush-hook.sh").is_file() and (t_info["primary_top"] / "bin" / "fm-guard-readiness.py").is_file():
        candidates.append(t_info["primary_top"])
    try:
        s_info = fmgr._resolve_git_dirs_pure(Path(script_dir))
        if s_info["primary_top"] not in candidates:
            candidates.append(s_info["primary_top"])
    except (OSError, fmgr.ObjectIntegrityError):
        pass
    fm_home = os.environ.get("FM_HOME", "").strip()
    if fm_home:
        try:
            h_info = fmgr._resolve_git_dirs_pure(Path(fm_home))
            if not h_info["is_linked"] and h_info["primary_top"] not in candidates:
                candidates.append(h_info["primary_top"])
        except (OSError, fmgr.ObjectIntegrityError):
            pass

    src_primary = None
    for cand in candidates:
        if fmgr._is_primary_v2_deployed(cand):
            if (cand / "bin" / "fm-prepush-hook.sh").is_file() and (cand / "bin" / "fm-guard-readiness.py").is_file():
                src_primary = cand
                break

    if src_primary is not None:
        int_err = fmgr._verify_repo_object_integrity(src_primary)
        if int_err:
            die(f"fm-prepush-hook: refused: primary checkout integrity failure: {int_err}")
        try:
            _, h_blob, h_sha = fmgr._read_verified_primary_blob(src_primary, "bin/fm-prepush-hook.sh")
        except (OSError, fmgr.ObjectIntegrityError) as exc:
            die(f"fm-prepush-hook: refused: cannot read primary HEAD hook/engine blobs: {exc}")
        disk_hp = src_primary / "bin/fm-prepush-hook.sh"
        try:
            disk_hb, st_h = fmgr._read_no_follow_bytes(disk_hp)
        except OSError as exc:
            die(f"fm-prepush-hook: refused: cannot read {disk_hp}: {exc}")
        if st_h.st_nlink != 1 or (st_h.st_mode & 0o022) != 0:
            die(f"fm-prepush-hook: refused: unsafe links or permissions on {disk_hp}")
        if hashlib.sha256(disk_hb).hexdigest() != h_sha:
            die("fm-prepush-hook: refused: primary checkout bin/fm-prepush-hook.sh is dirty relative to primary HEAD; commit or restore before installing hooks")
        read_bundled = getattr(fmgr, "read_bundled_engine_from_primary", None)
        if read_bundled is not None:
            try:
                e_blob, e_sha = read_bundled(src_primary, integrity_checked=True, check_disk=True)
            except (OSError, fmgr.ObjectIntegrityError) as exc:
                die(f"fm-prepush-hook: refused: {exc}")
        else:
            try:
                _, e_blob, e_sha = fmgr._read_verified_primary_blob(src_primary, "bin/fm-guard-readiness.py")
            except (OSError, fmgr.ObjectIntegrityError) as exc:
                die(f"fm-prepush-hook: refused: cannot read primary HEAD hook/engine blobs: {exc}")
            disk_ep = src_primary / "bin/fm-guard-readiness.py"
            try:
                disk_eb, st_e = fmgr._read_no_follow_bytes(disk_ep)
            except OSError as exc:
                die(f"fm-prepush-hook: refused: cannot read {disk_ep}: {exc}")
            if st_e.st_nlink != 1 or (st_e.st_mode & 0o022) != 0:
                die(f"fm-prepush-hook: refused: unsafe links or permissions on {disk_ep}")
            if hashlib.sha256(disk_eb).hexdigest() != e_sha:
                die("fm-prepush-hook: refused: primary checkout bin/fm-guard-readiness.py is dirty relative to primary HEAD; commit or restore before installing hooks")
        return str(src_primary), True, h_blob, h_sha, e_blob, e_sha

    try:
        h_blob, h_st = fmgr._read_no_follow_bytes(Path(self_path))
    except OSError as exc:
        die(f"fm-prepush-hook: refused: cannot read source hook/engine files: {exc}")
    if h_st.st_nlink != 1 or (h_st.st_mode & 0o022) != 0:
        die(f"fm-prepush-hook: refused: unsafe links or permissions on {self_path}")
    read_dir_bundled = getattr(fmgr, "read_bundled_engine_from_dir", None)
    if read_dir_bundled is not None:
        try:
            e_blob, e_sha = read_dir_bundled(Path(script_dir))
        except (OSError, fmgr.ObjectIntegrityError) as exc:
            die(f"fm-prepush-hook: refused: {exc}")
    else:
        try:
            e_blob, e_st = fmgr._read_no_follow_bytes(engine_cand)
        except OSError as exc:
            die(f"fm-prepush-hook: refused: cannot read source hook/engine files: {exc}")
        if e_st.st_nlink != 1 or (e_st.st_mode & 0o022) != 0:
            die(f"fm-prepush-hook: refused: unsafe links or permissions on {engine_cand}")
        e_sha = hashlib.sha256(e_blob).hexdigest()
    return "", False, h_blob, hashlib.sha256(h_blob).hexdigest(), e_blob, e_sha


def atomic_write_file(dest_path, content_bytes, mode):
    parent = dest_path.parent
    fd, tmp_name = tempfile.mkstemp(prefix=".fm-hook-tmp.", dir=str(parent))
    try:
        os.write(fd, content_bytes)
        os.fsync(fd)
        os.fchmod(fd, mode)
        os.fsync(fd)
        os.close(fd)
        fd = -1
        os.replace(tmp_name, str(dest_path))
        dir_fd = os.open(str(parent), os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except Exception:
        if fd >= 0:
            os.close(fd)
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def refuse(msg, code=1):
    die(f"fm-prepush-hook: refused: {msg}", code)


def build_wrapper_bytes(primary_top_str, primary_v2, hook_sha, eng_sha, hooks_dir_str):
    tpl_cand = Path(script_dir) / "fm_prepush_wrapper_tpl.py"
    if not tpl_cand.is_file():
        refuse(f"wrapper template {tpl_cand} is missing")
    spec = importlib.util.spec_from_file_location("fm_prepush_wrapper_tpl", str(tpl_cand))
    if spec is None or spec.loader is None:
        refuse(f"cannot load wrapper template {tpl_cand}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.build_wrapper_bytes(primary_top_str, primary_v2, hook_sha, eng_sha, hooks_dir_str)


if action == "status":
    hook_path = hooks_dir / HOOK_NAME
    if os.path.islink(str(hooks_dir)):
        state = "symlink-dir"
    else:
        state = classify_hook_file(hook_path)
    if state == "installed" and verify_fresh:
        flock_path = hooks_dir / FLOCK_NAME
        if not os.path.isfile(str(flock_path)) or os.path.islink(str(flock_path)):
            print(f"{HOOK_NAME}: stale-missing-flock ({hook_path})")
            sys.exit(1)
        try:
            raw, st_hp = fmgr._read_no_follow_bytes(hook_path)
            lines = raw.decode("utf-8", errors="replace").splitlines()
        except OSError:
            print(f"{HOOK_NAME}: stale-unreadable ({hook_path})")
            sys.exit(1)
        kv = {}
        for ln in lines[:12]:
            m = re.match(r"^# (FM-[A-Z0-9-]+)=(.*)$", ln)
            if m:
                kv[m.group(1)] = m.group(2)
        if kv.get("FM-HOOK-VERSION") != "2":
            print(f"{HOOK_NAME}: stale-v1 ({hook_path})")
            sys.exit(1)
        inst_h_sha = kv.get("FM-HOOK-SHA", "")
        inst_e_sha = kv.get("FM-ENGINE-SHA", "")
        _, _, _, exp_h_sha, _, exp_e_sha = resolve_source_artifacts()
        if inst_h_sha != exp_h_sha or inst_e_sha != exp_e_sha:
            print(f"{HOOK_NAME}: stale ({hook_path})")
            sys.exit(1)
        th = hooks_dir / f"fm-prepush-hook.{inst_h_sha}.trusted.sh"
        te = hooks_dir / f"fm-guard-readiness.{inst_e_sha}.trusted.py"
        for p_snap, exp_mode, exp_sha in ((th, 0o555, inst_h_sha), (te, 0o444, inst_e_sha)):
            try:
                sb, sst = fmgr._read_no_follow_bytes(p_snap)
            except OSError:
                print(f"{HOOK_NAME}: stale-missing-snapshot ({hook_path})")
                sys.exit(1)
            if sst.st_nlink != 1 or (sst.st_mode & 0o777) != exp_mode or hashlib.sha256(sb).hexdigest() != exp_sha:
                print(f"{HOOK_NAME}: stale-tampered-snapshot ({hook_path})")
                sys.exit(1)
    print(f"{HOOK_NAME}: {state} ({hook_path})")
    sys.exit(0 if state == "installed" else 1)

if os.path.islink(str(hooks_dir)):
    die(f"fm-prepush-hook: refused: hooks directory is a symbolic link ({hooks_dir}).")
if os.path.exists(str(hooks_dir)) and not os.path.isdir(str(hooks_dir)):
    die(f"fm-prepush-hook: refused: hooks path is not a directory ({hooks_dir}).")

if action == "remove" and not os.path.exists(str(hooks_dir)):
    print(f"fm-prepush-hook: hook already absent in {hooks_dir}")
    sys.exit(0)

if action == "install":
    try:
        os.makedirs(str(hooks_dir), exist_ok=True)
    except OSError as exc:
        die(f"fm-prepush-hook: refused: could not create hooks directory ({hooks_dir}): {exc}")

flock_path = hooks_dir / FLOCK_NAME
try:
    flock_fd = os.open(str(flock_path), os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
except OSError as exc:
    die(f"fm-prepush-hook: refused: cannot open permanent hook lock {flock_path}: {exc}")

try:
    st_f = os.fstat(flock_fd)
    if not stat.S_ISREG(st_f.st_mode):
        die(f"fm-prepush-hook: refused: hook lock {flock_path} is not a regular file")
    try:
        fcntl.flock(flock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK, errno.EACCES):
            die(f"fm-prepush-hook: refused: hook lock {flock_path} is busy (concurrent push or install active)")
        die(f"fm-prepush-hook: refused: cannot lock {flock_path}: {exc}")
    st_l = os.lstat(str(flock_path))
    if (st_f.st_dev, st_f.st_ino) != (st_l.st_dev, st_l.st_ino) or stat.S_ISLNK(st_l.st_mode):
        die(f"fm-prepush-hook: refused: hook lock {flock_path} replaced prior to lock ownership")

    hook_path = hooks_dir / HOOK_NAME
    state = classify_hook_file(hook_path)
    if state not in ("absent", "installed", "barrier"):
        if action == "remove":
            die(f"fm-prepush-hook: refused: hook at {hook_path} is {state} and not managed by Firstmate.")
        die(f"fm-prepush-hook: refused: existing {HOOK_NAME} hook at {hook_path} is {state}; remove or integrate it manually before running bin/fm-prepush-hook.sh install.")

    if action == "remove":
        if os.path.lexists(str(hook_path)):
            os.unlink(str(hook_path))
        for entry in os.listdir(str(hooks_dir)):
            if re.fullmatch(r"fm-prepush-hook\.[0-9a-f]{64}\.trusted\.sh", entry) or re.fullmatch(r"fm-guard-readiness\.[0-9a-f]{64}\.trusted\.py", entry):
                try:
                    os.unlink(str(hooks_dir / entry))
                except OSError:
                    pass
        print(f"fm-prepush-hook: removed managed hook in {hooks_dir}")
        sys.exit(0)

    primary_top_str, primary_v2, hook_bytes, hook_sha, eng_bytes, eng_sha = resolve_source_artifacts()

    barrier_bytes = (
        "#!/bin/bash -p\n"
        f"{BARRIER_MARKER}\n"
        f"{MARKER}\n"
        "printf 'fm-prepush-hook: refused: hook install/upgrade in progress or interrupted; rerun bin/fm-prepush-hook.sh install\\n' >&2\n"
        "exit 1\n"
    ).encode("utf-8")
    atomic_write_file(hook_path, barrier_bytes, 0o755)

    trusted_hook = hooks_dir / f"fm-prepush-hook.{hook_sha}.trusted.sh"
    trusted_eng = hooks_dir / f"fm-guard-readiness.{eng_sha}.trusted.py"
    atomic_write_file(trusted_hook, hook_bytes, 0o555)
    atomic_write_file(trusted_eng, eng_bytes, 0o444)

    wrapper_bytes = build_wrapper_bytes(primary_top_str, primary_v2, hook_sha, eng_sha, str(hooks_dir))
    atomic_write_file(hook_path, wrapper_bytes, 0o755)

    keep_names = {trusted_hook.name, trusted_eng.name}
    for entry in os.listdir(str(hooks_dir)):
        if entry in keep_names:
            continue
        if re.fullmatch(r"fm-prepush-hook\.[0-9a-f]{64}\.trusted\.sh", entry) or re.fullmatch(r"fm-guard-readiness\.[0-9a-f]{64}\.trusted\.py", entry):
            try:
                os.unlink(str(hooks_dir / entry))
            except OSError:
                pass
    print(f"fm-prepush-hook: installed {HOOK_NAME} hook in {hooks_dir}")
    sys.exit(0)
finally:
    try:
        fcntl.flock(flock_fd, fcntl.LOCK_UN)
    finally:
        os.close(flock_fd)
PY
}

resolve_engine_py() {
  if [ -n "$ENGINE_PY" ] && [ -f "$ENGINE_PY" ]; then
    return 0
  fi
  local helper=""
  if [ -n "${FM_PREPUSH_PRIMARY_TOP:-}" ] && [ -f "${FM_PREPUSH_PRIMARY_TOP}/bin/fm-guard-readiness.py" ]; then
    helper="${FM_PREPUSH_PRIMARY_TOP}/bin/fm-guard-readiness.py"
  elif [ -f "$SCRIPT_DIR/fm-guard-readiness.py" ]; then
    helper="$SCRIPT_DIR/fm-guard-readiness.py"
  elif [ -n "${RESOLVED_TOP:-}" ] && [ -f "$RESOLVED_TOP/bin/fm-guard-readiness.py" ]; then
    helper="$RESOLVED_TOP/bin/fm-guard-readiness.py"
  fi
  [ -n "$helper" ] || return 1
  local resolved=""
  resolved=$(/usr/bin/python3 -IB "$helper" resolve-engine --repo-dir "${RESOLVED_TOP:-.}" 2>/dev/null) || return 1
  [ -f "$resolved" ] || return 1
  ENGINE_PY=$resolved
  return 0
}

resolve_target_repo_for_check() {
  local dir=${REPO_ARG:-$PWD}
  local out=""
  out=$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_GLOBAL=/dev/null \
    /usr/bin/git --no-replace-objects -c core.useReplaceRefs=false -c core.fsmonitor=false -c diff.external= -c core.hooksPath=/dev/null \
    -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$out" ] && [ -d "$out" ] || return 1
  RESOLVED_TOP=$out
  return 0
}

check_pushed_refs_readiness() {
  local -a ref_specs=()
  local ref_specs_count=0
  local saw_line=0 has_non_delete=0
  local local_ref local_sha remote_ref _remote_sha
  local zero40="0000000000000000000000000000000000000000"
  local zero64="0000000000000000000000000000000000000000000000000000000000000000"

  if [ ! -t 0 ]; then
    while read -r local_ref local_sha remote_ref _remote_sha; do
      [ -n "${local_ref:-}" ] || continue
      saw_line=1
      if [ "$local_sha" != "$zero40" ] && [ "$local_sha" != "$zero64" ]; then
        has_non_delete=1
        ref_specs+=("${local_ref}|${local_sha}|${remote_ref:-}")
        ref_specs_count=$((ref_specs_count + 1))
      fi
    done
    if [ "$saw_line" -eq 1 ] && [ "$has_non_delete" -eq 0 ]; then
      ONLY_DELETE_REFS=1
      return 0
    fi
  fi

  if [ "$ref_specs_count" -eq 0 ]; then
    ref_specs+=("|HEAD|")
    ref_specs_count=1
  fi

  local entry check_err
  local -a args=(check-worktree --pre-push --repo-dir "$RESOLVED_TOP" --json)
  [ -z "$BASE_ARG" ] || args+=(--base "$BASE_ARG")
  [ -z "$REMOTE_NAME" ] || args+=(--remote-name "$REMOTE_NAME")
  [ -z "$REMOTE_URL" ] || args+=(--remote-url "$REMOTE_URL")
  if [ -n "${FM_GUARD_READINESS_CONFIG:-}" ]; then
    args+=(--config-file "$FM_GUARD_READINESS_CONFIG")
  fi
  for entry in ${ref_specs[@]+"${ref_specs[@]}"}; do
    args+=(--ref-spec "$entry")
  done

  local raw_out="" check_rc=0
  raw_out=$(/usr/bin/python3 -IB "$ENGINE_PY" "${args[@]}" 2>&1) || check_rc=$?
  if [ "$check_rc" -eq 0 ]; then
    case "$raw_out" in
      *'"schema":"fm-guard-readiness-result.v1"'*'"ok":true'*|*'"ok":true'*'"schema":"fm-guard-readiness-result.v1"'*)
        return 0
        ;;
    esac
  fi
  check_err=$(/usr/bin/python3 -IB - "$check_rc" "$raw_out" <<'PY'
import json, sys
rc = int(sys.argv[1])
raw = sys.argv[2]
try:
    doc = json.loads(raw)
except ValueError:
    print(f"unparseable readiness output (rc={rc}): {raw.strip()[:240]}")
    sys.exit(0)
if not isinstance(doc, dict) or doc.get("schema") != "fm-guard-readiness-result.v1":
    print("invalid readiness result schema")
    sys.exit(0)
if rc == 0 and doc.get("ok") is True:
    print("OK")
    sys.exit(0)
reasons = doc.get("reasons") or [f"exit {rc}"]
fref = doc.get("failed_ref") or ""
fsha = doc.get("failed_sha") or ""
prefix = f"for {fref} ({fsha}): " if fref or fsha else ""
print(prefix + "; ".join(str(r) for r in reasons))
PY
  ) || check_err="readiness check failed (rc=$check_rc)"
  if [ "$check_err" = "OK" ]; then
    return 0
  fi
  emit_event deny
  printf 'fm-prepush-hook: refused: design-gate readiness failed %s\n' "$check_err" >&2
  return 1
}

do_check() {
  RESOLVED_TOP=""
  if ! resolve_target_repo_for_check; then
    emit_event deny --source-ok false
    printf 'fm-prepush-hook: refused: cannot resolve git worktree identity; push from a valid worktree or run bin/fm-fast-guards.sh directly.\n' >&2
    exit 1
  fi
  if ! resolve_engine_py; then
    emit_event deny --source-ok false
    printf 'fm-prepush-hook: refused: trusted readiness engine bin/fm-guard-readiness.py is missing or unverifiable.\n' >&2
    exit 1
  fi

  ONLY_DELETE_REFS=0
  if ! check_pushed_refs_readiness; then
    exit 1
  fi
  if [ "$ONLY_DELETE_REFS" -eq 1 ]; then
    emit_event allow
    exit 0
  fi

  if [ "${FM_ALLOW_UNCHECKED_PUSH:-0}" = "1" ]; then
    emit_event allow --override --cleared-by env
    exit 0
  fi

  local runner=""
  if [ -n "${FM_PREPUSH_PRIMARY_TOP:-}" ] && [ -x "${FM_PREPUSH_PRIMARY_TOP}/bin/fm-fast-guards.sh" ]; then
    runner="${FM_PREPUSH_PRIMARY_TOP}/bin/fm-fast-guards.sh"
  elif [ -x "$RESOLVED_TOP/bin/fm-fast-guards.sh" ]; then
    runner="$RESOLVED_TOP/bin/fm-fast-guards.sh"
  elif [ -x "$SCRIPT_DIR/fm-fast-guards.sh" ]; then
    runner="$SCRIPT_DIR/fm-fast-guards.sh"
  fi
  if [ -z "$runner" ] || [ ! -x "$runner" ]; then
    emit_event deny --source-ok false
    printf 'fm-prepush-hook: refused: fast-guards entrypoint bin/fm-fast-guards.sh is missing or not executable.\n' >&2
    exit 1
  fi

  local -a args=(--root "$RESOLVED_TOP")
  [ -z "$BASE_ARG" ] || args+=(--base "$BASE_ARG")

  local rc=0
  /bin/bash -p "$runner" "${args[@]}" || rc=$?
  if [ "$rc" -ne 0 ]; then
    emit_event deny
    printf 'fm-prepush-hook: refused: fast CI guards failed locally (rc=%s); fix the violations above and re-verify with bin/fm-fast-guards.sh before pushing (emergency override: FM_ALLOW_UNCHECKED_PUSH=1).\n' "$rc" >&2
    exit 1
  fi
  emit_event allow
  exit 0
}

case "$ACTION" in
  check) do_check ;;
  install|remove|status) run_hook_manager_py ;;
esac
