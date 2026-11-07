#!/usr/bin/env python3
"""Fingerprint observable local reaper inputs, never authorize copy removal.

Only metadata is walked in the copy: no payload is copied or hashed. Git's
mutable read caches (index, FETCH_HEAD, logs and objects) are excluded, while
HEAD, refs, locks and in-progress operations remain inputs. Any unreadable
input fails the observation so it cannot restart an exhausted episode.
"""

import hashlib
import os
from pathlib import Path
import stat
import sys


def fingerprint(copy, occupancy, task, inputs):
    digest = hashlib.sha256()
    common_seen = set()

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
        for name in ("HEAD", "locked", "commondir", "MERGE_HEAD",
                     "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
                     "rebase-merge", "rebase-apply", "sequencer"):
            tree(admin / name)
        common = admin
        if (admin / "commondir").is_file():
            common = (admin / (admin / "commondir").read_text().strip()).resolve()
        common = common.resolve()
        if common in common_seen:
            return
        common_seen.add(common)
        for name in ("refs", "packed-refs", "config"):
            tree(common / name)
        # Registration, locks and nested-copy custody can change independently
        # of the enclosing worktree's files.
        worktrees = common / "worktrees"
        if worktrees.is_dir():
            for registered in sorted(worktrees.iterdir()):
                for name in ("gitdir", "locked", "HEAD"):
                    tree(registered / name)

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
            target = str(Path(copy).resolve()) if copy else ""
            for meta in sorted(path.glob("*.meta")):
                for line in meta.read_text().splitlines():
                    field, _, value = line.partition("=")
                    if field not in ("worktree", "prior_worktree", "home") or not value:
                        continue
                    owned = str(Path(value).resolve())
                    if target and (target == owned or target.startswith(owned + "/")
                                   or owned.startswith(target + "/")):
                        owners.add(meta.stem)
            for owner in sorted(owners):
                for suffix in (".meta", ".status", ".busy-state", ".busy-gen", ".control-exit", ".inbox"):
                    tree(path / (owner + suffix))
                for name in (f".lease-{owner}", f".control-{owner}.lock", f".fm-lease-command-{owner}.lock"):
                    tree(path / name)
        elif path.name == ".git":
            git_inputs(path)
        else:
            tree(path)
    return digest.hexdigest()


if __name__ == "__main__":
    try:
        print(fingerprint(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]))
    except (OSError, ValueError, RecursionError) as error:
        print(f"reap-retention: input observation failed: {error}", file=sys.stderr)
        sys.exit(1)
