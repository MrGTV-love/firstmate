#!/usr/bin/env bash
# Live CLI drive of bin/fm-review-record.py Zhipu/GLM family handling.
# Usage: drive-zhipu.sh <worktree-root>
set -u
ROOT=$1
RECORD="$ROOT/bin/fm-review-record.py"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-zhipu-lab.XXXXXX")
trap 'rm -rf "$LAB"' EXIT
URL=https://github.com/example/repo/pull/9
git_c() { git -c user.name=Lab -c user.email=lab@example.invalid "$@"; }
mkdir -p "$LAB/tmpl"; git -C "$LAB/tmpl" init -q -b main
echo x > "$LAB/tmpl/README.md"; git -C "$LAB/tmpl" add README.md; git_c -C "$LAB/tmpl" commit -qm init
BASE=$(git -C "$LAB/tmpl" rev-parse HEAD)
git_c -C "$LAB/tmpl" commit -q --allow-empty -m impl
HEAD1=$(git -C "$LAB/tmpl" rev-parse HEAD)

empty_db() { mkdir -p "$1"; python3 -c 'import sqlite3,sys; sqlite3.connect(sys.argv[1]).executescript("CREATE TABLE repos (id TEXT, working_path TEXT); CREATE TABLE runs (id TEXT, repo_id TEXT, branch TEXT, pr_url TEXT); CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);")' "$1/state.sqlite"; }
empty_db "$LAB/nm-empty"

n=0
mkcase() { # <author model>
  local d; d=$(mktemp -d "$LAB/case.XXXXXX"); mkdir -p "$d/home/state"; cp -R "$LAB/tmpl" "$d/wt"
  printf '%s\n' "worktree=$d/wt" kind=ship "model=$1" branch=fm/fixture mode=direct-PR > "$d/home/state/task-x1.meta"
  printf '%s' "$d"
}
record() { # <dir> <reader> <author>
  printf 'VERDICT: PASS head=%s\nIndependent reader evidence.\n' "$HEAD1" > "$1/report.md"
  FM_HOME="$1/home" "$RECORD" review --pr "$URL" --head "$HEAD1" --verdict PASS \
    --reader-model "$2" --author-groups "{\"ship\":[\"$3\"]}" \
    --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
    --report "$1/report.md" >/dev/null 2>&1 || echo "  (record step exit $?)"
}
verify() { # <dir> [nm-home]
  local rc=0 out
  out=$(NM_HOME="${2:-$LAB/nm-empty}" FM_HOME="$1/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --review-only --json 2>&1) || rc=$?
  echo "  exit=$rc"
  printf '%s' "$out" | python3 -c 'import json,sys
d=json.load(sys.stdin)
print("  ok=%s reader_family=%s error=%s" % (d.get("ok"), d.get("reader_family"), (d.get("error") or {}).get("message","")[:220]))'
}
scenario() { # <title> <reader> <author>
  echo "== $1"; echo "  reader=$2 author=$3"
  local d; d=$(mkcase "$3"); record "$d" "$2" "$3"; verify "$d"
}

echo "### S1 different-family: GLM reader covers other families"
scenario "GLM reads Claude" zai/glm-5.4 claude-opus-5-5
scenario "GLM reads GPT" z-ai/glm-5.4 gpt-5.1
scenario "uppercase GLM reads Claude" ZAI/GLM-5.4 claude-opus-5-5
scenario "Claude reads GLM author" claude-opus-5-5 zai/glm-5.4
echo
echo "### S2 same-family: GLM reader must not cover GLM author"
scenario "zai GLM reads openrouter z-ai GLM" zai/glm-5.4 openrouter/z-ai/glm-5.4
scenario "glm reads zhipu" glm-4.6 zhipu/glm-5
echo
echo "### S3 malformed / unknown / non-ASCII / trailing-slash readers stay unknown"
LONG_S=$(python3 -c 'print("zai/glm-5.4ſ")')
UML=$(python3 -c 'print("zäi/glm-5.4")')
for bad in zai z-ai zai/ z-ai/ zai/mystery-1 z-ai/mystery-1 glm!!! glm--- glm-5.4--- zai/glm!!! zai/glm-5.4/ glm/ zhipu/ glimpse-1 "$LONG_S" "$UML"; do
  scenario "bad reader '$bad'" "$bad" claude-opus-5-5
done
echo
echo "### S4 pipeline DB provider boundary (plan output groups)"
P="$LAB/nm-prov"; mkdir -p "$P"
python3 - "$P/state.sqlite" "$URL" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.executescript("CREATE TABLE repos (id TEXT, working_path TEXT); CREATE TABLE runs (id TEXT, pr_url TEXT, branch TEXT, repo_id TEXT); CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);")
db.execute("INSERT INTO runs VALUES ('r1', ?, 'fm/fixture', 'repo1')", (sys.argv[2],))
rows = [("", "zai"), ("", "z-ai"), ("glm-5.4", "zai"), ("glm-5.4", "openai"),
        ("glm!!!", "zai"), ("mystery-12", "z-ai"), ("glm---", "openai"),
        ("zai/", "openai"), ("z-ai/", "anthropic"), ("zai/mystery-1", "anthropic"),
        ("glm-5.4ſ", "zai"), ("mystery-9", "gpt"), ("mystery-10", "ZAI"), ("", "openai")]
for m, p in rows:
    db.execute("INSERT INTO agent_invocations VALUES ('r1','pi',?,?)", (m, p))
db.commit()
PY
d=$(mkcase claude-opus-5-5); record "$d" zai/glm-5.4 claude-opus-5-5
NM_HOME="$P" FM_HOME="$d/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" \
 | python3 -c 'import json,sys
d=json.load(sys.stdin)
for g,items in sorted(d["groups"].items()):
    print("  group %-24s models=%s" % (g, [(i.get("model"), i.get("family")) for i in items]))
print("  uncovered:", [(u.get("group"), u.get("families")) for u in d.get("uncovered", [])])'
