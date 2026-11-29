#!/usr/bin/env python3
"""Disposable mini-forge `gh` stand-in backed by a real local bare git repo.

Never touches the network. FORGE_DIR holds origin.git and prs.json
({"<number>": {"branch": ..., "base": "main"}}). update-branch really merges the
base into the PR branch on the bare origin, like GitHub's server-side update.
"""
import json, os, re, subprocess, sys, tempfile

D = os.environ["FORGE_DIR"]
ORIGIN = os.path.join(D, "origin.git")
PRS = json.load(open(os.path.join(D, "prs.json")))
args = sys.argv[1:]
with open(os.path.join(D, "gh-calls.log"), "a") as fh:
    fh.write(" ".join(a if len(a) < 120 else a[:60] + "..." for a in args) + "\n")


def git(*a, cwd=None):
    return subprocess.run(["git", *a], cwd=cwd, capture_output=True, text=True)


def rev(ref):
    return git("--git-dir", ORIGIN, "rev-parse", ref).stdout.strip()


def view(num):
    p = PRS[str(num)]
    return {
        "state": p.get("state", "OPEN"), "isDraft": False,
        "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN",
        "headRefOid": rev(f"refs/heads/{p['branch']}"), "headRefName": p["branch"],
        "baseRefName": p.get("base", "main"), "baseRefOid": rev(f"refs/heads/{p.get('base', 'main')}"),
        "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED",
                               "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}],
    }


if args[:2] == ["pr", "view"]:
    m = re.search(r"/pull/(\d+)$", args[2])
    if not m or m.group(1) not in PRS:
        sys.exit(1)
    print(json.dumps(view(m.group(1))))
    sys.exit(0)
if args[:1] == ["api"] and len(args) >= 2 and "/compare/" in args[1]:
    m = re.search(r"/compare/([^.]+)\.\.\.([0-9a-f]{40})", args[1])
    base, head = m.group(1), m.group(2)
    tip = rev(f"refs/heads/{base}")
    behind = int(git("--git-dir", ORIGIN, "rev-list", "--count", f"{head}..{tip}").stdout.strip() or 0)
    print(json.dumps({"base_commit": {"sha": tip}, "behind_by": behind}))
    sys.exit(0)
if args[:2] == ["api", "graphql"]:
    kv = {}
    for i, t in enumerate(args):
        if t in ("-f", "-F") and i + 1 < len(args) and "=" in args[i + 1]:
            k, v = args[i + 1].split("=", 1)
            kv[k] = v
    num = kv.get("number", "")
    if num not in PRS:
        sys.exit(1)
    v = view(num)
    print(json.dumps({"data": {"repository": {"pullRequest": {
        "state": v["state"], "isDraft": False, "baseRefName": v["baseRefName"],
        "headRefOid": v["headRefOid"], "baseRef": {"target": {"oid": v["baseRefOid"]}}}}}}))
    sys.exit(0)
if args[:3] == ["api", "-X", "PUT"] and args[3].endswith("/update-branch"):
    num = re.search(r"/pulls/(\d+)/update-branch", args[3]).group(1)
    exp = [a.split("=", 1)[1] for a in args if a.startswith("expected_head_sha=")]
    p = PRS[num]
    head = rev(f"refs/heads/{p['branch']}")
    if not exp or exp[0] != head:
        print(json.dumps({"message": "expected head sha mismatch"}), file=sys.stderr)
        sys.exit(1)
    with tempfile.TemporaryDirectory() as t:
        git("clone", "-q", ORIGIN, t + "/c")
        c = t + "/c"
        git("config", "user.name", "forge", cwd=c)
        git("config", "user.email", "forge@example.invalid", cwd=c)
        git("checkout", "-q", p["branch"], cwd=c)
        r = git("merge", "--no-edit", "-q", f"origin/{p.get('base', 'main')}", cwd=c)
        if r.returncode != 0:
            print(json.dumps({"message": "merge conflict"}), file=sys.stderr)
            sys.exit(1)
        git("push", "-q", "origin", p["branch"], cwd=c)
    print(json.dumps({"message": "Updating pull request branch."}))
    sys.exit(0)
sys.exit(1)
