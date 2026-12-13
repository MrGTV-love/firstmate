#!/usr/bin/env bash
# Shared fixtures and test helpers for tests/fm-design-gates.test.sh.
# shellcheck disable=SC2016

rgit() {
  local repo=$1; shift
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

sha256_of() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

make_git_repo() {
  local repo=$1 hash_algo=${2:-sha1}
  mkdir -p "$repo/bin" "$repo/docs/guards" "$repo/.claude"
  if [ "$hash_algo" = sha256 ]; then
    rgit "$repo" init -q --object-format=sha256 -b main
  else
    rgit "$repo" init -q -b main
  fi
  printf '# baseline\n' > "$repo/README.md"
  printf '{"schema_version":1,"guards":[]}\n' > "$repo/docs/guards/registry.json"
  printf '{"hooks":{}}\n' > "$repo/.claude/settings.json"
  rgit "$repo" add README.md docs/guards/registry.json .claude/settings.json
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' rgit "$repo" commit -q -m 'base'
  rgit "$repo" update-ref refs/remotes/origin/main HEAD
  rgit "$repo" checkout -q -b fm/fixture
}

make_valid_contract() {
  local path=$1 scope_line=$2
  mkdir -p "$(dirname "$path")"
  fm_test_contract "$path"
  python3 - "$path" "$scope_line" <<'PY'
import sys
p, sline = sys.argv[1], sys.argv[2]
lines = open(p, encoding="utf-8").read().splitlines()
out = [f"- {sline}" if line.startswith("- Scope:") else line for line in lines]
open(p, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
}

setup_spawn_world() {
  local case_dir=$1 _unused_label=${2:-}
  local home="$case_dir/home" proj="$case_dir/proj" wt="$case_dir/wt" fakebin
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  fm_test_spawn_home "$home" claude >/dev/null
  make_git_repo "$proj"
  rgit "$proj" remote add origin "file://$case_dir/origin.git"
  rgit "$proj" clone -q --bare "$proj" "$case_dir/origin.git"
  rgit "$proj" fetch -q origin
  rgit "$proj" update-ref refs/remotes/origin/main "$(rgit "$proj" rev-parse main)"
  rgit "$proj" worktree add -q "$wt" -b "pool-slot" main
  cp -R "$proj" "$home/projects/demo-proj"
  cat > "$home/data/projects.md" <<MD
# Projects
- demo-proj: $home/projects/demo-proj direct-PR yolo=off
MD
  cat > "$home/config/crew-dispatch.json" <<'JSON'
{"rules":[
  {"when":"Code changes","use":[{"harness":"claude","model":"claude-sonnet-5-5","effort":"high"}],"fallback":[]},
  {"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"openai-codex/gpt-6.1-terra"}],"fallback":[]}
]}
JSON
  : > "$home/config/allow-local-bare-origin"
  printf 'direct-PR\n' > "$home/config/default-mode"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir" claude)
  cat > "$fakebin/git" <<SH
#!/usr/bin/env bash
exec "$(command -v git)" "\$@"
SH
  chmod +x "$fakebin/git"
  fm_test_fake_no_mistakes "$fakebin"
  fm_test_fake_gh "$fakebin"
  fm_test_fake_gh_axi "$fakebin"
  printf '[]\n' > "$case_dir/pool.json"
  fm_test_pool_treehouse "$fakebin" "$case_dir/pool.json" "$case_dir/pool.log"
  fm_test_pool_row "$case_dir/pool.json" "$wt"
  printf '%s|%s|%s|%s\n' "$home" "$home/projects/demo-proj" "$wt" "$fakebin"
}

run_spawn_in_world() {
  local home=$1 wt=$2 fakebin=$3; shift 3
  FM_FAKE_LAUNCH_LOG="$home/launch.log" FM_SPAWN_SKIP_IDLE_PROOF=1 \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$@"
}

make_fake_claude_precode_bin() {
  local bin_dir=$1 model=$2
  mkdir -p "$bin_dir"
  cat > "$bin_dir/claude" <<SH
#!/usr/bin/env bash
set -eu
prompt="" sid="" mdl="$model"
while [ \$# -gt 0 ]; do
  case "\$1" in
    -p) prompt=\$2; shift 2 ;;
    --session-id) sid=\$2; shift 2 ;;
    --model) mdl=\$2; shift 2 ;;
    *) shift ;;
  esac
done
mode=\$(cat "\${CLAUDE_CONFIG_DIR}/mode" 2>/dev/null || echo PASS)
round_hdr=\$(printf '%s\n' "\$prompt" | sed -n '/leading headers:/,\$p' | grep -m1 '^Round: ' || true)
mkdir -p "\${CLAUDE_CONFIG_DIR}/projects/fake"
python3 - "\${CLAUDE_CONFIG_DIR}/projects/fake/\${sid}.jsonl" "\$prompt" "\$mdl" <<'PY'
import json, sys
out_p, prompt, model = sys.argv[1:4]
with open(out_p, "w", encoding="utf-8") as fh:
    fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": prompt}}) + "\n")
    fh.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "model": model, "content": [{"type": "text", "text": "reviewed"}]}}) + "\n")
PY
psha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' case-plan.json)
dsha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' design.md)
esha=""
if [ -f eval-plan.json ]; then
  esha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' eval-plan.json)
fi
{
  printf 'Model: %s\n' "\$mdl"
  [ -z "\$round_hdr" ] || printf '%s\n' "\$round_hdr"
  printf 'Verdict: %s\n' "\$mode"
  printf 'Plan-SHA256: %s\n' "\$psha"
  [ -z "\$esha" ] || printf 'Eval-Plan-SHA256: %s\n' "\$esha"
  printf 'Design-SHA256: %s\n\n' "\$dsha"
  printf 'Pre-code review round (%s).\n' "\$mode"
} > pre-code-check.md
SH
  chmod +x "$bin_dir/claude"
}

seed_row3_hook_readiness_fixture() {  # <rec> <cfg> <base> <head>
  local rec=$1 cfg=$2 base=$3 head=$4 psha dsha csha
  cat > "$rec/design.md" <<'MD'
# Hook design
Harm: missed stop wake.
MD
  cat > "$rec/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/fm-agy-rewake.sh"], "routes": ["Stop hook"], "states": ["active"],
  "contract_criteria": [{"id": "C1", "description": "fires"}, {"id": "C2", "description": "ignores"}, {"id": "C3", "description": "fails closed"}, {"id": "C4", "description": "dedups"}, {"id": "C5", "description": "bounded cost"}],
  "required_cases": [{"id": "R1", "source": "C1"}, {"id": "R2", "source": "C2"}, {"id": "R3", "source": "C3"}, {"id": "R4", "source": "C4"}, {"id": "R5", "source": "C5"}],
  "decision_points": [{"id": "D1", "location": ".pre-commit-config.yaml::repos", "branch": "hook wiring"}]
}
JSON
  psha=$(sha256_of "$rec/case-plan.json")
  dsha=$(sha256_of "$rec/design.md")
  csha=$(sha256_of "$cfg")
  printf '%s  case-plan.json\n' "$psha" > "$rec/case-plan.sha256"
  cat > "$rec/pre-code-check.md" <<MD
Model: openai-codex/gpt-6.1-terra
Verdict: PASS
Plan-SHA256: $psha
Design-SHA256: $dsha
MD
  python3 - "$rec" <<'PY'
import os, sys
from pathlib import Path
for n in ("case-plan.json", "case-plan.sha256", "design.md", "pre-code-check.md"):
    os.utime(Path(sys.argv[1]) / n, (1700000500, 1700000500))
PY
  cat > "$rec/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1", "tier": "strict",
  "base_sha": "$base", "head_sha": "$head", "plan_sha256": "$psha", "config_sha256": "$csha",
  "harm_record": "design.md:2", "author_models": ["claude-opus-5-5"], "late_plan": false, "late_reason": "",
  "pre_code_probe": {"command": "true", "observed": "ok"},
  "criteria_trace": [
    {"id": "C1", "plan_row": "R1", "test_command": "t1", "observed": "ok", "result": "pass"},
    {"id": "C2", "plan_row": "R2", "test_command": "t2", "observed": "ok", "result": "pass"},
    {"id": "C3", "plan_row": "R3", "test_command": "t3", "observed": "ok", "result": "pass"},
    {"id": "C4", "plan_row": "R4", "test_command": "t4", "observed": "ok", "result": "pass"},
    {"id": "C5", "plan_row": "R5", "test_command": "t5", "observed": "ok", "result": "pass"}
  ],
  "decision_point_faults": [{"decision_id":"D1","location":".pre-commit-config.yaml::repos","branch":"hook","fault_kind":"absent","test_command":"t","observed":"ok","result":"pass","control_command":"c","control_observed":"ok"}]
}
JSON
}

run_r6_structural_graph_driver() {  # <gate_path> <cdir>
  /usr/bin/python3 -IB - "$1" "$2" <<'PY'
import importlib.util, json, os, subprocess, sys
from pathlib import Path

gate_path, cdir = sys.argv[1], Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("fmgr", gate_path)
fmgr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fmgr)

def rgit(repo, *a):
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@e", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@e"}
    p = subprocess.run(["/usr/bin/git", "-C", str(repo), *a], capture_output=True, text=True, env=env, check=False)
    assert p.returncode == 0, (a, p.stdout, p.stderr)
    return p.stdout.strip()

def mk(name, files):
    r = cdir / name
    r.mkdir(parents=True, exist_ok=True)
    rgit(r, "init", "-q", "-b", "main")
    for rel, body in files.items():
        fp = r / rel
        fp.parent.mkdir(parents=True, exist_ok=True)
        fp.write_text(body, encoding="utf-8")
    rgit(r, "add", "-A")
    rgit(r, "commit", "-q", "-m", "base")
    return r, rgit(r, "rev-parse", "HEAD")

def commit_edit(r, updates, deletes=()):
    for rel, body in updates.items():
        fp = r / rel
        fp.parent.mkdir(parents=True, exist_ok=True)
        fp.write_text(body, encoding="utf-8")
    for rel in deletes:
        fp = r / rel
        if fp.exists():
            fp.unlink()
    rgit(r, "add", "-A")
    rgit(r, "commit", "-q", "-m", "edit")
    return rgit(r, "rev-parse", "HEAD")

base_files = {
    "README.md": "base\n",
    "ci/pr-gate.py": "def run(): return True\n",
    "tests/reached_gate.sh": "#!/bin/sh\necho reached\n",
    "tests/ordinary_unit.test.sh": "#!/bin/sh\necho unref\n",
    "scripts/hop1.sh": "#!/bin/sh\nbash scripts/hop2.sh\n",
    "scripts/hop2.sh": "#!/bin/sh\nbash scripts/hop3.sh\n",
    "scripts/hop3.sh": "#!/bin/sh\nbash scripts/hop4.sh\n",
    "scripts/hop4.sh": "#!/bin/sh\nbash scripts/hop5.sh\n",
    "scripts/hop5.sh": "#!/bin/sh\nbash scripts/hop6.sh\n",
    "scripts/hop6.sh": "#!/bin/sh\necho hop6\n",
    "scripts/inline_target.sh": "#!/bin/sh\necho inline\n",
    "scripts/eval_gen.sh": "#!/bin/sh\nbash scripts/eval_callee.sh\nprintf 'export FOO=%q\\n' \"ok\"\n",
    "scripts/eval_callee.sh": "#!/bin/sh\necho callee\n",
    "scripts/with_target.sh": "#!/bin/sh\necho with\n",
    "scripts/gates/test_policy.sh": "#!/bin/sh\necho policy\n",
    "scripts/disconn.sh": "#!/bin/sh\necho disc\n",
    ".github/actions/run-gate/action.yml": (
        "name: run-gate\n"
        "inputs:\n"
        "  script:\n"
        "    required: true\n"
        "runs:\n"
        "  using: composite\n"
        "  steps:\n"
        "    - shell: bash\n"
        "      env:\n"
        "        SCRIPT_PATH: ${{ inputs.script }}\n"
        "      run: |\n"
        "        bash scripts/with_target.sh\n"
    ),
    ".github/workflows/ci.yml": (
        "name: ci\n"
        "on: [push, workflow_dispatch]\n"
        "x-step: &shared_step\n"
        "  run: bash tests/reached_gate.sh\n"
        "jobs:\n"
        "  gates:\n"
        "    runs-on: ubuntu-latest\n"
        "    steps:\n"
        "      - *shared_step\n"
        "      - { run: 'python3 ci/pr-gate.py' }\n"
        "      - run: bash scripts/hop1.sh\n"
        "      - run: python3 -c \"import subprocess; subprocess.run(['bash', 'scripts/inline_target.sh'])\"\n"
        "      - run: eval \"$(bash scripts/eval_gen.sh)\"\n"
        "      - uses: ./.github/actions/run-gate\n"
        "        with:\n"
        "          script: scripts/with_target.sh\n"
        "      - env:\n"
        "          GATE_NAME: ${{ inputs.gate }}\n"
        "        run: |\n"
        "          case \"$GATE_NAME\" in\n"
        "            *[!A-Za-z0-9._-]*|\"\"|.*|..*|*..* ) exit 1 ;;\n"
        "          esac\n"
        "          bash \"scripts/gates/${GATE_NAME}.sh\"\n"
        "      - run: bash scripts/disconn.sh\n"
    ),
    "docs/guards/registry.json": json.dumps({
        "schema_version": 1,
        "guards": [
            {"id": "g-warn", "tier": "C", "harm": "reversible", "decision": "warn", "owner": "scripts/warn.sh", "sites": [{"file": "scripts/warn.sh", "match": "w"}]}
        ],
    }) + "\n",
    "scripts/warn.sh": "#!/bin/sh\necho w\n",
}
r1, b1 = mk("graph-main", base_files)

for rel in ("ci/pr-gate.py", "tests/reached_gate.sh", "scripts/hop6.sh", "scripts/inline_target.sh", "scripts/eval_callee.sh", "scripts/with_target.sh", "scripts/gates/test_policy.sh"):
    rgit(r1, "checkout", "-q", "-B", f"t-{rel.replace('/', '-')}", b1)
    h = commit_edit(r1, {rel: base_files[rel] + "# mod\n"})
    res = fmgr.classify_diff_paths(r1, b1, h)
    assert res["ok"] and "guard" in res["rows"], f"{rel} should trigger Row 1: {res}"

for rel in ("tests/ordinary_unit.test.sh", "README.md"):
    rgit(r1, "checkout", "-q", "-B", f"ord-{rel.replace('/', '-')}", b1)
    h = commit_edit(r1, {rel: base_files[rel] + "# mod\n"})
    res = fmgr.classify_diff_paths(r1, b1, h)
    assert res["ok"] and res["rows"] == [], f"ordinary {rel} must stay out of scope: {res}"

rgit(r1, "checkout", "-q", "-B", "sim-disconn", b1)
wf_no_disc = base_files[".github/workflows/ci.yml"].replace("      - run: bash scripts/disconn.sh\n", "")
h = commit_edit(r1, {".github/workflows/ci.yml": wf_no_disc}, deletes=("scripts/disconn.sh",))
res = fmgr.classify_diff_paths(r1, b1, h)
assert res["ok"] and "guard" in res["rows"] and "scripts/disconn.sh" in res["by_row"]["guard"], f"disconnection missed: {res}"

for dec in ("deny", "refuse", "block"):
    rgit(r1, "checkout", "-q", "-B", f"dec-{dec}", b1)
    reg = {"schema_version": 1, "guards": [{"id": "g-warn", "tier": "B", "harm": "reversible", "decision": dec, "owner": "scripts/warn.sh", "sites": [{"file": "scripts/warn.sh", "match": "w"}]}]}
    h = commit_edit(r1, {"docs/guards/registry.json": json.dumps(reg) + "\n"})
    res = fmgr.classify_diff_paths(r1, b1, h)
    assert res["ok"] and res["strict_registry_diff"] is True and "guard" in res["rows"], f"decision={dec} missed: {res}"

rgit(r1, "checkout", "-q", "-B", "routine-only", b1)
reg_r = {"schema_version": 1, "guards": [{"id": "g-warn", "tier": "C", "harm": "reversible", "decision": "warn", "owner": "scripts/warn.sh", "layer_note": "clarified", "sites": [{"file": "scripts/warn.sh", "match": "w"}]}]}
h = commit_edit(r1, {"docs/guards/registry.json": json.dumps(reg_r) + "\n"})
res = fmgr.classify_diff_paths(r1, b1, h)
assert res["ok"] and res["strict_registry_diff"] is False and res["rows"] == [], f"R16(g) routine warn edit should stay out of scope: {res}"

bad_cases = [
    ("untrusted-inputs-in-run", {".github/workflows/bad.yml": "name: b\non: workflow_dispatch\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: |\n          v=\"${{ inputs.gate }}\"\n          echo \"$v\"\n"}),
    ("untrusted-event-in-run", {".github/workflows/bad.yml": "name: b\non: pull_request\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo \"${{ github.event.pull_request.title }}\"\n"}),
    ("yaml-tag", {".github/workflows/bad.yml": "name: !evil b\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n"}),
    ("broken-alias", {".github/workflows/bad.yml": "name: b\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - *no_such_anchor\n"}),
    ("unescaped-eval-export", {".github/workflows/bad.yml": "name: b\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: eval \"$(bash scripts/bad_eval.sh)\"\n", "scripts/bad_eval.sh": "#!/bin/sh\nprintf \"export X='%s'\\n\" \"$1\"\n"}),
    ("dynamic-inline-c", {".github/workflows/bad.yml": "name: b\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: python3 -c \"import subprocess, os; subprocess.run([os.environ['CMD']])\"\n"}),
]
for tag, extra in bad_cases:
    rb, bb = mk(f"bad-{tag}", {"README.md": "x\n"})
    hb = commit_edit(rb, extra)
    res = fmgr.classify_diff_paths(rb, bb, hb)
    assert res["ok"] is False, f"adversarial {tag} must fail closed, got: {res}"

r_tree, b_tree = mk("tree-bound", {f"f{i}.txt": "x\n" for i in range(10)})
info = fmgr._resolve_git_dirs_pure(r_tree)
with fmgr._VerifiedObjectStore(info) as vs:
    toid, _, _ = vs.read_commit(b_tree)
    failed = False
    try:
        vs.walk_tree_closure(toid, max_entries=5, materialize_blobs=False)
    except fmgr.ObjectIntegrityError:
        failed = True
    assert failed, "walk_tree_closure must fail closed when exceeding max_entries"
PY
}

run_r7_adversarial_custody_probes() {  # <home> <repo> <rec> <claude_bin> <claude_cfg> <base>
  local home=$1 repo=$2 rec=$3 claude_bin=$4 claude_cfg=$5 base=$6 rc out
  rc=0; out=$(FM_TASK_ID=t-r7 CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    /usr/bin/python3 -IB "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r7 --author-models gpt-5.1 --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R7: FM_TASK_ID must refuse run-pre-code-check: $out"

  printf 'kind=ship\nworktree=%s\n' "$repo" > "$home/state/t-r7.meta"
  rc=0; out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    /usr/bin/python3 -IB "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r7 --author-models gpt-5.1 --json 2>&1) || rc=$?
  rm -f "$home/state/t-r7.meta"
  [ "$rc" -ne 0 ] || fail "R7: existing ship .meta must refuse run-pre-code-check: $out"

  rgit "$repo" update-index --assume-unchanged README.md
  rc=0; out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    /usr/bin/python3 -IB "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r7 --author-models gpt-5.1 --json 2>&1) || rc=$?
  rgit "$repo" update-index --no-assume-unchanged README.md
  [ "$rc" -ne 0 ] || fail "R7: --assume-unchanged must refuse run-pre-code-check: $out"

  rgit "$repo" update-index --skip-worktree README.md
  rc=0; out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    /usr/bin/python3 -IB "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r7 --author-models gpt-5.1 --json 2>&1) || rc=$?
  rgit "$repo" update-index --no-skip-worktree README.md
  [ "$rc" -ne 0 ] || fail "R7: --skip-worktree must refuse run-pre-code-check: $out"

  mkdir -p "$repo/.git/info"
  printf 'hidden.py\n' > "$repo/.git/info/exclude"
  printf 'x = 1\n' > "$repo/hidden.py"
  rc=0; out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    /usr/bin/python3 -IB "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r7 --author-models gpt-5.1 --json 2>&1) || rc=$?
  rm -f "$repo/hidden.py" "$repo/.git/info/exclude"
  [ "$rc" -ne 0 ] || fail "R7: .git/info/exclude hidden file must refuse run-pre-code-check: $out"

  printf 'stashme\n' >> "$repo/README.md"
  rgit "$repo" stash push -q -m "smuggle"
  rc=0; out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    /usr/bin/python3 -IB "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r7 --author-models gpt-5.1 --json 2>&1) || rc=$?
  rgit "$repo" stash clear
  [ "$rc" -ne 0 ] || fail "R7: persistent git stash must refuse run-pre-code-check: $out"

  printf 'secret\n' > "$rec/extra.py"
  rc=0; out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    /usr/bin/python3 -IB "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r7 --author-models gpt-5.1 --json 2>&1) || rc=$?
  rm -f "$rec/extra.py"
  [ "$rc" -ne 0 ] || fail "R7: extra file in record_dir must refuse run-pre-code-check: $out"

  printf '\ndiff --git a/bin/g.py b/bin/g.py\n--- a/bin/g.py\n+++ b/bin/g.py\n' >> "$rec/design.md"
  rc=0; out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    /usr/bin/python3 -IB "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r7 --author-models gpt-5.1 --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R7: embedded unified diff in design.md must refuse: $out"

  printf '# Design\nHarm: irreversible.\n' > "$rec/design.md"
  python3 -c 'print("A" * 300)' >> "$rec/design.md"
  rc=0; out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    /usr/bin/python3 -IB "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r7 --author-models gpt-5.1 --json 2>&1) || rc=$?
  printf '# Design\nHarm: irreversible.\n' > "$rec/design.md"
  [ "$rc" -ne 0 ] || fail "R7: >=256-char base64 payload in design.md must refuse: $out"
}

run_f3_n1_conflict_and_scout_checks() {  # <cdir> <wt_w> <rec_w> <repo> <base> <head> <cfg> <hook_log>
  local cdir=$1 wt_w=$2 rec_w=$3 repo=$4 base=$5 head=$6 cfg=$7 hook_log=$8 out rc
  local fake_sc="$cdir/fake-scout" stand_r="$cdir/stand-real" sc_h="$cdir/scout-home" sc_p="$cdir/scout-proj" sc_wt="$cdir/scout-home/.pool/slot-s"
  mkdir -p "$fake_sc/state" "$fake_sc/data/t-fake" "$stand_r/state" "$sc_h/state" "$sc_h/.pool"
  printf 'kind=scout\nworktree=%s\n' "$wt_w" > "$fake_sc/state/t-fake.meta"
  rm -f "$hook_log"; rc=0; out=$(cd "$wt_w" && env -u FM_HOME -u FM_TASK_ID FM_GUARD_READINESS_CONFIG="$cfg" PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main --record-dir "$fake_sc/data/t-fake" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$hook_log" ] || fail "F3(N1): --record-dir sibling fake scout must fail closed inside .pool: $out"
  rm -f "$hook_log"; rc=0; out=$(cd "$wt_w" && env -u FM_HOME -u FM_TASK_ID FM_STATE_OVERRIDE="$fake_sc/state" FM_GUARD_READINESS_CONFIG="$cfg" PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$hook_log" ] || fail "F3(N1): FM_STATE_OVERRIDE fake scout must fail closed inside .pool: $out"
  rc=0; out=$(FM_STATE_OVERRIDE="$fake_sc/state" /usr/bin/python3 -IB "$GATE" check --auto --json --record-dir "$rec_w" --repo-dir "$wt_w" --base "$base" --head "$head" --config-file "$cfg" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "F3(N1): fm-guard-readiness.py must refuse mismatched FM_STATE_OVERRIDE inside .pool: $out"
  rc=0; out=$(env -u FM_HOME -u FM_TASK_ID /usr/bin/python3 -IB "$GATE" check --auto --json --record-dir "$fake_sc/data/t-fake" --repo-dir "$wt_w" --base "$base" --head "$head" --config-file "$cfg" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "F3(N1): fm-guard-readiness.py must refuse forged --record-dir inside .pool: $out"
  rc=0; out=$(/usr/bin/python3 -IB "$GATE" check --auto --json --record-dir "$rec_w" --state-dir "$fake_sc/state" --repo-dir "$wt_w" --base "$base" --head "$head" --config-file "$cfg" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "F3(N1): fm-guard-readiness.py must refuse mismatched --state-dir inside .pool: $out"
  rgit "$repo" checkout -q -b fm/stand main; mkdir -p "$repo/.github/workflows"; printf 'name: st\n' > "$repo/.github/workflows/ci.yml"; rgit "$repo" add .github/workflows/ci.yml; rgit "$repo" commit -q -m 'stand wf'
  printf 'kind=ship\nworktree=%s\n' "$repo" > "$stand_r/state/t-real.meta"; printf 'kind=scout\nworktree=%s\n' "$repo" > "$fake_sc/state/t-fake.meta"
  rm -f "$hook_log"; rc=0; out=$(cd "$repo" && FM_HOME="$stand_r" PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main --record-dir "$fake_sc/data/t-fake" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$hook_log" ] || fail "F3(N1): non-.pool multi-state conflict must fail closed: $out"
  make_git_repo "$sc_p"; rgit "$sc_p" checkout -q main; printf 'repos: []\n' > "$sc_p/.pre-commit-config.yaml"; rgit "$sc_p" add .pre-commit-config.yaml
  rgit "$sc_p" commit -q -m 'base'; rgit "$sc_p" update-ref refs/remotes/origin/main HEAD; rgit "$sc_p" worktree add -q "$sc_wt" -b fm/t-s main
  mkdir -p "$sc_wt/.github/workflows"; printf 'name: s\n' > "$sc_wt/.github/workflows/ci.yml"; rgit "$sc_wt" add .github/workflows/ci.yml; rgit "$sc_wt" commit -q -m 'scout wf'
  printf 'kind=scout\nworktree=%s\n' "$sc_wt" > "$sc_h/state/t-s.meta"
  out=$(cd "$sc_wt" && env -u FM_TASK_ID -u FM_HOME PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main 2>&1) || fail "F3(N1): real .pool scout must pass: $out"
  assert_contains "$out" "exempted for kind=scout" "F3(N1): real .pool scout did not report exemption"
}
