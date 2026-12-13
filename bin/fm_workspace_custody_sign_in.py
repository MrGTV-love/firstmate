#!/usr/bin/env python3
"""Let a custody store sign in the way its project does, holding no sign-in details.

A project's http(s) origin address can carry a token. A store's address never does
(fm_custody_origin_url in bin/fm-workspace-custody-lib.sh), so a store of such a
project names a git credential helper instead. The helper asks git, inside the
project, for the sign-in the project itself would use, each time it is needed: a
replaced token reaches every existing copy, and no copy repeats it.

Usage: fm_workspace_custody_sign_in.py <custody-root> <repo-id> <project-dir> <store-address> <default-branch>
Creates the store when it does not exist yet, so its first fetch can sign in.
"""

import fcntl
import os
import shlex
import stat
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from fm_workspace_custody import CustodyConfig, WorkspaceCustody  # noqa: E402
from fm_workspace_custody_fs import (  # noqa: E402
    WorkspaceRefusedError, open_parent_dirfd, read_regular_nofollow, run_git, write_atomic_dirfd,
)

SETTINGS = "fm-sign-in.gitconfig"
INCLUDE = f"[include]\n\tpath = {SETTINGS}\n".encode()


def helper_for(project: Path, protocol: str, host: str) -> str:
    """A git credential helper answering with the project's sign-in for this one host."""
    common = run_git(project, "rev-parse", "--path-format=absolute", "--git-common-dir").stdout.strip()
    git = f"git --git-dir={shlex.quote(common)}"
    return (
        '!f() { [ "$1" = get ] || exit 0; '
        f"a=$(printf 'url=%s\\n\\n' \"$({git} remote get-url origin)\" | {git} credential fill) || exit 0; "
        f"[ \"$(printf '%s\\n' \"$a\" | grep -cxF -e protocol={shlex.quote(protocol)} -e host={shlex.quote(host)})\" = 2 ] || exit 0; "
        "printf '%s\\n' \"$a\" | grep -e '^username=' -e '^password='; }; f"
    )


def settings_for(key: str, helper: str) -> bytes:
    """The settings file's content, quoted by git itself.

    The empty first value drops the machine's helpers for this host: the project's
    own sign-in comes first, and git asks those same helpers inside the project when
    its address has none.
    """
    with tempfile.TemporaryDirectory() as private:
        draft = Path(private) / SETTINGS
        for value in ("", helper):
            run_git(Path(private), "config", "--file", str(draft), "--add", key, value)
        return draft.read_bytes()


def include_settings(store_fd: int) -> None:
    """Name the settings file in the store's own config, holding git's lock on that config."""
    if INCLUDE in read_regular_nofollow(store_fd, "config"):
        return
    lock_fd = os.open("config.lock", os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o644, dir_fd=store_fd)
    try:
        with os.fdopen(lock_fd, "wb") as out:
            out.write(read_regular_nofollow(store_fd, "config").rstrip(b"\n") + b"\n" + INCLUDE)
        os.replace("config.lock", "config", src_dir_fd=store_fd, dst_dir_fd=store_fd)
    except BaseException:
        os.unlink("config.lock", dir_fd=store_fd)
        raise


def lend(root: Path, repo_id: str, project: Path, address: str, default_branch: str) -> None:
    protocol, _, rest = address.partition("://")
    host = rest.partition("/")[0].partition("?")[0].partition("#")[0]
    settings = settings_for(f"credential.{protocol}://{host}.helper", helper_for(project, protocol, host))
    custody = WorkspaceCustody(root, address, repo_id, CustodyConfig(default_branch=default_branch))
    mount = custody._verify_filesystem_info(root)
    repos, device = f"{mount.resolved_path}/repos", mount.mount_dev
    custody.ensure_bare_cache()
    # The store is checked by now, and everything below is reached from a directory
    # opened without following a link, as ensure_bare_cache does: a path swapped
    # after that check is refused, never followed out of the custody root.
    repos_fd, _ = open_parent_dirfd(repos, expected_dev=device)
    try:
        lock_fd = os.open(f".{repo_id}.init.lock", os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=repos_fd)
    finally:
        os.close(repos_fd)
    with os.fdopen(lock_fd, "r+b", buffering=0) as lock:
        if not stat.S_ISREG(os.fstat(lock.fileno()).st_mode):
            raise WorkspaceRefusedError("unresolvable_path", f"the store lock of {repo_id!r} is not a regular file")
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        store_fd, _ = open_parent_dirfd(f"{repos}/{repo_id}.git", expected_dev=device)
        try:
            # Replaced whole, so a copy that is fetching meanwhile reads either the
            # earlier settings or these.
            write_atomic_dirfd(store_fd, SETTINGS, settings, expected_dev=device)
            include_settings(store_fd)
        finally:
            os.close(store_fd)


if __name__ == "__main__":
    if len(sys.argv) != 6:
        sys.exit(__doc__)
    try:
        lend(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), sys.argv[4], sys.argv[5])
    except (WorkspaceRefusedError, OSError) as exc:
        sys.exit(f"error: the custody store cannot use the project's sign-in: {exc}")
