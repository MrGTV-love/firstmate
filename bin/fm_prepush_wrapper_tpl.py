#!/usr/bin/python3 -IB
"""Template emitter for the mode-0555 .git/hooks/pre-push wrapper managed by bin/fm-prepush-hook.sh."""

MARKER = "# FIRSTMATE-MANAGED-PREPUSH-HOOK"
HOOK_NAME = "pre-push"
FLOCK_NAME = ".fm-hook.flock"


def build_wrapper_bytes(primary_top_str, primary_v2, hook_sha, eng_sha, hooks_dir_str):
    wrapper = f'''#!/usr/bin/python3 -IB
{MARKER}
# FM-HOOK-VERSION=2
# FM-HOOK-SHA={hook_sha}
# FM-ENGINE-SHA={eng_sha}
# FM-PRIMARY-TOP={primary_top_str}
# FM-PRIMARY-V2={"1" if primary_v2 else "0"}
import fcntl
import hashlib
import importlib.util
import os
import re
import stat
import subprocess
import sys
from pathlib import Path

HOOK_SHA = {hook_sha!r}
ENGINE_SHA = {eng_sha!r}
PRIMARY_TOP = {primary_top_str!r}
PRIMARY_V2 = {bool(primary_v2)!r}
HOOKS_DIR = Path({hooks_dir_str!r})
FLOCK_PATH = HOOKS_DIR / {FLOCK_NAME!r}
PREPUSH_PATH = HOOKS_DIR / {HOOK_NAME!r}
TRUSTED_HOOK = HOOKS_DIR / f"fm-prepush-hook.{{HOOK_SHA}}.trusted.sh"
TRUSTED_ENGINE = HOOKS_DIR / f"fm-guard-readiness.{{ENGINE_SHA}}.trusted.py"

HOSTILE_EXACT = frozenset({{
    "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "CDPATH", "GLOBIGNORE", "IFS",
    "EXECIGNORE", "GREP_OPTIONS", "SHELLCHECK_OPTS",
    "GIT_GRAFT_FILE", "GIT_REPLACE_REF_BASE", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_OBJECT_DIRECTORY", "GIT_NO_REPLACE_OBJECTS", "GIT_EXTERNAL_DIFF",
    "GIT_SSH_COMMAND", "GIT_ASKPASS",
}})
HOSTILE_PREFIXES = ("PYTHON", "BASH_FUNC_", "LD_", "DYLD_")
SCRUB_EXACT = HOSTILE_EXACT | frozenset({{
    "GIT_EXEC_PATH", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
    "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
}})
SCRUB_PREFIXES = HOSTILE_PREFIXES + ("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_")
ENV_IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
HARNESS_BENIGN_BASH_FUNCS = frozenset({{
    "BASH_FUNC_fm_test_process_read%%",
    "BASH_FUNC_fm_test_process_start%%",
    "BASH_FUNC_fm_test_record_process%%",
    "BASH_FUNC_fm_test_process_read()",
    "BASH_FUNC_fm_test_process_start()",
    "BASH_FUNC_fm_test_record_process()",
}})


def refuse(msg, code=1):
    print(f"fm-prepush-hook: refused: {{msg}}", file=sys.stderr)
    sys.exit(code)


def check_root_owned(path_str):
    cur = Path(os.path.abspath(path_str))
    for p in (cur,) + tuple(cur.parents):
        try:
            st = os.lstat(str(p))
            if stat.S_ISLNK(st.st_mode):
                st = os.stat(str(p))
        except OSError as exc:
            return f"cannot stat {{p}}: {{exc}}"
        if st.st_uid != 0 or (st.st_mode & 0o022) != 0:
            return f"{{p}} is not root-owned non-writable"
    return None


def check_git_exec_path(path_str):
    err = check_root_owned(path_str)
    if err is None:
        return None
    if sys.platform == "darwin":
        m = re.match(
            r"^(/Applications/Xcode(?:_[0-9A-Za-z.+-]+)?\\.app)/Contents/Developer/usr/libexec/git-core(?:/|$)",
            path_str,
        )
        if m:
            xcode_app = m.group(1)
            try:
                st_root = os.lstat("/")
                st_apps = os.lstat("/Applications")
            except OSError:
                return err
            if (
                not stat.S_ISLNK(st_root.st_mode)
                and st_root.st_uid == 0
                and (st_root.st_mode & 0o022) == 0
                and not stat.S_ISLNK(st_apps.st_mode)
                and stat.S_ISDIR(st_apps.st_mode)
                and st_apps.st_uid == 0
                and st_apps.st_gid in (0, 80)
                and (st_apps.st_mode & 0o002) == 0
            ):
                app_p = Path(xcode_app)
                my_uid = os.geteuid()
                ok = True
                all_root = True
                for node in (Path(path_str),) + tuple(Path(path_str).parents):
                    if str(node) in ("/Applications", "/"):
                        break
                    try:
                        st = os.lstat(str(node))
                    except OSError:
                        ok = False
                        break
                    if stat.S_ISLNK(st.st_mode) or st.st_uid not in (0, my_uid) or (st.st_mode & 0o022) != 0:
                        ok = False
                        break
                    if st.st_uid != 0:
                        all_root = False
                    if node == app_p:
                        break
                if ok and all_root:
                    return None
                if ok and check_root_owned("/private/var/db") is None:
                    try:
                        xst = os.lstat("/private/var/db/xcode_select_link")
                    except OSError:
                        xst = None
                    if (
                        xst is not None
                        and stat.S_ISLNK(xst.st_mode)
                        and xst.st_uid == 0
                        and os.path.realpath("/private/var/db/xcode_select_link") == xcode_app + "/Contents/Developer"
                    ):
                        return None
    return err


def read_regular_exact(path_obj, expected_mode, expected_sha=None):
    fd = os.open(str(path_obj), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            refuse(f"{{path_obj}} must be a single-link regular file")
        if expected_mode is not None and (st.st_mode & 0o777) != expected_mode:
            refuse(f"{{path_obj}} has mode {{oct(st.st_mode & 0o777)}}, expected {{oct(expected_mode)}}")
        chunks = []
        while True:
            blk = os.read(fd, 65536)
            if not blk:
                break
            chunks.append(blk)
        data = b"".join(chunks)
    finally:
        os.close(fd)
    if expected_sha is not None and hashlib.sha256(data).hexdigest() != expected_sha:
        refuse(f"integrity mismatch on {{path_obj}}; rerun bin/fm-prepush-hook.sh install")
    return data


def main():
    if sys.version_info < (3, 9):
        refuse(f"Python >= 3.9 required (got {{sys.version_info[:3]}})", 2)
    if not (sys.flags.isolated == 1 and sys.flags.ignore_environment == 1 and sys.flags.no_user_site == 1 and sys.flags.dont_write_bytecode == 1):
        refuse("pre-push wrapper requires /usr/bin/python3 -IB", 2)
    for sys_bin in ("/usr/bin/python3", "/usr/bin/git", "/bin/bash"):
        err = check_root_owned(sys_bin)
        if err:
            refuse(f"unsafe system binary {{sys_bin}}: {{err}}", 2)

    for k, v in os.environ.items():
        if k in HARNESS_BENIGN_BASH_FUNCS:
            continue
        if k == "GIT_EXEC_PATH":
            if not v or not os.path.isabs(v) or not os.path.isdir(v):
                refuse("forbidden environment variable 'GIT_EXEC_PATH'")
            ep_err = check_git_exec_path(os.path.realpath(v))
            if ep_err:
                refuse(f"untrusted GIT_EXEC_PATH {{v!r}}: {{ep_err}}")
            continue
        if k in HOSTILE_EXACT or k.startswith(HOSTILE_PREFIXES):
            refuse(f"forbidden environment variable {{k!r}}")
        if k.endswith("%%") or k.endswith("()") or not ENV_IDENT_RE.fullmatch(k):
            refuse(f"forbidden shell-function or non-identifier environment variable {{k!r}}")
        if isinstance(v, str) and v.lstrip().startswith("() {{"):
            refuse(f"forbidden shell-function value in environment variable {{k!r}}")

    try:
        flock_fd = os.open(str(FLOCK_PATH), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    except OSError as exc:
        refuse(f"cannot open hook lock {{FLOCK_PATH}}: {{exc}}; rerun bin/fm-prepush-hook.sh install")

    try:
        st_open = os.fstat(flock_fd)
        if not stat.S_ISREG(st_open.st_mode):
            refuse(f"hook lock {{FLOCK_PATH}} is not a regular file")
        fcntl.flock(flock_fd, fcntl.LOCK_SH)
        try:
            st_path = os.lstat(str(FLOCK_PATH))
        except OSError as exc:
            refuse(f"hook lock {{FLOCK_PATH}} unlinked prior to lock check: {{exc}}")
        if (st_open.st_dev, st_open.st_ino) != (st_path.st_dev, st_path.st_ino) or stat.S_ISLNK(st_path.st_mode):
            refuse(f"hook lock {{FLOCK_PATH}} inode replaced prior to lock check; retry push")

        try:
            live_prepush = read_regular_exact(PREPUSH_PATH, None).decode("utf-8", errors="replace").splitlines()
        except OSError as exc:
            refuse(f"pre-push hook unavailable after lock acquisition: {{exc}}")
        if f"# FM-HOOK-SHA={{HOOK_SHA}}" not in live_prepush or f"# FM-ENGINE-SHA={{ENGINE_SHA}}" not in live_prepush:
            refuse("pre-push hook was upgraded or replaced concurrently; retry git push")

        try:
            read_regular_exact(TRUSTED_HOOK, 0o555, HOOK_SHA)
            read_regular_exact(TRUSTED_ENGINE, 0o444, ENGINE_SHA)
        except OSError as exc:
            refuse(f"trusted hook snapshot missing or unreadable: {{exc}}; rerun bin/fm-prepush-hook.sh install")

        spec = importlib.util.spec_from_file_location("fm_guard_readiness_hook", str(TRUSTED_ENGINE))
        if spec is None or spec.loader is None:
            refuse(f"cannot load trusted engine {{TRUSTED_ENGINE}}")
        fmgr = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fmgr)

        try:
            repo_info = fmgr._resolve_git_dirs_pure(os.getcwd())
        except (OSError, fmgr.ObjectIntegrityError) as exc:
            refuse(f"cannot resolve git worktree identity: {{exc}}")
        int_err = fmgr._verify_repo_object_integrity(os.getcwd(), repo_info=repo_info)
        if int_err:
            refuse(f"repository object integrity check failed: {{int_err}}")

        if PRIMARY_V2 and PRIMARY_TOP:
            same_primary = os.path.realpath(PRIMARY_TOP) == os.path.realpath(str(repo_info["repo_top"]))
            if not same_primary:
                p_err = fmgr._verify_repo_object_integrity(PRIMARY_TOP)
                if p_err:
                    refuse(f"primary checkout integrity check failed: {{p_err}}")
            try:
                read_bundled = getattr(fmgr, "read_bundled_engine_from_primary", None)
                if read_bundled is not None:
                    _, _, head_h_sha = fmgr._read_verified_primary_blob(
                        PRIMARY_TOP,
                        "bin/fm-prepush-hook.sh",
                    )
                    _, head_e_sha = read_bundled(
                        PRIMARY_TOP,
                        integrity_checked=True,
                        repo_info=repo_info if same_primary else None,
                        check_disk=False,
                    )
                else:
                    blobs = fmgr._read_verified_primary_blobs(
                        PRIMARY_TOP,
                        ("bin/fm-prepush-hook.sh", "bin/fm-guard-readiness.py"),
                        integrity_checked=True,
                        repo_info=repo_info if same_primary else None,
                    )
                    _, _, head_h_sha = blobs["bin/fm-prepush-hook.sh"]
                    _, _, head_e_sha = blobs["bin/fm-guard-readiness.py"]
            except (OSError, fmgr.ObjectIntegrityError) as exc:
                refuse(f"cannot verify primary HEAD freshness: {{exc}}")
            if head_h_sha != HOOK_SHA or head_e_sha != ENGINE_SHA:
                refuse("pre-push hook is stale relative to primary HEAD; rerun bin/fm-prepush-hook.sh install")

        clean_env = {{}}
        for k, v in os.environ.items():
            if k in SCRUB_EXACT or k.startswith(SCRUB_PREFIXES):
                continue
            if k.endswith("%%") or k.endswith("()") or not ENV_IDENT_RE.fullmatch(k):
                continue
            if isinstance(v, str) and v.lstrip().startswith("() {{"):
                continue
            clean_env[k] = v
        old_path = clean_env.get("PATH", "")
        parts = [p for p in old_path.split(":") if p and p not in ("/usr/bin", "/bin")]
        clean_env["PATH"] = ":".join(["/usr/bin", "/bin"] + parts)
        if PRIMARY_TOP:
            clean_env["FM_PREPUSH_PRIMARY_TOP"] = PRIMARY_TOP

        remote_name = sys.argv[1] if len(sys.argv) > 1 else ""
        remote_url = sys.argv[2] if len(sys.argv) > 2 else ""
        stdin_bytes = b"" if sys.stdin.isatty() else sys.stdin.buffer.read()
        ref_specs = []
        saw_line = False
        has_non_delete = False
        for raw_ln in stdin_bytes.decode("utf-8", errors="replace").splitlines():
            cols = raw_ln.strip().split()
            if len(cols) < 2:
                continue
            saw_line = True
            l_ref = cols[0]
            l_sha = cols[1]
            r_ref = cols[2] if len(cols) >= 3 else ""
            if l_sha in ("0" * 40, "0" * 64) or l_ref == "(delete)":
                continue
            has_non_delete = True
            ref_specs.append(f"{{l_ref}}|{{l_sha}}|{{r_ref}}")
        if saw_line and not has_non_delete:
            sys.exit(0)
        if not ref_specs:
            ref_specs = ["|HEAD|"]

        import argparse
        orig_env = dict(os.environ)
        os.environ.clear()
        os.environ.update(clean_env)
        try:
            cwt_ns = argparse.Namespace(
                repo_dir=str(repo_info["repo_top"]),
                base="",
                head="HEAD",
                pushed_branch="",
                pushed_ref="",
                remote_ref="",
                remote_name=remote_name,
                remote_url=remote_url,
                record_dir="",
                task_id="",
                state_dir="",
                home="",
                config_file=clean_env.get("FM_GUARD_READINESS_CONFIG", ""),
                ref_spec=ref_specs,
                pre_push=True,
                repair_lane=False,
                resolve_trusted=False,
                json=True,
            )
            res = fmgr.run_check_worktree(cwt_ns, integrity_checked=True, repo_info=repo_info)
        finally:
            os.environ.clear()
            os.environ.update(orig_env)
        if not isinstance(res, dict) or res.get("schema") != "fm-guard-readiness-result.v1" or res.get("ok") is not True:
            reasons = (res.get("reasons") if isinstance(res, dict) else None) or ["invalid readiness result"]
            fref = (res.get("failed_ref") if isinstance(res, dict) else "") or ""
            fsha = (res.get("failed_sha") if isinstance(res, dict) else "") or ""
            prefix = f"for {{fref}} ({{fsha}}): " if (fref or fsha) else ""
            refuse("design-gate readiness failed " + prefix + "; ".join(str(r) for r in reasons))

        if clean_env.get("FM_ALLOW_UNCHECKED_PUSH", "0") == "1":
            sys.exit(0)

        repo_top_p = Path(repo_info["repo_top"])
        runner = ""
        for cand in (
            Path(PRIMARY_TOP) / "bin" / "fm-fast-guards.sh" if PRIMARY_TOP else None,
            repo_top_p / "bin" / "fm-fast-guards.sh",
        ):
            if cand is not None and cand.is_file() and os.access(str(cand), os.X_OK):
                runner = str(cand)
                break
        if not runner:
            refuse("fast-guards entrypoint bin/fm-fast-guards.sh is missing or not executable.")

        try:
            # measured: value=180 date=2026-12-12 host=Mac-Studio.local margin=5.0 (runaway hang backstop for full fm-fast-guards.sh during git pre-push, matching ci/pr-gate.py 180s budget; T02 full repo push with partitions and lint measured ~36s under load)
            proc = subprocess.run(["/bin/bash", "-p", runner, "--root", str(repo_top_p)], env=clean_env, timeout=180)
        except subprocess.TimeoutExpired:
            refuse("pre-push verification timed out after 180s")
        if proc.returncode != 0:
            refuse(f"fast CI guards failed locally (rc={{proc.returncode}}); fix the violations above and re-verify with bin/fm-fast-guards.sh before pushing (emergency override: FM_ALLOW_UNCHECKED_PUSH=1).")
        sys.exit(0)
    finally:
        try:
            fcntl.flock(flock_fd, fcntl.LOCK_UN)
        finally:
            os.close(flock_fd)


if __name__ == "__main__":
    main()
'''
    return wrapper.encode("utf-8")
