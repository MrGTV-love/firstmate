#!/usr/bin/env python3
"""CLI subcommands for CopyHygiene, LandedWorkProof, and Treehouse pane probes."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

HYGIENE_AND_GIT_CMDS = frozenset({
    "audit-hygiene",
    "preserve-entries",
    "check-commit-intent",
    "find-nested",
    "prove-git",
    "content-in-default",
    "remove-unignored-nested",
})

TREEHOUSE_PANE_CMDS = frozenset({
    "pane-pid",
    "pane-tree",
    "pane-agent-gone",
    "prove-pane-idle",
    "prove-unused",
    "end-pane-shell",
})


def register_hygiene_and_treehouse_subparsers(sub: argparse._SubParsersAction) -> None:
    p_ah = sub.add_parser("audit-hygiene")
    p_ah.add_argument("--copy", required=True)
    p_ah.add_argument("--task-branch", default="")
    p_ah.add_argument("--lines", action="store_true")

    p_pe = sub.add_parser("preserve-entries")
    p_pe.add_argument("--copy", required=True)
    p_pe.add_argument("--dest", required=True)
    p_pe.add_argument("entries", nargs="*")

    p_ci = sub.add_parser("check-commit-intent")
    p_ci.add_argument("--path", required=True)
    p_ci.add_argument("--task-branch", default="")

    p_fn = sub.add_parser("find-nested")
    p_fn.add_argument("--copy", required=True)
    p_fn.add_argument("--lines", action="store_true")

    p_pg = sub.add_parser("prove-git")
    p_pg.add_argument("--copy", required=True)
    p_pg.add_argument("--pr-number", default="")
    p_pg.add_argument("--cached-pr-head", default="")
    p_pg.add_argument("--cached-default-branch", default="")
    p_pg.add_argument("--nofetch", action="store_true")
    p_pg.add_argument("--scope", choices=("own", "all"), default="all")
    p_pg.add_argument("--nested", action="append", default=[])
    p_pg.add_argument("--lines", action="store_true")

    p_cid = sub.add_parser("content-in-default")
    p_cid.add_argument("--worktree", required=True)
    p_cid.add_argument("--project", default="")
    p_cid.add_argument("--default-branch", default="")
    p_cid.add_argument("--head-ref", default="HEAD")
    p_cid.add_argument("--nofetch", action="store_true")

    p_run = sub.add_parser("remove-unignored-nested")
    p_run.add_argument("--copy", required=True)
    p_run.add_argument("--nested", action="append", default=[])
    p_run.add_argument("--lines", action="store_true")

    p_pp = sub.add_parser("pane-pid")
    p_pp.add_argument("--meta", required=True)

    p_pt = sub.add_parser("pane-tree")
    p_pt.add_argument("--pane-pid", type=int, required=True)

    p_pag = sub.add_parser("pane-agent-gone")
    p_pag.add_argument("--meta", required=True)
    p_pag.add_argument("--pane-pid", type=int, default=None)

    p_ppi = sub.add_parser("prove-pane-idle")
    p_ppi.add_argument("--copy", required=True)
    p_ppi.add_argument("--pane-pid", default="")
    p_ppi.add_argument("--lines", action="store_true")

    p_pu = sub.add_parser("prove-unused")
    p_pu.add_argument("--copy", required=True)
    p_pu.add_argument("--copy-unused", dest="unused_alias", default="")
    p_pu.add_argument("--pane-pid", default="")
    p_pu.add_argument("--lines", action="store_true")

    p_eps = sub.add_parser("end-pane-shell")
    p_eps.add_argument("--shell-pid", type=int, required=True)
    p_eps.add_argument("--pane-pid", type=int, required=True)
    p_eps.add_argument("--copy", required=True)
    p_eps.add_argument("--wait-secs", type=int, required=True)


def dispatch_hygiene_and_git_cmd(args: argparse.Namespace, self_bin_dir: Path) -> int:
    from fm_workspace_custody_hygiene import (
        archive_preserved_entries,
        audit_copy_hygiene,
        check_commit_intent_spent,
        content_in_resolved_tree,
        find_nested_copies,
        prove_copy_git,
        resolve_default_ref_and_tree,
    )
    from fm_workspace_custody_treehouse import _duration_limit, remove_unignored_nested

    if args.cmd == "audit-hygiene":
        res = audit_copy_hygiene(args.copy, task_branch=args.task_branch)
        if args.lines:
            print(res.verdict)
            print(res.reason.replace("\n", " "))
            for p in res.preserve:
                print(p)
        else:
            print(json.dumps({"verdict": res.verdict, "reason": res.reason, "preserve": res.preserve}, sort_keys=True))
        return 0 if res.verdict == "ok" else 1
    if args.cmd == "preserve-entries":
        ok, err = archive_preserved_entries(args.copy, list(args.entries), args.dest)
        if not ok:
            print(err, file=sys.stderr)
            return 1
        return 0
    if args.cmd == "check-commit-intent":
        spent, _why = check_commit_intent_spent(args.path, args.task_branch)
        return 0 if spent else 1
    if args.cmd == "find-nested":
        verdict, reason, nested = find_nested_copies(args.copy)
        if args.lines:
            print(verdict)
            print(reason.replace("\n", " "))
            for n in nested:
                print(n)
        else:
            print(json.dumps({"verdict": verdict, "reason": reason, "nested": nested}, sort_keys=True))
        return 0 if verdict == "ok" else 1
    if args.cmd == "prove-git":
        bound = _duration_limit(self_bin_dir, "merge-prune.fetch", 120)
        gp = prove_copy_git(
            args.copy,
            pr_number=args.pr_number,
            cached_pr_head=args.cached_pr_head,
            cached_default_branch=args.cached_default_branch,
            fetch=not args.nofetch,
            scope=args.scope,
            nested_copies=args.nested,
            fetch_timeout_s=bound,
        )
        if args.lines:
            print(gp.verdict)
            print(gp.reason.replace("\n", " "))
            print(gp.pr_head_sha)
            print(gp.default_branch)
        else:
            print(json.dumps({
                "verdict": gp.verdict,
                "reason": gp.reason,
                "pr_head_sha": gp.pr_head_sha,
                "default_branch": gp.default_branch,
            }, sort_keys=True))
        return 0 if gp.verdict == "ok" else 1
    if args.cmd == "content-in-default":
        wt = Path(args.worktree)
        if not wt.is_dir():
            print(json.dumps({"landed": False, "unasked": "the content check could not compare with the default branch"}))
            return 1
        proj = Path(args.project) if args.project else None
        status, info, def_commit, def_tree, drivers = resolve_default_ref_and_tree(
            wt, proj, args.default_branch, fetch=not args.nofetch
        )
        if status != "ok":
            print(json.dumps({"landed": False, "unasked": info}))
            return 1
        landed = content_in_resolved_tree(wt, def_commit, def_tree, drivers, args.head_ref or "HEAD")
        print(json.dumps({"landed": landed, "unasked": "", "default_commit": def_commit, "default_tree": def_tree}))
        return 0 if landed else 1
    if args.cmd == "remove-unignored-nested":
        verdict, reason = remove_unignored_nested(args.copy, args.nested)
        if args.lines:
            print(verdict)
            print(reason.replace("\n", " "))
        else:
            print(json.dumps({"verdict": verdict, "reason": reason}, sort_keys=True))
        return 0 if verdict == "ok" else 1
    return 1


def dispatch_treehouse_pane_cmd(args: argparse.Namespace, self_bin_dir: Path) -> int:
    from fm_workspace_custody_treehouse import (
        end_idle_pane_shell,
        pane_agent_gone,
        pane_pid_for_meta,
        prove_copy_unused,
        prove_pane_idle,
        read_pane_process_tree,
    )

    if args.cmd == "pane-pid":
        pid = pane_pid_for_meta(args.meta, self_bin_dir)
        if pid is not None:
            print(pid)
        return 0
    if args.cmd == "pane-tree":
        tree = read_pane_process_tree(args.pane_pid)
        if tree is None:
            return 1
        for p, pp in tree:
            print(f"{p} {pp}")
        return 0
    if args.cmd == "pane-agent-gone":
        return 0 if pane_agent_gone(args.meta, self_bin_dir, pane_pid_override=args.pane_pid) else 1
    if args.cmd == "prove-pane-idle":
        p_int = int(args.pane_pid) if str(args.pane_pid).strip().isdigit() else None
        verdict, reason = prove_pane_idle(args.copy, p_int)
        if args.lines:
            print(verdict)
            print(reason.replace("\n", " "))
        else:
            print(json.dumps({"verdict": verdict, "reason": reason}, sort_keys=True))
        return 0 if verdict == "ok" else 1
    if args.cmd == "prove-unused":
        p_int = int(args.pane_pid) if str(args.pane_pid).strip().isdigit() else None
        verdict, reason, shell_pid = prove_copy_unused(args.copy, self_bin_dir, pane_pid=p_int)
        if args.lines:
            print(verdict)
            print(reason.replace("\n", " "))
            print("" if shell_pid is None else str(shell_pid))
        else:
            print(json.dumps({"verdict": verdict, "reason": reason, "pane_shell": shell_pid}, sort_keys=True))
        return 0 if verdict == "ok" else 1
    if args.cmd == "end-pane-shell":
        return 0 if end_idle_pane_shell(args.shell_pid, args.pane_pid, args.copy, args.wait_secs) else 1
    return 1
