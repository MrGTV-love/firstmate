#!/usr/bin/env python3
"""Config resolution, supervision state/endpoint checks, forge merge auth, and CLI for WorkspaceCustody."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import urllib.parse
from typing import Any

from fm_core.task_meta import parse_pr_url as _core_parse_pr_url, read_task_meta
from fm_workspace_custody_fs import (
    WorkspaceRefusedError,
    is_strict_int,
    open_dir_nofollow,
    read_regular_nofollow,
    run_git,
    strict_json_loads,
)
from fm_workspace_custody_ops import CustodyConfig, LeaseReceipt

ALLOWED_PROVIDERS = frozenset({"treehouse", "custody-cow"})
_SELF_BIN_DIR = Path(__file__).resolve().parent


def _read_single_line_regular(path: Path, label: str) -> str:
    if not os.path.lexists(str(path)):
        return ""
    try:
        st = os.lstat(str(path))
    except OSError as exc:
        raise WorkspaceRefusedError("config_unreadable", f"cannot inspect {label} {path}: {exc}") from exc
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise WorkspaceRefusedError("config_invalid", f"{label} {path} must be a regular non-symlink file")
    p_fd = open_dir_nofollow(str(path.parent))
    try:
        raw = read_regular_nofollow(p_fd, path.name).decode("utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise WorkspaceRefusedError("config_unreadable", f"cannot read {label} {path}: {exc}") from exc
    finally:
        os.close(p_fd)
    return next((ln.strip() for ln in raw.splitlines() if ln.strip()), "")


def resolve_workspace_provider(config_dir: Path | None, env_val: str | None = None) -> str:
    """Resolve provider: FM_WORKSPACE_PROVIDER > regular <config>/workspace-provider > treehouse."""
    raw = os.environ.get("FM_WORKSPACE_PROVIDER", "") if env_val is None else env_val
    if not raw and config_dir is not None:
        raw = _read_single_line_regular(config_dir / "workspace-provider", "workspace-provider config")
    val = raw.strip() or "treehouse"
    if val not in ALLOWED_PROVIDERS:
        raise WorkspaceRefusedError(
            "invalid_provider",
            f"unsupported FM_WORKSPACE_PROVIDER {val!r} (expected treehouse or custody-cow); workspace isolation blocked",
        )
    return val


def resolve_custody_root(fm_home: Path, config_dir: Path | None, env_val: str | None = None) -> Path:
    """Resolve custody storage root: FM_WORKSPACE_CUSTODY_ROOT > regular config > $FM_HOME/workspace-custody."""
    raw = os.environ.get("FM_WORKSPACE_CUSTODY_ROOT", "") if env_val is None else env_val
    if not raw and config_dir is not None:
        raw = _read_single_line_regular(config_dir / "workspace-custody-root", "workspace-custody-root config")
    val = raw.strip() or str(fm_home / "workspace-custody")
    if not os.path.isabs(val) or "\n" in val or "\r" in val:
        raise WorkspaceRefusedError("invalid_custody_root", f"custody root {val!r} must be an absolute path")
    p = Path(val)
    if os.path.lexists(str(p)):
        try:
            st = os.lstat(str(p))
        except OSError as exc:
            raise WorkspaceRefusedError("invalid_custody_root", f"cannot stat custody root {p}: {exc}") from exc
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise WorkspaceRefusedError("invalid_custody_root", f"custody root {p} must be a non-symlink directory")
    return p


def _parse_iso_epoch(raw: str | None) -> int | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    s = raw.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(s)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp())


def parse_pr_url(url: str) -> tuple[str, str, str, int] | None:
    parsed = _core_parse_pr_url(url)
    if parsed is None:
        return None
    return parsed.provider, parsed.host, parsed.repo_path, parsed.number


def _origin_repo_identity(bare_dir: Path) -> tuple[str, str] | None:
    res = run_git(bare_dir, "config", "--get", "remote.origin.url", check=False, no_optional_locks=True)
    if res.returncode != 0 or not res.stdout.strip():
        res = run_git(bare_dir, "remote", "get-url", "origin", check=False, no_optional_locks=True)
    if res.returncode != 0:
        return None
    raw = res.stdout.strip()
    if not raw:
        return None
    for pat in (
        re.compile(r"^(?:https?|ssh)://(?:[^@/]+@)?([^/:]+)(?::\d+)?/(.+?)(?:\.git)?/?$"),
        re.compile(r"^(?:[^@:]+@)?([^:/]+):(.+?)(?:\.git)?/?$"),
    ):
        m = pat.fullmatch(raw)
        if m:
            return m.group(1).lower(), m.group(2).strip("/")
    local = re.sub(r"^file://", "", raw).rstrip("/")
    if local.endswith(".git"):
        local = local[:-4]
    parts = [p for p in Path(local).parts if p and p != "/"]
    if len(parts) >= 2:
        return "", "/".join(parts[-2:])
    return "", local


def _read_meta_kv(meta_path: Path) -> dict[str, str]:
    return dict(read_task_meta(meta_path).fields)


def _backend_endpoint_dead(
    backend: str,
    target: str,
    *,
    allow_target_absent: bool = False,
    task_id: str = "",
) -> bool:
    if not backend or not target:
        return False
    backend_sh = _SELF_BIN_DIR / "fm-backend.sh"
    if not backend_sh.is_file() or backend_sh.is_symlink():
        return False
    proc = subprocess.run(
        ["/bin/bash", "-c", '. "$1" && fm_backend_agent_alive "$2" "$3"', "_", str(backend_sh), backend, target],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode == 0 and proc.stdout.strip() == "dead":
        return True
    if allow_target_absent and backend in ("zellij", "cmux"):
        chk = subprocess.run(
            ["/bin/bash", "-c", '. "$1" && fm_backend_target_exists "$2" "$3" "$4"', "_", str(backend_sh), backend, target, f"fm-{task_id}"],
            capture_output=True,
            text=True,
            check=False,
        )
        return chk.returncode == 1
    return False


def check_task_supervision_state(
    state_dir: Path | None,
    task_id: str,
    receipt: LeaseReceipt,
    *,
    require_done: bool = True,
) -> tuple[bool, str, dict[str, str]]:
    """Unconditionally validate state_dir, .meta, backend endpoint, status, inbox, holds, and decisions."""
    if state_dir is None or not receipt.state_dir:
        return False, "protected_state_unreadable", {}
    if not os.path.lexists(str(state_dir)) or os.path.islink(str(state_dir)) or not os.path.isdir(str(state_dir)):
        return False, "protected_state_unreadable", {}
    try:
        st_real = os.path.realpath(str(state_dir))
        rec_real = os.path.realpath(receipt.state_dir)
    except OSError:
        return False, "protected_state_unreadable", {}
    if st_real != rec_real or not os.access(st_real, os.R_OK | os.X_OK):
        return False, "protected_state_unreadable", {}
    meta_path = Path(st_real) / f"{task_id}.meta"
    try:
        mst = os.lstat(str(meta_path))
        if stat.S_ISLNK(mst.st_mode) or not stat.S_ISREG(mst.st_mode):
            return False, "protected_state_unreadable", {}
        meta = _read_meta_kv(meta_path)
    except (OSError, UnicodeDecodeError, WorkspaceRefusedError):
        return False, "protected_state_unreadable", {}

    wt_meta = meta.get("worktree", "")
    if not wt_meta or os.path.realpath(wt_meta) != os.path.realpath(receipt.worktree_path):
        return False, "protected_state_unreadable", meta
    if receipt.branch and meta.get("branch") and meta.get("branch") != receipt.branch:
        return False, "protected_state_unreadable", meta
    backend = meta.get("backend") or "tmux"
    endpoint_target = meta.get("window") or meta.get("terminal") or ""
    if receipt.backend and backend != receipt.backend:
        return False, "protected_state_unreadable", meta
    if receipt.endpoint_target and endpoint_target != receipt.endpoint_target:
        return False, "protected_state_unreadable", meta
    if not _backend_endpoint_dead(backend, endpoint_target, allow_target_absent=not require_done, task_id=task_id):
        return False, "protected_active", meta

    if not require_done:
        return True, "", meta

    inbox_dir = Path(st_real) / f"{task_id}.inbox"
    if os.path.lexists(str(inbox_dir)):
        if os.path.islink(str(inbox_dir)) or not os.path.isdir(str(inbox_dir)):
            return False, "protected_state_unreadable", meta
        try:
            for item in os.listdir(inbox_dir):
                if item.endswith(".msg"):
                    return False, "protected_inbox_pending", meta
        except OSError:
            return False, "protected_state_unreadable", meta

    status_path = Path(st_real) / f"{task_id}.status"
    try:
        sst = os.lstat(str(status_path))
        if stat.S_ISLNK(sst.st_mode) or not stat.S_ISREG(sst.st_mode):
            return False, "protected_state_unreadable", meta
        st_fd = open_dir_nofollow(st_real)
        try:
            status_bytes = read_regular_nofollow(st_fd, status_path.name)
        finally:
            os.close(st_fd)
        if not status_bytes.strip():
            return False, "protected_not_done", meta
    except (OSError, WorkspaceRefusedError):
        return False, "protected_state_unreadable", meta

    kind = meta.get("kind") or "ship"
    cls_sh = _SELF_BIN_DIR / "fm-classify-lib.sh"
    if not cls_sh.is_file():
        return False, "protected_state_unreadable", meta
    st_res = subprocess.run(
        [
            "/bin/bash",
            "-c",
            '. "$1" && declared=$(status_declared_wait_line "$2") && '
            'if status_is_paused_or_captain_held "$declared"; then printf "paused:%s\\n" "$declared"; exit 0; fi && '
            'last=$(last_status_line "$2") && status_line_verb "$last" verb && '
            'if [ "$verb" != "done" ]; then printf "verb:%s\\n" "$verb"; exit 0; fi && '
            'if ! open=$(status_open_decisions "$2" "$3"); then printf "decision_unreadable\\n"; exit 0; fi && '
            'if [ -n "$open" ]; then printf "decision_open\\n"; exit 0; fi && printf "ok\\n"',
            "_",
            str(cls_sh),
            str(status_path),
            kind,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if st_res.returncode != 0:
        return False, "protected_state_unreadable", meta
    verdict = st_res.stdout.strip()
    if verdict.startswith("paused:"):
        return False, "protected_paused", meta
    if verdict.startswith("verb:"):
        v = verdict.split(":", 1)[1]
        if v in ("blocked", "needs-decision", "failed"):
            return False, f"protected_{v}", meta
        return False, "protected_not_done", meta
    if verdict != "ok":
        return False, f"protected_{verdict or 'state_unreadable'}", meta

    home_dir = Path(st_real).parent
    data_dir = Path(os.environ.get("FM_DATA_OVERRIDE") or str(home_dir / "data"))
    hold_sh = _SELF_BIN_DIR / "fm-captain-hold.sh"
    hold_env = dict(os.environ, FM_HOME=str(home_dir), FM_STATE_OVERRIDE=st_real, FM_DATA_OVERRIDE=str(data_dir))
    for sub in ("open", "frozen"):
        hres = subprocess.run([str(hold_sh), sub, task_id], env=hold_env, capture_output=True, text=True, check=False)
        if hres.returncode == 0:
            return False, f"protected_hold_{sub}", meta
        if hres.returncode != 1:
            return False, "protected_hold_unreadable", meta
    return True, "", meta


def _check_local_merge_notified(state_dir: Path, task_id: str, pr_parsed: tuple[str, str, str, int]) -> bool:
    """Validate optional 0600 regular .pr-poll-merge-notified if present (fail closed if symlink/corrupt/mismatch)."""
    p = state_dir / f"{task_id}.pr-poll-merge-notified"
    if not os.path.lexists(str(p)):
        return True
    try:
        st = os.lstat(str(p))
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode) or (st.st_mode & 0o777) != 0o600:
            return False
        sd_fd = open_dir_nofollow(str(state_dir))
        try:
            lines = read_regular_nofollow(sd_fd, p.name).decode("utf-8").splitlines()
        finally:
            os.close(sd_fd)
    except (OSError, UnicodeDecodeError, WorkspaceRefusedError):
        return False
    if len(lines) < 5 or lines[0] != "fm-pr-poll-merge-notified-v1":
        return False
    return (lines[1], lines[2].lower(), lines[3], lines[4]) == (pr_parsed[0], pr_parsed[1].lower(), pr_parsed[2], str(pr_parsed[3]))


def _query_github_pr(
    host: str, repo_path: str, number: int, receipt: LeaseReceipt, expected_head_repo: str
) -> dict[str, Any]:
    owner, repo = repo_path.split("/", 1)
    env = dict(os.environ)
    env["GH_PROMPT_DISABLED"] = "1"
    if host != "github.com":
        env["GH_HOST"] = host
    gql = (
        "query($owner:String!,$repo:String!,$num:Int!,$cAfter:String,$tAfter:String){"
        "repository(owner:$owner,name:$repo){pullRequest(number:$num){"
        "state mergedAt headRefName headRefOid isCrossRepository "
        "headRepository{nameWithOwner} headRepositoryOwner{login} "
        "mergeCommit{oid} "
        "commits(first:100,after:$cAfter){pageInfo{hasNextPage endCursor} nodes{commit{oid committedDate}}} "
        "timelineItems(first:100,after:$tAfter,itemTypes:[PULL_REQUEST_COMMIT,HEAD_REF_FORCE_PUSHED_EVENT,HEAD_REF_RESTORED_EVENT,MERGED_EVENT]){"
        "pageInfo{hasNextPage endCursor} nodes{__typename "
        "... on PullRequestCommit{commit{oid committedDate}} "
        "... on MergedEvent{createdAt commit{oid}} "
        "... on HeadRefForcePushedEvent{createdAt} "
        "... on HeadRefRestoredEvent{createdAt}}}}}}"
    )
    c_after: str | None = None
    t_after: str | None = None
    pr_meta: dict[str, Any] | None = None
    commits_nodes: list[dict[str, Any]] = []
    timeline_nodes: list[dict[str, Any]] = []
    need_c, need_t = True, True
    for _ in range(50):
        cmd = [
            "gh", "api", "graphql", "-F", f"owner={owner}", "-F", f"repo={repo}", "-F", f"num={number}",
            "-f", f"query={gql}",
        ]
        if c_after:
            cmd.extend(["-F", f"cAfter={c_after}"])
        if t_after:
            cmd.extend(["-F", f"tAfter={t_after}"])
        res = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
        if res.returncode != 0:
            return {"authenticated": False, "reason": "forge_query_failed"}
        try:
            doc = strict_json_loads(res.stdout)
            pr = doc["data"]["repository"]["pullRequest"]
        except (ValueError, KeyError, TypeError):
            return {"authenticated": False, "reason": "forge_malformed_response"}
        if not isinstance(pr, dict):
            return {"authenticated": False, "reason": "forge_malformed_response"}
        pr_meta = pr
        if need_c:
            c_blk = pr.get("commits") or {}
            commits_nodes.extend(c_blk.get("nodes") or [])
            c_pi = c_blk.get("pageInfo") or {}
            need_c = bool(c_pi.get("hasNextPage"))
            c_after = c_pi.get("endCursor")
            if need_c and not c_after:
                return {"authenticated": False, "reason": "merge_boundary_unavailable"}
        if need_t:
            t_blk = pr.get("timelineItems") or {}
            timeline_nodes.extend(t_blk.get("nodes") or [])
            t_pi = t_blk.get("pageInfo") or {}
            need_t = bool(t_pi.get("hasNextPage"))
            t_after = t_pi.get("endCursor")
            if need_t and not t_after:
                return {"authenticated": False, "reason": "merge_boundary_unavailable"}
        if not need_c and not need_t:
            break
    else:
        return {"authenticated": False, "reason": "merge_boundary_unavailable"}

    assert pr_meta is not None
    rest_res = subprocess.run(["gh", "api", f"repos/{repo_path}/pulls/{number}"], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if rest_res.returncode != 0:
        return {"authenticated": False, "reason": "forge_query_failed"}
    try:
        rest_pr = strict_json_loads(rest_res.stdout)
    except ValueError:
        return {"authenticated": False, "reason": "forge_malformed_response"}
    if not isinstance(rest_pr, dict) or rest_pr.get("merged") is not True or pr_meta.get("state") != "MERGED":
        return {"authenticated": False, "reason": "pr_not_merged"}
    merged_epoch = _parse_iso_epoch(pr_meta.get("mergedAt"))
    if merged_epoch is None:
        return {"authenticated": False, "reason": "missing_merged_at"}
    branch_name = pr_meta.get("headRefName") or ""
    if not isinstance(branch_name, str) or not branch_name or branch_name != receipt.branch:
        return {"authenticated": False, "reason": "forge_branch_mismatch"}
    h_repo = (pr_meta.get("headRepository") or {}).get("nameWithOwner") or ""
    if not h_repo or h_repo.lower() != expected_head_repo.lower():
        return {"authenticated": False, "reason": "foreign_fork_pr"}
    mc_oid = (pr_meta.get("mergeCommit") or {}).get("oid") or ""
    if not mc_oid or mc_oid != rest_pr.get("merge_commit_sha"):
        return {"authenticated": False, "reason": "merge_commit_mismatch"}

    merged_events = [idx for idx, n in enumerate(timeline_nodes) if isinstance(n, dict) and n.get("__typename") == "MergedEvent"]
    if len(merged_events) != 1:
        return {
            "authenticated": True, "reason": "", "merge_commit_sha": mc_oid, "merged_at_epoch": merged_epoch,
            "immutable_boundary_verified": False, "immutable_commits": set(),
        }
    me_idx = merged_events[0]
    me_node = timeline_nodes[me_idx]
    if (me_node.get("commit") or {}).get("oid") != mc_oid:
        return {"authenticated": False, "reason": "merge_commit_mismatch"}
    pre_commits: set[str] = set()
    post_boundary = False
    for idx, node in enumerate(timeline_nodes):
        if not isinstance(node, dict):
            continue
        tn = node.get("__typename")
        if idx < me_idx and tn == "PullRequestCommit":
            c = node.get("commit") or {}
            oid = c.get("oid") or ""
            ce = _parse_iso_epoch(c.get("committedDate"))
            if oid and ce is not None and ce <= merged_epoch:
                pre_commits.add(oid)
        elif idx > me_idx and tn in ("PullRequestCommit", "HeadRefForcePushedEvent", "HeadRefRestoredEvent"):
            post_boundary = True
    commits_ok = bool(pre_commits) and not post_boundary
    for cn in commits_nodes:
        c = (cn or {}).get("commit") or {}
        oid, ce = c.get("oid") or "", _parse_iso_epoch(c.get("committedDate"))
        if not oid or ce is None or ce > merged_epoch or oid not in pre_commits:
            commits_ok = False
    head_oid = pr_meta.get("headRefOid") or ""
    merged_commits: set[str] | None = pre_commits if commits_ok else None
    if head_oid != receipt.base_sha and (merged_commits is None or head_oid not in merged_commits):
        return {"authenticated": False, "reason": "merge_boundary_unavailable"}
    return {
        "authenticated": True,
        "reason": "",
        "merge_commit_sha": mc_oid,
        "merged_at_epoch": merged_epoch,
        "immutable_boundary_verified": commits_ok,
        "immutable_commits": pre_commits if commits_ok else set(),
    }


def _query_gitlab_mr(host: str, repo_path: str, number: int, receipt: LeaseReceipt, expected_head_repo: str) -> dict[str, Any]:
    env = dict(os.environ, GITLAB_HOST=host)
    enc = urllib.parse.quote(repo_path, safe="")
    mr_res = subprocess.run(["glab", "api", f"projects/{enc}/merge_requests/{number}"], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if mr_res.returncode != 0:
        return {"authenticated": False, "reason": "forge_query_failed"}
    try:
        mr = strict_json_loads(mr_res.stdout)
    except ValueError:
        return {"authenticated": False, "reason": "forge_malformed_response"}
    if not isinstance(mr, dict) or mr.get("state") != "merged":
        return {"authenticated": False, "reason": "pr_not_merged"}
    merged_epoch = _parse_iso_epoch(mr.get("merged_at"))
    if merged_epoch is None or not mr.get("source_branch") or mr.get("source_branch") != receipt.branch:
        return {"authenticated": False, "reason": "forge_branch_mismatch"}
    if mr.get("source_project_id") != mr.get("target_project_id") and expected_head_repo == repo_path:
        return {"authenticated": False, "reason": "foreign_fork_pr"}
    mc_oid = mr.get("squash_commit_sha") or mr.get("merge_commit_sha") or ""
    if not isinstance(mc_oid, str) or not mc_oid:
        return {"authenticated": False, "reason": "merge_commit_mismatch"}

    versions: list[dict[str, Any]] = []
    for page in range(1, 51):
        vres = subprocess.run(
            ["glab", "api", f"projects/{enc}/merge_requests/{number}/versions?per_page=100&page={page}"],
            env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False,
        )
        if vres.returncode != 0:
            return {
                "authenticated": True, "reason": "", "merge_commit_sha": mc_oid, "merged_at_epoch": merged_epoch,
                "immutable_boundary_verified": False, "immutable_commits": set(),
            }
        try:
            items = strict_json_loads(vres.stdout)
        except ValueError:
            return {"authenticated": False, "reason": "forge_malformed_response"}
        if not isinstance(items, list):
            return {"authenticated": False, "reason": "forge_malformed_response"}
        versions.extend(i for i in items if isinstance(i, dict))
        if len(items) < 100:
            break
    else:
        return {
            "authenticated": True, "reason": "", "merge_commit_sha": mc_oid, "merged_at_epoch": merged_epoch,
            "immutable_boundary_verified": False, "immutable_commits": set(),
        }

    eligible = [v for v in versions if (_parse_iso_epoch(v.get("created_at")) or 10**12) <= merged_epoch]
    if not eligible or any((_parse_iso_epoch(v.get("created_at")) or 0) > merged_epoch for v in versions):
        return {
            "authenticated": True, "reason": "", "merge_commit_sha": mc_oid, "merged_at_epoch": merged_epoch,
            "immutable_boundary_verified": False, "immutable_commits": set(),
        }
    v_merge = eligible[0]
    vid = v_merge.get("id")
    if not is_strict_int(vid):
        return {"authenticated": False, "reason": "merge_boundary_unavailable"}
    vd_res = subprocess.run(["glab", "api", f"projects/{enc}/merge_requests/{number}/versions/{vid}"], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if vd_res.returncode != 0:
        return {
            "authenticated": True, "reason": "", "merge_commit_sha": mc_oid, "merged_at_epoch": merged_epoch,
            "immutable_boundary_verified": False, "immutable_commits": set(),
        }
    try:
        vdetail = strict_json_loads(vd_res.stdout)
    except ValueError:
        return {"authenticated": False, "reason": "forge_malformed_response"}
    diff_head = ((mr.get("diff_refs") or {}).get("head_sha")) or ""
    if diff_head != v_merge.get("head_commit_sha"):
        return {
            "authenticated": True, "reason": "", "merge_commit_sha": mc_oid, "merged_at_epoch": merged_epoch,
            "immutable_boundary_verified": False, "immutable_commits": set(),
        }
    v_commits = set()
    for c in (vdetail.get("commits") or []):
        if isinstance(c, dict) and isinstance(c.get("id"), str) and c["id"]:
            raw_cd = c.get("committed_date")
            ce = _parse_iso_epoch(raw_cd) if isinstance(raw_cd, str) and raw_cd.strip() else None
            if raw_cd and (ce is None or ce > merged_epoch):
                continue
            v_commits.add(c["id"])
    return {
        "authenticated": True,
        "reason": "",
        "merge_commit_sha": mc_oid,
        "merged_at_epoch": merged_epoch,
        "immutable_boundary_verified": bool(v_commits),
        "immutable_commits": v_commits,
    }


def _query_forgejo_pr(host: str, repo_path: str, number: int, receipt: LeaseReceipt, expected_head_repo: str) -> dict[str, Any]:
    lres = subprocess.run(["tea", "login", "list", "--output", "json"], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    login = ""
    if lres.returncode == 0:
        try:
            logins = strict_json_loads(lres.stdout)
            if isinstance(logins, list):
                matches = [
                    str(x.get("name") or "")
                    for x in logins
                    if isinstance(x, dict) and host.lower() in str(x.get("url") or "").lower() and x.get("name")
                ]
                if len(matches) == 1:
                    login = matches[0]
        except ValueError:
            pass
    if not login:
        return {"authenticated": False, "reason": "forge_login_unavailable"}
    pres = subprocess.run(
        ["tea", "api", "--login", login, "--repo", repo_path, f"/repos/{{owner}}/{{repo}}/pulls/{number}"],
        capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL,
    )
    if pres.returncode != 0:
        return {"authenticated": False, "reason": "forge_query_failed"}
    try:
        pr = strict_json_loads(pres.stdout)
    except ValueError:
        return {"authenticated": False, "reason": "forge_malformed_response"}
    if not isinstance(pr, dict) or pr.get("merged") is not True:
        return {"authenticated": False, "reason": "pr_not_merged"}
    merged_epoch = _parse_iso_epoch(pr.get("merged_at"))
    head_obj = pr.get("head") or {}
    h_ref = head_obj.get("ref") or ""
    h_repo = (head_obj.get("repo") or {}).get("full_name") or ""
    if not isinstance(h_ref, str) or not h_ref or h_ref != receipt.branch:
        return {"authenticated": False, "reason": "forge_branch_mismatch"}
    if not h_repo or h_repo.lower() != expected_head_repo.lower():
        return {"authenticated": False, "reason": "foreign_fork_pr"}
    mc_oid = pr.get("merge_commit_sha") or pr.get("merged_commit_id") or ""
    if not isinstance(mc_oid, str) or not mc_oid:
        return {"authenticated": False, "reason": "merge_commit_mismatch"}
    return {
        "authenticated": True,
        "reason": "",
        "merge_commit_sha": mc_oid,
        "merged_at_epoch": merged_epoch,
        "immutable_boundary_verified": False,
        "immutable_commits": set(),
    }


def verify_pr_merge_authenticated(
    state_dir: Path,
    task_id: str,
    bare_dir: Path,
    receipt: LeaseReceipt,
    meta: dict[str, str],
) -> dict[str, Any]:
    """Authenticate merged PR against live forge base+head repo, branch, and provider-immutable boundary."""
    pr_url = meta.get("pr") or receipt.pr_url
    if not pr_url or (receipt.pr_url and meta.get("pr") and meta.get("pr") != receipt.pr_url):
        return {"authenticated": False, "reason": "pr_url_missing_or_mismatch"}
    parsed = parse_pr_url(pr_url)
    if parsed is None:
        return {"authenticated": False, "reason": "pr_url_unsupported"}
    if not _check_local_merge_notified(state_dir, task_id, parsed):
        return {"authenticated": False, "reason": "merge_marker_mismatch"}
    prov, host, repo_path, number = parsed
    orig_id = _origin_repo_identity(bare_dir)
    if orig_id is None:
        return {"authenticated": False, "reason": "origin_missing"}
    orig_host, orig_slug = orig_id
    if not orig_host or orig_host != host.lower() or orig_slug.lower() != repo_path.lower():
        return {"authenticated": False, "reason": "base_repo_mismatch"}
    fork_repo = meta.get("fork_repo") or receipt.fork_repo or repo_path
    if prov == "github":
        return {"provider": prov, **_query_github_pr(host, repo_path, number, receipt, fork_repo)}
    if prov == "gitlab":
        return {"provider": prov, **_query_gitlab_mr(host, repo_path, number, receipt, fork_repo)}
    return {"provider": prov, **_query_forgejo_pr(host, repo_path, number, receipt, fork_repo)}


def _build_custody(args: argparse.Namespace) -> Any:
    from fm_workspace_custody import WorkspaceCustody

    cfg_args: dict[str, Any] = {}
    if getattr(args, "default_branch", ""):
        cfg_args["default_branch"] = args.default_branch
    if getattr(args, "has_origin", None) is not None:
        cfg_args["has_origin"] = bool(args.has_origin)
    if getattr(args, "source_repo", ""):
        cfg_args["source_repo"] = Path(args.source_repo)
    if getattr(args, "slot_tmpdir", ""):
        cfg_args["slot_tmpdir_override"] = Path(args.slot_tmpdir)
    if getattr(args, "state_dir", ""):
        cfg_args["state_dir"] = Path(args.state_dir)
    if getattr(args, "now", None) is not None:
        cfg_args["now_epoch"] = int(args.now)
    return WorkspaceCustody(Path(args.root), upstream_url=getattr(args, "upstream", "") or "", repo_id=args.repo_id, config=CustodyConfig(**cfg_args))


def _require_valid_state_dir_arg(raw: str) -> Path:
    if not raw or not os.path.lexists(raw) or os.path.islink(raw) or not os.path.isdir(raw):
        raise WorkspaceRefusedError("protected_state_unreadable", f"invalid --state-dir {raw!r}")
    return Path(raw)


def cli_main(argv: list[str] | None = None) -> int:
    """Zero-bypass fail-closed subcommand dispatcher for shell callers."""
    from fm_workspace_custody_ops import release_port_reservation

    parser = argparse.ArgumentParser(prog="fm_workspace_custody.py")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_rp = sub.add_parser("resolve-provider")
    p_rp.add_argument("--config-dir", default="")
    p_rp.add_argument("--env-value", default=None)

    p_rr = sub.add_parser("resolve-root")
    p_rr.add_argument("--fm-home", required=True)
    p_rr.add_argument("--config-dir", default="")
    p_rr.add_argument("--env-value", default=None)

    def _add_common(sp: argparse.ArgumentParser, *, need_state: bool) -> None:
        sp.add_argument("--root", required=True)
        sp.add_argument("--repo-id", required=True)
        sp.add_argument("--upstream", default="")
        sp.add_argument("--default-branch", default="")
        sp.add_argument("--state-dir", required=need_state, default="")
        sp.add_argument("--no-origin", action="store_true")
        sp.add_argument("--source-repo", default="")
        sp.add_argument("--now", type=int, default=None)

    p_acq = sub.add_parser("acquire")
    _add_common(p_acq, need_state=True)
    p_acq.add_argument("--task-id", required=True)
    p_acq.add_argument("--branch", default=None)
    p_acq.add_argument("--attempt-gen", type=int, default=1)
    p_acq.add_argument("--holder-pid", type=int, default=None)
    p_acq.add_argument("--backend", default="")
    p_acq.add_argument("--endpoint-target", default="")
    p_acq.add_argument("--slot-tmpdir", default="")

    p_sh = sub.add_parser("set-runtime")
    _add_common(p_sh, need_state=True)
    p_sh.add_argument("--task-id", required=True)
    p_sh.add_argument("--attempt-gen", type=int, default=None)
    p_sh.add_argument("--holder-pid", type=int, default=None)
    p_sh.add_argument("--backend", default="")
    p_sh.add_argument("--endpoint-target", default="")

    p_ab = sub.add_parser("abort-release")
    _add_common(p_ab, need_state=True)
    p_ab.add_argument("--task-id", required=True)
    p_ab.add_argument("--lease-nonce", required=True)
    p_ab.add_argument("--attempt-gen", type=int, default=None)

    p_vs = sub.add_parser("verify-slot")
    _add_common(p_vs, need_state=False)
    p_vs.add_argument("--task-id", required=True)
    p_vs.add_argument("--attempt-gen", type=int, default=None)
    p_vs.add_argument("--resumed", action="store_true")

    for cname in ("precheck", "reclaim"):
        sp = sub.add_parser(cname)
        _add_common(sp, need_state=True)
        sp.add_argument("--task-id", required=True)
        sp.add_argument("--force", action="store_true")
        sp.add_argument("--drop-file", default="")
        sp.add_argument("--origin-main", default="")
        if cname == "reclaim":
            sp.add_argument("--require-done", action="store_true")

    p_sw = sub.add_parser("sweep")
    _add_common(p_sw, need_state=True)
    p_sw.add_argument("--json", action="store_true")

    p_ie = sub.add_parser("instant-eligible")
    _add_common(p_ie, need_state=True)
    p_ie.add_argument("--task-id", required=True)

    p_mm = sub.add_parser("mark-merged")
    _add_common(p_mm, need_state=False)
    p_mm.add_argument("--task-id", required=True)
    p_mm.add_argument("--pr-url", required=True)

    p_rel = sub.add_parser("release-port-reservation")
    p_rel.add_argument("--root", required=True)
    p_rel.add_argument("--repo-id", required=True)
    p_rel.add_argument("--task-id", required=True)
    p_rel.add_argument("--attempt-gen", type=int, required=True)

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
    p_pu.add_argument("--pane-pid", default="")
    p_pu.add_argument("--lines", action="store_true")

    p_eps = sub.add_parser("end-pane-shell")
    p_eps.add_argument("--shell-pid", type=int, required=True)
    p_eps.add_argument("--pane-pid", type=int, required=True)
    p_eps.add_argument("--copy", required=True)
    p_eps.add_argument("--wait-secs", type=int, required=True)

    args = parser.parse_args(argv)
    try:
        if args.cmd in (
            "audit-hygiene", "preserve-entries", "check-commit-intent", "find-nested",
            "prove-git", "content-in-default", "remove-unignored-nested",
        ):
            return _dispatch_hygiene_and_git_cmd(args)
        if args.cmd in (
            "pane-pid", "pane-tree", "pane-agent-gone", "prove-pane-idle",
            "prove-unused", "end-pane-shell",
        ):
            return _dispatch_treehouse_pane_cmd(args)
        if args.cmd == "resolve-provider":
            print(resolve_workspace_provider(Path(args.config_dir) if args.config_dir else None, args.env_value))
            return 0
        if args.cmd == "resolve-root":
            print(resolve_custody_root(Path(args.fm_home), Path(args.config_dir) if args.config_dir else None, args.env_value))
            return 0
        if args.cmd in ("acquire", "set-runtime", "abort-release", "precheck", "reclaim", "sweep", "instant-eligible"):
            _require_valid_state_dir_arg(args.state_dir)
        if args.cmd == "release-port-reservation":
            release_port_reservation(Path(args.root) / "leases" / args.repo_id, args.repo_id, args.task_id, args.attempt_gen)
            return 0
        if args.cmd == "acquire":
            args.has_origin = not args.no_origin
            rec = _build_custody(args).acquire(args.task_id, branch=args.branch, attempt_gen=args.attempt_gen, holder_pid=args.holder_pid)
            if args.backend or args.endpoint_target:
                _build_custody(args).set_runtime(args.task_id, attempt_gen=rec.attempt_gen, backend=args.backend, endpoint_target=args.endpoint_target, holder_pid=args.holder_pid)
            print(json.dumps({"task_id": rec.task_id, "attempt_gen": rec.attempt_gen, "worktree_path": rec.worktree_path, "branch": rec.branch, "base_sha": rec.base_sha, "port_base": rec.port_base, "pg_database": rec.pg_database, "slot_tmpdir": rec.slot_tmpdir, "lease_nonce": rec.lease_nonce, "worker_token": rec.worker_token}, sort_keys=True))
            return 0
        c = _build_custody(args)
        if args.cmd == "set-runtime":
            c.set_runtime(args.task_id, attempt_gen=args.attempt_gen, backend=args.backend, endpoint_target=args.endpoint_target, holder_pid=args.holder_pid)
            return 0
        if args.cmd == "verify-slot":
            rec = c.read_lease(args.task_id, args.attempt_gen)
            c.verify_ready(rec, resumed=args.resumed)
            return 0
        if args.cmd == "abort-release":
            c.abort_release_unlaunched(args.task_id, args.lease_nonce, attempt_gen=args.attempt_gen, state_dir=Path(args.state_dir))
            return 0
        if args.cmd == "precheck":
            res = c.teardown_precheck(args.task_id, Path(args.state_dir), force=args.force, drop_file=args.drop_file, origin_main_sha=args.origin_main or None)
            print(json.dumps(res, sort_keys=True))
            return 0 if res.get("ok") else 1
        if args.cmd == "reclaim":
            res = c.reclaim_for_teardown(args.task_id, Path(args.state_dir), force=args.force, drop_file=args.drop_file, origin_main_sha=args.origin_main or None, require_done=args.require_done)
            print(json.dumps(res, sort_keys=True))
            return 0 if res.get("ok") else 1
        if args.cmd == "sweep":
            out = c.sweep()
            print(json.dumps(out, sort_keys=True))
            return 0
        if args.cmd == "instant-eligible":
            res = c.check_instant_eligible(args.task_id, Path(args.state_dir))
            print(json.dumps(res, sort_keys=True))
            return 0 if res.get("eligible") else 1
        if args.cmd == "mark-merged":
            c.record_pr_url(args.task_id, args.pr_url)
            return 0
    except WorkspaceRefusedError as exc:
        print(f"error ({exc.code}): {exc.detail}", file=sys.stderr)
        return 1
    return 1


def _dispatch_hygiene_and_git_cmd(args: argparse.Namespace) -> int:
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
        bound = _duration_limit(_SELF_BIN_DIR, "merge-prune.fetch", 120)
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


def _dispatch_treehouse_pane_cmd(args: argparse.Namespace) -> int:
    from fm_workspace_custody_treehouse import (
        end_idle_pane_shell,
        pane_agent_gone,
        pane_pid_for_meta,
        prove_copy_unused,
        prove_pane_idle,
        read_pane_process_tree,
    )

    if args.cmd == "pane-pid":
        pid = pane_pid_for_meta(args.meta, _SELF_BIN_DIR)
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
        return 0 if pane_agent_gone(args.meta, _SELF_BIN_DIR, pane_pid_override=args.pane_pid) else 1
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
        verdict, reason, shell_pid = prove_copy_unused(args.copy, _SELF_BIN_DIR, pane_pid=p_int)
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
