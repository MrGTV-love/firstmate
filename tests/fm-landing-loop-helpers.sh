# shellcheck shell=bash
# Shared fixtures for tests/fm-landing-loop.test.sh and tests/fm-landing-loop-train.test.sh.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOOP="$ROOT/bin/fm-landing-loop.py"
INSTALL="$ROOT/bin/fm-landing-loop-install.sh"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot "${FM_LANDING_LOOP_TMP_PREFIX:-fm-landing-loop-tests}")
export LOOP INSTALL JQ_BIN TMP_ROOT

# The loop's verify seam: answers fm-review-record.py verify from $FM_HOME/fake-verify.json (PR URL ->
# verify --json object), defaulting to an in-gate no-mistakes PASS, and logs each argv line to
# $FM_HOME/fake-verify.log so a test can check which head and base were asked about.
FM_LANDING_LOOP_REVIEW_RECORD_BIN="$TMP_ROOT/fake-review-record.py"
cat > "$FM_LANDING_LOOP_REVIEW_RECORD_BIN" <<'PY'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
home = os.environ["FM_HOME"]
with open(os.path.join(home, "fake-verify.log"), "a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\n")
pr, head = args[args.index("--pr") + 1], args[args.index("--head") + 1]
answers = {}
path = os.path.join(home, "fake-verify.json")
if os.path.exists(path):
    with open(path, encoding="utf-8") as fh:
        answers = json.load(fh)
answer = answers.get(pr, {"schema": "fm-review-verification.v1", "ok": True, "basis": "independent-review",
                          "pr": pr, "head": head, "source": "no-mistakes", "protected_class": "no"})
print(json.dumps(answer))
sys.exit(0 if answer.get("ok") is True else 1)
PY
export FM_LANDING_LOOP_REVIEW_RECORD_BIN

make_git_pair() {  # <dir> <branch> <pr_file> <base_file> [conflict]
  local dir=$1 branch=$2 pr_file=$3 base_file=$4 conflict=${5:-0}
  local bare="$dir/origin.git" wt="$dir/wt"
  mkdir -p "$dir"
  git init -q --bare "$bare"
  git clone -q "$bare" "$wt"
  git -C "$wt" config user.name 'Firstmate Tests'
  git -C "$wt" config user.email 'tests@example.invalid'
  git -C "$wt" checkout -q -b main
  printf 'initial\n' > "$wt/README.md"
  git -C "$wt" add README.md
  git -C "$wt" commit -q -m 'base initial'
  git -C "$wt" push -q -u origin main
  git -C "$wt" checkout -q -b "$branch"
  printf 'pr change\n' > "$wt/$pr_file"
  git -C "$wt" add "$pr_file"
  git -C "$wt" commit -q -m 'pr work'
  git -C "$wt" push -q -u origin "$branch"
  local pr_head
  pr_head=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" checkout -q main
  if [ "$conflict" = 1 ]; then
    printf 'conflicting main change\n' > "$wt/$pr_file"
    git -C "$wt" add "$pr_file"
  else
    printf 'main advance\n' > "$wt/$base_file"
    git -C "$wt" add "$base_file"
  fi
  git -C "$wt" commit -q -m 'main advance'
  git -C "$wt" push -q origin main
  local base_tip
  base_tip=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" checkout -q "$branch"
  printf '%s %s %s\n' "$wt" "$pr_head" "$base_tip"
}

# The fake forge also answers the repository read (top-level default_branch, "main" unless set;
# null makes it unreadable) and the base branch's required checks (top-level required_checks).
# hooks is a list of {"on": text, "skip": n, "patch": {...}, "run": argv}: each fires once, on the first
# call whose space-joined argv contains its text after skipping n such calls, before that call is
# answered. Its patch merges into this state (objects merge key by key, anything else replaces) and its
# run is then executed, so a test can change the forge between two reads. update_failures is a list of
# messages: each update-branch call takes the first and fails with it on stderr until none are left.
# update_advance_head moves only the updated PR's head. Every rewrite of the state file is atomic.
write_fake_gh() {  # <shim_dir> <state_json>
  local shim=$1 data=$2
  mkdir -p "$shim"
  cat > "$shim/gh" <<SH
#!/usr/bin/env python3
import json, os, re, subprocess, sys
data = json.load(open("$data"))
args = sys.argv[1:]
def save():
    tmp = "$data.%d.tmp" % os.getpid()
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh)
    os.replace(tmp, "$data")
def merge(dst, src):
    for key, value in src.items():
        if isinstance(value, dict) and isinstance(dst.get(key), dict):
            merge(dst[key], value)
        else:
            dst[key] = value
joined = " ".join(args)
for hook in list(data.get("hooks") or []):
    if hook["on"] not in joined:
        continue
    if hook.get("skip", 0) > 0:
        hook["skip"] -= 1
        save()
        continue
    data["hooks"].remove(hook)
    merge(data, hook.get("patch") or {})
    save()
    if hook.get("run"):
        subprocess.run(hook["run"], check=True, stdout=subprocess.DEVNULL)
if len(args) == 2 and args[0] == "api" and re.fullmatch(r"repos/[^/]+/[^/]+", args[1]):
    branch = data.get("default_branch", "main")
    if branch is None:
        sys.exit(1)
    print(json.dumps({"default_branch": branch}))
    sys.exit(0)
if len(args) == 2 and args[0] == "api" and re.fullmatch(r"repos/[^/]+/[^/]+/branches/[^/]+", args[1]):
    required = data.get("required_checks", [])
    print(json.dumps({"protected": bool(required), "protection": {"required_status_checks": {"contexts": required}}}))
    sys.exit(0)
if len(args) == 3 and args[:2] == ["api", "--paginate"] and "/rules/branches/" in args[2]:
    print("[]")
    sys.exit(0)
if len(args) >= 3 and args[0] == "pr" and args[1] == "view":
    url = args[2]
    entry = data["prs"].get(url)
    if not entry:
        sys.exit(1)
    print(json.dumps(entry["view"]))
    sys.exit(0)
if len(args) >= 2 and args[0] == "api" and "/compare/" in args[1]:
    ep = args[1]
    for k, v in data["compares"].items():
        if k in ep:
            print(json.dumps(v))
            sys.exit(0)
    sys.exit(1)
if len(args) >= 2 and args[0] == "api" and args[1] == "graphql":
    kv = {}
    for i, tok in enumerate(args):
        if tok in ("-F", "-f") and i + 1 < len(args) and "=" in args[i + 1]:
            k, v = args[i + 1].split("=", 1)
            kv[k] = v
    url = f"https://github.com/{kv.get('owner','')}/{kv.get('repo','')}/pull/{kv.get('number','')}"
    entry = data["prs"].get(url)
    if not entry:
        sys.exit(1)
    v = entry["view"]
    cmp_tip = (data.get("compares", {}).get(v.get("headRefOid", "")) or {}).get("base_commit", {}).get("sha") or v.get("baseRefOid", "")
    print(json.dumps({"data": {"repository": {"pullRequest": {
        "state": v["state"],
        "isDraft": v["isDraft"],
        "baseRefName": v["baseRefName"],
        "headRefOid": v["headRefOid"],
        "baseRef": {"target": {"oid": cmp_tip}},
        "commits": {"nodes": [{"commit": {"oid": v["headRefOid"], "statusCheckRollup": {"contexts": {
            "pageInfo": {"hasNextPage": False}, "nodes": v.get("statusCheckRollup") or []}}}}]},
    }}}}))
    sys.exit(0)
if len(args) >= 4 and args[0] == "api" and args[1] == "-X" and args[2] == "PUT" and args[3].endswith("/update-branch"):
    log_path = data.get("update_log")
    if log_path:
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(" ".join(args) + "\n")
    failures = data.get("update_failures") or []
    if failures:
        message = failures.pop(0)
        save()
        print(message, file=sys.stderr)
        sys.exit(1)
    advance = data.get("update_advance_head")
    if advance:
        number = args[3].split("/")[-2]
        for url, entry in data.get("prs", {}).items():
            if url.endswith(f"/pull/{number}"):
                entry["view"]["headRefOid"] = advance
        save()
    print(json.dumps({"message": "Updating pull request branch."}))
    sys.exit(0)
sys.exit(1)
SH
  chmod +x "$shim/gh"
}

write_fake_nm() {  # <shim_dir> <log_file> <rc>
  local shim=$1 log=$2 rc=${3:-0}
  mkdir -p "$shim"
  cat > "$shim/fake-duration.py" <<PY
#!/usr/bin/env python3
import os, subprocess, sys
args = sys.argv[1:]
if "--" not in args:
    sys.exit(2)
sep = args.index("--")
prefix = args[:sep]
cmd = args[sep + 1:]
with open("$log.duration", "a", encoding="utf-8") as fh:
    fh.write(" ".join(prefix) + "\n")
sys.exit(subprocess.run(cmd).returncode)
PY
  chmod +x "$shim/fake-duration.py"
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  printf 'status: completed\nbranch: %s\n' "\$(git rev-parse --abbrev-ref HEAD)"
  exit 0
fi
printf '%s %s\n' "\$PWD" "\$*" >> "$log"
if [ "$rc" -ne 0 ]; then
  printf 'simulated rerun failure\n' >&2
  exit "$rc"
fi
exit 0
SH
  chmod +x "$shim/no-mistakes"
}

wait_for_inflight_done() {  # <home>
  local home=$1 i=0
  while [ "$i" -lt 40 ]; do
    FM_HOME="$home" python3 "$LOOP" step --no-reconcile >/dev/null || return 1
    if [ "$("$JQ_BIN" -r '.inflight | length' "$home/state/.landing-loop/state.json" 2>/dev/null || echo 1)" = 0 ]; then
      return 0
    fi
    sleep 0.2
    i=$((i + 1))
  done
  return 1
}

