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
     open, non-draft, mergeable, and behind their base branch, and keeps only those whose one blocker
     is staleness. qualify() is the single owner of that predicate: the base is the repository's
     default branch, the current head's checks are green with every required check reported, no
     captain hold is open on the task, and an independent-review PASS that fm-review-record.py verify
     accepts at the head against the live base tip (so it carries across a clean base merge) clears
     the auto-review lane's protected-class rules. A captain word binds only its exact head, so a
     catch-up would spend it and the merge stays Main's. Before launching any update, it checks
     that merging the live base tip with the PR head is conflict-free via an isolated git merge-tree.
  3. Up to FM_LANDING_LOOP_MAX_INFLIGHT (default 1, strict serial) clean stale-base PRs are updated
     at a time, ordered oldest-first by PR number so concurrent PRs do not race each other in an
     O(N^2) rebase loop:
       - mode=no-mistakes: launches `python3 bin/fm-duration.py run --pipeline-priority merge-train
         fm-landing-update-<task> -- no-mistakes rerun` detached in the task worktree, only when
         `no-mistakes axi status` shows no run active there. Never passes --yes.
       - mode=direct-PR: verifies the worktree exists and merge-tree proves the exact base tip + head
         conflict-free, then calls GitHub's server-side
         `PUT /repos/{owner}/{repo}/pulls/{number}/update-branch` bound to `expected_head_sha=<head>`
         only when the update boundary below still holds, and polls until the forge PR head advances
         before releasing the serial slot (failing into backoff + wake if it does not).
     A scan reads every candidate before admitting one, so what qualify() proved is judged again at
     the update boundary (boundary_block()). The slow, stable reads come first: the captain hold, then
     the checks the proved base requires. Then one forge view (gh_pr_boundary_view()) gives the state,
     head, base name, live base tip and the head's check rollup together, and every remaining
     condition is judged from it: open and ready, the proved head, the proved default base, the proved
     base tip (direct-PR, whose merge-tree proof binds it), and green checks with every required one
     reported. direct-PR does this under the task's control lock and sends update-branch next, with no
     forge read between, as bin/fm-pr-merge.sh keeps the lock from its hold check through the forge
     merge, so a hold raised by bin/fm-captain-hold.sh cannot slip between them. no-mistakes judges in
     its guard after the admission wait, just before `no-mistakes rerun`, without the lock (a lock held
     through the rerun would stall a hold for the whole launch) and without the base tip (the rerun
     catches up to whatever base it finds). A PR that stopped qualifying is withdrawn with its reason:
     no update, no backoff, no breaker count, no wake; the next scan judges it afresh.
  4. A per-head circuit breaker stops retrying a deterministic refusal: a failed update attempt is
     counted once, keyed by its run directory, under its head and failure class (the failure detail
     with run ids, SHAs, timestamps, durations and attempt counters masked, while a short number
     such as an HTTP status stays, so 403 and 503 differ), and the second failure of one class
     on one head parks that PR. A parked PR is never updated again on that head, so the serial slot
     goes to the next candidate; a new head, or a completed update, clears the record.
  5. Every merge still goes through bin/fm-pr-merge.sh (never gh pr merge directly, never
     --attended-override). Main is woken via a `check: landing-loop <task>: ...` wake only on
     conflicts, failed updates and parked heads, with normal-case deduplication per (task, wake
     kind, full head SHA) and at-least-once crash recovery, never on routine updates, held rows,
     or landings. A finished attempt's outcome, backoff, breaker count and wakes are recorded
     together before any state write, and its wakes are delivered from pending_wakes.

Durable state lives under <state>/.landing-loop/: lock, state.json (in-flight, backoff, breaker,
completed-head and emitted-wake records), events.jsonl, emitted-wakes.log, per-update logs/results
under runs/ (one unique directory per admission), and train --build intent files under trains/.
Exit status: 0 on normal pass/command, 1 when a train proof or build failed, 2 on usage or configuration error.
--repo, else FM_LANDING_LOOP_REPO, limits registered candidates to one owner/repo; train --prs
requires --repo and --worktree and reads those PR numbers from that repo. Other settings, in seconds:
FM_LANDING_LOOP_RETRY_SECS (1800) backs off a failed head, FM_LANDING_LOOP_GH_TIMEOUT (60) bounds
each gh call and no-mistakes status read, FM_LANDING_LOOP_GIT_TIMEOUT (120) each git proof or build command,
FM_LANDING_LOOP_CMD_TIMEOUT (120) any other helper, FM_LANDING_LOOP_UPDATE_TIMEOUT (7200) one
no-mistakes rerun, and FM_LANDING_LOOP_UPDATE_POLL_SECS (120) the direct-PR head-advance poll.
step --no-reconcile skips phase 1, FM_LANDING_LOOP_RECONCILE_BIN replaces the reconcile helper,
FM_LANDING_LOOP_DURATION_BIN replaces bin/fm-duration.py for the no-mistakes rerun, and
FM_LANDING_LOOP_REVIEW_RECORD_BIN replaces bin/fm-review-record.py for verify, all honored only
when FM_TEST_SEAM=1.
"""
import argparse
import contextlib
import errno
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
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
UPDATE_TIMEOUT = int(os.environ.get("FM_LANDING_LOOP_UPDATE_TIMEOUT", "7200") or 7200)
UPDATE_POLL_SECS = int(os.environ.get("FM_LANDING_LOOP_UPDATE_POLL_SECS", "120") or 120)
BREAKER_FAILURES = 2
# What varies between two tries of one refusal, masked so they share a class: dates and clock times,
# attempt counters, durations and decimals, runs of 4+ digits (run ids, epoch stamps), and 6+ character
# words mixing letters and digits (sha fragments, ULIDs). Short numbers such as an HTTP status or an
# exit code stay, so 403 and 503 are different classes.
VOLATILE = (
    (re.compile(r"\d{4}-\d\d-\d\d(?:[T ]\d\d:\d\d(?::\d\d(?:\.\d+)?)?(?:Z|[+-]\d\d:?\d\d)?)?|\b\d{1,2}:\d\d(?::\d\d(?:\.\d+)?)?\b"), "#"),
    (re.compile(r"(?i)\b(attempt|try|retry|round)(s?\W{1,3})\d+(?:/\d+)?"), r"\1\2#"),
    (re.compile(r"\b\d+(?:\.\d+)+(?:ms|s|m|h)?\b|\b\d+(?:ms|s|m|h)\b|\b\d{4,}\b"), "#"),
    (re.compile(r"\b(?=[A-Za-z0-9]*[A-Za-z])(?=[A-Za-z0-9]*[0-9])[A-Za-z0-9]{6,}\b"), "#"),
)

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


BOUNDARY_QUERY = (
    "query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){"
    "state isDraft baseRefName headRefOid baseRef{target{oid}} "
    "commits(last:1){nodes{commit{oid statusCheckRollup{contexts(first:100){pageInfo{hasNextPage} nodes{"
    "__typename ... on CheckRun{name status conclusion startedAt} ... on StatusContext{context state}"
    "}}}}}}}}}"
)


def gh_pr_boundary_view(owner, repo, number, timeout=GH_TIMEOUT):
    """One forge read of everything the update boundary judges, so no part of it is older than another.

    {"state", "isDraft", "headRefOid", "baseRefName", "liveBaseTip", "statusCheckRollup"}, or None when
    unreadable. liveBaseTip is the base branch's tip now (baseRef.target.oid; the PR's own baseRefOid
    can lag). statusCheckRollup is the PR's last commit's check contexts in gh pr view's shape, or None
    when that commit is not headRefOid or its contexts run past one page.
    """
    res = run(
        ["gh", "api", "graphql", "-f", f"query={BOUNDARY_QUERY}",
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
    head = str(pr.get("headRefOid") or "")
    live_base_tip = str(((pr.get("baseRef") or {}).get("target") or {}).get("oid") or "")
    if not SHA.fullmatch(head) or not SHA.fullmatch(live_base_tip):
        return None
    commits = ((pr.get("commits") or {}).get("nodes") or [{}])
    commit = (commits[-1] or {}).get("commit") or {}
    contexts = (commit.get("statusCheckRollup") or {}).get("contexts") or {"nodes": []}
    rollup = contexts.get("nodes")
    if commit.get("oid") != head or (contexts.get("pageInfo") or {}).get("hasNextPage") or not isinstance(rollup, list):
        rollup = None
    return {"state": pr.get("state"), "isDraft": pr.get("isDraft"), "headRefOid": head,
            "baseRefName": pr.get("baseRefName") or "", "liveBaseTip": live_base_tip, "statusCheckRollup": rollup}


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


def gh_default_branch(owner, repo):
    """The repository's default branch name from the forge, or "" when it cannot be read."""
    res = run(["gh", "api", f"repos/{owner}/{repo}"], timeout=GH_TIMEOUT)
    try:
        name = json.loads(res.stdout).get("default_branch") if res.returncode == 0 else ""
    except (ValueError, AttributeError):
        return ""
    return name if isinstance(name, str) else ""


def review_verdict(home, task, pr, head, base):
    """fm-review-record.py verify --json's answer; an unreadable answer or a nonzero exit is never an accept."""
    record_bin = str(BIN / "fm-review-record.py")
    if os.environ.get("FM_TEST_SEAM") == "1" and os.environ.get("FM_LANDING_LOOP_REVIEW_RECORD_BIN"):
        record_bin = os.environ["FM_LANDING_LOOP_REVIEW_RECORD_BIN"]
    res = run(
        [sys.executable, record_bin, "verify",
         "--pr", pr, "--head", head, "--task", task, "--base", base, "--json"],
        home,
    )
    try:
        out = json.loads(res.stdout)
    except ValueError:
        out = None
    if isinstance(out, dict) and (res.returncode == 0 or out.get("ok") is not True):
        return out
    return {"ok": False, "error": {"kind": "unavailable", "message": f"verify gave no readable answer (exit {res.returncode})"}}


def qualify(home, task, pr, meta, view, base_tip, default_branch):
    """None when staleness is the PR's only blocker, else (action, reason) for the first condition it fails.

    The single owner of which PRs the loop may act on, cheapest condition first: the PR targets the
    repository's default branch; every check on the current head is green and every check the base
    requires has reported, judged as bin/fm-pr-auto-review.py judges a head ready to read; no captain
    hold is open on the task, asked as bin/fm-pr-merge.sh asks (an unreadable hold counts as held);
    and fm-review-record.py verify, given the live base tip, accepts an independent-review PASS at the
    head (one verify carries across a clean base merge) that the auto-review lane's protected_reasons
    would hand to the merge gate. A captain word binds only its exact head, so a catch-up would spend
    it: that merge stays Main's.
    """
    auto_review = load_auto_review()
    base_name = view.get("baseRefName") or ""
    if not default_branch:
        return "unreadable", "could not read the repository default branch"
    if base_name != default_branch:
        return "stacked", f"targets {base_name or '(unknown)'}, not the default branch {default_branch}"
    rollup = view.get("statusCheckRollup")
    blocked = checks_block(rollup, ())
    if not blocked:
        required, blocked = required_checks(pr, base_name)
        blocked = blocked or checks_block(rollup, required)
    blocked = blocked or hold_block(home, task)
    if blocked:
        return blocked
    head = view["headRefOid"]
    worktree = meta.get("worktree", "")
    if worktree and os.path.isdir(worktree):
        fetch_missing_commits(worktree, (base_tip, head))
    verdict = review_verdict(home, task, pr, head, base_tip)
    if verdict.get("ok") is not True:
        error = verdict.get("error") if isinstance(verdict.get("error"), dict) else {}
        return "unauthorized", f"verify did not accept this head:{str(error.get('message') or error.get('kind') or 'no reason given')[:200]}"
    if verdict.get("basis") != "independent-review":
        return "unauthorized", "only a captain merge word, which binds this exact head and a catch-up would spend; the merge is Main's"
    reasons = auto_review.protected_reasons(pr, verdict.get("carried_from") or head, meta, verdict)
    if reasons:
        return "protected", f"the merge is Main's: {'; '.join(reasons)[:200]}"
    return None


def checks_block(rollup, required):
    """None when every check in rollup is green and every name in required has reported in it, else (action, reason)."""
    problems = load_auto_review().checks_not_green(rollup) if isinstance(rollup, list) else None
    if problems is None:
        return "waiting", "check rollup unreadable"
    pending = [name for state, name in problems if state == "pending"]
    if pending:
        return "waiting-ci", f"checks still running: {', '.join(pending[:3])}"
    if problems:
        return "red-checks", f"red checks: {', '.join(name for _, name in problems[:3])}"
    missing = sorted(set(required) - {e.get("name") or e.get("context") for e in rollup if isinstance(e, dict)})
    if missing:
        return "waiting-ci", f"required checks not reported: {', '.join(missing[:3])}"
    return None


def required_checks(pr, base_name):
    """(names, block): the checks base_name requires, branch config read from the forge; block is set when unreadable."""
    required, why = load_auto_review().required_contexts(pr, base_name, timeout=GH_TIMEOUT)
    return required, (("waiting", f"required checks unreadable: {why}") if why else None)


def hold_block(home, task):
    """None when no captain hold is open on task, else (action, reason); an unreadable hold counts as held."""
    hold = run([str(BIN / "fm-captain-hold.sh"), "open", task, "--distinguish-absent"], home).returncode
    if hold in (1, 3):
        return None
    return "captain-held", "held for the captain" if hold == 0 else f"captain hold unreadable (exit {hold}), so treated as held"


def boundary_block(home, req, bind_base_tip):
    """Judge an admitted update at the moment it is sent: None when it may go, else (action, reason) to withdraw it.

    A scan reads every candidate before it admits one, so anything qualify() proved can change first.
    The slow, stable reads come first: the captain hold and the checks the proved base requires.
    Then one gh_pr_boundary_view(), and the rest is judged from that view alone: open and ready, the
    proved head, the proved default base, the proved base tip when bind_base_tip, and green checks
    with every required one reported. The caller sends its update next, with no forge read between.
    """
    held = hold_block(home, req["task"])
    if held:
        return held
    required, blocked = required_checks(req["pr"], req["base_name"])
    if blocked:
        return blocked
    view = gh_pr_boundary_view(req["owner"], req["repo"], req["number"])
    if not view:
        return "unreadable", "could not read the PR at the update"
    if str(view["state"]).upper() != "OPEN" or view["isDraft"] is not False:
        return "closed", f"the PR is no longer open and ready (state={view['state']}, draft={view['isDraft']})"
    if view["headRefOid"] != req["head"]:
        return "head-moved", f"head moved to {view['headRefOid'][:10]} from the proved {req['head'][:10]}"
    if view["baseRefName"] != req["base_name"]:
        return "retargeted", f"retargeted to {view['baseRefName'] or '(unknown)'} from the proved {req['base_name']}"
    if bind_base_tip and view["liveBaseTip"] != req["base_tip"]:
        return "base-advanced", f"{req['base_name']} advanced to {view['liveBaseTip'][:10]} from the proved {req['base_tip'][:10]}"
    return checks_block(view["statusCheckRollup"], required)


@contextlib.contextmanager
def task_control_lock(home, task):
    """Hold the task's control lock for the with-block, as bin/fm-pr-merge.sh holds it from its hold check through the forge call.

    bin/fm-captain-hold.sh takes the same lock to raise or answer a hold, so a hold read under it
    stays true until the block ends. A bash child owns the lock through bin/fm-wake-lib.sh and
    releases it when this process closes its stdin or dies. Yields False when the lock could not be
    taken within FM_LANDING_LOOP_GH_TIMEOUT seconds.
    """
    script = (
        '. "$1/fm-wake-lib.sh" || exit 1\n'
        'fm_lock_acquire_wait "$2" "$3" || exit 75\n'
        "trap 'fm_lock_release \"$2\"' EXIT\n"
        "printf 'locked\\n'\n"
        "read -r _ || :\n"
    )
    proc = subprocess.Popen(
        ["bash", "-c", script, "fm-landing-loop", str(BIN), str(home.state / f".control-{task}.lock"), str(GH_TIMEOUT)],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=home.env(),
    )
    try:
        yield proc.stdout.readline() == "locked\n"
    finally:
        proc.stdin.close()
        proc.wait()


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


def failure_class(detail):
    """The failure detail with its VOLATILE parts masked, so run ids, SHAs, timestamps and attempt counts never split one refusal."""
    detail = detail or ""
    for pattern, repl in VOLATILE:
        detail = pattern.sub(repl, detail)
    return " ".join(detail.split())[:160]


def record_failure(breaker, task, head, attempt, detail):
    """Count one failed update attempt on head and return the task's breaker record, parked once one class reaches BREAKER_FAILURES.

    Failures are keyed by attempt, so reaping one attempt again after a crash counts it once,
    and a record kept for another head is replaced, so a new head starts from zero.
    """
    rec = breaker.get(task)
    if not rec or rec.get("head") != head:
        rec = breaker[task] = {"head": head, "failures": {}}
    cls = failure_class(detail)
    rec["failures"][attempt] = cls
    if not rec.get("parked") and list(rec["failures"].values()).count(cls) >= BREAKER_FAILURES:
        rec["parked"] = {"class": cls, "attempt": attempt, "at": int(time.time())}
    return rec


def reap_inflight(home, state_doc, state_path=None):
    inflight = state_doc.setdefault("inflight", {})
    backoff = state_doc.setdefault("backoff", {})
    completed = state_doc.setdefault("completed_heads", {})
    breaker = state_doc.setdefault("breaker", {})
    pending_wakes = state_doc.setdefault("pending_wakes", {})

    def pend(task, pr, head, kind, message):
        pending_wakes[f"{task}:{kind}:{head or ''}"] = {"task": task, "pr": pr, "head": head, "kind": kind, "message": message}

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
        if result.get("withdrawn"):
            # The PR stopped qualifying between admission and the update: not an update failure, so no
            # backoff, breaker count or wake; the next scan judges it afresh.
            append_event(home, task, entry["pr"], entry["head"], "update-withdrawn", result["withdrawn"])
            continue
        rc = result.get("rc", 1)
        detail = result.get("detail") or (f"exited {rc}" if "rc" in result else "update worker exited without result")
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
            breaker.pop(task, None)
            completed[task] = {"head": entry["head"], "at": int(time.time())}
            continue
        log = run_dir / "output.log"
        backoff[task] = {"until": int(time.time()) + RETRY_SECS, "head": entry["head"], "reason": detail}
        append_event(home, task, entry["pr"], entry["head"], "update-failed", detail)
        pend(task, entry["pr"], entry["head"], "update-failed",
             f"base update for {entry['pr']} failed: {detail[:200]} (log: {log})")
        parked = record_failure(breaker, task, entry["head"], run_dir.name, detail).get("parked")
        if parked and parked["attempt"] == run_dir.name:
            append_event(home, task, entry["pr"], entry["head"], "parked", parked["class"])
            pend(task, entry["pr"], entry["head"], "parked",
                 f"{entry['pr']} parked at {(entry['head'] or '')[:12]}: its base update failed {BREAKER_FAILURES} times "
                 f"on this head with the same failure ({parked['class']}); the loop will not retry this head, "
                 f"a new head resets it (log: {log})")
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
    # Persist the reaped state first, so no wake is delivered for an outcome state.json does not yet
    # hold; deliver after every finished attempt is recorded, and an undelivered wake stays pending
    # and is retried next pass (at-least-once).
    if state_path is not None:
        write_atomic(state_path, json.dumps(state_doc, sort_keys=True, indent=1) + "\n")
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
    return still_running


def launch_update(home, item, base_name, base_tip, state_doc, state_path):
    task = item["task"]
    meta = item["meta"]
    mode = meta["mode"]
    worktree = meta.get("worktree", "")
    branch = meta.get("branch") or item["view"].get("headRefName") or ""
    head = item["view"]["headRefOid"]
    pre_run_id = no_mistakes_current_run_id(worktree, branch) if mode == "no-mistakes" else ""
    runs_dir = home.root / "runs"
    runs_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    # One fresh directory per admission: its name is the attempt id the breaker counts, and a reused
    # directory would hand a new worker an earlier attempt's result.json.
    run_dir = Path(tempfile.mkdtemp(prefix=f"{task}-{head[:10]}-{int(time.time())}-", dir=runs_dir))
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


def recheck_worker(run_dir_str):
    """The no-mistakes guard's last step before `no-mistakes rerun`: exit 0 when the admitted PR is still eligible.

    Otherwise record why in the attempt's withdrawn file, which the update worker reads back, and exit 3.
    """
    run_dir = Path(run_dir_str)
    blocked = boundary_block(Home(), read_json(run_dir / "request.json", {}), bind_base_tip=False)
    if not blocked:
        return 0
    (run_dir / "withdrawn").write_text(blocked[1] + "\n", encoding="utf-8")
    print(f"landing-loop: withdrawn before rerun: {blocked[1]}", file=sys.stderr)
    return 3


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
    rc = 1
    detail = ""
    launched_run_id = ""
    withdrawn = ""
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
                    "if [ \"${1:-}\" = rerun ]; then\n"
                    "  \"${FM_LANDING_PYTHON:?}\" \"${FM_LANDING_LOOP:?}\" _recheck \"${FM_LANDING_RUN_DIR:?}\" || exit 1\n"
                    "fi\n"
                    "exec \"${FM_LANDING_REAL_NM:?}\" \"$@\"\n",
                    encoding="utf-8",
                )
                os.chmod(guard_nm, 0o700)
                worker_env = os.environ.copy()
                worker_env["PATH"] = f"{guard_bin}:{worker_env.get('PATH', '')}"
                worker_env["FM_LANDING_EXPECTED_BRANCH"] = expected_branch
                worker_env["FM_LANDING_REAL_NM"] = real_nm
                worker_env["FM_LANDING_PYTHON"] = sys.executable
                worker_env["FM_LANDING_LOOP"] = str(Path(__file__).resolve())
                worker_env["FM_LANDING_RUN_DIR"] = str(run_dir)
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
                cmd = [
                    sys.executable,
                    duration_bin,
                    "run",
                    "--pipeline-priority",
                    "merge-train",
                    f"fm-landing-update-{req['task']}",
                    "--",
                    "no-mistakes",
                    "rerun",
                ]
                proc = subprocess.Popen(
                    cmd,
                    cwd=worktree,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    start_new_session=True,
                    env=worker_env,
                )
                try:
                    stdout, stderr = proc.communicate(timeout=UPDATE_TIMEOUT)
                    rc = proc.returncode
                except subprocess.TimeoutExpired:
                    # One SIGTERM to the wrapper group starts fm-duration.py's own stop:
                    # it signals its child's separate process group and owns the
                    # TERM-to-KILL escalation with no guessed grace number
                    # (bin/fm-duration.py header), so wait for that stop to finish.
                    try:
                        os.killpg(proc.pid, signal.SIGTERM)
                    except OSError:
                        proc.terminate()
                    stdout, stderr = proc.communicate()
                    rc = 124
                log_path.write_text((stdout or "") + (stderr or ""), encoding="utf-8")
                try:
                    withdrawn = (run_dir / "withdrawn").read_text(encoding="utf-8").strip()
                except OSError:
                    pass
                if rc == 0:
                    launched_run_id = parse_rerun_id(stdout or "", expected_branch)
                tail = [
                    line.strip()
                    for line in ((stderr or "") + "\n" + (stdout or "")).splitlines()
                    if line.strip() and not line.strip().startswith(("progress:", "calibration:", "fallback:", "fm-cpu-pass:"))
                ]
                if rc == 124:
                    detail = f"no-mistakes rerun timed out after {UPDATE_TIMEOUT}s"
                else:
                    detail = "no-mistakes rerun launched" if rc == 0 else (tail[-1][:200] if tail else f"no-mistakes rerun exited {rc}")
        elif mode == "direct-PR":
            # Use GitHub's server-side update-branch API bound to expected_head_sha
            # so the local task worktree is never mutated, ignored local files cannot
            # be overwritten, and unpushed local commits can never be published.
            # Send it only when boundary_block() still holds, live base tip included (matching
            # bin/fm-pr-merge.sh's pre-call base-tip check), and poll after HTTP 202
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
                home = Home()
                done = None
                # Under the task's control lock, so no hold can be raised between the boundary's hold
                # read and the PUT; the PUT follows the boundary's one forge view with no read between.
                with task_control_lock(home, req["task"]) as locked:
                    blocked = boundary_block(home, req, bind_base_tip=True) if locked else ("busy", "the task control lock is busy")
                    if blocked:
                        withdrawn = blocked[1]
                    else:
                        endpoint = f"repos/{owner}/{repo_name}/pulls/{number}/update-branch"
                        cmd = ["gh", "api", "-X", "PUT", endpoint, "-f", f"expected_head_sha={expected_head}"]
                        done = run(cmd, timeout=GH_TIMEOUT)
                        logs.append(f"$ {' '.join(cmd)}\n{done.stdout}{done.stderr}\n")
                if done is not None:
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
    if withdrawn:
        rc, detail = 3, f"withdrawn before the update was sent: {withdrawn}"
    result_doc = {"rc": rc, "detail": detail, "at": int(time.time())}
    if withdrawn:
        result_doc["withdrawn"] = withdrawn
    if launched_run_id:
        result_doc["run_id"] = launched_run_id
    write_atomic(run_dir / "result.json", json.dumps(result_doc) + "\n")
    try:
        os.close(int(fd_str))
    except OSError:
        pass


def assess_candidates(home, inflight=None, backoff=None, completed_heads=None, repo_filter=None, breaker=None):
    inflight = inflight or {}
    backoff = backoff or {}
    completed_heads = completed_heads or {}
    breaker = breaker or {}
    default_branches = {}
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
        tripped = breaker.get(task) or {}
        if tripped.get("head") == head and tripped.get("parked"):
            entry["action"] = "parked"
            entry["reason"] = f"base update failed {BREAKER_FAILURES} times on this head with: {tripped['parked'].get('class', '')}; waiting for a new head"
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
        repo_key = f"{item['owner']}/{item['repo']}".lower()
        if repo_key not in default_branches:
            default_branches[repo_key] = gh_default_branch(item["owner"], item["repo"])
        blocked = qualify(home, task, pr, meta, view, cmp["base_tip"], default_branches[repo_key])
        if blocked:
            entry["action"], entry["reason"] = blocked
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
        entry["reason"] = f"behind {base_name} by {cmp['behind_by']} (green, unheld, PASS verified)"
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
        breaker = state_doc.setdefault("breaker", {})
        rows = assess_candidates(home, inflight=inflight,
                                 backoff=state_doc.get("backoff"), completed_heads=state_doc.get("completed_heads"),
                                 repo_filter=repo_filter, breaker=breaker)
        admitted = len(inflight)
        summary = {}
        for row in rows:
            task = row["task"]
            if task in breaker and row["head"] and breaker[task].get("head") != row["head"]:
                breaker.pop(task)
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
                             completed_heads=state_doc.get("completed_heads"), repo_filter=repo_filter,
                             breaker=state_doc.get("breaker"))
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
                                 completed_heads=state_doc.get("completed_heads"), repo_filter=repo_filter,
                                 breaker=state_doc.get("breaker"))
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
    if len(argv) == 3 and argv[1] == "_recheck":
        return recheck_worker(argv[2])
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
