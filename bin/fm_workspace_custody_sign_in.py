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
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from fm_workspace_custody import CustodyConfig, WorkspaceCustody  # noqa: E402
from fm_workspace_custody_fs import WorkspaceRefusedError, run_git  # noqa: E402

SETTINGS = "fm-sign-in.gitconfig"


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


def lend(root: Path, repo_id: str, project: Path, address: str, default_branch: str) -> None:
    protocol, _, rest = address.partition("://")
    host = rest.partition("/")[0].partition("?")[0].partition("#")[0]
    helper = helper_for(project, protocol, host)
    WorkspaceCustody(root, address, repo_id, CustodyConfig(default_branch=default_branch)).ensure_bare_cache()
    store = root / "repos" / f"{repo_id}.git"
    key = f"credential.{protocol}://{host}.helper"
    with open(root / "repos" / f".{repo_id}.init.lock", "a+", encoding="utf-8") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        # Written whole and then renamed, so a copy that is fetching meanwhile reads
        # either the earlier settings or these. The empty first value drops the
        # machine's helpers for this host: the project's own sign-in comes first, and
        # git asks those same helpers inside the project when its address has none.
        draft = store / f"{SETTINGS}.new"
        draft.unlink(missing_ok=True)
        for value in ("", helper):
            run_git(store, "config", "--file", str(draft), "--add", key, value)
        os.replace(draft, store / SETTINGS)
        if SETTINGS not in run_git(store, "config", "--get-all", "include.path", check=False).stdout.splitlines():
            run_git(store, "config", "--add", "include.path", SETTINGS)


if __name__ == "__main__":
    if len(sys.argv) != 6:
        sys.exit(__doc__)
    try:
        lend(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), sys.argv[4], sys.argv[5])
    except (WorkspaceRefusedError, OSError) as exc:
        sys.exit(f"error: the custody store cannot use the project's sign-in: {exc}")
