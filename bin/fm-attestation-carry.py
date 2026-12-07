#!/usr/bin/env python3
"""Choose the head the provenance check judges: the live head, or an attested head it carries.

Usage: fm-attestation-carry.py   (the `attested_head` step of .github/workflows/no-mistakes-required.yml)

Reads GITHUB_EVENT_PATH, GITHUB_REPOSITORY, GITHUB_API_URL, GITHUB_TOKEN, PR_NUMBER,
GITHUB_OUTPUT and GITHUB_STEP_SUMMARY, and runs git in the job's checkout.

A no-mistakes attestation in the PR body names the head P its pipeline run checked.
This helper publishes the step output `head=<P>`, so the pinned verifier judges P
against this run's event body, only when all of these hold:
  1. Binding: the live PR's head H is 40 lowercase hex and equals the event's head,
     its body equals the event's body byte for byte, its base branch equals the
     event's, and its head and base repositories are both GITHUB_REPOSITORY.
  2. The first v1 attestation in the body names a 40-hex P, and P != H.
  3. P is an ancestor of H.
  4. B = merge-base(T, H) exists, T being the event base branch's tip, fetched by name.
  5. git merge-tree --write-tree of B and P, in a scratch repository with no refs,
     configuration, attributes, replace refs or grafts, prints exactly one tree id,
     and that tree equals H^{tree}.
Every git read runs with replace refs and grafts off. The rule judges H's final tree,
not the commits between P and H: any history carries when H's tree is exactly the
clean merge of P with base content, and a rebase or any extra byte never does.

Anything else, including any read, fetch, git or write failure, publishes nothing,
and the verifier then makes its own live lookup exactly as without this step.
The output is published by renaming a complete temp file over GITHUB_OUTPUT, and only
when GITHUB_OUTPUT is the empty regular file the runner made, so the verifier sees no
head or the whole of P, never a prefix. The step summary names P, H, B, T and
N = git rev-list --count H ^P ^T on a carry, or the reason there was none. The exit
status is always 0. The helper decides only which head is judged; the pinned action
makes every verdict.
"""
import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path
from typing import NamedTuple

HEX40 = re.compile(r"[0-9a-f]{40}")
TREE = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
ATTESTATION_PREFIX = "<!-- no-mistakes-pipeline-attestation:v1 "
ATTESTATION_CLOSING = " -->"
# The pinned verifier's own live-lookup timeout (verify.py LIVE_LOOKUP_TIMEOUT_SECONDS).
# measured: value=10 date=2026-12-07 host=Mac-Studio.local margin=1 (copies the verifier's constant; not timed here)
LIVE_LOOKUP_TIMEOUT_SECONDS = 10


class Facts(NamedTuple):
    head: str
    body: str
    base_ref: str


class Carry(NamedTuple):
    attested: str
    head: str
    base_point: str
    base_tip: str
    count: int


class NoCarry(NamedTuple):
    reason: str


def git(*args):
    env = {**os.environ, "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": os.devnull}
    return subprocess.run(["git", *args], capture_output=True, text=True, check=False, env=env)


def field(value, *keys):
    for key in keys:
        value = value.get(key) if isinstance(value, dict) else None
    return value


def event_pull(path):
    with open(path, encoding="utf-8") as handle:
        return field(json.load(handle), "pull_request") or {}


def live_pull(repo, number):
    api = os.environ.get("GITHUB_API_URL") or "https://api.github.com"
    request = urllib.request.Request(f"{api}/repos/{repo}/pulls/{number}", headers={
        "Authorization": f"Bearer {os.environ.get('GITHUB_TOKEN', '')}",
        "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"})
    try:
        with urllib.request.urlopen(request, timeout=LIVE_LOOKUP_TIMEOUT_SECONDS) as response:
            return json.load(response) if response.status == 200 else None
    except (OSError, ValueError):
        return None


def bound_facts(event, live, repo):
    head = field(live, "head", "sha")
    if not isinstance(head, str) or not HEX40.fullmatch(head) or head != field(event, "head", "sha"):
        return NoCarry("the live head is not the 40-hex head this run was raised for")
    body = field(live, "body")
    if not isinstance(body, str) or body != field(event, "body"):
        return NoCarry("the live body differs from this run's event body")
    base_ref = field(event, "base", "ref")
    if not isinstance(base_ref, str) or not base_ref or field(live, "base", "ref") != base_ref:
        return NoCarry("the live base branch differs from this run's event base")
    if not field(live, "head", "repo", "full_name") == field(live, "base", "repo", "full_name") == repo:
        return NoCarry("the pull request is not a same-repository pull request")
    return Facts(head, body, base_ref)


def attested_head(body):
    start = body.find(ATTESTATION_PREFIX)
    if start < 0:
        return None
    start += len(ATTESTATION_PREFIX)
    end = body.find(ATTESTATION_CLOSING, start)
    try:
        head = field(json.loads(body[start:end]), "head_sha") if end >= 0 else None
    except ValueError:
        return None
    return head if isinstance(head, str) and HEX40.fullmatch(head) else None


def fetch_history(number, base_ref, head):
    fetched = git("fetch", "--no-tags", "--unshallow", "origin",
                  f"+refs/pull/{number}/head:refs/fm-carry/head", f"+refs/heads/{base_ref}:refs/fm-carry/base")
    tip = git("rev-parse", "--verify", "refs/fm-carry/base^{commit}")
    if fetched.returncode or tip.returncode or git("cat-file", "-e", f"{head}^{{commit}}").returncode:
        return None
    return tip.stdout.strip()


def decide(facts, attested, tip):
    head = facts.head
    if attested == head:
        return NoCarry("the attestation names this head itself")
    if git("merge-base", "--is-ancestor", attested, head).returncode:
        return NoCarry(f"attested head {attested} is not in the history of head {head}")
    point = git("merge-base", tip, head)
    if point.returncode or not HEX40.fullmatch(point.stdout.strip()):
        return NoCarry(f"head {head} shares no merge base with base tip {tip}")
    point = point.stdout.strip()
    objects = git("rev-parse", "--path-format=absolute", "--git-path", "objects").stdout.strip()
    object_format = git("rev-parse", "--show-object-format").stdout.strip()
    spec = importlib.util.spec_from_file_location("fm_review_record", Path(__file__).with_name("fm-review-record.py"))
    review = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(review)
    with tempfile.TemporaryDirectory(prefix="fm-carry-") as scratch:
        merged = review.isolated_merge_tree(scratch, objects, object_format, point, attested)
    lines = merged.stdout.splitlines()
    if merged.returncode or len(lines) != 1 or not TREE.fullmatch(lines[0]):
        return NoCarry(f"git merge-tree of base content {point} and {attested} gave no clean tree (exit {merged.returncode})")
    tree = git("rev-parse", "--verify", f"{head}^{{tree}}")
    if tree.returncode or tree.stdout.strip() != lines[0]:
        return NoCarry(f"the tree of head {head} differs from the clean merge of {attested} with base content {point}")
    count = git("rev-list", "--count", head, f"^{attested}", f"^{tip}")
    return Carry(attested, head, point, tip, int(count.stdout.strip()))


def emit(result):
    if isinstance(result, Carry):
        path = os.environ["GITHUB_OUTPUT"]
        found = os.lstat(path)
        if not stat.S_ISREG(found.st_mode) or found.st_size:
            raise RuntimeError("GITHUB_OUTPUT is not the empty regular file the runner made")
        line = f"head={result.attested}\n".encode()
        temp = f"{path}.fm-carry.{os.getpid()}"
        descriptor = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
        try:
            try:
                os.write(descriptor, line)
                os.fsync(descriptor)
            finally:
                os.close(descriptor)
            if Path(temp).read_bytes() != line:
                raise RuntimeError("the output temp file does not hold the whole line")
            os.replace(temp, path)
        except BaseException:
            Path(temp).unlink(missing_ok=True)
            raise
        summary = (f"Attestation carried: head {result.head} has exactly the tree of attested head "
                   f"{result.attested} merged cleanly with base content {result.base_point} "
                   f"(base tip {result.base_tip}, N={result.count} commits after the attested head).")
    else:
        summary = f"Attestation not carried: {result.reason}. The verifier judges the live head itself."
    try:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as handle:
            handle.write(summary + "\n")
    except (KeyError, OSError):
        pass


def carry():
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    number = os.environ.get("PR_NUMBER", "")
    facts = bound_facts(event_pull(os.environ["GITHUB_EVENT_PATH"]), live_pull(repo, number), repo)
    if isinstance(facts, NoCarry):
        return facts
    attested = attested_head(facts.body)
    if attested is None:
        return NoCarry("the body has no v1 attestation naming a 40-hex head")
    if attested == facts.head:
        return NoCarry("the attestation names this head itself")
    tip = fetch_history(number, facts.base_ref, facts.head)
    if tip is None:
        return NoCarry(f"could not fetch the full history of the pull request and base branch {facts.base_ref}")
    return decide(facts, attested, tip)


def main():
    try:
        emit(carry())
    except Exception as exc:  # every failure keeps the verifier's own lookup
        emit(NoCarry(f"the helper failed ({type(exc).__name__}: {exc})"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
