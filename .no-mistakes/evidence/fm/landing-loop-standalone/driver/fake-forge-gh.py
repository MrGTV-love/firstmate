#!/usr/bin/env python3
"""Disposable local 'GitHub' for the landing-loop live drive.
Backs every gh call with a real local bare git repo, so compare/behind_by,
head SHAs and server-side update-branch (a real merge commit) are computed live.
Only example/repo is served; any other call exits 1 (no network)."""
import json, os, subprocess, sys
CFG = json.load(open(os.environ["FAKE_FORGE_CFG"]))
BARE = CFG["bare"]
LOG = CFG["log"]
def git(*a):
    return subprocess.run(["git", "-C", BARE, *a], capture_output=True, text=True)
def rev(ref):
    r = git("rev-parse", "--verify", "-q", ref + "^{commit}")
    return r.stdout.strip() if r.returncode == 0 else ""
def view(num):
    pr = CFG["prs"][str(num)]
    head = rev("refs/heads/" + pr["branch"])
    return {"state": "OPEN", "isDraft": False, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN",
            "headRefOid": head, "headRefName": pr["branch"], "baseRefName": "main", "baseRefOid": rev("refs/heads/main"),
            "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}
args = sys.argv[1:]
with open(LOG, "a") as fh:
    fh.write("gh " + " ".join(a if " " not in a else repr(a) for a in args)[:300] + "\n")
pfx = "https://github.com/example/repo/pull/"
if args[:2] == ["pr", "view"] and args[2].startswith(pfx):
    n = args[2][len(pfx):]
    if n not in CFG["prs"]: sys.exit(1)
    print(json.dumps(view(n))); sys.exit(0)
if len(args) >= 2 and args[0] == "api" and args[1].startswith("repos/example/repo/compare/"):
    spec = args[1].split("/compare/", 1)[1].split("?", 1)[0]
    base, head = spec.split("...", 1)
    tip = rev("refs/heads/" + base)
    if not tip or not rev(head): sys.exit(1)
    behind = int(git("rev-list", "--count", f"{head}..{tip}").stdout.strip())
    print(json.dumps({"base_commit": {"sha": tip}, "behind_by": behind})); sys.exit(0)
if args[:2] == ["api", "graphql"]:
    kv = {}
    for i, t in enumerate(args):
        if t in ("-f", "-F") and i + 1 < len(args) and "=" in args[i + 1]:
            k, v = args[i + 1].split("=", 1); kv[k] = v
    if kv.get("owner") != "example" or kv.get("repo") != "repo" or kv.get("number") not in CFG["prs"]: sys.exit(1)
    v = view(kv["number"])
    print(json.dumps({"data": {"repository": {"pullRequest": {"state": v["state"], "isDraft": v["isDraft"],
        "baseRefName": "main", "headRefOid": v["headRefOid"], "baseRef": {"target": {"oid": v["baseRefOid"]}}}}}})); sys.exit(0)
if len(args) >= 4 and args[:3] == ["api", "-X", "PUT"] and args[3].startswith("repos/example/repo/pulls/") and args[3].endswith("/update-branch"):
    n = args[3].split("/pulls/")[1].split("/")[0]
    pr = CFG["prs"].get(n)
    if not pr: sys.exit(1)
    if pr.get("fail_update"):
        print("HTTP 422: simulated forge refusal", file=sys.stderr); sys.exit(1)
    exp = [a.split("=", 1)[1] for a in args if a.startswith("expected_head_sha=")]
    head, tip = rev("refs/heads/" + pr["branch"]), rev("refs/heads/main")
    if not exp or exp[0] != head:
        print("HTTP 422: expected_head_sha mismatch", file=sys.stderr); sys.exit(1)
    tree = git("merge-tree", "--write-tree", head, tip)
    if tree.returncode != 0:
        print("HTTP 422: merge conflict", file=sys.stderr); sys.exit(1)
    env = dict(os.environ, GIT_AUTHOR_NAME="forge", GIT_AUTHOR_EMAIL="forge@example.invalid",
               GIT_COMMITTER_NAME="forge", GIT_COMMITTER_EMAIL="forge@example.invalid")
    c = subprocess.run(["git", "-C", BARE, "commit-tree", tree.stdout.split()[0], "-p", head, "-p", tip,
                        "-m", "Merge branch 'main' into " + pr["branch"]], capture_output=True, text=True, env=env)
    git("update-ref", "refs/heads/" + pr["branch"], c.stdout.strip(), head)
    print(json.dumps({"message": "Updating pull request branch."})); sys.exit(0)
sys.exit(1)
