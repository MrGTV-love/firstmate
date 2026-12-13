#!/usr/bin/env python3
"""Read-only orphan custody and repository inventory helpers."""
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import tempfile

if "_META" not in globals():
    _META = runpy.run_path(str(Path(__file__).resolve().parent / "fm_open_loops_meta.py"))

_OID_RE = _META["_OID_RE"]
_REF_LINE_BYTES = _META["_REF_LINE_BYTES"]
MetaPathError = _META["MetaPathError"]
read_regular_text = _META["read_regular_text"]
resolve_confined_repo = _META["resolve_confined_repo"]
stage_copy_objects = _META["stage_copy_objects"]
stripped_git_env = _META["stripped_git_env"]
_read_packed_refs = _META["_read_packed_refs"]
_resolve_ref_value = _META["_resolve_ref_value"]
_collect_loose_refs_under = _META["_collect_loose_refs_under"]
_write_staged_ref = _META["_write_staged_ref"]
_resolve_owned_worktree = _META["_resolve_owned_worktree"]
_git = _META["_git"]
_is_landed = _META["_is_landed"]
confined_projects_children = _META["confined_projects_children"]

_ANCHOR_REF_RE = re.compile(r"^refs/fm/anchor/(.+)-([0-9a-f]{4,64})$")
_ARCHIVE_REF_RE = re.compile(r"^refs/heads/archive/(.+)-(?:submitted|pipeline)-[0-9a-f]{8}$")


def _match_task_ref(rname, roid, ident):
    """Match only bin/fm-custody.sh's canonical refs owned by ident."""
    if rname.startswith(f"refs/fm/custody/{ident}/"):
        return True
    m_anc = _ANCHOR_REF_RE.fullmatch(rname)
    if m_anc:
        return m_anc.group(1) == ident and roid.lower().startswith(m_anc.group(2))
    m_arc = _ARCHIVE_REF_RE.fullmatch(rname)
    if m_arc:
        return m_arc.group(1) == ident
    return False


def readonly_custody_check(collector, item, task, allow_forge=True):
    ident = item["id"]
    repo_name = item.get("repo") or collector.home.name
    project_hint = task.get("project") if isinstance(task, dict) else None
    wt_hint = (task or {}).get("paths", {}).get("worktree", {}).get("path") if isinstance(task, dict) else None
    resolved = resolve_confined_repo(collector, repo_name, project_hint, wt_hint)
    if resolved is None:
        return None
    checkout_phys, git_fd, git_phys, git_dev, git_ino = resolved
    try:
        staged_objs = stage_copy_objects(collector, git_fd, git_dev, git_ino)
        with tempfile.TemporaryDirectory(prefix="fm-openloops-git-") as stage_root:
            os.chmod(stage_root, 0o700)
            stage_git = os.path.join(stage_root, "gitdir")
            tmp_objs = os.path.join(stage_root, "tmpobjs")
            os.mkdir(stage_git, 0o700)
            os.mkdir(tmp_objs, 0o700)
            os.mkdir(os.path.join(stage_git, "objects"), 0o700)
            os.mkdir(os.path.join(stage_git, "refs"), 0o700)
            packed = _read_packed_refs(git_fd, stage_root)

            # Validate & stage checkout HEAD (repo/default integrity ONLY, never attributed to orphans).
            co_head_raw = read_regular_text("HEAD", git_fd, limit=_REF_LINE_BYTES).strip()
            wanted = {}
            if co_head_raw.startswith("ref:"):
                co_target = co_head_raw[4:].strip()
                if not _META["_safe_refname"](co_target):
                    raise MetaPathError(f"unsafe checkout HEAD target: {co_target!r}")
                try:
                    _, co_oid = _resolve_ref_value(git_fd, packed, co_target)
                    wanted[co_target] = co_oid
                    _write_staged_ref(stage_git, "HEAD", f"ref: {co_target}")
                except FileNotFoundError as exc:
                    raise MetaPathError(f"missing checkout HEAD target: {co_target!r}") from exc
            elif _OID_RE.fullmatch(co_head_raw):
                _write_staged_ref(stage_git, "HEAD", co_head_raw)
            else:
                raise MetaPathError(f"malformed checkout HEAD: {co_head_raw!r}")

            # Stage refs/remotes/origin/HEAD (if present) and base branches cleanly.
            origin_head_target = None
            try:
                oh_target, oh_oid = _resolve_ref_value(git_fd, packed, "refs/remotes/origin/HEAD")
                if oh_target:
                    if not oh_target.startswith("refs/remotes/origin/"):
                        raise MetaPathError(f"unsafe origin/HEAD target: {oh_target!r}")
                    origin_head_target = oh_target
                    wanted[oh_target] = oh_oid
                    _write_staged_ref(stage_git, "refs/remotes/origin/HEAD", f"ref: {oh_target}")
                else:
                    wanted["refs/remotes/origin/HEAD"] = oh_oid
            except FileNotFoundError:
                pass
            for std_ref in ("refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master"):
                if std_ref not in wanted:
                    try:
                        _, oid = _resolve_ref_value(git_fd, packed, std_ref)
                        wanted[std_ref] = oid
                    except FileNotFoundError:
                        pass

            # Canonical task custody, anchor, and archive refs ONLY.
            loose_task = {}
            _collect_loose_refs_under(git_fd, ["refs", "fm", "custody", ident], loose_task)
            _collect_loose_refs_under(git_fd, ["refs", "fm", "anchor"], loose_task)
            _collect_loose_refs_under(git_fd, ["refs", "heads", "archive"], loose_task)
            task_refs = {}
            merged_refs = dict(packed)
            merged_refs.update(loose_task)
            for rname, roid in merged_refs.items():
                if _match_task_ref(rname, roid, ident):
                    task_refs[rname] = roid
                    wanted[rname] = roid

            # Retained confined worktree HEAD (optional, only if task record exists and passes mutual binding).
            wt_head_path = None
            wt_head_oid = None
            wt_branch = None
            raw_wt = (task or {}).get("paths", {}).get("worktree", {}).get("path") if isinstance(task, dict) else None
            if raw_wt:
                wt_phys, wt_ref, wt_oid = _resolve_owned_worktree(collector, raw_wt, ident, git_fd, git_phys, git_dev, git_ino)
                wt_head_path = wt_phys
                if wt_ref:
                    wt_branch = wt_ref[len("refs/heads/"):] if wt_ref.startswith("refs/heads/") else wt_ref
                    try:
                        _, wt_oid = _resolve_ref_value(git_fd, packed, wt_ref)
                    except FileNotFoundError as exc:
                        raise MetaPathError(f"missing worktree HEAD target: {wt_ref!r}") from exc
                wt_head_oid = wt_oid
                wanted[f"refs/fm/custody-wt/{ident}"] = wt_oid

            with open(os.path.join(stage_git, "config"), "w", encoding="utf-8") as fh:
                fh.write("[core]\n\trepositoryformatversion = 0\n\tbare = false\n")
            if wanted:
                pr_lines = [f"{oid} {ref}\n" for ref, oid in sorted(wanted.items())]
                with open(os.path.join(stage_git, "packed-refs"), "w", encoding="utf-8") as fh:
                    fh.writelines(pr_lines)

            if not task_refs and wt_head_oid is None:
                return None

            env = stripped_git_env(stage_git, tmp_objs, staged_objs)
            mode = (task.get("mode") if isinstance(task, dict) else None) or item.get("mode")
            base_candidates = (
                ([origin_head_target.replace("refs/remotes/origin/", "refs/heads/", 1)] if origin_head_target else [])
                + ["refs/heads/main", "refs/heads/master"]
            ) if mode == "local-only" else (
                ([origin_head_target] if origin_head_target else ["refs/remotes/origin/HEAD"])
                + ["refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master"]
            )
            base_ref = base_commit = base_tree = None
            for cand in dict.fromkeys(base_candidates):
                rv = _git(stage_git, env, "rev-parse", "--verify", "--quiet", cand + "^{commit}")
                if rv.returncode == 0:
                    tv = _git(stage_git, env, "rev-parse", "--verify", "--quiet", cand + "^{tree}")
                    if tv.returncode == 0:
                        base_ref = cand
                        base_commit = rv.stdout.splitlines()[0].strip()
                        base_tree = tv.stdout.splitlines()[0].strip()
                        break
            if base_ref is None:
                raise MetaPathError("default branch is unknown")

            held_refs = [(rname, oid) for rname, oid in sorted(task_refs.items())
                         if not _is_landed(stage_git, env, oid, base_commit, base_tree)]
            wt_unlanded = wt_head_oid is not None and not _is_landed(stage_git, env, wt_head_oid, base_commit, base_tree)
            if not held_refs and not wt_unlanded:
                return None

            pr_urls = {u for u in [item.get("pr_url"), *(item.get("links") or []), (task or {}).get("pr", {}).get("url")]
                       if isinstance(u, str) and u}
            branches = {f"fm/{ident}", ident}
            if wt_branch:
                branches.add(wt_branch)
            if isinstance(task, dict) and isinstance(task.get("branch"), str) and task["branch"]:
                branches.add(task["branch"])
            candidate_prs = []
            seen_urls = set()
            for u in sorted(pr_urls):
                pr_obj = collector.prs.get(u)
                if pr_obj is None and allow_forge:
                    pr_obj = collector.pr_state(u)
                if pr_obj and pr_obj.get("html_url") not in seen_urls:
                    seen_urls.add(pr_obj.get("html_url"))
                    candidate_prs.append(pr_obj)
            for pr_obj in list(collector.prs.values()):
                if not isinstance(pr_obj, dict) or pr_obj.get("html_url") in seen_urls:
                    continue
                if collector.owns_pr(pr_obj) and ((pr_obj.get("head") or {}).get("ref") in branches):
                    seen_urls.add(pr_obj.get("html_url"))
                    candidate_prs.append(pr_obj)

            pr_heads = []
            coverage_note = ""
            for pr_obj in candidate_prs:
                if not (pr_obj.get("merged_at") or pr_obj.get("state") == "open"):
                    continue
                p_sha = (pr_obj.get("head") or {}).get("sha")
                if not p_sha or not _OID_RE.fullmatch(str(p_sha)):
                    continue
                chk = _git(stage_git, env, "rev-parse", "--verify", "--quiet", p_sha + "^{commit}")
                if chk.returncode != 0:
                    collector.missing_heads[ident] = str(p_sha)
                    coverage_note = f"; PR head {str(p_sha)[:8]} is not in this copy, so PR coverage was not applied"
                else:
                    ptree = _git(stage_git, env, "rev-parse", "--verify", "--quiet", p_sha + "^{tree}")
                    if ptree.returncode != 0 or not ptree.stdout.splitlines():
                        raise MetaPathError(f"missing PR head tree for {p_sha}")
                    pr_heads.append((chk.stdout.splitlines()[0].strip(), ptree.stdout.splitlines()[0].strip()))

            def covered_by_prs(tip_oid, commit_list):
                if not pr_heads:
                    return commit_list
                rem = list(commit_list)
                for p_oid, p_tree in pr_heads:
                    if _is_landed(stage_git, env, tip_oid, p_oid, p_tree):
                        return []
                    diff = _git(stage_git, env, "rev-list", "--reverse", "--cherry-pick", "--right-only",
                                "--no-merges", f"{p_oid}...{tip_oid}")
                    if diff.returncode == 0:
                        uncov = set(diff.stdout.splitlines())
                        rem = [c for c in rem if c in uncov]
                return rem

            pending_wt = []
            if wt_unlanded:
                rl = _git(stage_git, env, "rev-list", "--reverse", "--cherry-pick", "--right-only",
                          "--no-merges", f"{base_commit}...{wt_head_oid}")
                raw_wt_commits = rl.stdout.splitlines() if rl.returncode == 0 else [wt_head_oid]
                pending_wt = covered_by_prs(wt_head_oid, raw_wt_commits or [wt_head_oid])

            remaining_held = []
            unlanded_custody_commits = []
            for rname, oid in held_refs:
                rl = _git(stage_git, env, "rev-list", "--reverse", "--cherry-pick", "--right-only",
                          "--no-merges", f"{base_commit}...{oid}")
                raw_c = rl.stdout.splitlines() if rl.returncode == 0 else [oid]
                rem_c = covered_by_prs(oid, raw_c or [oid])
                if rem_c:
                    remaining_held.append((rname, oid))
                    unlanded_custody_commits.extend(rem_c)

            if not pending_wt and not remaining_held:
                return None

            listed = list(dict.fromkeys(pending_wt + unlanded_custody_commits + [oid for _, oid in remaining_held]))
            ct_done = _git(stage_git, env, "show", "-s", "--format=%ct", *listed)
            epochs = [int(x) for x in ct_done.stdout.splitlines() if x.strip().isdigit()]
            oldest = min(epochs) if epochs else None
            newest_oid = (pending_wt or listed)[-1]
            sub_done = _git(stage_git, env, "show", "-s", "--format=%s", newest_oid)
            title = sub_done.stdout.splitlines()[0].strip() if sub_done.stdout else ""
            if pending_wt:
                evidence = f"{len(pending_wt)} commit(s) not on {base_ref}{coverage_note}; newest: {title}"
            else:
                evidence = f"{len(remaining_held)} custody tip(s) not on {base_ref}{coverage_note}; newest: {title}"
            if remaining_held:
                evidence += f"; held in custody by {len(remaining_held)} ref(s)"
            custody_fp = hashlib.sha256(
                json.dumps("\n".join(sorted(f"{r} {s}" for r, s in task_refs.items())), sort_keys=True).encode()
            ).hexdigest()
            commits_fp = hashlib.sha256(json.dumps(listed, sort_keys=True).encode()).hexdigest()
            source = {
                "home": collector._roots.get("home_phys") or str(collector.home),
                "state": collector._roots.get("state_phys") or str(collector.state),
                "data": collector._roots.get("data_phys") or str(collector.data),
                "config": str(collector.config),
                "task": ident,
                "generation": None,
                "kind": "commits",
                "worktree": wt_head_path or checkout_phys,
                "head": wt_head_oid,
                "copy_path": raw_wt,
                "copy_present": bool(wt_head_oid),
                "mode": mode,
                "base": base_ref,
                "base_commit": base_commit,
                "commits": commits_fp,
                "custody": custody_fp,
            }
            return {"oldest": oldest, "evidence": evidence, "source": source}
    finally:
        os.close(git_fd)


def confined_repo_slugs(collector, gh_pr_re, gh_origin_re, is_local_fn, src_errors):
    paths = {t["project"] for t in collector.tasks
             if t.get("project") and t.get("id") not in collector.invalid_meta_subjects}
    if collector._roots.get("projects_err"):
        collector.degraded.append(f"projects inventory: {collector._roots['projects_err']}")
    if not collector.lane:
        hfd = collector._roots.get("home_fd")
        if hfd is not None:
            try:
                os.lstat(".git", dir_fd=hfd)
                paths.add(collector._roots["home_phys"])
            except OSError:
                pass
        children, proj_err = confined_projects_children(collector._roots.get("projects_fd"))
        paths |= {p for _, p in children}
        for p, err in proj_err:
            collector.degraded.append(f"project origin {p}: {err}")
    invalid_paths = {}
    for record, task in collector._invalid_ship_targets:
        try:
            res = resolve_confined_repo(collector, record.get("repo") or collector.home.name)
            if res is not None:
                cphys, gfd, _, _, _ = res
                os.close(gfd)
                paths.add(cphys)
                invalid_paths.setdefault(cphys, set()).add(record["id"])
                if isinstance(task, dict) and isinstance(task.get("branch"), str) and task["branch"]:
                    invalid_paths[cphys].add(task["branch"])
        except src_errors:
            pass
    slugs = set()
    for url in collector.owned_urls:
        m = gh_pr_re.fullmatch(url)
        if m:
            slugs.add(m[1])
    for task in collector.tasks:
        url = task["pr"].get("url")
        if not url:
            continue
        m = gh_pr_re.fullmatch(url)
        if m:
            slugs.add(m[1])
        else:
            collector.pr_state(url)
    for path in sorted(paths):
        origin = collector.source("project origin " + path, collector.repo_origin, path)
        if not origin:
            continue
        m = gh_origin_re.fullmatch(origin)
        if m:
            slugs.add(m[1])
            collector.owned_branches.update(
                (m[1].casefold(), t["branch"]) for t in collector.tasks
                if t.get("project") == path and t.get("branch") and t.get("id") not in collector.invalid_meta_subjects)
            for ident in invalid_paths.get(path, ()):
                collector.owned_branches.add((m[1].casefold(), ident if "/" in ident else f"fm/{ident}"))
        elif is_local_fn(origin):
            collector.add("coverage", "no forge coverage: " + Path(path).name,
                          "none: this project's origin is a local path, so it has no forge pull requests to collect",
                          None, evidence=f"{path}: local origin {origin}", informational=True)
        else:
            collector.add("coverage", "no forge coverage: " + Path(path).name,
                          "none: this project's origin is not GitHub, so its pull requests are outside this ledger's scope",
                          None, evidence=f"{path}: unsupported non-GitHub origin {origin}", informational=True)
    return sorted(slugs)
