# Disposable shims for the live landing-loop drive. gh stands in for GitHub
# (never contact the real forge); no-mistakes stands in for the pipeline CLI.
write_shims() {  # <shim_dir> <gh_json> <nm_dir>
  local shim=$1 data=$2 nmdir=$3
  mkdir -p "$shim" "$nmdir"
  cat > "$shim/gh" <<SH
#!/usr/bin/env python3
import json, sys
path = "$data"
data = json.load(open(path))
args = sys.argv[1:]
with open(path + ".calls", "a") as fh:
    fh.write(" ".join(args) + "\n")
if args[:2] == ["pr", "view"]:
    e = data["prs"].get(args[2])
    if not e: sys.exit(1)
    print(json.dumps(e["view"])); sys.exit(0)
if args[:1] == ["api"] and len(args) > 1 and "/compare/" in args[1]:
    for k, v in data["compares"].items():
        if k in args[1]:
            print(json.dumps(v)); sys.exit(0)
    sys.exit(1)
if args[:2] == ["api", "graphql"]:
    kv = {}
    for i, t in enumerate(args):
        if t in ("-F", "-f") and i + 1 < len(args) and "=" in args[i + 1]:
            k, v = args[i + 1].split("=", 1); kv[k] = v
    url = f"https://github.com/{kv.get('owner','')}/{kv.get('repo','')}/pull/{kv.get('number','')}"
    e = data["prs"].get(url)
    if not e: sys.exit(1)
    v = e["view"]
    print(json.dumps({"data": {"repository": {"pullRequest": {"state": v["state"], "isDraft": v["isDraft"],
        "baseRefName": v["baseRefName"], "headRefOid": v["headRefOid"], "baseRef": {"target": {"oid": v["baseRefOid"]}}}}}}))
    sys.exit(0)
if args[:3] == ["api", "-X", "PUT"] and args[3].endswith("/update-branch"):
    adv = data.get("update_advance_head")
    if adv:
        for e in data["prs"].values():
            e["view"]["headRefOid"] = adv
        json.dump(data, open(path, "w"))
    print(json.dumps({"message": "Updating pull request branch."})); sys.exit(0)
sys.exit(1)
SH
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
br=\$(git rev-parse --abbrev-ref HEAD)
safe=\${br//\//_}
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  if [ "\$3" = --run ]; then
    if [ -f "$nmdir/run-\$4" ]; then cat "$nmdir/run-\$4"; else printf 'id: "%s"\nstatus: running\nbranch: %s\n' "\$4" "\$br"; fi
    exit 0
  fi
  printf 'id: "01PRIOR0000"\nstatus: completed\nbranch: %s\n' "\$br"
  exit 0
fi
if [ "\$1" = axi ] && [ "\$2" = logs ]; then exit 0; fi
printf '%s %s\n' "\$PWD" "\$*" >> "$nmdir/calls.log"
if [ -f "$nmdir/rerun-rc" ] && [ "\$(cat "$nmdir/rerun-rc")" != 0 ]; then echo 'simulated rerun failure' >&2; exit "\$(cat "$nmdir/rerun-rc")"; fi
printf '  ✓ Rerun started for %s %s\n' "\$br" "01LIVE\${safe//-/_}"
exit 0
SH
  chmod +x "$shim/gh" "$shim/no-mistakes"
}

make_git_pair() {  # <dir> <branch> <pr_file> <base_file> [conflict] -> "wt head tip"
  local dir=$1 branch=$2 pr_file=$3 base_file=$4 conflict=${5:-0}
  local bare="$dir/origin.git" wt="$dir/wt"
  mkdir -p "$dir"; git init -q --bare "$bare"; git clone -q "$bare" "$wt" 2>/dev/null
  git -C "$wt" config user.name 'Live Lab'; git -C "$wt" config user.email 'lab@example.invalid'
  git -C "$wt" checkout -q -b main; printf 'initial\n' > "$wt/README.md"
  git -C "$wt" add README.md; git -C "$wt" commit -q -m base; git -C "$wt" push -q -u origin main
  git -C "$wt" checkout -q -b "$branch"; printf 'pr change\n' > "$wt/$pr_file"
  git -C "$wt" add "$pr_file"; git -C "$wt" commit -q -m 'pr work'; git -C "$wt" push -q -u origin "$branch"
  local head; head=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" checkout -q main
  if [ "$conflict" = 1 ]; then printf 'conflicting main change\n' > "$wt/$pr_file"; git -C "$wt" add "$pr_file"
  else printf 'main advance\n' > "$wt/$base_file"; git -C "$wt" add "$base_file"; fi
  git -C "$wt" commit -q -m 'main advance'; git -C "$wt" push -q origin main
  local tip; tip=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" checkout -q "$branch"
  printf '%s %s %s\n' "$wt" "$head" "$tip"
}

pr_entry() {  # <url> <head> <branch> <tip> [mode-draft]
  printf '"%s": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "%s", "headRefName": "%s", "baseRefName": "main", "baseRefOid": "%s", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}' "$1" "$2" "$3" "$4"
}

write_duration_shim() {  # <shim_dir> <log> : passthrough for bin/fm-duration.py so the lab never joins the host-wide CPU admission pool
  cat > "$1/fake-duration.py" <<PY
#!/usr/bin/env python3
import subprocess, sys
a = sys.argv[1:]; i = a.index("--")
open("$2", "a").write(" ".join(a[:i]) + "\n")
sys.exit(subprocess.run(a[i + 1:]).returncode)
PY
  chmod +x "$1/fake-duration.py"
}
