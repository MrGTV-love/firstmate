# shellcheck shell=bash
# Shared fixtures for tests/fm-landing-loop.test.sh and tests/fm-landing-loop-train.test.sh.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOOP="$ROOT/bin/fm-landing-loop.py"
INSTALL="$ROOT/bin/fm-landing-loop-install.sh"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot "${FM_LANDING_LOOP_TMP_PREFIX:-fm-landing-loop-tests}")
export LOOP INSTALL JQ_BIN TMP_ROOT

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

write_fake_gh() {  # <shim_dir> <state_json>
  local shim=$1 data=$2
  mkdir -p "$shim"
  cat > "$shim/gh" <<SH
#!/usr/bin/env python3
import json, sys
data = json.load(open("$data"))
args = sys.argv[1:]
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
    }}}}))
    sys.exit(0)
if len(args) >= 4 and args[0] == "api" and args[1] == "-X" and args[2] == "PUT" and args[3].endswith("/update-branch"):
    log_path = data.get("update_log")
    if log_path:
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(" ".join(args) + "\n")
    advance = data.get("update_advance_head")
    if advance:
        for entry in data.get("prs", {}).values():
            entry["view"]["headRefOid"] = advance
        with open("$data", "w", encoding="utf-8") as fh:
            json.dump(data, fh)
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

# One loop step, then whether nothing is in flight. A failed step ends the wait
# and is recorded beside the home, so wait_for_inflight_done can fail on it.
inflight_drained() {  # <home>
  FM_HOME="$1" python3 "$LOOP" step --no-reconcile >/dev/null || { : > "$1.inflight-step-failed"; return 0; }
  [ "$("$JQ_BIN" -r '.inflight | length' "$1/state/.landing-loop/state.json" 2>/dev/null || echo 1)" = 0 ]
}

wait_for_inflight_done() {  # <home>
  rm -f "$1.inflight-step-failed"
  fm_test_wait_until --progress-file "$1/state/.landing-loop/state.json" -- inflight_drained "$1" || return 1
  [ ! -e "$1.inflight-step-failed" ]
}

