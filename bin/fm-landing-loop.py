#!/usr/bin/env python3
"""Standalone PR landing loop: reconcile, update stale bases serially, and let carried PASSes merge.

Usage (FM_HOME names the absolute home; FM_STATE_OVERRIDE and FM_CONFIG_OVERRIDE select state/config):
  fm-landing-loop.py step [--repo O/R]                             one bounded pass (launchd entrypoint)
  fm-landing-loop.py plan [--repo O/R] [--json]                    read-only plan of candidates and trains
  fm-landing-loop.py train [--repo O/R] [--prs N,M --worktree DIR] [--max K] [--base B] [--json]
                           [--build --worktree DIR --branch B]
                                                                   plan or build a non-conflicting Train-member batch branch
                                                                   (members must target --base, default main; --max default 5;
                                                                   without --worktree, proves in the first candidate's worktree,
                                                                   which like --worktree must be a git worktree root)
  fm-landing-loop.py status [--json]                               print durable landing-loop state
  fm-landing-loop.py events [--limit N]                            print recent landing-loop events

This program decouples PR landing from Main's chat and watcher lifecycle without adding a second
merge gate or weakening any guard:
  1. It invokes bin/fm-pr-ready-reconcile.sh so registered ready ship PRs continue stepping through
     bin/fm-pr-auto-review.py (independent review + carried PASS verification + bin/fm-pr-merge.sh)
     even while Main's watcher is down. Like the watcher, it stops that pass only when it goes
     silent for FM_PR_READY_RECONCILE_TIMEOUT seconds (default 120) under fm-duration.py keep-going,
     never for taking long.
  2. It scans this home's registered kind=ship GitHub PRs (mode no-mistakes or direct-PR) that are
     open, non-draft, mergeable, and behind their base branch. Before launching any update, it checks
     that merging the live base tip with the PR head is conflict-free via an isolated git merge-tree.
  3. Up to FM_LANDING_LOOP_MAX_INFLIGHT (default 1, strict serial) clean stale-base PRs are updated
     at a time, ordered oldest-first by PR number so concurrent PRs do not race each other in an
     O(N^2) rebase loop:
       - mode=no-mistakes: launches `python3 bin/fm-duration.py run --pipeline-priority merge-train
         fm-landing-update-<task> -- no-mistakes rerun` detached in the task worktree, only when
         `no-mistakes axi status` shows no run active there. Never passes --yes.
       - mode=direct-PR: verifies the worktree exists and merge-tree proves the exact base tip + head
         conflict-free, re-reads the live base tip immediately before calling GitHub's server-side
         `PUT /repos/{owner}/{repo}/pulls/{number}/update-branch` bound to `expected_head_sha=<head>`
         (matching bin/fm-pr-merge.sh's pre-call base-tip check residual), and polls until the forge
         PR head advances before releasing the serial slot (failing into backoff + wake if it does not).
  4. Every merge still goes through bin/fm-pr-merge.sh (never gh pr merge directly, never
     --attended-override). Main is woken via a `check: landing-loop <task>: ...` wake only on
     conflicts and failed updates, with normal-case deduplication per (task, wake kind, full head
     SHA) and at-least-once crash recovery, never on routine updates, held rows, or landings.

Durable state lives under <state>/.landing-loop/: lock, state.json (in-flight, backoff, completed-head
and emitted-wake records), events.jsonl, emitted-wakes.log, per-update logs/results under runs/, and
train --build intent files under trains/.
Exit status: 0 on normal pass/command, 1 when a train proof or build failed, 2 on usage or configuration error.
--repo, else FM_LANDING_LOOP_REPO, limits registered candidates to one owner/repo; train --prs
requires --repo and --worktree and reads those PR numbers from that repo. Other settings, in seconds:
FM_LANDING_LOOP_RETRY_SECS (1800) backs off a failed head, FM_LANDING_LOOP_GH_TIMEOUT (60) bounds
each gh call and no-mistakes status read, FM_LANDING_LOOP_GIT_TIMEOUT (120) each git proof or build command,
FM_LANDING_LOOP_CMD_TIMEOUT (120) any other helper, and FM_LANDING_LOOP_UPDATE_POLL_SECS (120) the
direct-PR head-advance poll. FM_LANDING_LOOP_UPDATE_TIMEOUT overrides the measured 240-second
no-progress window for a no-mistakes rerun. It starts at pipeline admission and renews on new
rerun progress; admission queue time never counts.
step --no-reconcile skips phase 1, FM_LANDING_LOOP_RECONCILE_BIN replaces the reconcile helper, and
FM_LANDING_LOOP_DURATION_BIN replaces bin/fm-duration.py for the no-mistakes rerun, all honored only
when FM_TEST_SEAM=1.
"""
import argparse
import errno
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import urllib.parse

BIN = Path(__file__).resolve().parent
PR_URL = re.compile(r"https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/pull/([1-9][0-9]*)")
SHA = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
MAX_INFLIGHT = int(os.environ.get("FM_LANDING_LOOP_MAX_INFLIGHT", "1") or 1)
RETRY_SECS = int(os.environ.get("FM_LANDING_LOOP_RETRY_SECS", "1800") or 1800)
GH_TIMEOUT = int(os.environ.get("FM_LANDING_LOOP_GH_TIMEOUT", "60") or 60)
GIT_TIMEOUT = int(os.environ.get("FM_LANDING_LOOP_GIT_TIMEOUT", "120") or 120)
DEFAULT_CMD_TIMEOUT = int(os.environ.get("FM_LANDING_LOOP_CMD_TIMEOUT", "120") or 120)
# Successful reruns had a 1.018 s maximum observed quiet gap; allow four 60 s report intervals.
# measured: value=240 date=2026-11-30 host=Mac-Studio.local margin=235.76
DEFAULT_UPDATE_TIMEOUT = 240
UPDATE_TIMEOUT = int(os.environ.get("FM_LANDING_LOOP_UPDATE_TIMEOUT") or DEFAULT_UPDATE_TIMEOUT)
UPDATE_POLL_SECS = int(os.environ.get("FM_LANDING_LOOP_UPDATE_POLL_SECS", "120") or 120)

_AUTO_REVIEW_MOD = []
_DURATION_MOD = []


def load_auto_review():
    if not _AUTO_REVIEW_MOD:
        spec = importlib.util.spec_from_file_location("fm_pr_auto_review", BIN / "fm-pr-auto-review.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _AUTO_REVIEW_MOD.append(mod)
    return _AUTO_REVIEW_MOD[0]


def load_duration_module():
    if not _DURATION_MOD:
        spec = importlib.util.spec_from_file_location("fm_duration", BIN / "fm-duration.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _DURATION_MOD.append(mod)
    return _DURATION_MOD[0]


class Home:
    def __init__(self):
        home = os.environ.get("FM_HOME", "")
        if not home or not os.path.isabs(home):
            raise SystemExit("error: FM_HOME must name the absolute home")
        self.home = Path(home)
        self.state = Path(os.environ.get("FM_STATE_OVERRIDE") or self.home / "state")
        self.config = Path(os.environ.get("FM_CONFIG_OVERRIDE") or self.home / "config")
        self.data = Path(os.environ.get("FM_DATA_OVERRIDE") or self.home / "data")
        self.root = self.state / ".landing-loop"

    def env(self):
        return {
            **os.environ,
            "FM_HOME": str(self.home),
            "FM_STATE_OVERRIDE": str(self.state),
            "FM_CONFIG_OVERRIDE": str(self.config),
            "FM_DATA_OVERRIDE": str(self.data),
        }


def run(command, home=None, cwd=None, timeout=DEFAULT_CMD_TIMEOUT):
    try:
        return subprocess.run(
            command,
            cwd=str(cwd) if cwd else None,
            capture_output=True,
            text=True,
            check=False,
            env=home.env() if home else None,
            timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return subprocess.CompletedProcess(command, 127, "", str(exc))


def write_atomic(path, text):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def read_json(path, default):
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, type(default)) else default
    except (OSError, ValueError):
        return default


def append_event(home, task, pr, head, kind, detail):
    home.root.mkdir(mode=0o700, parents=True, exist_ok=True)
    row = {
        "at": int(time.time()),
        "task": task,
        "pr": pr,
        "head": (head or "")[:12],
        "kind": kind,
        "detail": detail,
    }
    path = home.root / "events.jsonl"
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(row, separators=(",", ":")) + "\n")


def emit_wake_once(home, state_doc, task, pr, head, key, text, state_path=None):
    emitted = state_doc.setdefault("emitted_wakes", {})
    dedup = f"{task}:{key}:{head or ''}"
    if dedup in emitted:
        return False
    marker_file = home.root / "emitted-wakes.log"
    marker_file.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    # Hold FM_WAKE_QUEUE_LOCK across the dedup check, append, and marker write
    # (bin/fm-wake-lib.sh:fm_wake_append_locked). This guarantees normal-case
    # deduplication per (task, wake kind, full head SHA) and deduplication while the wake
    # remains queued, with at-least-once recovery (matching bin/fm-pr-merge.sh
    # and bin/fm-pr-auto-review.py) if killed between queue append and marker
    # write so an actionable wake is never silently lost.
    script = r'''
. "$1/fm-wake-lib.sh"
dedup=$2
wake_key="landing-loop:$dedup"
payload=$3
marker=$4
fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
rc=0
already=0
if [ -f "$marker" ] && grep -Fxq -- "$dedup" "$marker" 2>/dev/null; then
  already=1
elif [ -e "$FM_WAKE_QUEUE" ] && awk -F '\t' -v k="$wake_key" 'NF==5 && $3=="check" && $4==k {f=1} END {exit(f?0:1)}' "$FM_WAKE_QUEUE" 2>/dev/null; then
  already=1
  printf '%s\n' "$dedup" >> "$marker" || rc=$?
fi
if [ "$already" -eq 0 ] && [ "$rc" -eq 0 ]; then
  if fm_wake_append_locked check "$wake_key" "$payload"; then
    printf '%s\n' "$dedup" >> "$marker" || rc=$?
  else
    rc=$?
  fi
fi
fm_lock_release "$FM_WAKE_QUEUE_LOCK"
if [ "$rc" -ne 0 ]; then exit "$rc"; fi
if [ "$already" -eq 1 ]; then exit 3; fi
exit 0
'''
    sent = run(
        ["bash", "-c", script, "fm-landing-loop", str(BIN), dedup,
         f"check: landing-loop {task}: {text}", str(marker_file)],
        home,
    )
    if sent.returncode in (0, 3):
        emitted[dedup] = int(time.time())
        if state_path is not None:
            write_atomic(state_path, json.dumps(state_doc, sort_keys=True, indent=1) + "\n")
        if sent.returncode == 0:
            append_event(home, task, pr, head, f"wake:{key}", text)
            return True
    return False


def read_meta(path):
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError):
        return None
    return dict(line.split("=", 1) for line in lines if "=" in line)


def ship_tasks(home, repo_filter=None):
    if not home.state.is_dir():
        return []
    want_repo = (repo_filter or os.environ.get("FM_LANDING_LOOP_REPO", "")).strip().lower()
    found = []
    for meta_path in sorted(home.state.glob("*.meta")):
        if meta_path.is_symlink() or not meta_path.is_file():
            continue
        task = meta_path.stem
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", task):
            continue
        meta = read_meta(meta_path)
        if not meta:
            continue
        if meta.get("kind") != "ship":
            continue
        if meta.get("mode") not in ("no-mistakes", "direct-PR"):
            continue
        pr = meta.get("pr", "")
        match = PR_URL.fullmatch(pr)
        if not match:
            continue
        if want_repo and f"{match.group(1)}/{match.group(2)}".lower() != want_repo:
            continue
        found.append({
            "task": task,
            "meta": meta,
            "pr": pr,
            "owner": match.group(1),
            "repo": match.group(2),
            "number": int(match.group(3)),
        })
    found.sort(key=lambda item: (item["number"], item["task"]))
    return found


def gh_pr_view(url, timeout=GH_TIMEOUT):
    fields = "state,isDraft,mergeable,mergeStateStatus,headRefOid,headRefName,baseRefName,baseRefOid,statusCheckRollup"
    res = run(["gh", "pr", "view", url, "--json", fields], timeout=timeout)
    if res.returncode != 0:
        return None
    try:
        data = json.loads(res.stdout)
    except ValueError:
        return None
    if not isinstance(data, dict) or not SHA.fullmatch(str(data.get("headRefOid", ""))):
        return None
    return data


def gh_pr_live_snapshot(owner, repo, number, timeout=GH_TIMEOUT):
    """Read state, isDraft, baseRefName, headRefOid, and the LIVE base branch ref tip in one GraphQL call."""
    query = (
        "query($owner:String!,$repo:String!,$number:Int!){"
        "repository(owner:$owner,name:$repo){"
        "pullRequest(number:$number){state isDraft baseRefName headRefOid baseRef{target{oid}}}"
        "}}"
    )
    res = run(
        ["gh", "api", "graphql", "-f", f"query={query}",
         "-f", f"owner={owner}", "-f", f"repo={repo}", "-F", f"number={int(number)}"],
        timeout=timeout,
    )
    if res.returncode != 0:
        return None
    try:
        pr = (((json.loads(res.stdout) or {}).get("data") or {}).get("repository") or {}).get("pullRequest")
    except ValueError:
        return None
    if not isinstance(pr, dict):
        return None
    live_base_tip = ((pr.get("baseRef") or {}).get("target") or {}).get("oid") or ""
    if not SHA.fullmatch(str(pr.get("headRefOid", ""))) or not SHA.fullmatch(str(live_base_tip)):
        return None
    pr["liveBaseTip"] = live_base_tip
    return pr


def gh_compare(owner, repo, base, head):
    seg = urllib.parse.quote(base, safe="")
    res = run(["gh", "api", f"repos/{owner}/{repo}/compare/{seg}...{head}?per_page=1"], timeout=GH_TIMEOUT)
    if res.returncode != 0:
        return None
    try:
        data = json.loads(res.stdout)
    except ValueError:
        return None
    tip = (data.get("base_commit") or {}).get("sha", "")
    behind = data.get("behind_by")
    if not SHA.fullmatch(str(tip)) or not isinstance(behind, int) or behind < 0:
        return None
    return {"base_tip": tip, "behind_by": behind}


def review_verified(home, task, pr, head, base):
    res = run(
        [sys.executable, str(BIN / "fm-review-record.py"), "verify",
         "--pr", pr, "--head", head, "--task", task, "--base", base, "--json"],
        home,
    )
    try:
        out = json.loads(res.stdout)
    except ValueError:
        return False, None
    return out.get("ok") is True and out.get("basis") == "independent-review", out


def fetch_missing_commits(worktree, shas):
    missing = [sha for sha in shas
               if run(["git", "-C", str(worktree), "cat-file", "-e", f"{sha}^{{commit}}"]).returncode != 0]
    if missing:
        run(["git", "-C", str(worktree), "fetch", "--quiet", "origin", *missing])


def isolated_scratch_repo(worktree, scratch):
    """Return (env, error) for a bare repo under scratch that borrows worktree's objects.

    The env drops every inherited GIT_* variable and disables system/global config, attributes,
    replace refs, and grafts, so no worktree config, hooks, or files take part in a proof.
    """
    objects = run(["git", "-C", str(worktree), "rev-parse", "--path-format=absolute", "--git-path", "objects"])
    obj_fmt = run(["git", "-C", str(worktree), "rev-parse", "--show-object-format"])
    if objects.returncode != 0 or obj_fmt.returncode != 0:
        return None, "could not locate worktree object store"
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    repo = os.path.join(scratch, "proof.git")
    env.update({
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_ATTR_NOSYSTEM": "1",
        "GIT_NO_REPLACE_OBJECTS": "1",
        "GIT_GRAFT_FILE": os.devnull,
        "XDG_CONFIG_HOME": scratch,
        "HOME": scratch,
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_AUTHOR_NAME": "Firstmate Train",
        "GIT_AUTHOR_EMAIL": "train@local.invalid",
        "GIT_COMMITTER_NAME": "Firstmate Train",
        "GIT_COMMITTER_EMAIL": "train@local.invalid",
    })
    made = subprocess.run(
        ["git", "init", "-q", "--bare", "--template=", f"--object-format={obj_fmt.stdout.strip()}", repo],
        capture_output=True, text=True, check=False, env=env, timeout=GIT_TIMEOUT,
    )
    if made.returncode != 0:
        return None, "could not initialize scratch merge-tree repo"
    with open(os.path.join(repo, "objects", "info", "alternates"), "w", encoding="utf-8") as handle:
        handle.write(objects.stdout.strip() + "\n")
    env["GIT_DIR"] = repo
    return env, None


def check_clean_merge_tree(worktree, base_tip, head):
    """Return (ok, detail) using an isolated bare scratch repo so worktree config never interferes."""
    wt = Path(worktree)
    if not wt.is_dir():
        return False, f"worktree {worktree} is missing"
    fetch_missing_commits(wt, (base_tip, head))
    for sha in (base_tip, head):
        if run(["git", "-C", str(wt), "cat-file", "-e", f"{sha}^{{commit}}"]).returncode != 0:
            return False, f"commit {sha[:12]} unavailable in worktree"
    try:
        with tempfile.TemporaryDirectory(prefix="fm-land-mt-") as scratch:
            env, error = isolated_scratch_repo(wt, scratch)
            if error:
                return False, error
            merged = subprocess.run(
                ["git", "-c", f"core.attributesFile={os.devnull}", "merge-tree", "--write-tree", "--no-messages", base_tip, head],
                capture_output=True, text=True, check=False, env=env, timeout=GIT_TIMEOUT,
            )
            if merged.returncode == 1:
                return False, "conflicts with current base tip"
            if merged.returncode != 0:
                return False, f"git merge-tree failed (exit {merged.returncode})"
            lines = merged.stdout.splitlines()
            if len(lines) != 1 or not SHA.fullmatch(lines[0]):
                return False, "unexpected git merge-tree output"
            return True, "clean"
    except subprocess.TimeoutExpired:
        return False, "git merge-tree timed out"


def worktree_is_clean(worktree):
    res = run(["git", "-C", worktree, "status", "--porcelain"])
    return res.returncode == 0 and res.stdout.strip() == ""


def worktree_branch(worktree):
    res = run(["git", "-C", worktree, "symbolic-ref", "--quiet", "--short", "HEAD"])
    if res.returncode != 0:
        return ""
    return res.stdout.strip()


NM_STATUS_READ = r'''
. "$1/fm-nm-run-lib.sh" >/dev/null || exit 127
out=$2
for key in id status branch; do
  if fm_nm_field_to v "$out" "$key"; then
    fm_nm_strip_quotes_to v "$v"
    printf '%s=%s\n' "$key" "$v"
  fi
done
fm_nm_field_to s "$out" status || s=
fm_nm_strip_quotes_to s "$s"
printf 'class=%s\n' "$(fm_nm_run_status_class "$s")"
if fm_nm_run_is_parked "$out"; then printf 'parked=1\n'; fi
'''


def nm_status_read(output):
    """Read `no-mistakes axi status` TOON through bin/fm-nm-run-lib.sh (fm_nm_field, fm_nm_run_status_class, fm_nm_run_is_parked).

    Returns a dict with the present id/status/branch scalars, `class`, and `parked`,
    or None when the shared library could not classify the output.
    """
    res = run(["bash", "-c", NM_STATUS_READ, "fm-landing-loop", str(BIN), output or ""])
    if res.returncode != 0:
        return None
    fields = {}
    for line in res.stdout.splitlines():
        key, sep, value = line.partition("=")
        if sep and key not in fields:
            fields[key] = value
    if not fields.get("class"):
        return None
    return fields


def no_mistakes_run_state(worktree, branch):
    """Return (busy_or_unreadable, reason). Requires checked-out branch match and explicit terminal status; fails closed otherwise.

    `no-mistakes rerun` targets the worktree's currently checked-out branch, so we must
    refuse whenever the checked-out branch differs from the task branch or cannot be read.
    Once the checked-out branch matches, a status naming a different branch belongs to a
    sibling worktree's run in the shared repository (bin/fm-crew-state.sh) and will not
    be cancelled by rerunning this branch.
    """
    if not branch:
        return True, "task branch unreadable"
    checked_out = worktree_branch(worktree)
    if not checked_out:
        return True, "worktree checked-out branch unreadable or detached"
    if checked_out != branch:
        return True, f"worktree checked-out branch ({checked_out}) does not match task branch ({branch})"
    res = run(["no-mistakes", "axi", "status"], cwd=worktree, timeout=GH_TIMEOUT)
    if res.returncode != 0:
        return True, f"no-mistakes axi status unreadable or timed out (exit {res.returncode})"
    fields = nm_status_read(res.stdout)
    if fields is None:
        return True, "no-mistakes axi status could not be classified"
    seen_status = fields.get("status")
    if seen_status is None:
        return True, "no-mistakes axi status returned no run status"
    run_branch = fields.get("branch")
    if not run_branch:
        return True, "no-mistakes axi status run branch unreadable"
    if run_branch != branch:
        return False, f"no own run (status names sibling branch {run_branch})"
    if fields["class"] == "terminal":
        return False, f"terminal status ({seen_status})"
    return True, f"no-mistakes run already active in worktree (status: {seen_status})"


def no_mistakes_current_run_id(worktree, branch):
    if not worktree or not branch:
        return ""
    res = run(["no-mistakes", "axi", "status"], cwd=worktree, timeout=GH_TIMEOUT)
    if res.returncode != 0:
        return ""
    fields = nm_status_read(res.stdout) or {}
    if fields.get("branch") != branch:
        return ""
    return fields.get("id") or ""


ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def parse_rerun_id(stdout, branch=""):
    """Extract the launched run ID from `no-mistakes rerun` stdout (rerun.go:88) or TOON `id:`."""
    clean = ANSI_RE.sub("", stdout or "")
    for line in clean.splitlines():
        m = re.search(r"\bRerun started for\s+(\S+)\s+([A-Za-z0-9][A-Za-z0-9_-]{7,})\b", line)
        if m and (not branch or m.group(1) == branch):
            return m.group(2)
    return (nm_status_read(clean) or {}).get("id") or ""


def no_mistakes_pipeline_outcome(worktree, branch, pre_run_id="", run_id=""):
    """Return (outcome, detail) where outcome is 'running', 'passed', or 'failed'.

    `no-mistakes rerun` returns a launch acknowledgement before the daemon run completes,
    so a no-mistakes inflight slot stays held until the launched run reaches a terminal
    state or parks at a gate; reap_inflight releases it without a wake, before
    calling here, once lstat proves both the task worktree and its state/<task>.meta
    record absent (teardown done). Passive post-green CI monitoring
    stays tracked as 'running' until the PR merges/closes and the run reaches terminal
    status, so a live CI monitor
    that restarts on base advance can never overlap with another admitted update or park
    unobserved. When `run_id` was captured from the rerun acknowledgement, poll that exact
    run with `--run <id>` so a later run on the same branch can never hide its failure.
    """
    if not run_id and not branch:
        return "failed", "no-mistakes inflight record missing branch"
    cmd = ["no-mistakes", "axi", "status", "--run", run_id] if run_id else ["no-mistakes", "axi", "status"]
    res = run(cmd, cwd=worktree, timeout=GH_TIMEOUT)
    if res.returncode != 0:
        return "running", f"no-mistakes axi status unreadable or timed out (exit {res.returncode})"
    fields = nm_status_read(res.stdout)
    if fields is None:
        return "running", "no-mistakes axi status could not be classified"
    seen_status = fields.get("status")
    run_branch = fields.get("branch")
    seen_id = fields.get("id") or ""
    if not seen_status:
        return "running", "no-mistakes axi status missing status"
    if run_id:
        if seen_id and seen_id != run_id:
            return "running", f"no-mistakes axi status returned run {seen_id} instead of launched {run_id}"
        if branch and run_branch and run_branch != branch:
            return "failed", f"launched run {run_id} targeted branch {run_branch} instead of {branch}"
    else:
        if not run_branch:
            return "running", "no-mistakes axi status missing branch"
        if run_branch != branch:
            return "running", f"waiting for {branch} run status (currently observing {run_branch})"
        if pre_run_id and seen_id and seen_id == pre_run_id:
            return "running", f"waiting for rerun to supersede prior run {pre_run_id}"
    if fields["class"] == "terminal":
        if seen_status == "completed":
            return "passed", f"no-mistakes rerun completed ({seen_status})"
        return "failed", f"no-mistakes rerun ended with status {seen_status}"
    if fields.get("parked"):
        return "failed", f"no-mistakes rerun parked at gate (run {seen_id or run_id or 'unknown'})"
    return "running", f"no-mistakes rerun still active (status: {seen_status})"


def inflight_status(entry):
    run_dir = Path(entry["run_dir"])
    if (run_dir / "result.json").exists():
        return "done"
    try:
        with open(run_dir / "lock", "a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return "done" if (run_dir / "result.json").exists() else "crashed"
    except BlockingIOError:
        return "running"
    except OSError:
        return "crashed"


def path_positively_absent(path):
    """Return True only when os.lstat proves path does not exist; permission and I/O errors fail closed."""
    if not path:
        return False
    try:
        os.lstat(path)
        return False
    except OSError as exc:
        return exc.errno in (errno.ENOENT, errno.ENOTDIR)


def reap_inflight(home, state_doc, state_path=None):
    inflight = state_doc.setdefault("inflight", {})
    backoff = state_doc.setdefault("backoff", {})
    completed = state_doc.setdefault("completed_heads", {})
    pending_wakes = state_doc.setdefault("pending_wakes", {})
    for wake_key, pending in list(pending_wakes.items()):
        dedup = f"{pending['task']}:{pending['kind']}:{pending.get('head') or ''}"
        delivered = emit_wake_once(
            home,
            state_doc,
            pending["task"],
            pending["pr"],
            pending["head"],
            pending["kind"],
            pending["message"],
            state_path=state_path,
        ) or (dedup in state_doc.get("emitted_wakes", {}))
        if delivered:
            pending_wakes.pop(wake_key, None)
    still_running = {}
    tracked_dirs = set()
    for task, entry in list(inflight.items()):
        tracked_dirs.add(str(Path(entry["run_dir"]).resolve()))
        run_dir = Path(entry["run_dir"])
        st = inflight_status(entry)
        if st == "running":
            still_running[task] = entry
            continue
        meta_path = str(home.state / f"{task}.meta")
        if (
            entry.get("mode") == "no-mistakes"
            and path_positively_absent(entry.get("worktree") or "")
            and path_positively_absent(meta_path)
        ):
            append_event(home, task, entry["pr"], entry["head"], "update-released",
                         f"task worktree and record removed ({entry.get('worktree') or '(unset)'}); released serial slot")
            continue
        result = read_json(run_dir / "result.json", {})
        rc = result.get("rc", 1 if st == "crashed" else 0)
        detail = result.get("detail") or (f"exited {rc}" if st == "done" else "update worker exited without result")
        if rc == 0 and entry.get("mode") == "no-mistakes":
            outcome, nm_detail = no_mistakes_pipeline_outcome(
                entry["worktree"],
                entry.get("branch", ""),
                entry.get("pre_run_id", ""),
                run_id=str(result.get("run_id") or ""),
            )
            if outcome == "running":
                still_running[task] = entry
                continue
            detail = nm_detail
            if outcome != "passed":
                rc = 1
        if rc == 0:
            append_event(home, task, entry["pr"], entry["head"], "update-completed", detail)
            backoff.pop(task, None)
            completed[task] = {"head": entry["head"], "at": int(time.time())}
        else:
            backoff[task] = {"until": int(time.time()) + RETRY_SECS, "head": entry["head"], "reason": detail}
            append_event(home, task, entry["pr"], entry["head"], "update-failed", detail)
            msg = f"base update for {entry['pr']} failed: {detail[:200]} (log: {run_dir / 'output.log'})"
            dedup = f"{task}:update-failed:{entry['head'] or ''}"
            delivered = emit_wake_once(
                home, state_doc, task, entry["pr"], entry["head"], "update-failed",
                msg,
                state_path=state_path,
            ) or (dedup in state_doc.get("emitted_wakes", {}))
            if not delivered:
                pending_wakes[dedup] = {
                    "task": task,
                    "pr": entry["pr"],
                    "head": entry["head"],
                    "kind": "update-failed",
                    "message": msg,
                }
    # Also detect any live detached updater whose state.json write was interrupted
    # before persisting, so serial admission (MAX_INFLIGHT) holds even across SIGKILL.
    runs_dir = home.root / "runs"
    if runs_dir.is_dir():
        for run_dir in sorted(runs_dir.iterdir()):
            if not run_dir.is_dir():
                continue
            resolved = str(run_dir.resolve())
            if resolved in tracked_dirs or (run_dir / "result.json").exists():
                continue
            if inflight_status({"run_dir": str(run_dir)}) == "running":
                req = read_json(run_dir / "request.json", {})
                task = str(req.get("task") or run_dir.name)
                if task not in still_running:
                    still_running[task] = {
                        "task": task,
                        "pr": str(req.get("pr") or ""),
                        "head": str(req.get("head") or ""),
                        "base_tip": str(req.get("base_tip") or ""),
                        "mode": str(req.get("mode") or ""),
                        "worktree": str(req.get("worktree") or ""),
                        "branch": str(req.get("branch") or ""),
                        "pre_run_id": str(req.get("pre_run_id") or ""),
                        "run_dir": str(run_dir),
                        "started_at": int(req.get("at") or time.time()),
                    }
    state_doc["inflight"] = still_running
    return still_running


def launch_update(home, item, base_name, base_tip, state_doc, state_path):
    task = item["task"]
    meta = item["meta"]
    mode = meta["mode"]
    worktree = meta.get("worktree", "")
    branch = meta.get("branch") or item["view"].get("headRefName") or ""
    head = item["view"]["headRefOid"]
    pre_run_id = no_mistakes_current_run_id(worktree, branch) if mode == "no-mistakes" else ""
    run_id = f"{task}-{head[:10]}-{int(time.time())}"
    run_dir = home.root / "runs" / run_id
    run_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    pr_match = PR_URL.fullmatch(item["pr"])
    request = {
        "task": task,
        "pr": item["pr"],
        "owner": pr_match.group(1) if pr_match else "",
        "repo": pr_match.group(2) if pr_match else "",
        "number": int(pr_match.group(3)) if pr_match else item.get("number", 0),
        "mode": mode,
        "worktree": worktree,
        "branch": branch,
        "pre_run_id": pre_run_id,
        "head": head,
        "base_name": base_name,
        "base_tip": base_tip,
        "at": int(time.time()),
    }
    req_text = json.dumps(request, indent=1) + "\n"
    write_atomic(run_dir / "request.json", req_text)
    lock = open(run_dir / "lock", "a+")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    # Persist admission BEFORE spawning so an interruption right after Popen cannot
    # break serial admission on the next pass.
    inflight_entry = {
        "task": task,
        "pr": item["pr"],
        "head": head,
        "base_tip": base_tip,
        "mode": mode,
        "worktree": worktree,
        "branch": branch,
        "pre_run_id": pre_run_id,
        "run_dir": str(run_dir),
        "started_at": request["at"],
    }
    state_doc.setdefault("inflight", {})[task] = inflight_entry
    write_atomic(state_path, json.dumps(state_doc, sort_keys=True, indent=1) + "\n")
    req_r, req_w = os.pipe()
    try:
        os.write(req_w, req_text.encode("utf-8"))
        os.close(req_w)
        req_w = -1
        subprocess.Popen(
            [sys.executable, str(Path(__file__).resolve()), "_update", str(run_dir), str(lock.fileno()), str(req_r)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            pass_fds=(lock.fileno(), req_r),
            start_new_session=True,
            env=home.env(),
        )
    except Exception:
        state_doc.get("inflight", {}).pop(task, None)
        write_atomic(state_path, json.dumps(state_doc, sort_keys=True, indent=1) + "\n")
        raise
    finally:
        if req_w >= 0:
            os.close(req_w)
        os.close(req_r)
        lock.close()
    append_event(home, task, item["pr"], head, "update-started", f"updating onto {base_name} ({base_tip[:10]}) via {mode}")


RERUN_ADMITTED = b"fm-cpu-pass: pipeline-start admitted: "
RERUN_CLAIMED = re.compile(
    rb"fm-cpu-pass: pipeline-start: this start was admitted by its enclosing start \(pid [0-9]+\); not queued again"
)
RERUN_NOISE = ("progress:", "calibration:", "fallback:", "fm-cpu-pass:")


def capture_rerun(proc, log, duration_key):
    """Drain both pipes and stop only when an admitted rerun goes quiet."""
    # The admission owner and duration runner share stderr with the client.
    # Only their complete grant and task-keyed progress records arm/renew the clock.
    progress = re.compile(
        rb"progress: " + re.escape(json.dumps(duration_key, ensure_ascii=False)[:-1].encode("utf-8"))
        + rb' elapsed=([0-9]+\.[0-9]+)s output_bytes=[0-9]+ tree_cpu=[0-9]+\.[0-9]+s"'
    )
    stdout = bytearray()
    stderr_prefix = b""
    stderr_clipped = False
    last_stderr = ""
    last_elapsed = -1.0
    deadline = None
    stopped = False
    log_error = ""

    def observe_stderr(chunk):
        nonlocal stderr_prefix, stderr_clipped, last_stderr, last_elapsed, deadline
        # Keep only the start of a long line: a continuation cannot become a grant or progress.
        lines = chunk.split(b"\n")
        for i, part in enumerate(lines):
            room = 1024 - len(stderr_prefix)
            stderr_prefix += part[:room]
            stderr_clipped |= len(part) > room
            if i == len(lines) - 1:
                break
            if not stopped:
                if deadline is None:
                    # The grant reason can carry checkout/pool paths longer than the retained prefix.
                    if (stderr_prefix.startswith(RERUN_ADMITTED) and len(stderr_prefix) > len(RERUN_ADMITTED)
                            or (not stderr_clipped and RERUN_CLAIMED.fullmatch(stderr_prefix))):
                        deadline = time.monotonic() + UPDATE_TIMEOUT
                elif (not stderr_clipped and (event := progress.fullmatch(stderr_prefix))
                      and (elapsed := float(event[1])) > last_elapsed):
                    last_elapsed = elapsed
                    deadline = time.monotonic() + UPDATE_TIMEOUT
            text = stderr_prefix.decode("utf-8", errors="replace").strip()
            if text and not text.startswith(RERUN_NOISE):
                last_stderr = text[:200]
            stderr_prefix = b""
            stderr_clipped = False

    def relay(stream, size):
        nonlocal log_error
        chunk = os.read(stream.fileno(), size)
        if chunk:
            if stream is proc.stderr:
                observe_stderr(chunk)
            else:
                stdout.extend(chunk)
            if not log_error:
                try:
                    if log.write(chunk) != len(chunk):
                        log_error = "short write to rerun output log"
                except OSError as exc:
                    # A failed sink must not abandon the wrapper, its pipes, or the slot.
                    log_error = str(exc)
        return len(chunk)

    def drain_queued(stream):
        remaining = struct.unpack("i", fcntl.ioctl(stream.fileno(), termios.FIONREAD, bytes(4)))[0]
        while remaining > 0:
            copied = relay(stream, min(remaining, 65536))
            if not copied:
                break
            remaining -= copied

    with selectors.DefaultSelector() as streams:
        for stream in (proc.stdout, proc.stderr):
            streams.register(stream, selectors.EVENT_READ)
        while proc.poll() is None:
            # The poll notices wrapper exit even if a descendant still holds its pipes.
            wait = 1.0 if deadline is None or stopped else max(0.0, min(1.0, deadline - time.monotonic()))
            if streams.get_map():
                for ready, _ in streams.select(wait):
                    if not relay(ready.fileobj, 65536):
                        streams.unregister(ready.fileobj)
            else:
                try:
                    proc.wait(timeout=wait)
                except subprocess.TimeoutExpired:
                    pass
            if deadline is None or stopped or time.monotonic() < deadline or proc.poll() is not None:
                continue
            # Give already queued progress a chance before tripping, without waiting on a noisy writer.
            if proc.stderr.fileno() in streams.get_map():
                drain_queued(proc.stderr)
            if time.monotonic() < deadline or proc.poll() is not None:
                continue
            # The wrapper owns the nested child's TERM-to-KILL stop, not this observer.
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                proc.terminate()
            stopped = True
        for stream in (proc.stdout, proc.stderr):
            drain_queued(stream)
    if stderr_prefix:
        observe_stderr(b"\n")
    return stdout.decode("utf-8", errors="replace"), last_stderr, stopped, log_error


def update_worker(run_dir_str, fd_str, req_fd_str):
    run_dir = Path(run_dir_str)
    with os.fdopen(int(req_fd_str), "r", encoding="utf-8") as req_stream:
        req = json.load(req_stream)
    worktree = req["worktree"]
    mode = req["mode"]
    base_name = req["base_name"]
    base_tip = req["base_tip"]
    expected_head = req["head"]
    log_path = run_dir / "output.log"
    log_error = ""
    rc = 1
    detail = ""
    launched_run_id = ""
    try:
        if mode == "no-mistakes":
            expected_branch = str(req.get("branch") or "")
            checked_out = worktree_branch(worktree)
            real_nm = shutil.which("no-mistakes")
            if not expected_branch or checked_out != expected_branch:
                rc = 1
                detail = (
                    f"worktree checked-out branch ({checked_out or 'detached'}) "
                    f"does not match task branch ({expected_branch or '(unset)'}) before rerun"
                )
                log_path.write_text(detail + "\n", encoding="utf-8")
            elif not real_nm:
                rc = 127
                detail = "no-mistakes executable not found on PATH"
                log_path.write_text(detail + "\n", encoding="utf-8")
            else:
                # Re-verify the checked-out branch AFTER fm-duration.py/fm-cpu-pass
                # grants admission, immediately before exec'ing the real no-mistakes binary,
                # while keeping the command line `no-mistakes rerun` so admission still
                # classifies it as a pipeline-start command.
                guard_bin = run_dir / "guard-bin"
                guard_bin.mkdir(mode=0o700, parents=True, exist_ok=True)
                guard_nm = guard_bin / "no-mistakes"
                guard_nm.write_text(
                    "#!/usr/bin/env bash\n"
                    "set -u\n"
                    "cur=$(git symbolic-ref --quiet --short HEAD 2>/dev/null) || {\n"
                    "  printf 'worktree checked-out branch unreadable or detached before rerun\\n' >&2\n"
                    "  exit 1\n"
                    "}\n"
                    "if [ \"$cur\" != \"${FM_LANDING_EXPECTED_BRANCH:-}\" ]; then\n"
                    "  printf 'worktree checked-out branch (%s) does not match task branch (%s) before rerun\\n' \"$cur\" \"${FM_LANDING_EXPECTED_BRANCH:-}\" >&2\n"
                    "  exit 1\n"
                    "fi\n"
                    "exec \"${FM_LANDING_REAL_NM:?}\" \"$@\"\n",
                    encoding="utf-8",
                )
                os.chmod(guard_nm, 0o700)
                worker_env = os.environ.copy()
                worker_env["PATH"] = f"{guard_bin}:{worker_env.get('PATH', '')}"
                worker_env["FM_LANDING_EXPECTED_BRANCH"] = expected_branch
                worker_env["FM_LANDING_REAL_NM"] = real_nm
                if req.get("task"):
                    worker_env["FM_TASK_ID"] = str(req["task"])
                else:
                    worker_env.pop("FM_TASK_ID", None)
                author_models = load_duration_module().merged_author_models_value(
                    state_dir=os.environ.get("FM_STATE_OVERRIDE") or None,
                    task_id=req.get("task"),
                    environ=worker_env,
                )
                if author_models is not None:
                    worker_env["NM_AUTHOR_MODELS"] = author_models
                duration_bin = str(BIN / "fm-duration.py")
                if os.environ.get("FM_TEST_SEAM") == "1" and os.environ.get("FM_LANDING_LOOP_DURATION_BIN"):
                    duration_bin = os.environ["FM_LANDING_LOOP_DURATION_BIN"]
                duration_key = f"fm-landing-update-{req['task']}"
                cmd = [
                    sys.executable,
                    duration_bin,
                    "run",
                    "--pipeline-priority",
                    "merge-train",
                    duration_key,
                    "--",
                    "no-mistakes",
                    "rerun",
                ]
                with log_path.open("wb", buffering=0) as log, subprocess.Popen(
                    cmd,
                    cwd=worktree,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    start_new_session=True,
                    env=worker_env,
                ) as proc:
                    stdout, last_stderr, stopped, log_error = capture_rerun(proc, log, duration_key)
                rc = 124 if stopped else proc.returncode
                if stopped:
                    detail = f"no-mistakes rerun timed out after {UPDATE_TIMEOUT}s without progress post-admission"
                elif rc == 0:
                    launched_run_id = parse_rerun_id(stdout, expected_branch)
                    detail = "no-mistakes rerun launched"
                else:
                    last_stdout = next((line for raw in reversed(stdout.splitlines()) if (line := raw.strip())
                                        and not line.startswith(RERUN_NOISE)), "")
                    detail = last_stdout[:200] or last_stderr or f"no-mistakes rerun exited {rc}"
        elif mode == "direct-PR":
            # Use GitHub's server-side update-branch API bound to expected_head_sha
            # so the local task worktree is never mutated, ignored local files cannot
            # be overwritten, and unpushed local commits can never be published.
            # Re-check the live base tip immediately before the call (matching
            # bin/fm-pr-merge.sh's pre-call base-tip check) and poll after HTTP 202
            # until the PR head actually advances before reporting completion.
            owner = req.get("owner") or ""
            repo_name = req.get("repo") or ""
            number = req.get("number") or 0
            pr_url = req.get("pr") or ""
            if not (owner and repo_name and number and pr_url and SHA.fullmatch(expected_head) and SHA.fullmatch(base_tip)):
                rc = 2
                detail = "direct-PR update missing canonical owner/repo/number, pr URL, head SHA, or base tip"
                log_path.write_text(detail + "\n", encoding="utf-8")
            else:
                logs = []
                # Single atomic GraphQL snapshot of state, isDraft, baseRefName, headRefOid,
                # and live baseRef.target.oid immediately before PUT /update-branch (avoids
                # both a second round-trip and stale PR baseRefOid caching).
                pre_view = gh_pr_live_snapshot(owner, repo_name, number)
                if not pre_view:
                    rc = 1
                    detail = f"could not re-verify live PR state and {base_name} tip before update-branch"
                elif str(pre_view.get("state", "")).upper() != "OPEN" or pre_view.get("isDraft") is not False:
                    rc = 1
                    detail = f"PR is no longer open/non-draft before update-branch (state={pre_view.get('state')})"
                elif pre_view.get("baseRefName") != base_name:
                    rc = 1
                    detail = f"PR retargeted ({pre_view.get('baseRefName')} != proved {base_name}) before update-branch"
                elif pre_view.get("headRefOid") != expected_head:
                    rc = 1
                    detail = f"PR head moved ({str(pre_view.get('headRefOid', ''))[:10]} != proved {expected_head[:10]}) before update-branch"
                elif pre_view.get("liveBaseTip") != base_tip:
                    rc = 1
                    detail = f"live {base_name} advanced ({str(pre_view.get('liveBaseTip', ''))[:10]} != proved {base_tip[:10]}) before update-branch"
                else:
                    endpoint = f"repos/{owner}/{repo_name}/pulls/{number}/update-branch"
                    cmd = ["gh", "api", "-X", "PUT", endpoint, "-f", f"expected_head_sha={expected_head}"]
                    done = run(cmd, timeout=GH_TIMEOUT)
                    logs.append(f"$ {' '.join(cmd)}\n{done.stdout}{done.stderr}\n")
                    if done.returncode != 0:
                        rc = done.returncode
                        detail = f"update-branch failed (exit {rc}): {(done.stderr or done.stdout).strip()[:160]}"
                    else:
                        deadline = time.monotonic() + max(1, UPDATE_POLL_SECS)
                        advanced_to = ""
                        while True:
                            rem = deadline - time.monotonic()
                            if rem <= 0:
                                break
                            live_view = gh_pr_view(pr_url, timeout=min(GH_TIMEOUT, max(0.5, rem)))
                            if time.monotonic() > deadline:
                                break
                            live_head = live_view.get("headRefOid", "") if live_view else ""
                            if live_head and live_head != expected_head:
                                advanced_to = live_head
                                break
                            rem_after = deadline - time.monotonic()
                            if rem_after <= 0:
                                break
                            time.sleep(min(2.0, rem_after))
                        if advanced_to:
                            rc = 0
                            detail = f"updated {owner}/{repo_name}#{number} server-side from {expected_head[:10]} to {advanced_to[:10]}"
                        else:
                            rc = 1
                            detail = f"update-branch accepted for {expected_head[:10]} but PR head did not advance within {UPDATE_POLL_SECS}s"
                log_path.write_text("".join(logs), encoding="utf-8")
        else:
            detail = f"unsupported delivery mode: {mode}"
            rc = 2
    except Exception as exc:
        detail = f"{type(exc).__name__}: {exc}"
        rc = 1
    result_doc = {"rc": rc, "detail": detail, "at": int(time.time())}
    if launched_run_id:
        result_doc["run_id"] = launched_run_id
    if log_error:
        result_doc["log_error"] = log_error
    write_atomic(run_dir / "result.json", json.dumps(result_doc) + "\n")
    try:
        os.close(int(fd_str))
    except OSError:
        pass


def assess_candidates(home, inflight=None, backoff=None, completed_heads=None, repo_filter=None):
    inflight = inflight or {}
    backoff = backoff or {}
    completed_heads = completed_heads or {}
    auto_review = load_auto_review()
    rows = []
    now = time.time()
    for item in ship_tasks(home, repo_filter=repo_filter):
        task = item["task"]
        pr = item["pr"]
        meta = item["meta"]
        entry = {
            "task": task,
            "pr": pr,
            "number": item["number"],
            "mode": meta["mode"],
            "action": "skip",
            "reason": "",
            "behind_by": None,
            "head": None,
            "base_name": None,
            "base_tip": None,
            "view": None,
            "meta": meta,
        }
        if task in inflight:
            entry["action"] = "inflight"
            entry["head"] = inflight[task]["head"]
            entry["reason"] = "base update already running"
            rows.append(entry)
            continue
        view = gh_pr_view(pr)
        if not view:
            entry["action"] = "unreadable"
            entry["reason"] = "could not read PR from forge"
            rows.append(entry)
            continue
        entry["view"] = view
        head = view["headRefOid"]
        base_name = view.get("baseRefName") or "main"
        entry["head"] = head
        entry["base_name"] = base_name
        if str(view.get("state", "")).upper() != "OPEN":
            entry["action"] = "closed"
            entry["reason"] = f"PR state is {view.get('state')}"
            rows.append(entry)
            continue
        if view.get("isDraft") is not False:
            entry["action"] = "draft"
            entry["reason"] = "PR is a draft"
            rows.append(entry)
            continue
        if view.get("mergeable") == "CONFLICTING" or view.get("mergeStateStatus") == "DIRTY":
            entry["action"] = "conflict"
            entry["reason"] = "PR has merge conflicts with base"
            rows.append(entry)
            continue
        cmp = gh_compare(item["owner"], item["repo"], base_name, head)
        if not cmp:
            entry["action"] = "unreadable"
            entry["reason"] = "could not compare PR head against base"
            rows.append(entry)
            continue
        entry["behind_by"] = cmp["behind_by"]
        entry["base_tip"] = cmp["base_tip"]
        if cmp["behind_by"] == 0:
            entry["action"] = "at-tip"
            entry["reason"] = "already contains base tip; handled by auto-review/merge lane"
            rows.append(entry)
            continue
        bo = backoff.get(task)
        if bo and bo.get("head") == head and now < bo.get("until", 0):
            entry["action"] = "backoff"
            entry["reason"] = f"waiting after failed update: {bo.get('reason', '')}"
            rows.append(entry)
            continue
        done_head = completed_heads.get(task)
        if done_head and done_head.get("head") == head:
            entry["action"] = "updated"
            entry["reason"] = "update already ran for this head; waiting for forge head to advance"
            rows.append(entry)
            continue
        rollup = view.get("statusCheckRollup")
        problems = auto_review.checks_not_green(rollup) if isinstance(rollup, list) else None
        if problems is None:
            entry["action"] = "waiting"
            entry["reason"] = "check rollup unreadable"
            rows.append(entry)
            continue
        pending = [name for st, name in problems if st == "pending"]
        if pending:
            entry["action"] = "waiting-ci"
            entry["reason"] = f"checks still running: {', '.join(pending[:3])}"
            rows.append(entry)
            continue
        has_pass, _ = review_verified(home, task, pr, head, view.get("baseRefOid") or cmp["base_tip"])
        failed = [name for st, name in problems if st != "pending"]
        if failed and not has_pass:
            entry["action"] = "red-checks"
            entry["reason"] = f"red checks without PASS: {', '.join(failed[:3])}"
            rows.append(entry)
            continue
        worktree = meta.get("worktree", "")
        if not worktree or not os.path.isdir(worktree):
            entry["action"] = "held"
            entry["reason"] = f"worktree missing: {worktree or '(unset)'}"
            rows.append(entry)
            continue
        if meta["mode"] == "no-mistakes":
            if not worktree_is_clean(worktree):
                entry["action"] = "held"
                entry["reason"] = "worktree has uncommitted changes"
                rows.append(entry)
                continue
            nm_busy, nm_reason = no_mistakes_run_state(worktree, meta.get("branch") or view.get("headRefName") or "")
            if nm_busy:
                entry["action"] = "busy"
                entry["reason"] = nm_reason
                rows.append(entry)
                continue
        clean, detail = check_clean_merge_tree(worktree, cmp["base_tip"], head)
        if not clean:
            entry["action"] = "conflict" if "conflict" in detail else "held"
            entry["reason"] = detail
            rows.append(entry)
            continue
        entry["action"] = "update"
        entry["reason"] = f"behind {base_name} by {cmp['behind_by']} ({'PASS verified' if has_pass else 'checks green'})"
        rows.append(entry)
    return rows


def run_step(home, no_reconcile=False, repo_filter=None):
    home.root.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_file = open(home.root / "lock", "a+")
    try:
        fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock_file.close()
        return 0
    try:
        state_path = home.root / "state.json"
        state_doc = read_json(state_path, {"v": 1, "inflight": {}, "backoff": {}, "emitted_wakes": {}, "tasks": {}})
        # Phase 1: run reconcile + auto-review/merge independently of Main's watcher.
        if not no_reconcile:
            reconcile_bin = str(BIN / "fm-pr-ready-reconcile.sh")
            if os.environ.get("FM_TEST_SEAM") == "1" and os.environ.get("FM_LANDING_LOOP_RECONCILE_BIN"):
                reconcile_bin = os.environ["FM_LANDING_LOOP_RECONCILE_BIN"]
            # The watcher's stall interval (fm_pr_ready_reconcile_secs) bounds the pass
            # and is handed down to the helper's own reads.
            script = (
                '. "$1/fm-timeout-lib.sh" || exit 127\n'
                'FM_PR_READY_RECONCILE_TIMEOUT=$(fm_pr_ready_reconcile_secs)\n'
                'export FM_PR_READY_RECONCILE_TIMEOUT\n'
                'exec "$2" "$1/fm-duration.py" keep-going "$FM_PR_READY_RECONCILE_TIMEOUT" -- "$3"\n'
            )
            try:
                rc = subprocess.run(
                    ["bash", "-c", script, "fm-landing-loop", str(BIN), sys.executable, reconcile_bin],
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                    env=home.env(),
                ).returncode
            except OSError:
                rc = 127
            state_doc["last_reconcile"] = {"at": int(time.time()), "rc": rc}
        # Phase 2: collect finished detached base-update workers.
        inflight = reap_inflight(home, state_doc, state_path=state_path)
        # Phase 3: assess stale-base PRs and admit up to MAX_INFLIGHT serial updates.
        rows = assess_candidates(home, inflight=inflight,
                                 backoff=state_doc.get("backoff"), completed_heads=state_doc.get("completed_heads"),
                                 repo_filter=repo_filter)
        admitted = len(inflight)
        summary = {}
        for row in rows:
            task = row["task"]
            summary[task] = {
                "pr": row["pr"],
                "head": row["head"],
                "behind_by": row["behind_by"],
                "action": row["action"],
                "reason": row["reason"],
                "at": int(time.time()),
            }
            if row["action"] == "conflict":
                emit_wake_once(home, state_doc, task, row["pr"], row["head"], "conflict",
                               f"{row['pr']} has merge conflicts against {row['base_name']}; needs conflict resolution",
                               state_path=state_path)
            elif row["action"] == "update" and admitted < MAX_INFLIGHT:
                launch_update(home, row, row["base_name"], row["base_tip"], state_doc, state_path)
                summary[task]["action"] = "inflight"
                summary[task]["reason"] = f"launched {row['mode']} base update"
                admitted += 1
        state_doc["tasks"] = summary
        state_doc["last_step_at"] = int(time.time())
        write_atomic(state_path, json.dumps(state_doc, sort_keys=True, indent=1) + "\n")
        return 0
    finally:
        lock_file.close()


def cmd_plan(home, as_json=False, repo_filter=None):
    state_doc = read_json(home.root / "state.json", {"inflight": {}, "backoff": {}})
    rows = assess_candidates(home,
                             inflight=state_doc.get("inflight"), backoff=state_doc.get("backoff"),
                             completed_heads=state_doc.get("completed_heads"), repo_filter=repo_filter)
    out = [{k: v for k, v in r.items() if k not in ("view", "meta")} for r in rows]
    if as_json:
        print(json.dumps({"tasks": out, "max_inflight": MAX_INFLIGHT}, indent=1))
        return 0
    if not out:
        print("landing-loop: no registered GitHub ship PRs")
        return 0
    for r in out:
        behind = "-" if r["behind_by"] is None else str(r["behind_by"])
        print(f"#{r['number']:4d} {r['action']:10s} behind={behind:3s} {r['task']} ({r['reason']})")
    return 0


def plan_train_batch(worktree, base_tip, candidates, max_members=5):
    """Greedily select up to max_members PRs that merge cleanly onto base_tip cumulatively.

    Uses an isolated bare scratch repository borrowing objects from worktree so no worktree
    config, hooks, or files are touched while proving conflict-free composition.
    Returns (selected, excluded, final_tree).
    """
    wt = Path(worktree)
    fetch_missing_commits(wt, [base_tip, *(c["head"] for c in candidates)])
    selected, excluded = [], []
    final_tree = None
    with tempfile.TemporaryDirectory(prefix="fm-train-plan-") as scratch:
        env, error = isolated_scratch_repo(wt, scratch)
        if error:
            return [], [{"pr": c["pr"], "reason": error} for c in candidates], None
        cur_commit = base_tip
        for cand in candidates:
            if len(selected) >= max_members:
                excluded.append({"pr": cand["pr"], "head": cand["head"], "reason": f"batch cap ({max_members}) reached"})
                continue
            head = cand["head"]
            if subprocess.run(["git", "cat-file", "-e", f"{head}^{{commit}}"], capture_output=True, env=env, timeout=GIT_TIMEOUT).returncode != 0:
                excluded.append({"pr": cand["pr"], "head": head, "reason": "commit unavailable in object store"})
                continue
            merged = subprocess.run(
                ["git", "-c", f"core.attributesFile={os.devnull}", "merge-tree", "--write-tree", "--no-messages", cur_commit, head],
                capture_output=True, text=True, check=False, env=env, timeout=GIT_TIMEOUT,
            )
            if merged.returncode == 1:
                excluded.append({"pr": cand["pr"], "head": head, "reason": "conflicts with train batch"})
                continue
            if merged.returncode != 0:
                excluded.append({"pr": cand["pr"], "head": head, "reason": f"merge-tree failed (exit {merged.returncode})"})
                continue
            tree_lines = merged.stdout.splitlines()
            if len(tree_lines) != 1 or not SHA.fullmatch(tree_lines[0]):
                excluded.append({"pr": cand["pr"], "head": head, "reason": "unexpected merge-tree output"})
                continue
            tree = tree_lines[0]
            ct = subprocess.run(
                ["git", "commit-tree", tree, "-p", cur_commit, "-p", head, "-m", f"train member {cand['pr']}"],
                capture_output=True, text=True, check=False, env=env, timeout=GIT_TIMEOUT,
            )
            if ct.returncode != 0 or not SHA.fullmatch(ct.stdout.strip()):
                excluded.append({"pr": cand["pr"], "head": head, "reason": "commit-tree failed in scratch repo"})
                continue
            cur_commit = ct.stdout.strip()
            final_tree = tree
            selected.append(cand)
    return selected, excluded, final_tree


def format_train_closes_block(members):
    lines = ["<!-- firstmate-backlog-closes:begin -->"]
    for member in members:
        lines.append(f"Train-member: {member['pr']}")
    lines.append("<!-- firstmate-backlog-closes:end -->")
    return "\n".join(lines) + "\n"


def cmd_train(home, repo_filter=None, prs_csv=None, max_members=5,
              worktree=None, branch=None, base_name="main", build=False, as_json=False):
    candidates = []
    excluded_pre = []
    first_meta = {}
    if prs_csv:
        if not repo_filter or "/" not in repo_filter:
            print("error: --prs requires --repo <owner/repo>", file=sys.stderr)
            return 2
        if not worktree:
            print("error: --prs requires --worktree DIR (a checkout of the PRs' repository)", file=sys.stderr)
            return 2
        for tok in [t.strip() for t in prs_csv.split(",") if t.strip()]:
            if not re.fullmatch(r"[1-9][0-9]*", tok):
                print(f"error: invalid PR number: {tok}", file=sys.stderr)
                return 2
            url = f"https://github.com/{repo_filter}/pull/{tok}"
            view = gh_pr_view(url)
            if not view:
                excluded_pre.append({"pr": url, "head": None, "reason": "could not read PR from forge"})
                continue
            if str(view.get("state", "")).upper() != "OPEN":
                excluded_pre.append({"pr": url, "head": view["headRefOid"], "reason": f"PR state is {view.get('state')}"})
                continue
            if view.get("isDraft") is not False:
                excluded_pre.append({"pr": url, "head": view["headRefOid"], "reason": "PR is a draft"})
                continue
            cand_base = view.get("baseRefName") or ""
            if cand_base != base_name:
                excluded_pre.append({"pr": url, "head": view["headRefOid"], "reason": f"targets base {cand_base or '(unknown)'}, not {base_name}"})
                continue
            candidates.append({
                "task": f"pr-{tok}",
                "pr": url,
                "number": int(tok),
                "head": view["headRefOid"],
                "base_name": cand_base,
            })
        owner, repo = repo_filter.split("/", 1)
    else:
        state_doc = read_json(home.root / "state.json", {"inflight": {}, "backoff": {}})
        rows = assess_candidates(home,
                                 inflight=state_doc.get("inflight"), backoff=state_doc.get("backoff"),
                                 completed_heads=state_doc.get("completed_heads"), repo_filter=repo_filter)
        owner = repo = None
        for r in rows:
            if r["action"] in ("update", "at-tip"):
                cand_base = r["base_name"] or ""
                if cand_base != base_name:
                    excluded_pre.append({"pr": r["pr"], "head": r["head"], "reason": f"targets base {cand_base or '(unknown)'}, not {base_name}"})
                    continue
                match = PR_URL.fullmatch(r["pr"])
                if owner is None:
                    owner, repo = match.group(1), match.group(2)
                    first_meta = r["meta"]
                elif f"{match.group(1)}/{match.group(2)}".lower() != f"{owner}/{repo}".lower():
                    excluded_pre.append({"pr": r["pr"], "head": r["head"], "reason": f"in {match.group(1)}/{match.group(2)}, not train repository {owner}/{repo}"})
                    continue
                candidates.append({
                    "task": r["task"],
                    "pr": r["pr"],
                    "number": r["number"],
                    "head": r["head"],
                    "base_name": cand_base,
                })
            else:
                excluded_pre.append({"pr": r["pr"], "head": r["head"], "reason": r["reason"] or r["action"]})
    if not candidates:
        out = {"ok": True, "selected": [], "excluded": excluded_pre, "closes_block": ""}
        print(json.dumps(out, indent=1) if as_json else "landing-loop train: no eligible PRs")
        return 0
    wt = worktree or first_meta.get("worktree", "")
    wt_top = run(["git", "-C", wt, "rev-parse", "--show-toplevel"], timeout=GIT_TIMEOUT) if wt and os.path.isdir(wt) else None
    if not wt_top or wt_top.returncode != 0 or not wt_top.stdout.strip() or os.path.realpath(wt_top.stdout.strip()) != os.path.realpath(wt):
        print(f"error: train worktree {wt or '(unset)'} is not a git worktree root; pass --worktree DIR", file=sys.stderr)
        return 2
    cmp = gh_compare(owner, repo, base_name, candidates[0]["head"])
    if not cmp:
        print(f"error: could not resolve live tip of {owner}/{repo} {base_name}", file=sys.stderr)
        return 1
    base_tip = cmp["base_tip"]
    selected, excluded_plan, final_tree = plan_train_batch(wt, base_tip, candidates, max_members=max_members)
    excluded = excluded_pre + excluded_plan
    closes_block = format_train_closes_block(selected) if selected else ""
    built_head = None
    intent_path = None
    if build:
        if not selected:
            print("error: no conflict-free PRs selected for train", file=sys.stderr)
            return 1
        if not worktree or not branch:
            print("error: --build requires --worktree DIR and --branch NAME", file=sys.stderr)
            return 2
        if not worktree_is_clean(worktree):
            print(f"error: train worktree {worktree} is not clean", file=sys.stderr)
            return 1
        if run(["git", "-C", worktree, "show-ref", "--verify", "--quiet", f"refs/heads/{branch}"], timeout=GIT_TIMEOUT).returncode == 0:
            print(f"error: branch {branch} already exists; pick a new branch name to preserve existing commits", file=sys.stderr)
            return 1
        run(["git", "-C", worktree, "fetch", "--quiet", "origin", base_name, *(m["head"] for m in selected)], timeout=GIT_TIMEOUT)
        original_ref = worktree_branch(worktree) or run(
            ["git", "-C", worktree, "rev-parse", "--verify", "--quiet", "HEAD"], timeout=GIT_TIMEOUT
        ).stdout.strip()
        def abandon_build(expected_oid=None):
            # Disable hooks during rollback so a failing post-checkout hook cannot block restoring original_ref.
            # Never delete the branch if HEAD is still on it (e.g., if restoring original_ref failed).
            if original_ref:
                co_back = run(
                    ["git", "-C", worktree, "-c", f"core.hooksPath={os.devnull}", "checkout", "--quiet", original_ref],
                    timeout=GIT_TIMEOUT,
                )
                if co_back.returncode != 0 or worktree_branch(worktree) == branch:
                    return
            elif worktree_branch(worktree) == branch:
                return
            if expected_oid:
                run(["git", "-C", worktree, "update-ref", "-d", f"refs/heads/{branch}", expected_oid], timeout=GIT_TIMEOUT)
            elif run(["git", "-C", worktree, "show-ref", "--verify", "--quiet", f"refs/heads/{branch}"], timeout=GIT_TIMEOUT).returncode == 0:
                run(["git", "-C", worktree, "branch", "-D", branch], timeout=GIT_TIMEOUT)
            raw_project = first_meta.get("project") or ""
            project_name = Path(raw_project).name if raw_project else ""
            if not project_name:
                common = run(["git", "-C", worktree, "rev-parse", "--git-common-dir"], timeout=GIT_TIMEOUT)
                common_path = (Path(worktree) / common.stdout.strip()).resolve() if common.returncode == 0 and common.stdout.strip() else None
                projects_root = (home.home / "projects").resolve()
                if common_path and common_path.name == ".git" and common_path.parent.parent == projects_root:
                    project_name = common_path.parent.name
                else:
                    project_name = repo
            run(
                [
                    "bash", "-c", '. "$1" && fm_restore_branch_ref_dirs "$2" "$3" "$4"',
                    "fm-landing-loop", str(BIN / "fm-branch-ref-dirs-lib.sh"), worktree, project_name, branch,
                ],
                home=home,
                timeout=DEFAULT_CMD_TIMEOUT,
            )

        co = run(["git", "-C", worktree, "checkout", "-b", branch, base_tip], timeout=GIT_TIMEOUT)
        if co.returncode != 0:
            # Roll back only when checkout -b actually created and switched HEAD onto branch
            # (e.g. a failing post-checkout hook); if another process raced and created branch
            # before checkout -b ran, HEAD never moved onto it and that ref must stay intact.
            if worktree_branch(worktree) == branch:
                abandon_build(expected_oid=base_tip)
            print(f"error: could not checkout {branch} at {base_tip}: {co.stderr.strip()}", file=sys.stderr)
            return 1
        for member in selected:
            mg = run(
                ["git", "-C", worktree, "-c", "merge.ff=false", "merge", "--no-ff", "--no-edit",
                 "-m", f"train: merge PR #{member['number']} ({member['head'][:10]})", member["head"]],
                timeout=GIT_TIMEOUT,
            )
            if mg.returncode != 0:
                run(["git", "-C", worktree, "merge", "--abort"], timeout=GIT_TIMEOUT)
                abandon_build()
                print(f"error: merge failed for {member['pr']}: {mg.stderr.strip()}", file=sys.stderr)
                return 1
        built_tree = run(["git", "-C", worktree, "rev-parse", "HEAD^{tree}"], timeout=GIT_TIMEOUT).stdout.strip()
        if final_tree and built_tree != final_tree:
            abandon_build()
            print(f"error: built train tree {built_tree[:12]} diverged from proven final_tree {final_tree[:12]}", file=sys.stderr)
            return 1
        built_head = run(["git", "-C", worktree, "rev-parse", "HEAD"], timeout=GIT_TIMEOUT).stdout.strip()
        trains_dir = home.root / "trains"
        trains_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        slug_name = re.sub(r"[^A-Za-z0-9._-]", "_", branch)
        intent_file = trains_dir / f"{slug_name}.intent.txt"
        nums = ", ".join(f"#{m['number']}" for m in selected)
        intent_text = (
            f"Compound merge train landing {len(selected)} conflict-free PRs ({nums}) onto {base_name} ({base_tip[:10]}).\n\n"
            f"Include this closes block at the very top of the PR body:\n{closes_block}"
        )
        write_atomic(intent_file, intent_text)
        intent_path = str(intent_file)
        append_event(home, f"train:{slug_name}", selected[0]["pr"], built_head, "train-built",
                     f"built {branch} with {len(selected)} members ({nums})")
    result = {
        "ok": True,
        "base": base_name,
        "base_tip": base_tip,
        "selected": selected,
        "excluded": excluded,
        "final_tree": final_tree,
        "branch": branch if build else None,
        "built_head": built_head,
        "intent_file": intent_path,
        "closes_block": closes_block,
    }
    if as_json:
        print(json.dumps(result, indent=1))
        return 0
    print(f"train base={base_name} ({base_tip[:10]}) selected={len(selected)} excluded={len(excluded)}")
    for m in selected:
        print(f"  + #{m['number']} {m['head'][:10]} {m['pr']}")
    for e in excluded:
        print(f"  - {e['pr']} ({e['reason']})")
    if build:
        print(f"built branch={branch} head={built_head[:10]} intent={intent_path}")
    return 0


def cmd_status(home, as_json=False):
    state_doc = read_json(home.root / "state.json", {})
    if as_json:
        print(json.dumps(state_doc, indent=1))
        return 0
    if not state_doc:
        print("landing-loop: idle (no passes recorded)")
        return 0
    print(f"last_step_at={state_doc.get('last_step_at', 0)} inflight={len(state_doc.get('inflight') or {})}")
    for task, info in sorted((state_doc.get("tasks") or {}).items()):
        print(f"  {task}: {info.get('action')} behind={info.get('behind_by')} {info.get('pr')} ({info.get('reason')})")
    return 0


def cmd_events(home, limit=50):
    path = home.root / "events.jsonl"
    if not path.is_file():
        return 0
    lines = path.read_text(encoding="utf-8").splitlines()[-limit:]
    for line in lines:
        try:
            row = json.loads(line)
            print(f"{row['at']} {row['task']} {row['head']} {row['kind']}: {row['detail']}")
        except (ValueError, KeyError):
            print(line)
    return 0


def main(argv):
    if len(argv) == 5 and argv[1] == "_update":
        update_worker(argv[2], argv[3], argv[4])
        return 0
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_step = sub.add_parser("step")
    p_step.add_argument("--no-reconcile", action="store_true")
    p_step.add_argument("--repo", default=None)
    p_plan = sub.add_parser("plan")
    p_plan.add_argument("--json", action="store_true")
    p_plan.add_argument("--repo", default=None)
    p_train = sub.add_parser("train")
    p_train.add_argument("--repo", default=None)
    p_train.add_argument("--prs", default=None)
    p_train.add_argument("--max", dest="max_members", type=int, default=5)
    p_train.add_argument("--worktree", default=None)
    p_train.add_argument("--branch", default=None)
    p_train.add_argument("--base", default="main")
    p_train.add_argument("--build", action="store_true")
    p_train.add_argument("--json", action="store_true")
    p_status = sub.add_parser("status")
    p_status.add_argument("--json", action="store_true")
    p_events = sub.add_parser("events")
    p_events.add_argument("--limit", type=int, default=50)
    args = parser.parse_args(argv[1:])
    home = Home()
    if args.cmd == "step":
        if args.no_reconcile and os.environ.get("FM_TEST_SEAM") != "1":
            print("error: step --no-reconcile is honored only when FM_TEST_SEAM=1", file=sys.stderr)
            return 2
        return run_step(home, no_reconcile=args.no_reconcile, repo_filter=args.repo)
    if args.cmd == "plan":
        return cmd_plan(home, as_json=args.json, repo_filter=args.repo)
    if args.cmd == "train":
        return cmd_train(
            home,
            repo_filter=args.repo,
            prs_csv=args.prs,
            max_members=max(1, args.max_members),
            worktree=args.worktree,
            branch=args.branch,
            base_name=args.base,
            build=args.build,
            as_json=args.json,
        )
    if args.cmd == "status":
        return cmd_status(home, as_json=args.json)
    if args.cmd == "events":
        return cmd_events(home, limit=args.limit)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
