#!/usr/bin/env python3
from __future__ import annotations
"""fm_pr_merge_stacked.py - stacked PR discovery, journal persistence, and git plumbing restack helpers.

Invoked by bin/fm-pr-merge-stacked-lib.sh via subcommands:
  verify-rewrite | discover-bfs | write-journal | prewave-probe |
  restack-step | finalize-node | post-merge-state | mark-post-merge |
  mark-unmatched-manual
"""

import json
import os
import subprocess
import sys
import tempfile

GQL_OPEN_CHILDREN = (
    "query($owner:String!,$repo:String!,$base:String!,$endCursor:String){"
    "repository(owner:$owner,name:$repo){"
    "pullRequests(states:[OPEN],baseRefName:$base,first:100,after:$endCursor,"
    "orderBy:{field:CREATED_AT,direction:ASC}){"
    "totalCount pageInfo{hasNextPage endCursor} "
    "nodes{id number url headRefName headRefOid baseRefName isCrossRepository "
    "headRepositoryOwner{login} headRepository{name}}}}}"
)


def atomic_save(path: str, data: dict) -> None:
    pdir = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".stacked-restack.tmp.", dir=pdir)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def probe_pr(pr_url: str) -> dict | None:
    p = subprocess.run(
        ["gh", "pr", "view", pr_url, "--json", "state,headRefOid,baseRefName,isCrossRepository"],
        capture_output=True, text=True,
    )
    if p.returncode != 0 or not p.stdout.strip():
        return None
    try:
        obj = json.loads(p.stdout)
        return obj if isinstance(obj, dict) else None
    except ValueError:
        return None


def probe_remote_branch(repo: str, v_push_url: str, branch: str) -> tuple[bool, str]:
    p = subprocess.run(["git", "-C", repo, "ls-remote", "--heads", v_push_url, f"refs/heads/{branch}"], capture_output=True, text=True)
    if p.returncode != 0:
        return False, ""
    for line in p.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[1] == f"refs/heads/{branch}":
            return True, parts[0]
    return True, ""


def ensure_commit_local(repo: str, v_remote: str, sha: str, branch: str, num: int | None = None) -> bool:
    if not sha:
        return False
    chk = subprocess.run(["git", "-C", repo, "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True)
    if chk.returncode == 0:
        return True
    refs: list[str] = []
    if num is not None:
        refs.append(f"refs/pull/{num}/head")
    refs.extend([f"refs/heads/{branch}", sha])
    for ref in refs:
        subprocess.run(["git", "-C", repo, "fetch", "--no-tags", v_remote, ref], capture_output=True)
        chk = subprocess.run(["git", "-C", repo, "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True)
        if chk.returncode == 0:
            return True
    return False


def hold_commits(custody_sh: str, repo: str, hold_task: str, *shas: str) -> bool:
    valid = [s for s in shas if s]
    if not valid:
        return True
    p = subprocess.run([custody_sh, "hold", repo, hold_task, *valid], capture_output=True)
    return p.returncode == 0


def checkpoint2_retarget(
    pr_owner: str, pr_repo: str, pr_num: int, node: dict,
    parent_pr: int, expected_old_base: str, intended_base: str,
) -> tuple[str, str]:
    if parent_pr != pr_num:
        return "ok", ""
    p2 = probe_pr(node["url"])
    if p2 is None:
        return "retry", "Checkpoint 2 gh pr view failed after branch push; retry to complete base retarget"
    live_base2 = p2.get("baseRefName") or ""
    if live_base2 == expected_old_base:
        ed = subprocess.run(
            ["gh", "pr", "edit", str(node["number"]), "--repo", f"{pr_owner}/{pr_repo}", "--base", intended_base],
            capture_output=True, text=True,
        )
        if ed.returncode != 0:
            return "retry", f"gh pr edit --base {intended_base} failed after branch push: {ed.stderr.strip()}"
        return "ok", ""
    if live_base2 == intended_base:
        return "ok", ""
    return "manual", f"Checkpoint 2 detected concurrent base retarget to '{live_base2}' (expected '{expected_old_base}' or '{intended_base}')"


def cmd_verify_rewrite(argv: list[str]) -> int:
    repo, raw_fetch, raw_push = argv[0], argv[1], argv[2]
    p = subprocess.run(
        ["git", "-C", repo, "config", "--null", "--get-regexp", r"^url\..*\.(insteadof|pushinsteadof)$"],
        capture_output=True,
    )
    if p.returncode >= 2:
        return 1
    if p.returncode == 0:
        for rec in p.stdout.split(b"\x00"):
            if not rec or b"\n" not in rec:
                continue
            _, val_b = rec.split(b"\n", 1)
            val = val_b.decode("utf-8", errors="surrogateescape")
            if val and (raw_fetch.startswith(val) or raw_push.startswith(val)):
                return 1
    return 0


def cmd_discover_bfs(argv: list[str]) -> int:
    owner, repo, pr_num_s, parent_head_ref, parent_head_sha, parent_base_ref = argv[:6]
    pr_num = int(pr_num_s)
    base_repo_lc = f"{owner}/{repo}".lower()

    def list_open_children(q_base: str) -> list[dict]:
        p = subprocess.run(
            ["gh", "api", "graphql", "--paginate", "-f", f"query={GQL_OPEN_CHILDREN}",
             "-F", f"owner={owner}", "-F", f"repo={repo}", "-F", f"base={q_base}"],
            capture_output=True, text=True,
        )
        if p.returncode != 0:
            raise RuntimeError(f"GraphQL query failed for base {q_base}: {p.stderr.strip()}")
        dec = json.JSONDecoder()
        raw = p.stdout.strip()
        idx = 0
        pages = []
        while idx < len(raw):
            while idx < len(raw) and raw[idx].isspace():
                idx += 1
            if idx >= len(raw):
                break
            obj, end = dec.raw_decode(raw, idx)
            pages.append(obj)
            idx = end
        if not pages:
            raise RuntimeError(f"empty GraphQL response for base {q_base}")
        pr_pages = []
        for pg in pages:
            if not isinstance(pg, dict):
                raise RuntimeError("non-object GraphQL page")
            errs = pg.get("errors")
            if errs:
                raise RuntimeError(f"GraphQL errors: {errs}")
            pr_conn = (((pg.get("data") or {}).get("repository") or {}).get("pullRequests"))
            if not isinstance(pr_conn, dict):
                raise RuntimeError("missing data.repository.pullRequests")
            tc = pr_conn.get("totalCount")
            if not (isinstance(tc, int) and not isinstance(tc, bool) and tc >= 0):
                raise RuntimeError("invalid totalCount")
            pi = pr_conn.get("pageInfo")
            nodes = pr_conn.get("nodes")
            if not isinstance(pi, dict) or not isinstance(pi.get("hasNextPage"), bool) or not isinstance(nodes, list):
                raise RuntimeError("invalid pageInfo or nodes")
            pr_pages.append(pr_conn)
        if len({c["totalCount"] for c in pr_pages}) != 1:
            raise RuntimeError("totalCount shifted mid-pagination")
        if pr_pages[-1]["pageInfo"]["hasNextPage"] is not False:
            raise RuntimeError("final GraphQL page still has hasNextPage=true")
        for c in pr_pages[:-1]:
            if c["pageInfo"]["hasNextPage"] is not True:
                raise RuntimeError("non-final page has hasNextPage=false")
            cur = c["pageInfo"].get("endCursor")
            if not isinstance(cur, str) or not cur:
                raise RuntimeError("non-final page missing endCursor")
        nodes = [n for c in pr_pages for n in c["nodes"]]
        if len(nodes) != pr_pages[0]["totalCount"]:
            raise RuntimeError(f"node count {len(nodes)} != totalCount {pr_pages[0]['totalCount']}")
        seen_ids = set()
        for n in nodes:
            if not isinstance(n, dict):
                raise RuntimeError("non-object PR node")
            nid = n.get("id")
            num = n.get("number")
            if not isinstance(nid, str) or not nid or nid in seen_ids:
                raise RuntimeError("invalid or duplicate PR id")
            seen_ids.add(nid)
            if not (isinstance(num, int) and not isinstance(num, bool) and num > 0):
                raise RuntimeError("invalid PR number")
            for k in ("url", "headRefName", "headRefOid", "baseRefName"):
                if not isinstance(n.get(k), str) or not n[k]:
                    raise RuntimeError(f"missing {k} on PR #{num}")
            if not isinstance(n.get("isCrossRepository"), bool):
                raise RuntimeError(f"invalid isCrossRepository on PR #{num}")
        return nodes

    def discover_bfs() -> list[dict]:
        queue = [(pr_num, parent_head_ref, parent_head_sha)]
        visited_prs = {pr_num}
        visited_bases = set()
        snaps = []
        while queue:
            p_pr, p_branch, p_sha = queue.pop(0)
            if p_branch in visited_bases:
                continue
            visited_bases.add(p_branch)
            children = list_open_children(p_branch)
            for n in children:
                c_num = n["number"]
                if c_num in visited_prs:
                    continue
                visited_prs.add(c_num)
                h_own = (n.get("headRepositoryOwner") or {}).get("login") or ""
                h_rep = (n.get("headRepository") or {}).get("name") or ""
                h_slug = f"{h_own}/{h_rep}".lower() if h_own and h_rep else ""
                cross_repo = bool(n["isCrossRepository"]) or (bool(h_slug) and h_slug != base_repo_lc)
                intended_base = parent_base_ref if p_pr == pr_num else p_branch
                snaps.append({
                    "number": c_num,
                    "url": n["url"],
                    "branch": n["headRefName"],
                    "old_sha": n["headRefOid"],
                    "parent_pr": p_pr,
                    "parent_old_sha": p_sha,
                    "expected_old_base": p_branch,
                    "intended_base": intended_base,
                    "cross_repo": cross_repo,
                })
                if not cross_repo:
                    queue.append((c_num, n["headRefName"], n["headRefOid"]))
        snaps.sort(key=lambda s: (s["number"], s["parent_pr"], s["old_sha"], s["expected_old_base"]))
        return snaps

    def canonical(snaps: list[dict]) -> list[tuple]:
        return [
            (s["number"], s["branch"], s["old_sha"], s["parent_pr"],
             s["parent_old_sha"], s["expected_old_base"], s["intended_base"], s["cross_repo"])
            for s in snaps
        ]

    try:
        p1 = discover_bfs()
        p2 = discover_bfs()
        if canonical(p1) != canonical(p2):
            p3 = discover_bfs()
            if canonical(p2) != canonical(p3):
                print("error: open stacked child PR set did not stabilize across quiescence reads", file=sys.stderr)
                return 1
            final = p3
        else:
            final = p2
    except Exception as exc:
        print(f"error: failed to enumerate open stacked children: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(final))
    return 0


def cmd_write_journal(argv: list[str]) -> int:
    (jpath, task_id, taskless_s, pr_url, merge_auth, project_repo, v_remote,
     v_push_url, pr_owner, pr_repo, pr_num_s, parent_head, parent_base, disc_s) = argv[:14]
    taskless = (taskless_s == "true")
    pr_num = int(pr_num_s)
    discovered = json.loads(disc_s)
    attempt_key = f"{parent_head}:{parent_base}"

    journal = {}
    if os.path.isfile(jpath) and not os.path.islink(jpath):
        with open(jpath, "r", encoding="utf-8") as fh:
            journal = json.load(fh)
        if not isinstance(journal, dict):
            print("error: existing stacked restack journal is not a JSON object", file=sys.stderr)
            return 1

    attempts = journal.get("attempts") if isinstance(journal.get("attempts"), dict) else {}
    attempt = attempts.get(attempt_key)
    if not isinstance(attempt, dict):
        attempt = {"parent_head": parent_head, "parent_head_sha": parent_head, "target_base": parent_base, "descendants": {}}
    descendants = attempt.get("descendants") if isinstance(attempt.get("descendants"), dict) else {}

    for item in discovered:
        key = str(item["number"])
        node = descendants.get(key)
        snap = {
            "old_sha": item["old_sha"], "parent_pr": item["parent_pr"],
            "parent_old_sha": item["parent_old_sha"], "expected_old_base": item["expected_old_base"],
            "intended_base": item["intended_base"], "cross_repo": bool(item["cross_repo"]),
        }
        if not isinstance(node, dict):
            node = {
                "number": item["number"], "url": item["url"], "branch": item["branch"],
                "status": "pending", "known_snapshots": [snap], "intended_new_sha": "",
                "restack_base_sha": "", "replayed_old_sha": "", "active_parent_pr": None,
                "active_expected_old_base": "", "active_intended_base": "", "new_sha": "", "manual_reason": "",
            }
        else:
            node["url"], node["branch"] = item["url"], item["branch"]
            snaps = node.get("known_snapshots") if isinstance(node.get("known_snapshots"), list) else []
            if snap not in snaps:
                snaps.append(snap)
            node["known_snapshots"] = snaps
        descendants[key] = node

    attempt["descendants"] = descendants
    attempts[attempt_key] = attempt
    prev_pm = journal.get("post_merge") if isinstance(journal.get("post_merge"), dict) else {}
    raw_orc = prev_pm.get("outcome_rc", 0)
    post_merge = {
        "outcome_reported": bool(prev_pm.get("outcome_reported", False)),
        "outcome_rc": raw_orc if (isinstance(raw_orc, int) and not isinstance(raw_orc, bool)) else 0,
        "close_items_done": bool(prev_pm.get("close_items_done", taskless)),
        "prune_armed": bool(prev_pm.get("prune_armed", taskless)),
    }
    atomic_save(jpath, {
        "schema": "fm-stacked-restack.v1", "task_id": task_id, "taskless": taskless,
        "pr_url": pr_url, "pr_owner": pr_owner, "pr_repo": pr_repo, "pr_number": pr_num,
        "merge_authority": merge_auth or journal.get("merge_authority", ""),
        "project_repo": project_repo, "verified_remote": v_remote,
        "verified_push_url": v_push_url, "attempts": attempts, "post_merge": post_merge,
    })
    return 0


def cmd_prewave_probe(argv: list[str]) -> int:
    (jpath, landed_key, fresh_base_sha, repo, v_remote, v_push_url,
     _pr_owner, _pr_repo, pr_num_s, custody_sh, hold_task, ready_file) = argv[:12]
    pr_num = int(pr_num_s)

    with open(jpath, "r", encoding="utf-8") as fh:
        journal = json.load(fh)
    attempt = journal["attempts"][landed_key]
    descendants = attempt["descendants"]
    landed_head = attempt.get("parent_head") or attempt.get("parent_head_sha") or landed_key.split(":", 1)[0]

    ready_parents = {str(pr_num): {"old_sha": landed_head, "new_sha": fresh_base_sha}}
    live_cache = {}
    retry_errors: list[str] = []
    dirty = False

    for key in sorted(descendants.keys(), key=lambda k: int(k)):
        node = descendants[key]
        st = node.get("status", "pending")
        if st not in ("restacked", "pending"):
            continue
        pr_info = probe_pr(node["url"])
        sha_ok, live_sha = probe_remote_branch(repo, v_push_url, node["branch"])
        live_state = (pr_info.get("state") or "").upper() if pr_info else ""
        live_base = (pr_info.get("baseRefName") or "") if pr_info else ""
        live_cross = bool(pr_info.get("isCrossRepository")) if pr_info and isinstance(pr_info.get("isCrossRepository"), bool) else False
        live_cache[key] = {
            "state": live_state, "base": live_base, "cross": live_cross, "sha": live_sha,
            "head_oid": (pr_info.get("headRefOid") or "") if pr_info else "",
            "pr_ok": pr_info is not None, "sha_ok": sha_ok,
        }
        if st == "restacked":
            new_sha, replayed_old, exp_base = node.get("new_sha") or "", node.get("replayed_old_sha") or "", node.get("active_intended_base") or ""
            if pr_info is None or not sha_ok:
                retry_errors.append(f"{node['url']}: transient failure probing restacked parent")
            elif live_state == "OPEN" and live_base == exp_base and live_sha == new_sha and new_sha and replayed_old:
                if ensure_commit_local(repo, v_remote, new_sha, node["branch"]) and hold_commits(custody_sh, repo, hold_task, new_sha):
                    ready_parents[key] = {"old_sha": replayed_old, "new_sha": new_sha}
                else:
                    retry_errors.append(f"{node['url']}: transient fetch/custody failure for restacked parent {new_sha}")
        elif st == "pending" and pr_info is not None and live_state != "OPEN":
            node["status"] = "closed"
            dirty = True

    if dirty:
        atomic_save(jpath, journal)
    with open(ready_file, "w", encoding="utf-8") as fh:
        json.dump({"ready_parents": ready_parents, "live_cache": live_cache, "retry_errors": retry_errors}, fh)
    return 0


def cmd_restack_step(argv: list[str]) -> int:
    (jpath, landed_key, repo, v_remote, v_push_url,
     pr_owner, pr_repo, pr_num_s, custody_sh, hold_task, ready_file) = argv[:11]
    pr_num = int(pr_num_s)

    with open(jpath, "r", encoding="utf-8") as fh:
        journal = json.load(fh)
    with open(ready_file, "r", encoding="utf-8") as fh:
        rstate = json.load(fh)

    attempt = journal["attempts"][landed_key]
    descendants = attempt["descendants"]
    ready_parents = rstate["ready_parents"]
    live_cache = rstate["live_cache"]
    retry_errors: list[str] = list(rstate.get("retry_errors") or [])

    def mark_manual(node: dict, reason: str) -> None:
        node["status"] = "manual"
        node["manual_reason"] = reason
        atomic_save(jpath, journal)
        print(f"actionable: stacked-child-restack: {node['url']} ({reason})", file=sys.stderr)

    progress = False
    for key in sorted(descendants.keys(), key=lambda k: int(k)):
        node = descendants[key]
        if node.get("status") != "pending":
            continue
        lc = live_cache.get(key) or {}
        if not lc.get("pr_ok"):
            retry_errors.append(f"{node['url']}: live PR metadata unreadable during restack; retry to continue")
            continue
        if lc.get("state") != "OPEN":
            node["status"] = "closed"
            atomic_save(jpath, journal)
            progress = True
            continue
        live_cross = bool(lc.get("cross"))
        if not live_cross and not lc.get("sha_ok"):
            retry_errors.append(f"{node['url']}: remote branch read failed during restack; retry to continue")
            continue
        live_sha = (lc.get("head_oid") or lc.get("sha") or "") if live_cross else (lc.get("sha") or "")
        live_base = lc.get("base") or ""

        # 1) Crash-after-push completion path.
        intended_sha = node.get("intended_new_sha") or ""
        active_parent = node.get("active_parent_pr")
        if intended_sha and live_sha == intended_sha and active_parent is not None and str(active_parent) in ready_parents:
            if not ensure_commit_local(repo, v_remote, intended_sha, node["branch"], node["number"]) \
                    or not hold_commits(custody_sh, repo, hold_task, intended_sha):
                retry_errors.append(f"{node['url']}: transient fetch/hold failure for pushed commit {intended_sha}")
                continue
            st2, err2 = checkpoint2_retarget(
                pr_owner, pr_repo, pr_num, node, int(active_parent),
                node.get("active_expected_old_base") or "", node.get("active_intended_base") or "",
            )
            if st2 == "retry":
                print(f"error: {node['url']}: {err2}", file=sys.stderr)
                return 1
            if st2 != "ok":
                mark_manual(node, err2)
                progress = True
                continue
            print(f"FINALIZE\t{key}\t{node['url']}\t{intended_sha}\t{node.get('replayed_old_sha') or ''}")
            return 0

        # 2) Compatible snapshot matching against ready_parents.
        matches = []
        for snap in node.get("known_snapshots") or []:
            p_key = str(snap.get("parent_pr"))
            if p_key not in ready_parents or snap.get("old_sha") != live_sha:
                continue
            if live_base not in (snap.get("expected_old_base"), snap.get("intended_base")):
                continue
            if snap.get("parent_old_sha") != ready_parents[p_key]["old_sha"]:
                continue
            matches.append(snap)

        if not matches:
            continue

        distinct_deps = {(m["parent_pr"], m["intended_base"]) for m in matches}
        if len(distinct_deps) > 1:
            mark_manual(node, "ambiguous ready parent snapshots across retries")
            progress = True
            continue

        snap = matches[0]
        p_key = str(snap["parent_pr"])

        def revalidate_ready_parent(parent_k: str) -> tuple[str, str]:
            if int(parent_k) == pr_num:
                return ("ok", "")
            p_node = descendants.get(parent_k)
            if not isinstance(p_node, dict) or parent_k not in ready_parents:
                return ("moved", f"parent PR #{parent_k} is no longer ready")
            p_info = probe_pr(p_node["url"])
            p_sha_ok, p_sha = probe_remote_branch(repo, v_push_url, p_node["branch"])
            if p_info is None or not p_sha_ok:
                return ("retry", f"could not revalidate live parent PR #{parent_k}")
            p_state = (p_info.get("state") or "").upper()
            p_base = p_info.get("baseRefName") or ""
            exp_p_base = p_node.get("active_intended_base") or ""
            exp_p_sha = ready_parents[parent_k]["new_sha"]
            if p_state != "OPEN" or p_base != exp_p_base or p_sha != exp_p_sha:
                ready_parents.pop(parent_k, None)
                with open(ready_file, "w", encoding="utf-8") as rfh:
                    json.dump(rstate, rfh)
                return ("moved", f"parent PR #{parent_k} moved, retargeted, or closed after restack")
            return ("ok", "")

        pst, perr = revalidate_ready_parent(p_key)
        if pst == "retry":
            print(f"error: {node['url']}: {perr}", file=sys.stderr)
            return 1
        if pst != "ok":
            mark_manual(node, perr)
            progress = True
            continue

        # Cross-repository fork child: retarget depth-1 base if needed, never push.
        if snap.get("cross_repo") or live_cross:
            if int(snap["parent_pr"]) == pr_num:
                st_fk, err_fk = checkpoint2_retarget(pr_owner, pr_repo, pr_num, node, int(snap["parent_pr"]), snap["expected_old_base"], snap["intended_base"])
                if st_fk == "retry":
                    print(f"error: {node['url']}: {err_fk}", file=sys.stderr)
                    return 1
                if st_fk != "ok":
                    mark_manual(node, f"cross-repository fork child PR requires manual restack ({err_fk})")
                    progress = True
                    continue
            mark_manual(node, "cross-repository fork child PR requires manual restack")
            progress = True
            continue

        # Same-repository child: pure git plumbing replay.
        base_for_child = node["restack_base_sha"] if (node.get("restack_base_sha") and node.get("replayed_old_sha") == snap["old_sha"]) else ready_parents[p_key]["new_sha"]
        if not ensure_commit_local(repo, v_remote, snap["parent_old_sha"], snap["expected_old_base"], int(snap["parent_pr"])) \
                or not ensure_commit_local(repo, v_remote, snap["old_sha"], node["branch"], node["number"]) \
                or not ensure_commit_local(repo, v_remote, base_for_child, snap["intended_base"], int(snap["parent_pr"])):
            retry_errors.append(f"{node['url']}: transient fetch failure for required ancestor or base commit")
            continue

        anc = subprocess.run(
            ["git", "-C", repo, "merge-base", "--is-ancestor", snap["parent_old_sha"], snap["old_sha"]],
            capture_output=True,
        )
        if anc.returncode != 0:
            mark_manual(node, f"parent tip {snap['parent_old_sha']} is not an ancestor of child tip {snap['old_sha']}")
            progress = True
            continue

        rev = subprocess.run(
            ["git", "-C", repo, "rev-list", "--reverse", f"{snap['parent_old_sha']}..{snap['old_sha']}"],
            capture_output=True, text=True,
        )
        delta = [ln.strip() for ln in rev.stdout.splitlines() if ln.strip()]
        if rev.returncode != 0 or not delta:
            mark_manual(node, "no linear delta commits found beyond parent tip")
            progress = True
            continue

        cfg_un = subprocess.run(["git", "-C", repo, "config", "user.name"], capture_output=True, text=True).stdout.strip()
        cfg_ue = subprocess.run(["git", "-C", repo, "config", "user.email"], capture_output=True, text=True).stdout.strip()
        cur = base_for_child
        replay_err = ""
        for c in delta:
            pp = subprocess.run(["git", "-C", repo, "rev-list", "--parents", "-n", "1", c], capture_output=True, text=True)
            toks = pp.stdout.strip().split()
            if pp.returncode != 0 or len(toks) != 2:
                replay_err = f"non-linear or merge commit {c} cannot be auto-replayed"
                break
            p1 = toks[1]
            mt = subprocess.run(
                ["git", "-C", repo, "merge-tree", "--write-tree", f"--merge-base={p1}", cur, c],
                capture_output=True, text=True,
            )
            if mt.returncode != 0:
                replay_err = f"semantic conflict replaying commit {c}"
                break
            new_tree = mt.stdout.splitlines()[0].strip() if mt.stdout.splitlines() else ""
            if not new_tree:
                replay_err = f"merge-tree returned empty tree for commit {c}"
                break
            meta_p = subprocess.run(
                ["git", "-C", repo, "log", "-1", "--format=%an%x00%ae%x00%aI", c],
                capture_output=True, text=True,
            )
            msg_p = subprocess.run(["git", "-C", repo, "log", "-1", "--format=%B", c], capture_output=True)
            if meta_p.returncode != 0 or msg_p.returncode != 0:
                replay_err = f"could not read commit metadata for {c}"
                break
            an, ae, ad = (meta_p.stdout.split("\x00") + ["", "", ""])[:3]
            cenv = os.environ.copy()
            cenv["GIT_AUTHOR_NAME"] = an
            cenv["GIT_AUTHOR_EMAIL"] = ae
            cenv["GIT_AUTHOR_DATE"] = ad
            cenv["GIT_COMMITTER_NAME"] = cfg_un or an or "Firstmate Restack"
            cenv["GIT_COMMITTER_EMAIL"] = cfg_ue or ae or "restack@firstmate.invalid"
            ct = subprocess.run(
                ["git", "-C", repo, "commit-tree", new_tree, "-p", cur],
                input=msg_p.stdout, capture_output=True, env=cenv,
            )
            if ct.returncode != 0 or not ct.stdout.strip():
                replay_err = f"git commit-tree failed for {c}"
                break
            cur = ct.stdout.decode("utf-8").strip()

        if replay_err:
            mark_manual(node, replay_err)
            progress = True
            continue

        if not hold_commits(custody_sh, repo, hold_task, cur, base_for_child):
            mark_manual(node, f"failed to pin custody hold for restacked tip {cur}")
            progress = True
            continue

        # Write-ahead persist intended_new_sha and restack_base_sha BEFORE push.
        node["intended_new_sha"] = cur
        node["restack_base_sha"] = base_for_child
        node["replayed_old_sha"] = snap["old_sha"]
        node["active_parent_pr"] = int(snap["parent_pr"])
        node["active_expected_old_base"] = snap["expected_old_base"]
        node["active_intended_base"] = snap["intended_base"]
        atomic_save(jpath, journal)

        # Checkpoint 1: re-verify live child PR state & base AND live parent tip immediately before push.
        pst1, perr1 = revalidate_ready_parent(p_key)
        if pst1 == "retry":
            print(f"error: {node['url']}: {perr1}", file=sys.stderr)
            return 1
        if pst1 != "ok":
            mark_manual(node, perr1)
            progress = True
            continue
        p1 = probe_pr(node["url"])
        if p1 is None:
            print(f"error: {node['url']}: Checkpoint 1 gh pr view failed before push; retry to continue", file=sys.stderr)
            return 1
        if ((p1.get("state") or "").upper() != "OPEN" or bool(p1.get("isCrossRepository"))
                or (p1.get("baseRefName") or "") not in (snap["expected_old_base"], snap["intended_base"])):
            mark_manual(node, "Checkpoint 1 detected concurrent PR state or base change before push")
            progress = True
            continue

        push = subprocess.run(
            ["git", "-C", repo, "push", v_push_url,
             f"{cur}:refs/heads/{node['branch']}",
             f"--force-with-lease=refs/heads/{node['branch']}:{snap['old_sha']}"],
            capture_output=True, text=True,
        )
        if push.returncode != 0:
            chk_ok, chk_sha = probe_remote_branch(repo, v_push_url, node["branch"])
            if not (chk_ok and chk_sha == cur):
                if not chk_ok or chk_sha == snap["old_sha"]:
                    print(f"error: {node['url']}: transient git push failure ({push.stderr.strip()}); retry to continue", file=sys.stderr)
                    return 1
                mark_manual(node, f"git push --force-with-lease failed: {push.stderr.strip()}")
                progress = True
                continue

        # Checkpoint 2: re-verify base immediately before depth-1 gh pr edit.
        st2, err2 = checkpoint2_retarget(
            pr_owner, pr_repo, pr_num, node, int(snap["parent_pr"]),
            snap["expected_old_base"], snap["intended_base"],
        )
        if st2 == "retry":
            print(f"error: {node['url']}: {err2}", file=sys.stderr)
            return 1
        if st2 != "ok":
            mark_manual(node, err2)
            progress = True
            continue

        print(f"FINALIZE\t{key}\t{node['url']}\t{cur}\t{snap['old_sha']}")
        return 0

    if progress:
        print("CONTINUE")
        return 0
    if retry_errors:
        print(f"error: {retry_errors[0]}", file=sys.stderr)
        return 1

    # Zero progress in a full wave: every remaining pending node settles to manual.
    for key in sorted(descendants.keys(), key=lambda k: int(k)):
        node = descendants[key]
        if node.get("status") == "pending":
            mark_manual(node, "no ready parent snapshot matched live child state (concurrent push, moved parent, retarget, or cycle)")
    print("DONE")
    return 0


def cmd_finalize_node(argv: list[str]) -> int:
    jpath, landed_key, ready_file, key, new_sha, old_sha = argv[:6]
    with open(jpath, "r", encoding="utf-8") as fh:
        journal = json.load(fh)
    node = journal["attempts"][landed_key]["descendants"][key]
    node["status"] = "restacked"
    node["new_sha"] = new_sha
    atomic_save(jpath, journal)
    with open(ready_file, "r", encoding="utf-8") as fh:
        rstate = json.load(fh)
    rstate["ready_parents"][key] = {"old_sha": old_sha, "new_sha": new_sha}
    with open(ready_file, "w", encoding="utf-8") as fh:
        json.dump(rstate, fh)
    return 0


def cmd_post_merge_state(argv: list[str]) -> int:
    jpath, landed_key = argv[0], argv[1]
    with open(jpath, "r", encoding="utf-8") as fh:
        j = json.load(fh)
    pm = j.get("post_merge") or {}
    attempts = j.get("attempts") or {}
    if landed_key and landed_key in attempts:
        desc = (attempts[landed_key] or {}).get("descendants") or {}
        pending = sum(1 for n in desc.values() if isinstance(n, dict) and n.get("status") == "pending")
    else:
        pending = sum(
            1
            for a in attempts.values() if isinstance(a, dict)
            for n in ((a.get("descendants") or {}).values())
            if isinstance(n, dict) and n.get("status") == "pending"
        )
    orc = pm.get("outcome_rc", 0)
    if not (isinstance(orc, int) and not isinstance(orc, bool)):
        orc = 0
    print(f"{'true' if pm.get('outcome_reported') else 'false'}\t{'true' if pm.get('close_items_done') else 'false'}\t{pending}\t{orc}")
    return 0


def cmd_mark_post_merge(argv: list[str]) -> int:
    jpath, field = argv[0], argv[1]
    with open(jpath, "r", encoding="utf-8") as fh:
        j = json.load(fh)
    pm = j.setdefault("post_merge", {})
    if field == "outcome_reported":
        pm["outcome_reported"] = True
        pm["outcome_rc"] = int(argv[2])
    elif field in ("close_items_done", "prune_armed"):
        pm[field] = True
    else:
        print(f"error: unknown post_merge field '{field}'", file=sys.stderr)
        return 2
    atomic_save(jpath, j)
    return 0


def cmd_mark_unmatched_manual(argv: list[str]) -> int:
    jpath, lhead, lbase = argv[0], argv[1], argv[2]
    reason = f"parent PR merged into {lbase} without a matching ({lhead}, {lbase}) snapshot"
    with open(jpath, "r", encoding="utf-8") as fh:
        j = json.load(fh)
    for att in (j.get("attempts") or {}).values():
        if not isinstance(att, dict):
            continue
        for node in (att.get("descendants") or {}).values():
            if isinstance(node, dict) and node.get("status") == "pending":
                node["status"] = "manual"
                node["manual_reason"] = reason
                print(f"actionable: stacked-child-restack: {node.get('url', '')} ({reason})", file=sys.stderr)
    atomic_save(jpath, j)
    return 0


SUBCOMMANDS = {
    "verify-rewrite": cmd_verify_rewrite,
    "discover-bfs": cmd_discover_bfs,
    "write-journal": cmd_write_journal,
    "prewave-probe": cmd_prewave_probe,
    "restack-step": cmd_restack_step,
    "finalize-node": cmd_finalize_node,
    "post-merge-state": cmd_post_merge_state,
    "mark-post-merge": cmd_mark_post_merge,
    "mark-unmatched-manual": cmd_mark_unmatched_manual,
}


def main(argv: list[str]) -> int:
    if len(argv) < 2 or argv[1] not in SUBCOMMANDS:
        print("usage: fm_pr_merge_stacked.py <subcmd> [args...]", file=sys.stderr)
        return 2
    return SUBCOMMANDS[argv[1]](argv[2:])


if __name__ == "__main__":
    sys.exit(main(sys.argv))
