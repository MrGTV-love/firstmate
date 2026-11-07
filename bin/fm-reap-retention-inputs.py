#!/usr/bin/env python3
"""Fingerprint observable local reaper inputs, never authorize copy removal.

Only metadata is walked in the copy: no payload is copied or hashed. Git's
mutable read caches (index, FETCH_HEAD, logs and objects) are excluded. Linked
copies observe their own branch, remote containment refs, locks and operations,
not other slots' local branches, registrations or leases. An independent clone
inside the copy observes all its refs because removal would destroy them.
Any unreadable input fails the observation so it cannot reopen an exhausted episode.
"""

from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys


def fingerprint(copy, occupancy, task, inputs):
    digest = hashlib.sha256()
    common_seen = set()
    references = {}
    target = Path(copy).resolve() if copy else None

    def inside(path):
        resolved = path.resolve()
        return target is not None and (resolved == target or target in resolved.parents)

    def add(value):
        digest.update(os.fsencode(str(value)))
        digest.update(b"\0")

    def entry(path):
        add(path)
        try:
            info = path.lstat()
        except FileNotFoundError:
            add("absent")
            return None
        add((info.st_dev, info.st_ino, info.st_mode, info.st_size,
             info.st_mtime_ns, info.st_ctime_ns))
        if stat.S_ISLNK(info.st_mode):
            add(os.readlink(path))
        return info

    def tree(path):
        info = entry(path)
        if info is None or not stat.S_ISDIR(info.st_mode):
            return
        for child in sorted(path.iterdir()):
            if child.name == ".git":
                git_inputs(child)
            else:
                tree(child)

    def git_inputs(dotgit):
        # A linked worktree's .git file and commondir are small custody records.
        if dotgit.is_file():
            text = dotgit.read_text().strip()
            add(text)
            if not text.startswith("gitdir: "):
                raise ValueError("unreadable git custody")
            admin = (dotgit.parent / text[8:]).resolve()
        else:
            admin = dotgit
        owned = inside(dotgit.parent)
        branch = ""
        if owned:
            for name in ("HEAD", "locked", "commondir", "config.worktree", "MERGE_HEAD",
                         "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
                         "rebase-merge", "rebase-apply", "sequencer"):
                tree(admin / name)
            if (admin / "HEAD").is_file():
                head = (admin / "HEAD").read_text().strip()
                if head.startswith("ref: "):
                    branch = head[5:]
        common = admin
        if (admin / "commondir").is_file():
            common = (admin / (admin / "commondir").read_text().strip()).resolve()
        common = common.resolve()
        if not common.is_dir():
            add((str(common), "absent"))
            return
        # Shared local branches belong to other slots. Their commits/config and
        # ref packing must not restart this copy's failed-proof episode. An
        # independent clone inside the copy is different: all its refs are work
        # removal would destroy, matching the existing reap proof's scope.
        independent = owned and common == admin.resolve()
        if common not in references:
            references[common] = subprocess.check_output(
                ["git", "--git-dir", str(common), "for-each-ref",
                 "--format=%(refname) %(objectname)"], text=True).splitlines()
        for row in references[common]:
            ref = row.partition(" ")[0]
            if independent or ref == branch or ref.startswith(("refs/remotes/", "refs/pull/")):
                add(row)
        if common in common_seen:
            return
        common_seen.add(common)
        config = subprocess.run(
            ["git", "--git-dir", str(common), "config", "--get-regexp",
             r"^(remote\..*\.(url|fetch)|extensions\..*|core\.(repositoryformatversion|bare|worktree))$"],
            text=True, stdout=subprocess.PIPE, check=False)
        if config.returncode not in (0, 1):
            raise ValueError("Git configuration cannot be observed")
        add(config.stdout)
        worktrees = common / "worktrees"
        if worktrees.is_dir():
            for registered in sorted(worktrees.iterdir()):
                gitdir = registered / "gitdir"
                if gitdir.is_file() and inside(Path(gitdir.read_text().strip()).parent):
                    for name in ("gitdir", "locked", "HEAD"):
                        tree(registered / name)

    def pool_inputs(path):
        add(path)
        if not path.exists():
            add("absent")
            return
        rows = json.loads(path.read_text()).get("worktrees", [])
        if isinstance(rows, dict):
            rows = list(rows.values())
        if not isinstance(rows, list):
            raise ValueError("pool slots cannot be observed")
        selected = []
        for row in rows:
            value = row.get("path", "")
            if not value:
                continue
            if not isinstance(value, str) or not os.path.isabs(value) or any(c in value for c in "\\\\\t\n"):
                # The existing lease proof rejects malformed paths anywhere in
                # the pool. Keep that failure/repair observable, not other leases.
                add(("uncomparable pool path", value))
                continue
            candidate = Path(value).resolve()
            same = candidate == target
            if not same and target is not None and candidate.exists() and target.exists():
                same = os.path.samefile(candidate, target)
            if same:
                selected.append(row)
        add(json.dumps(selected, sort_keys=True))

    add(occupancy)
    if copy:
        tree(Path(copy))
    else:
        add("no recorded copy")
    for source in inputs:
        path = Path(source)
        # State directories contribute only task inputs, never the retry record,
        # wake queue, size cache, or logs produced by these reapers themselves.
        if path.is_dir() and path.name == "state":
            owners = {task}
            target_text = str(target) if target is not None else ""
            for meta in sorted(path.glob("*.meta")):
                for line in meta.read_text().splitlines():
                    field, _, value = line.partition("=")
                    if field not in ("worktree", "prior_worktree", "home") or not value:
                        continue
                    owned = str(Path(value).resolve())
                    if target_text and (target_text == owned or target_text.startswith(owned + "/")
                                        or owned.startswith(target_text + "/")):
                        owners.add(meta.stem)
            for owner in sorted(owners):
                for suffix in (".meta", ".status", ".busy-state", ".busy-gen", ".control-exit", ".inbox"):
                    tree(path / (owner + suffix))
                for name in (f".lease-{owner}", f".control-{owner}.lock", f".fm-lease-command-{owner}.lock"):
                    tree(path / name)
        elif path.name == ".git":
            git_inputs(path)
        elif path.name == "treehouse-state.json":
            pool_inputs(path)
        else:
            tree(path)
    return digest.hexdigest()


def first_refusal_epoch(logfile):
    with open(logfile, encoding="utf-8") as stream:
        for line in stream:
            stamp, _, detail = line.partition(" ")
            if not detail.startswith(("retry in ", "retained ")):
                continue
            when = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
            if when.tzinfo is None or when.timestamp() <= 0:
                raise ValueError("refusal timestamp has no reliable epoch")
            return int(when.timestamp())
    raise ValueError("no timestamped refusal in the available log")


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--first-refusal":
            print(first_refusal_epoch(sys.argv[2]))
        else:
            print(fingerprint(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]))
    except (OSError, ValueError, RecursionError, subprocess.SubprocessError) as error:
        print(f"reap-retention: input observation failed: {error}", file=sys.stderr)
        sys.exit(1)
