"""LandedWorkProof, clean-tree, and own-stash verification for WorkspaceCustody."""

from __future__ import annotations

import dataclasses
import os
from pathlib import Path
import subprocess


@dataclasses.dataclass
class GitProofResult:
    """Result of unified clean-tree, own-stash, and LandedWorkProof verification."""

    verdict: str  # "ok" | "keep" | "transient"
    reason: str = ""
    pr_head_sha: str = ""
    default_branch: str = ""


def count_own_stashes(copy_root: Path, scope: str = "all") -> int | None:
    """Count stashes belonging to copy_root (all entries for clones; matching/unbranched entries for linked slots)."""
    sym = subprocess.run(
        ["git", "-C", str(copy_root), "symbolic-ref", "-q", "--short", "HEAD"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    branch = sym.stdout.strip() if sym.returncode == 0 else ""
    st = subprocess.run(
        ["git", "-C", str(copy_root), "stash", "list", "--format=%gs"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if st.returncode != 0:
        return None
    count = 0
    for subj in st.stdout.splitlines():
        if not subj:
            continue
        if scope == "all":
            count += 1
            continue
        name = ""
        if subj.startswith("WIP on "):
            name = subj[len("WIP on ") :].split(":", 1)[0]
        elif subj.startswith("On "):
            name = subj[len("On ") :].split(":", 1)[0]
        if not branch or not name or name == "(no branch)" or name == branch:
            count += 1
    return count


def resolve_default_ref_and_tree(
    worktree: Path,
    project: Path | None = None,
    default_branch: str = "",
    *,
    fetch: bool = True,
    fetch_timeout_s: int = 120,
) -> tuple[str, str, str, str, tuple[str, ...]]:
    """Resolve (status, reason, default_commit, default_tree, merge_driver_keys) for LandedWorkProof."""
    env = {**os.environ, "GIT_TERMINAL_PROMPT": "0"}
    has_origin = (
        subprocess.run(
            ["git", "-C", str(worktree), "remote", "get-url", "origin"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            check=False,
        ).returncode
        == 0
    )
    name = default_branch.strip()
    if not name and has_origin and fetch:
        try:
            ls_rem = subprocess.run(
                ["git", "-C", str(worktree), "ls-remote", "--symref", "origin", "HEAD"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                env=env,
                timeout=fetch_timeout_s,
                check=False,
            )
        except subprocess.TimeoutExpired:
            return "transient", "origin's default branch could not be read and fetched", "", "", ()
        first = ls_rem.stdout.splitlines()[0] if ls_rem.returncode == 0 and ls_rem.stdout.splitlines() else ""
        if first.startswith("ref: refs/heads/") and first.endswith("\tHEAD"):
            name = first[len("ref: refs/heads/") : -len("\tHEAD")]
        else:
            return "transient", "origin's default branch could not be read and fetched", "", "", ()

    if not name:
        probe_repo = project if (project and project.is_dir()) else worktree
        sym = subprocess.run(
            ["git", "-C", str(probe_repo), "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if sym.returncode == 0 and sym.stdout.strip().startswith("origin/"):
            name = sym.stdout.strip()[len("origin/") :]
        else:
            for cand in ("main", "master"):
                chk = subprocess.run(
                    ["git", "-C", str(probe_repo), "show-ref", "--verify", "--quiet", f"refs/heads/{cand}"],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    check=False,
                )
                if chk.returncode == 0:
                    name = cand
                    break
                chk_rem = subprocess.run(
                    ["git", "-C", str(probe_repo), "show-ref", "--verify", "--quiet", f"refs/remotes/origin/{cand}"],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    check=False,
                )
                if chk_rem.returncode == 0:
                    name = cand
                    break
    if not name:
        return "keep", "the content check could not compare with the default branch", "", "", ()

    if has_origin:
        if fetch:
            try:
                ft = subprocess.run(
                    ["git", "-C", str(worktree), "fetch", "--quiet", "origin", f"+refs/heads/{name}:refs/remotes/origin/{name}"],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    env=env,
                    timeout=fetch_timeout_s,
                    check=False,
                )
            except subprocess.TimeoutExpired:
                return "transient", f"origin/{name} could not be fetched", "", "", ()
            if ft.returncode != 0:
                return "transient", "origin's default branch could not be read and fetched", "", "", ()
        ref = f"refs/remotes/origin/{name}"
    else:
        ref = f"refs/heads/{name}"

    rev = subprocess.run(
        ["git", "-C", str(worktree), "rev-parse", f"{ref}^{{commit}}", f"{ref}^{{tree}}"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    lines = [ln.strip() for ln in rev.stdout.splitlines() if ln.strip()]
    if rev.returncode != 0 or len(lines) < 2:
        return "keep", "the content check could not compare with the default branch", "", "", ()

    drv = subprocess.run(
        ["git", "-C", str(worktree), "config", "--name-only", "--get-regexp", r"^merge\..*\.driver$"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if drv.returncode not in (0, 1):
        return "keep", "the content check could not compare with the default branch", "", "", ()
    drivers: list[str] = []
    for k in drv.stdout.splitlines():
        ks = k.strip()
        if not ks:
            continue
        if "=" in ks:
            return "keep", "the content check could not compare with the default branch", "", "", ()
        drivers.append(ks)
    return "ok", name, lines[0], lines[1], tuple(drivers)


def content_in_resolved_tree(
    worktree: Path,
    default_commit: str,
    default_tree: str,
    drivers: tuple[str, ...],
    head_ref: str,
) -> bool:
    """True when merging head_ref into default_commit with custom drivers disabled produces default_tree."""
    if subprocess.run(
        ["git", "-C", str(worktree), "merge-base", "--is-ancestor", head_ref, default_commit],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        check=False,
    ).returncode == 0:
        return True
    opts = ["-c", "merge.renormalize=false", "-c", "merge.union.driver=false"]
    for drv in drivers:
        opts.extend(["-c", f"{drv}=false"])
    mt = subprocess.run(
        ["git", "-C", str(worktree), *opts, "merge-tree", "--write-tree", default_commit, head_ref],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if mt.returncode != 0 or not mt.stdout.splitlines():
        return False
    return mt.stdout.splitlines()[0].strip() == default_tree


def prove_copy_git(
    copy_path: str | Path,
    *,
    pr_number: str = "",
    cached_pr_head: str = "",
    cached_default_branch: str = "",
    fetch: bool = True,
    scope: str = "all",
    nested_copies: list[str] | tuple[str, ...] = (),
    preserved_shas: set[str] | frozenset[str] = frozenset(),
    fetch_timeout_s: int = 120,
) -> GitProofResult:
    """Prove copy_path is a clean git root with 0 own stashes and every in-scope commit landed."""
    copy_root = Path(os.path.realpath(str(copy_path)))
    top = subprocess.run(
        ["git", "-C", str(copy_root), "rev-parse", "--show-toplevel"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if top.returncode != 0 or not top.stdout.strip() or os.path.realpath(top.stdout.strip()) != str(copy_root):
        return GitProofResult(verdict="keep", reason=f"{copy_root} is not a git work tree root")

    st = subprocess.run(
        ["git", "-C", str(copy_root), "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if st.returncode != 0:
        return GitProofResult(verdict="transient", reason=f"git status failed in {copy_root}")
    ignored_nested_lines: set[str] = set()
    prefix = str(copy_root) + "/"
    for npath in nested_copies:
        nreal = os.path.realpath(npath)
        if nreal.startswith(prefix):
            rel_n = nreal[len(prefix) :]
            ignored_nested_lines.add(f"?? {rel_n}/")
    dirty = [ln for ln in st.stdout.splitlines() if ln and ln not in ignored_nested_lines]
    if dirty:
        return GitProofResult(
            verdict="keep",
            reason=f"{copy_root} has changed or untracked files ({len(dirty)} entries, first: {dirty[0]})",
        )

    stashes = count_own_stashes(copy_root, scope)
    if stashes is None:
        return GitProofResult(verdict="transient", reason=f"git stash list failed in {copy_root}")
    if stashes != 0:
        return GitProofResult(verdict="keep", reason=f"{copy_root} holds {stashes} stash entries of its own work")

    pr_sha = cached_pr_head if not fetch else ""
    if fetch and pr_number:
        env = {**os.environ, "GIT_TERMINAL_PROMPT": "0"}
        try:
            fp = subprocess.run(
                ["git", "-C", str(copy_root), "fetch", "-q", "origin", f"refs/pull/{pr_number}/head"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                env=env,
                timeout=fetch_timeout_s,
                check=False,
            )
            if fp.returncode == 0:
                fh = subprocess.run(
                    ["git", "-C", str(copy_root), "rev-parse", "-q", "--verify", "FETCH_HEAD"],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if fh.returncode == 0:
                    pr_sha = fh.stdout.strip()
        except subprocess.TimeoutExpired:
            pr_sha = ""

    with_head = True
    if not pr_number:
        sym = subprocess.run(
            ["git", "-C", str(copy_root), "symbolic-ref", "-q", "HEAD"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if sym.returncode == 0 and sym.stdout.strip():
            headref = sym.stdout.strip()
            if subprocess.run(
                ["git", "-C", str(copy_root), "rev-parse", "-q", "--verify", headref],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                check=False,
            ).returncode != 0:
                with_head = False

    tips: list[tuple[str, str]] = []
    if with_head:
        hd = subprocess.run(
            ["git", "-C", str(copy_root), "rev-parse", "-q", "--verify", "HEAD^{commit}"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if hd.returncode != 0 or not hd.stdout.strip():
            return GitProofResult(verdict="keep", reason=f"cannot read the HEAD of {copy_root}", pr_head_sha=pr_sha)
        tips.append((hd.stdout.strip(), "HEAD"))

    if scope == "all":
        refs = subprocess.run(
            ["git", "-C", str(copy_root), "for-each-ref", "--format=%(objectname) %(refname:short)", "refs/heads/"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if refs.returncode != 0:
            return GitProofResult(verdict="keep", reason=f"cannot list the branches of {copy_root}", pr_head_sha=pr_sha)
        for line in refs.stdout.splitlines():
            parts = line.split(" ", 1)
            if len(parts) == 2 and parts[0]:
                tips.append((parts[0], f"branch {parts[1]}"))

    proved: set[str] = set()
    resolved = False
    def_branch = cached_default_branch
    def_commit = ""
    def_tree = ""
    drivers: tuple[str, ...] = ()

    for tip, what in tips:
        if tip in proved or tip in preserved_shas:
            proved.add(tip)
            continue
        if pr_sha and subprocess.run(
            ["git", "-C", str(copy_root), "merge-base", "--is-ancestor", tip, pr_sha],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            check=False,
        ).returncode == 0:
            proved.add(tip)
            continue
        if not resolved:
            if subprocess.run(
                ["git", "-C", str(copy_root), "remote", "get-url", "origin"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                check=False,
            ).returncode != 0:
                return GitProofResult(
                    verdict="keep",
                    reason=f"cannot compare {copy_root} with its default branch: it has no origin",
                    pr_head_sha=pr_sha,
                )
            if not fetch and not def_branch:
                return GitProofResult(
                    verdict="keep",
                    reason=f"cannot compare {copy_root} with its default branch: origin's default branch was not cached",
                    pr_head_sha=pr_sha,
                )
            status, info, def_commit, def_tree, drivers = resolve_default_ref_and_tree(
                copy_root,
                default_branch=def_branch,
                fetch=fetch,
                fetch_timeout_s=fetch_timeout_s,
            )
            if status != "ok":
                reason = (
                    f"cannot compare {copy_root} with its default branch: origin's default branch could not be read and fetched"
                    if status == "transient"
                    else f"cannot compare {copy_root} with its default branch: {info}"
                )
                return GitProofResult(verdict=status, reason=reason, pr_head_sha=pr_sha)
            def_branch = info
            resolved = True
        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip):
            proved.add(tip)
            continue
        if pr_number:
            msg = (
                f"{copy_root} has commits that are not in the merged pull request: "
                f"its {what} {tip[:12]} is not in the pull request's head and the default branch does not carry its content"
            )
        else:
            msg = (
                f"{copy_root} has commits that are not landed: "
                f"its {what} {tip[:12]} is in no merged pull request and the default branch does not carry its content"
            )
        return GitProofResult(verdict="keep", reason=msg, pr_head_sha=pr_sha, default_branch=def_branch)

    return GitProofResult(verdict="ok", pr_head_sha=pr_sha, default_branch=def_branch)
