#!/usr/bin/env bash
# Behavior, matrix, and atomic sensitivity tests for docs/merge-policy.json and
# bin/fm_merge_policy.py across bin/fm-pr-auto-review.py and direct multi-forge
# bin/fm-pr-merge.sh. Shared fixtures: tests/fm-pr-merge-helpers.sh.
set -euo pipefail

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

MP_URL="https://github.com/example/repo/pull/9"

auto_report() {
  local file=$1 head=$2 word=$3 line=${4-} dod_line=${5-}
  {
    printf 'VERDICT: %s head=%s\n' "$word" "$head"
    [ -n "$dod_line" ] && printf '%s\n' "$dod_line" || printf 'External reader report.\n'
    printf -- '- Loosens a deny or allow list: no - fixture\n'
    printf -- '- Widens what a guard permits: no - fixture\n'
    printf -- '- Touches customer data, billing or spend: no - fixture\n'
    [ -z "$line" ] || printf '%s\n' "$line"
    printf 'VERDICT: %s\n' "$word"
  } > "$file"
}

auto_record_external() {
  local case_dir=$1 report=$2 word=$3 reader=$4 groups=$5 covered=$6 pr_url=${7:-$AUTO_URL} head_sha=${8:-}
  [ -n "$head_sha" ] || head_sha=$(cat "$case_dir/github-head")
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-review-record.py" review \
    --pr "$pr_url" --head "$head_sha" --verdict "$word" --reader-model "$reader" \
    --author-groups "$groups" --covered-groups "$covered" --loosens-deny-allow-list no --widens-guard no \
    --customer-data-billing-spend no --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 --report "$report" > "$case_dir/external.out" 2>&1 \
    || fail "recording an external review failed: $(cat "$case_dir/external.out")"
}

mp_write_policy() {
  local dest=$1 std_hold_pc=${2:-false} std_req_pc=${3:-false} std_req_yolo=${4:-false} std_facts=${5:-[]} rep_req_rev=${6:-false}
  mkdir -p "$(dirname "$dest")"
  cat > "$dest" <<JSON
{"schema":"firstmate-merge-policy.v1","rule_id":"test-override-v1","standard_lane":{"require_green_ci":true,"require_independent_review_pass":true,"hold_on_protected_class":$std_hold_pc,"require_protected_class_line_on_pass":$std_req_pc,"require_yolo_for_auto_merge":$std_req_yolo,"hold_on_report_facts":$std_facts},"repair_lane":{"require_fast_guards":true,"require_green_ci":true,"require_independent_review_pass":$rep_req_rev}}
JSON
}

mp_run_pty_merge() {
  local case_dir=$1 url=$2; shift 2
  python3 - "$case_dir" "$ROOT" "$url" "$@" <<'PY'
import os, pty, shlex, subprocess, sys
cd, root, url, extra = sys.argv[1], sys.argv[2], sys.argv[3], " ".join(shlex.quote(a) for a in sys.argv[4:])
m, s = pty.openpty()
cmd = f". '{root}/tests/fm-pr-merge-helpers.sh'; run_pr_merge '{cd}' task-x1 '{url}' {extra}"
env = {k: v for k, v in os.environ.items() if k not in ("FM_TASK_ID", "FM_AUTONOMOUS_LOOP", "FM_PR_AUTO_REVIEW_ACTIVE", "FM_SUPERVISION_ACTOR")}
env["FM_TEST_SKIP_ORPHAN_REAP"] = "1"
p = subprocess.Popen(["bash", "-c", cmd], stdin=s, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
os.close(s); res = p.communicate()[0].decode(); os.close(m); print(res); raise SystemExit(p.returncode)
PY
}

mp_dod_carryover() {
  local ar_py=$1 case_dir=$2 url=$3 sha=$4
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" python3 -c '
import importlib.util, sys
sp = importlib.util.spec_from_file_location("ar", sys.argv[1]); ar = importlib.util.module_from_spec(sp); sp.loader.exec_module(ar)
h = ar.Home()
print(ar.try_dod_registry_carryover(h, "task-x1", sys.argv[2], sys.argv[3], sys.argv[4], ar.read_meta(h, "task-x1"), ar.Sidecar(h, "task-x1", sys.argv[2]), {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}))
' "$ar_py" "$url" "$sha" "$(cat "$case_dir/github-base")" 2>/dev/null || true
}

mp_forge_merges() {
  case "$1" in gh-std|gh-repair) grep -c '^pr merge ' "$2/gh.log" || true ;; gitlab) grep -cF ' mr merge ' "$2/glab.log" || true ;; forgejo) grep -cF '/merge' "$2/tea.log" || true ;; esac
}

mp_setup_repair_checkout() {
  local case_dir=$1 rel_path=${2:-bin/fm-duration.py} fail_guard=${3:-0}
  local wt="$case_dir/wt"
  mkdir -p "$wt/bin" "$(dirname "$wt/$rel_path")"
  cat > "$wt/bin/fm-fast-guards.sh" <<SH
#!/usr/bin/env bash
set -eu
printf 'FAST_GUARDS_RAN root=%s\n' "\$(pwd)" >> "$case_dir/fast-guards.log"
[ "$fail_guard" -eq 0 ] || exit 1
echo "FAST_GUARDS_SUMMARY checks=1 failed=0"
SH
  chmod +x "$wt/bin/fm-fast-guards.sh"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$wt/$rel_path"
  git -C "$wt" add bin/fm-fast-guards.sh "$rel_path"
  git -C "$wt" -c user.name=t -c user.email=t@example.invalid commit -q -m "base fg and gate"
  git -C "$wt" update-ref refs/remotes/origin/main "$(git -C "$wt" rev-parse HEAD)"
  git -C "$wt" rev-parse refs/remotes/origin/main > "$case_dir/github-base"
  if git -C "$wt" remote get-url origin >/dev/null 2>&1; then
    git -C "$wt" push -q -f origin HEAD:refs/heads/main
  fi
  printf '#!/usr/bin/env bash\n# gate removed\n' > "$wt/$rel_path"
  git -C "$wt" add "$rel_path"
  git -C "$wt" -c user.name=t -c user.email=t@example.invalid commit -q -m "repair gate removal"
  git -C "$wt" update-ref refs/remotes/origin/fm/fixture "$(git -C "$wt" rev-parse HEAD)"
}

mp_seed_dod_registry() {
  local case_dir=$1 sha=$2 pc_line=${3:-}
  local wt="$case_dir/wt" home="$case_dir/home"
  local mb_sha tree_sha dod_id="DOD-CARRY-1" rcpt_sha csha
  mb_sha=$(git -C "$wt" merge-base origin/main "$sha")
  tree_sha=$(git -C "$wt" rev-parse --verify "${sha}^{tree}")
  mkdir -p "$case_dir/dod-pass" "$home/data/task-x1"
  cat > "$case_dir/dod-pass/contract.md" <<'MD'
# Acceptance Contract

## Definition Of Done

### User Outcome Achieved

- Problem: Carryover fixture requires verified test item.
- Required change: Add changed.txt.
- Scope: `changed.txt`.

- **C1** Changed file exists *(mandatory)*
  - Basis: Fixture request.
  - Expected: `changed.txt` exists.
  - Verify: `test -f changed.txt`
  - Edge/negative: Missing file fails `test -f`.
  - Evidence: `changed.txt`
  - Authority: gate

## How You're Graded

Every mandatory criterion must pass.

## Contract Review

- Revision: r1
- Exit and basis: NOT RUN - Tier-0 carryover fixture
- Budget: 1 round
MD
  cp "$case_dir/dod-pass/contract.md" "$home/data/task-x1/contract.md"
  printf '# Brief\n## Captain'\''s intent\nFixture.\n## Definition Of Done (task)\ncontract=%s/data/task-x1/contract.md\n' "$home" > "$home/data/task-x1/brief.md"
  csha=$(shasum -a 256 "$home/data/task-x1/contract.md" | awk '{print $1}')
  printf 'dod_id=%s\ncontract=%s/data/task-x1/contract.md@%s\n' "$dod_id" "$home" "$csha" >> "$case_dir/state/task-x1.meta"
  auto_report "$case_dir/dod-pass/review.md" "$sha" PASS "$pc_line" "DoD C1: Passed - fixture"
  python3 - "$case_dir/dod-pass/session-record.jsonl" "$csha" "$sha" <<'PY'
import json, pathlib, sys
dest, csha, sha = sys.argv[1:4]
rows = [
    {"type": "user", "message": {"content": f"Verify contract_sha256={csha} at target={sha}"}},
    {"type": "assistant", "message": {"model": "claude-sonnet-5-5", "content": [{"type": "tool_use", "id": "t1", "name": "Skill", "input": {"skill": "assess-done-and-grade"}}]}},
    {"type": "user", "sourceToolUseID": "t1", "message": {"content": "Base directory for this skill: /tmp/.claude/skills/assess-done-and-grade\n"}},
]
pathlib.Path(dest).write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")
PY
  rcpt_sha=$(shasum -a 256 "$case_dir/dod-pass/session-record.jsonl" | awk '{print $1}')
  local reg_out
  reg_out=$(FM_HOME="$home" python3 "$ROOT/bin/fm-dod-registry.py" register --dod-id "$dod_id" --contract "$home/data/task-x1/contract.md" \
    --stage implementation --repo "example/repo" --repo-root "$wt" --tier0 --json 2>&1) || fail "register failed: $reg_out"
  reg_out=$(FM_HOME="$home" python3 "$ROOT/bin/fm-dod-registry.py" record-outcome --dod-id "$dod_id" --verdict PASS \
    --repo "example/repo" --commit-sha "$sha" --base-sha "$mb_sha" --surface-tree-sha "$tree_sha" --pr-url "$MP_URL" \
    --reader-model "claude-sonnet-5-5" --author-families openai --isolated --skill-receipt-sha256 "$rcpt_sha" \
    --criteria-grades '{"C1":"Passed"}' --report-path "$case_dir/dod-pass/review.md" --diff-path "$case_dir/dod-pass/review.md" --json 2>&1) || fail "record-outcome failed: $reg_out"
}

test_c01_loader_schema_fallback_and_fail_closed() {
  local case_dir lines
  case_dir=$(make_case mp-c01)
  lines=$(wc -l < "$ROOT/bin/fm_merge_policy.py")
  [ "$lines" -le 450 ] || fail "bin/fm_merge_policy.py exceeds 450 lines ($lines)"

  python3 - "$ROOT" "$case_dir" "$(id -u)" <<'PY'
import importlib.util, json, os, pathlib, subprocess, sys
root, case_dir, uid = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), int(sys.argv[3])
spec = importlib.util.spec_from_file_location("mp", root / "bin" / "fm_merge_policy.py")
mp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mp)

# 1. Exact SSOT schema & active rule defaults
ssot = json.loads((root / "docs" / "merge-policy.json").read_text(encoding="utf-8"))
assert ssot["schema"] == "firstmate-merge-policy.v1"
assert ssot["rule_id"] == "independent-review-and-green-ci-v1"
assert ssot["standard_lane"] == {
  "require_green_ci": True, "require_independent_review_pass": True,
  "hold_on_protected_class": False, "require_protected_class_line_on_pass": False,
  "require_yolo_for_auto_merge": False, "hold_on_report_facts": [],
}
assert ssot["repair_lane"] == {"require_fast_guards": True, "require_green_ci": True, "require_independent_review_pass": False}

# 2. Populated home/config/ WITHOUT merge-policy.json falls back cleanly to docs/merge-policy.json
pop_home = case_dir / "pop-home"
(pop_home / "config").mkdir(parents=True)
(pop_home / "config" / "review-runner").write_text("bin/fm-review-runner.py\n")
pol = mp.load_merge_policy(home_dir=pop_home)
assert pol.rule_id == "independent-review-and-green-ci-v1" and pol.source_path.endswith("docs/merge-policy.json")

# 3. Copied bin/: absent sibling falls back to FM_ROOT_OVERRIDE; symlinked sibling or FM_ROOT docs fails closed; real sibling loads cleanly; corrupt fails closed
cop_root = case_dir / "copied-no-docs"
(cop_root / "bin").mkdir(parents=True)
for fn in ("fm_merge_policy.py", "fm_review_policy.py"):
    (cop_root / "bin" / fn).write_text((root / "bin" / fn).read_text())
cop_cmd = [sys.executable, str(cop_root / "bin" / "fm_merge_policy.py"), "query", "--field", "rule_id"]
r_ok = subprocess.run(cop_cmd, env={**os.environ, "FM_ROOT_OVERRIDE": str(root), "FM_HOME": str(pop_home)}, capture_output=True, text=True)
assert r_ok.returncode == 0 and r_ok.stdout.strip() == "independent-review-and-green-ci-v1", r_ok.stderr

ext_docs = case_dir / "outside-docs"; ext_docs.mkdir()
(ext_docs / "merge-policy.json").write_text(json.dumps({**ssot, "rule_id": "escaped-outside-v1"}), encoding="utf-8")
sym_root = case_dir / "sym-fm-root"; sym_root.mkdir(); os.symlink(ext_docs, sym_root / "docs")
r_sroot = subprocess.run(cop_cmd, env={**os.environ, "FM_ROOT_OVERRIDE": str(sym_root), "FM_HOME": str(pop_home)}, capture_output=True, text=True)
assert r_sroot.returncode != 0 and "must not be a symlink" in r_sroot.stderr, f"symlinked FM_ROOT docs must fail closed: {r_sroot.stdout} {r_sroot.stderr}"

os.symlink(ext_docs, cop_root / "docs")
r_ssib = subprocess.run(cop_cmd, env={**os.environ, "FM_ROOT_OVERRIDE": str(root), "FM_HOME": str(pop_home)}, capture_output=True, text=True)
assert r_ssib.returncode != 0 and "must not be a symlink" in r_ssib.stderr, f"symlinked sibling docs must fail closed: {r_ssib.stdout} {r_ssib.stderr}"

(cop_root / "docs").unlink(); (cop_root / "docs").mkdir()
(cop_root / "docs" / "merge-policy.json").write_text(json.dumps({**ssot, "rule_id": "full-tree-copy-v1"}), encoding="utf-8")
r_full = subprocess.run(cop_cmd, env={**os.environ, "FM_ROOT_OVERRIDE": str(root), "FM_HOME": str(pop_home)}, capture_output=True, text=True)
assert r_full.returncode == 0 and r_full.stdout.strip() == "full-tree-copy-v1", f"real sibling docs must load: {r_full.stderr}"

(cop_root / "docs" / "merge-policy.json").write_text("{corrupt")
r_bad = subprocess.run(cop_cmd, env={**os.environ, "FM_ROOT_OVERRIDE": str(root), "FM_HOME": str(pop_home)}, capture_output=True, text=True)
assert r_bad.returncode != 0, "corrupt sibling SSOT must not fall back to FM_ROOT_OVERRIDE"

# 4. CLI evaluate & query coverage
assert subprocess.run([sys.executable, str(root / "bin" / "fm_merge_policy.py"), "query", "--home", str(pop_home),
                       "--field", "standard_lane.hold_on_protected_class"], capture_output=True, text=True).stdout.strip() == "false"
assert subprocess.run([sys.executable, str(root / "bin" / "fm_merge_policy.py"), "evaluate", "--home", str(pop_home),
                       "--json", '{"green_ci":true,"independent_review_pass":true}'], capture_output=True).returncode == 0
assert subprocess.run([sys.executable, str(root / "bin" / "fm_merge_policy.py"), "evaluate", "--home", str(pop_home),
                       "--json", '{"green_ci":true,"independent_review_pass":false}'], capture_output=True).returncode == 1
assert subprocess.run([sys.executable, str(root / "bin" / "fm_merge_policy.py"), "evaluate", "--home", str(pop_home),
                       "--json", '{"green_ci":1,"independent_review_pass":true}'], capture_output=True).returncode != 0

# 5. Fail-closed loader rejections
def assert_fails(label, fn):
    try:
        fn()
    except mp.MergePolicyError:
        return
    raise AssertionError(f"expected MergePolicyError for {label}")

neg_dir = case_dir / "neg"
neg_dir.mkdir()
assert_fails("missing", lambda: mp.load_merge_policy(policy_path=neg_dir / "absent.json"))
for name, body in (
    ("corrupt", "{bad"),
    ("dup-key", '{"schema":"firstmate-merge-policy.v1","schema":"firstmate-merge-policy.v1","rule_id":"r","standard_lane":{},"repair_lane":{}}'),
    ("nan", '{"schema":"firstmate-merge-policy.v1","rule_id":NaN,"standard_lane":{},"repair_lane":{}}'),
    ("bad-schema", json.dumps({**ssot, "schema": "v99"})),
    ("extra-key", json.dumps({**ssot, "extra": 1})),
    ("bad-fact", json.dumps({**ssot, "standard_lane": {**ssot["standard_lane"], "hold_on_report_facts": ["invented_fact"]}})),
    ("bool-int", json.dumps({**ssot, "standard_lane": {**ssot["standard_lane"], "hold_on_protected_class": 1}})),
    ("floor-std-ci", json.dumps({**ssot, "standard_lane": {**ssot["standard_lane"], "require_green_ci": False}})),
    ("floor-std-rev", json.dumps({**ssot, "standard_lane": {**ssot["standard_lane"], "require_independent_review_pass": False}})),
    ("floor-rep-fg", json.dumps({**ssot, "repair_lane": {**ssot["repair_lane"], "require_fast_guards": False}})),
    ("floor-rep-ci", json.dumps({**ssot, "repair_lane": {**ssot["repair_lane"], "require_green_ci": False}})),
):
    fp = neg_dir / f"{name}.json"
    fp.write_text(body, encoding="utf-8")
    assert_fails(name, lambda p=fp: mp.load_merge_policy(policy_path=p))

nul_p = neg_dir / "nul.json"; nul_p.write_bytes(b'{\x00}')
assert_fails("nul-bytes", lambda: mp.load_merge_policy(policy_path=nul_p))
sym_target = neg_dir / "real.json"; sym_target.write_text(json.dumps(ssot))
sym_p = neg_dir / "sym.json"; os.symlink(sym_target, sym_p)
assert_fails("symlink-policy", lambda: mp.load_merge_policy(policy_path=sym_p))
hl_p = neg_dir / "hardlink.json"; os.link(sym_target, hl_p)
assert_fails("hardlink-policy", lambda: mp.load_merge_policy(policy_path=hl_p))
sym_cfg_h = neg_dir / "sym-cfg-home"; sym_cfg_h.mkdir(); (neg_dir / "real-cfg").mkdir(); os.symlink(neg_dir / "real-cfg", sym_cfg_h / "config")
assert_fails("symlink-config-dir", lambda: mp.load_merge_policy(home_dir=sym_cfg_h))
u_p = neg_dir / "unreadable.json"; u_p.write_text(json.dumps(ssot)); pre_fd = os.open(str(u_p), os.O_RDONLY); os.chmod(u_p, 0o000)
try:
    assert_fails("chmod-000", lambda: mp.load_merge_policy(policy_path=u_p))
    with __import__("unittest.mock").mock.patch("os.open", side_effect=lambda *a, **k: os.dup(pre_fd)):
        assert_fails("chmod-000-privileged", lambda: mp.load_merge_policy(policy_path=u_p))
finally:
    os.close(pre_fd); os.chmod(u_p, 0o600)
fifo_p = neg_dir / "fifo.json"; os.mkfifo(fifo_p)
assert_fails("fifo-policy", lambda: mp.load_merge_policy(policy_path=fifo_p))
cfg_file_h = neg_dir / "cfg-file-home"; cfg_file_h.mkdir(); (cfg_file_h / "config").write_text("not-a-dir", encoding="utf-8")
assert_fails("config-not-dir", lambda: mp.load_merge_policy(home_dir=cfg_file_h))

cfg_000_h = neg_dir / "cfg-000-home"
(cfg_000_h / "config").mkdir(parents=True)
(cfg_000_h / "config" / "merge-policy.json").write_text(json.dumps({**ssot, "standard_lane": {**ssot["standard_lane"], "hold_on_protected_class": True}}))
os.chmod(cfg_000_h / "config", 0o000)
try:
    assert_fails("config-dir-000", lambda: mp.load_merge_policy(home_dir=cfg_000_h))
finally:
    os.chmod(cfg_000_h / "config", 0o700)
with __import__("unittest.mock").mock.patch("os.lstat", side_effect=PermissionError(13, "Permission denied")):
    assert_fails("lstat-eacces", lambda: mp._lstat_exists(pop_home / "config" / "merge-policy.json"))
PY
  # Unsearchable home/config/ (chmod 000) holding a strict override must fail closed across loader, auto-review, and direct merge
  local h1 rc_q=0 rc_ar=0 rc_m=0 ar_m=0 gh_m=0 out=""
  case_dir=$(auto_case c01-cfg-000)
  mp_write_policy "$case_dir/home/config/merge-policy.json" true true false '[]' false
  h1=$(auto_sha "$case_dir" h1)
  auto_report "$case_dir/rep.md" "$h1" PASS 'Protected class: yes - security-sensitive fixture'
  auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"ship":["gpt-5.1-codex"]}' '["ship"]' "$MP_URL" "$h1"
  : > "$case_dir/explicit-review"
  add_gh_mocks "$case_dir" "$h1"
  chmod 000 "$case_dir/home/config"
  python3 "$ROOT/bin/fm_merge_policy.py" query --home "$case_dir/home" --field rule_id >/dev/null 2>&1 || rc_q=$?
  auto_helper "$case_dir" step || rc_ar=$?
  ar_m=$(auto_merges "$case_dir")
  out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc_m=$?
  gh_m=$(grep -c '^pr merge ' "$case_dir/gh.log" || true)
  chmod 700 "$case_dir/home/config"
  [ "$rc_q" -ne 0 ] || fail "c01-cfg-000: loader query must fail closed on chmod 000 home/config"
  expect_code 0 "$ar_m" "c01-cfg-000: auto-review must not merge when home/config is chmod 000 (rc=$rc_ar)"
  [ "$rc_m" -ne 0 ] || fail "c01-cfg-000: direct merge must fail closed on chmod 000 home/config ($out)"
  expect_code 0 "$gh_m" "c01-cfg-000: forge merge must not run when home/config is chmod 000"
  # Normal 0755 home/config/ with absent merge-policy.json falls back to docs/merge-policy.json and merges on both callers
  case_dir=$(auto_case c01-cfg-absent-ar)
  mkdir -p "$case_dir/home/config"; chmod 0755 "$case_dir/home/config"; rm -f "$case_dir/home/config/merge-policy.json"
  h1=$(auto_sha "$case_dir" h1)
  auto_report "$case_dir/rep.md" "$h1" PASS 'Protected class: yes - security-sensitive fixture'
  auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"ship":["gpt-5.1-codex"]}' '["ship"]' "$MP_URL" "$h1"
  auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "c01-cfg-absent-ar: absent override must load default docs/merge-policy.json and merge"
  case_dir=$(make_case c01-cfg-absent-direct)
  mkdir -p "$case_dir/home/config"; chmod 0755 "$case_dir/home/config"; rm -f "$case_dir/home/config/merge-policy.json"
  : > "$case_dir/explicit-review"
  h1=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$h1"
  auto_report "$case_dir/rep.md" "$h1" PASS 'Protected class: yes - security-sensitive fixture'
  auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$MP_URL" "$h1"
  rc_m=0; out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc_m=$?
  expect_code 0 "$rc_m" "c01-cfg-absent-direct: absent override must load default docs/merge-policy.json and merge ($out)"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  pass "R1/C01-docs-symlink: symlinked sibling and FM_ROOT docs directories rejected; normal, copied-bin FM_ROOT fallback, and full-tree copy load cleanly"
  pass "R1/C01: SSOT schema, populated/copied fallback, CLI, permission fail-closed, and absent-override positive invariants verified"
}

test_c02_active_rule_merges_protected_and_missing_line_and_fact_yes() {
  local case_dir sha mode dmode pcline out rc
  # Auto-review: Protected class: yes, meta protected=..., missing/malformed PASS lines, yolo=off, loosens-yes all merge
  for mode in protected-yes protected-missing protected-malformed loosens-yes; do
    case_dir=$(auto_case "c02-$mode")
    [ "$mode" != protected-yes ] || printf 'protected=destructive,security-sensitive\nyolo=off\n' >> "$case_dir/state/task-x1.meta"
    [ "$mode" != protected-malformed ] || sed -i.bak 's/Protected class: maybe/Protected class: garbage/' "$case_dir/fake-runner.sh"
    auto_mode "$case_dir" "$AUTO_SONNET" "$mode"
    auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
    expect_code 1 "$(auto_merges "$case_dir")" "c02-$mode: active rule must merge PASS + green CI"
    expect_code 0 "$(auto_count ':protected' "$case_dir/state/.wake-queue")" "c02-$mode: no protected wake"
  done

  # DoD-registry carryover accepts PASS report omitting Protected class: line under active default
  case_dir=$(auto_case c02-dod-carry)
  sha=$(auto_sha "$case_dir" h1)
  mp_seed_dod_registry "$case_dir" "$sha" ""
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "c02-dod-carry: carryover omitting Protected class merges under active rule"
  expect_code 0 "$(auto_calls "$case_dir")" "c02-dod-carry: no LLM call needed on carryover"

  # Direct fm-pr-merge.sh (no auto-review env vars, yolo=off) merges Protected class: yes, missing, and malformed lines
  for dmode in yes missing malformed; do
    case_dir=$(make_case "c02-direct-$dmode")
    : > "$case_dir/explicit-review"
    sha=$(git -C "$case_dir/wt" rev-parse HEAD)
    add_gh_mocks "$case_dir" "$sha"
    case "$dmode" in
      yes) printf 'protected=destructive\nyolo=off\n' >> "$case_dir/state/task-x1.meta"; pcline='Protected class: yes - security-sensitive fixture' ;;
      missing) pcline='' ;;
      malformed) pcline='Protected class: garbage' ;;
    esac
    auto_report "$case_dir/rep.md" "$sha" PASS "$pcline"
    auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]'
    rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc=$?
    expect_code 0 "$rc" "c02-direct-$dmode: direct merge must succeed under active policy ($out)"
    assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  done
  pass "R2/C02-missing-malformed: active policy merges missing and malformed Protected class lines on both auto-review and direct merge"
  pass "R2/C02: active standing rule merges Protected class yes, meta protected, missing/malformed lines, carryover, and yolo=off across both routes"
}

test_c03_integrity_errors_always_hold_and_ignore_override() {
  local case_dir sha out rc
  case_dir=$(make_case c03-direct-tamper)
  : > "$case_dir/explicit-review"
  sha=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$sha"
  auto_report "$case_dir/rep.md" "$sha" PASS 'Protected class: no - routine'
  auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]'
  auto_report "$case_dir/rep.md" "$sha" PASS 'Protected class: no - tampered-body'
  # Even verified --attended-override MUST NOT clear a review-integrity failure (use real PTY for headless CI)
  rc=0; out=$(mp_run_pty_merge "$case_dir" "$MP_URL" --attended-override) || rc=$?
  [ "$rc" -ne 0 ] || fail "c03-direct-tamper: tampered PASS report must refuse even with --attended-override"
  case "$out" in *"review-integrity"*"cannot be verified"*) ;; *) fail "c03-direct-tamper: expected review-integrity refusal: $out" ;; esac
  expect_code 0 "$(grep -c '^pr merge ' "$case_dir/gh.log" || true)" "c03-direct-tamper: forge merge must not run"

  # Recorded PASS report with matching SHA-256 digest but conflicting or missing closing VERDICT is refused on direct merge
  for bad_mode in conflict missing-closing; do
    case_dir=$(make_case "c03-direct-$bad_mode")
    : > "$case_dir/explicit-review"
    sha=$(git -C "$case_dir/wt" rev-parse HEAD)
    add_gh_mocks "$case_dir" "$sha"
    if [ "$bad_mode" = conflict ]; then
      printf 'VERDICT: PASS head=%s\nBody text.\nProtected class: no - routine\nVERDICT: FAIL\n' "$sha" > "$case_dir/bad.md"
    else
      printf 'VERDICT: PASS head=%s\nBody text without closing verdict.\n' "$sha" > "$case_dir/bad.md"
    fi
    auto_record_external "$case_dir" "$case_dir/bad.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$MP_URL" "$sha"
    rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "c03-direct-$bad_mode: malformed PASS report must refuse direct merge"
    case "$out" in *"review-integrity"*"last line does not repeat"*) ;; *) fail "c03-direct-$bad_mode: unexpected output: $out" ;; esac
    expect_code 0 "$(grep -c '^pr merge ' "$case_dir/gh.log" || true)" "c03-direct-$bad_mode: forge merge must not run"
  done

  # Unreadable ledger holds auto-review with review-integrity
  case_dir=$(auto_case c03-ar-corrupt-ledger)
  auto_step "$case_dir"; auto_wait "$case_dir"
  printf '{corrupt-ledger\n' > "$case_dir/state/review-records.jsonl"
  auto_step "$case_dir"
  expect_code 0 "$(auto_merges "$case_dir")" "c03-ar-corrupt-ledger: must hold"
  pass "R2/C03: report integrity failures hold in auto-review and refuse direct merge even under attended override"
}

test_c04_json_overrides_zero_code_edits_and_multi_forge() {
  local case_dir h1 h2 out rc ym pcmode pcline pc_url mr_url="https://gitlab.example/group/proj/-/merge_requests/11" f_url="https://forgejo.example/org/repo/pulls/12"
  # 1. hold_on_report_facts=["widens_guard"] blocks both auto-review and direct merge, including externally recorded --widens-guard no discrepancies
  case_dir=$(auto_case c04-ar-fact)
  mp_write_policy "$case_dir/home/config/merge-policy.json" false false false '["widens_guard"]' false
  sed -i.bak 's/Widens what a guard permits: no/Widens what a guard permits: yes/' "$case_dir/fake-runner.sh"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_merges "$case_dir")" "c04-ar-fact: widens_guard=yes must hold"
  grep -q 'policy-hold' "$case_dir/state/.wake-queue" || fail "c04-ar-fact: expected policy-hold wake"

  # Externally recorded rows with --widens-guard no cannot bypass report text (yes or missing holds on both callers; legitimate no merges on both callers)
  for fmode in yes missing no; do
    case_dir=$(auto_case "c04-seam-$fmode"); mp_write_policy "$case_dir/home/config/merge-policy.json" false false false '["widens_guard"]' false; h1=$(auto_sha "$case_dir" h1)
    { printf 'VERDICT: PASS head=%s\n- Loosens a deny or allow list: no\n' "$h1"; [ "$fmode" = missing ] || printf -- '- Widens what a guard permits: %s\n' "$fmode"; printf -- '- Touches customer data, billing or spend: no\nProtected class: no - seam\nVERDICT: PASS\n'; } > "$case_dir/seam.md"
    auto_record_external "$case_dir" "$case_dir/seam.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$MP_URL" "$h1"
    : > "$case_dir/explicit-review"; add_gh_mocks "$case_dir" "$h1"
    rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc=$?
    if [ "$fmode" = no ]; then expect_code 0 "$rc" "c04-seam-no direct merge should succeed ($out)"; else
      [ "$rc" -ne 0 ] || fail "c04-seam-$fmode: direct merge must hold when report widens_guard is $fmode despite --widens-guard no"
      expect_code 0 "$(grep -c '^pr merge ' "$case_dir/gh.log" || true)" "c04-seam-$fmode: direct merge must not call forge"
    fi
    case_dir=$(auto_case "c04-ar-seam-$fmode"); mp_write_policy "$case_dir/home/config/merge-policy.json" false false false '["widens_guard"]' false; h1=$(auto_sha "$case_dir" h1)
    { printf 'VERDICT: PASS head=%s\n- Loosens a deny or allow list: no\n' "$h1"; [ "$fmode" = missing ] || printf -- '- Widens what a guard permits: %s\n' "$fmode"; printf -- '- Touches customer data, billing or spend: no\nProtected class: no - seam\nVERDICT: PASS\n'; } > "$case_dir/seam.md"
    auto_record_external "$case_dir" "$case_dir/seam.md" PASS "$AUTO_SONNET" '{"ship":["gpt-5.1-codex"]}' '["ship"]' "$MP_URL" "$h1"
    auto_step "$case_dir"
    if [ "$fmode" = no ]; then expect_code 1 "$(auto_merges "$case_dir")" "c04-ar-seam-no: auto-review must merge legitimate no report"
    else expect_code 0 "$(auto_merges "$case_dir")" "c04-ar-seam-$fmode: auto-review must hold when report widens_guard is $fmode despite --widens-guard no"; fi
  done

  # 2a. Auto-review require_yolo_for_auto_merge=true: holds yolo=off with policy-hold wake and merges yolo=on
  case_dir=$(auto_case c04-ar-yolo-off)
  mp_write_policy "$case_dir/home/config/merge-policy.json" false false true '[]' false
  printf 'yolo=off\n' >> "$case_dir/state/task-x1.meta"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_merges "$case_dir")" "c04-ar-yolo-off: require_yolo_for_auto_merge=true must hold yolo=off"
  grep -q 'policy-hold' "$case_dir/state/.wake-queue" || fail "c04-ar-yolo-off: expected policy-hold wake"
  pass "R2/C04-yolo: auto-review require_yolo_for_auto_merge=true holds yolo=off"

  case_dir=$(auto_case c04-ar-yolo-on)
  mp_write_policy "$case_dir/home/config/merge-policy.json" false false true '[]' false
  printf 'yolo=on\n' >> "$case_dir/state/task-x1.meta"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "c04-ar-yolo-on: require_yolo_for_auto_merge=true must merge yolo=on"
  pass "R2/C04-yolo: auto-review require_yolo_for_auto_merge=true merges yolo=on"

  # 2b. Direct fm-pr-merge require_yolo_for_auto_merge=true: refuses yolo=off (no markers), blocks worker override, clears via PTY override, merges autonomous yolo=on
  case_dir=$(make_case c04-direct-yolo)
  : > "$case_dir/explicit-review"
  mp_write_policy "$case_dir/home/config/merge-policy.json" false false true '[]' false
  h1=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$h1"
  printf 'yolo=off\n' >> "$case_dir/state/task-x1.meta"
  auto_report "$case_dir/rep.md" "$h1" PASS 'Protected class: no - ok'
  auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]'
  rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "c04-direct-yolo: yolo=off direct merge with no markers must fail"
  expect_code 0 "$(grep -c '^pr merge ' "$case_dir/gh.log" || true)" "c04-direct-yolo: yolo=off must not call forge"
  rc=0; out=$(FM_TASK_ID=worker-9 run_pr_merge "$case_dir" task-x1 "$MP_URL" --attended-override 2>&1) || rc=$?
  expect_code 2 "$rc" "c04-direct-yolo: worker override must fail closed with exit 2"
  out=$(mp_run_pty_merge "$case_dir" "$MP_URL" --attended-override) || fail "c04-direct-yolo: verified PTY override should merge ($out)"
  case "$out" in *"attended override cleared hold: policy requires yolo=on"*) ;; *) fail "missing cleared-hold notice: $out" ;; esac
  for ym in default autonomous; do
    case_dir=$(make_case "c04-direct-yolo-on-$ym")
    : > "$case_dir/explicit-review"
    mp_write_policy "$case_dir/home/config/merge-policy.json" false false true '[]' false
    h1=$(git -C "$case_dir/wt" rev-parse HEAD)
    add_gh_mocks "$case_dir" "$h1"
    printf 'yolo=on\n' >> "$case_dir/state/task-x1.meta"
    auto_report "$case_dir/rep.md" "$h1" PASS 'Protected class: no - ok'
    auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]'
    rc=0
    if [ "$ym" = autonomous ]; then
      out=$(FM_AUTONOMOUS_LOOP=1 run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc=$?
    else
      out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc=$?
    fi
    expect_code 0 "$rc" "c04-direct-yolo-on-$ym: direct autonomous merge with yolo=on must succeed ($out)"
    expect_code 1 "$(grep -c '^pr merge ' "$case_dir/gh.log" || true)" "c04-direct-yolo-on-$ym: expected 1 forge merge"
  done
  pass "R2/C04-yolo: direct autonomous fm-pr-merge merges yolo=on and refuses yolo=off under require_yolo_for_auto_merge=true"

  # 2c. ONLY require_protected_class_line_on_pass=true (hold_on_protected_class=false): holds missing/malformed, merges valid yes on both routes (incl. already-recorded external PASS)
  for pcmode in missing malformed yes; do
    case "$pcmode" in
      missing) pcline='' ;;
      malformed) pcline='Protected class: maybe' ;;
      yes) pcline='Protected class: yes - security-sensitive' ;;
    esac
    case_dir=$(auto_case "c04-pcline-dir-$pcmode"); mp_write_policy "$case_dir/home/config/merge-policy.json" false true false '[]' false; h1=$(auto_sha "$case_dir" h1)
    auto_report "$case_dir/rep.md" "$h1" PASS "$pcline"
    auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$MP_URL" "$h1"
    : > "$case_dir/explicit-review"; add_gh_mocks "$case_dir" "$h1"
    rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc=$?
    if [ "$pcmode" = yes ]; then
      expect_code 0 "$rc" "c04-pcline-dir-yes: valid Protected class yes must merge when hold_on_protected_class=false ($out)"
      expect_code 1 "$(grep -c '^pr merge ' "$case_dir/gh.log" || true)" "c04-pcline-dir-yes: expected 1 forge merge"
    else
      [ "$rc" -ne 0 ] || fail "c04-pcline-dir-$pcmode: require_protected_class_line_on_pass=true must refuse direct merge"
      expect_code 0 "$(grep -c '^pr merge ' "$case_dir/gh.log" || true)" "c04-pcline-dir-$pcmode: expected 0 forge merges"
      case "$out" in *"protected class line $pcmode"*) ;; *) fail "c04-pcline-dir-$pcmode: unexpected stderr: $out" ;; esac
    fi
    case_dir=$(auto_case "c04-pcline-ar-$pcmode"); mp_write_policy "$case_dir/home/config/merge-policy.json" false true false '[]' false; h1=$(auto_sha "$case_dir" h1)
    auto_report "$case_dir/rep.md" "$h1" PASS "$pcline"
    auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"ship":["gpt-5.1-codex"]}' '["ship"]' "$MP_URL" "$h1"
    auto_step "$case_dir"
    if [ "$pcmode" = yes ]; then expect_code 1 "$(auto_merges "$case_dir")" "c04-pcline-ar-yes: valid Protected class yes must merge in auto-review when hold_on_protected_class=false"
    else
      expect_code 0 "$(auto_merges "$case_dir")" "c04-pcline-ar-$pcmode: already-recorded external PASS with $pcmode line must hold in auto-review"
      assert_grep "protected class line $pcmode" "$(auto_event_file "$case_dir")" "c04-pcline-ar-$pcmode: expected hold reason"
    fi
  done
  pass "R2/C04-pcline: require_protected_class_line_on_pass=true alone holds missing/malformed and merges valid yes across auto-review and direct merge"

  # 3. Carried PASS from h1 across clean base update evaluated at h2 under hold_on_protected_class=true + captain-word (Notes 1 & 2)
  case_dir=$(auto_case c04-carry-pc)
  mp_write_policy "$case_dir/home/config/merge-policy.json" true true false '[]' false
  h1=$(auto_sha "$case_dir" h1)
  auto_report "$case_dir/rep1.md" "$h1" PASS 'Protected class: yes - irreversible migration'
  auto_record_external "$case_dir" "$case_dir/rep1.md" PASS "$AUTO_SONNET" '{"ship":["gpt-5.1-codex"]}' '["ship"]'
  git -C "$case_dir/wt" checkout -q main
  printf 'base-upd\n' > "$case_dir/wt/base-upd.txt"
  git -C "$case_dir/wt" add base-upd.txt
  git -C "$case_dir/wt" -c user.name=t -c user.email=t@example.invalid commit -q -m "base upd"
  git -C "$case_dir/wt" rev-parse HEAD > "$case_dir/github-base"
  git -C "$case_dir/wt" push -q origin main
  git -C "$case_dir/wt" checkout -q fm/fixture
  git -C "$case_dir/wt" -c user.name=t -c user.email=t@example.invalid merge -q --no-edit main
  auto_publish_head "$case_dir" h2
  h2=$(auto_sha "$case_dir" h2)
  rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "c04-carry-pc: carried PASS from h1 with Protected class yes must hold at h2"
  case "$out" in *"protected class yes - irreversible migration"*) ;; *) fail "c04-carry-pc: wrong reason: $out" ;; esac
  # --allow-captain-word with zero PASS rows at h2 succeeds cleanly (Note 2)
  out=$(python3 - "$case_dir" "$ROOT" "$MP_URL" "$h2" <<'PY'
import os, pty, subprocess, sys
cd, root, url, head = sys.argv[1:5]
m, s = pty.openpty()
env = {**os.environ, "FM_HOME": f"{cd}/home", "FM_STATE_OVERRIDE": f"{cd}/state", "FM_ROOT_OVERRIDE": root, "FM_TEST_SKIP_ORPHAN_REAP": "1"}
for k in ("FM_TASK_ID", "FM_AUTONOMOUS_LOOP", "FM_PR_AUTO_REVIEW_ACTIVE", "FM_SUPERVISION_ACTOR"): env.pop(k, None)
subprocess.run([sys.executable, f"{root}/bin/fm-review-record.py", "captain-word", "--pr", url, "--head", head,
                "--words", "Owner approved merge", "--interactive-override"], stdin=s, env=env, check=True)
cmd = f". '{root}/tests/fm-pr-merge-helpers.sh'; run_pr_merge '{cd}' task-x1 '{url}' --allow-captain-word"
p = subprocess.Popen(["bash", "-c", cmd], stdin=s, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
os.close(s)
out = p.communicate()[0].decode()
os.close(m)
print(out)
raise SystemExit(p.returncode)
PY
  ) || fail "c04-carry-pc: valid captain-word should clear hold ($out)"

  # 4. DoD carryover rejects PASS omitting Protected class: when require_protected_class_line_on_pass=true
  case_dir=$(auto_case c04-dod-override)
  mp_write_policy "$case_dir/home/config/merge-policy.json" true true false '[]' false
  h1=$(auto_sha "$case_dir" h1)
  mp_seed_dod_registry "$case_dir" "$h1" ""
  rc=$(mp_dod_carryover "$ROOT/bin/fm-pr-auto-review.py" "$case_dir" "$MP_URL" "$h1")
  expect_code "none" "$rc" "c04-dod-override: carryover omitting Protected class must reject under override"

  # 5. repair_lane.require_independent_review_pass=true E2E in fm-pr-auto-review (runs review AND fast guards, Note 3) + direct --repair-lane
  case_dir=$(auto_case c04-repair-e2e)
  mp_write_policy "$case_dir/home/config/merge-policy.json" false false false '[]' true
  mp_setup_repair_checkout "$case_dir" "bin/fm-duration.py" 0
  h1=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$h1"
  auto_publish_head "$case_dir" h1
  printf 'mode=repair-lane\n' >> "$case_dir/state/task-x1.meta"
  # Also assert direct --repair-lane refuses when review record is absent (Note 3)
  rc=0; run_pr_merge "$case_dir" task-x1 "$MP_URL" --repair-lane >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "c04-repair-e2e: direct --repair-lane must refuse before PASS when require_independent_review_pass=true"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "c04-repair-e2e: must run independent review"
  expect_code 1 "$(auto_reviews "$case_dir")" "c04-repair-e2e: must record PASS"
  expect_code 1 "$(auto_merges "$case_dir")" "c04-repair-e2e: must merge after PASS"
  assert_grep 'FAST_GUARDS_RAN' "$case_dir/fast-guards.log" "c04-repair-e2e: fast guards must still run on merge"
  # Worker --attended-override blocked on --repair-lane too (Note 2)
  rc=0; out=$(FM_TASK_ID=worker-9 run_pr_merge "$case_dir" task-x1 "$MP_URL" --repair-lane --attended-override 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "c04-repair-e2e: worker override must fail closed on --repair-lane"
  case "$out" in *"attended override refused from worker context"*) ;; *) fail "c04-repair-e2e: expected worker context refusal: $out" ;; esac
  expect_code 1 "$(auto_merges "$case_dir")" "c04-repair-e2e: worker override must not merge"
  # 5b. repair_lane.require_independent_review_pass=true refuses captain-word on direct --repair-lane and accepts qualifying PASS
  case_dir=$(make_case c04-repair-cw)
  : > "$case_dir/explicit-review"
  mp_write_policy "$case_dir/home/config/merge-policy.json" false false false '[]' true
  mp_setup_repair_checkout "$case_dir" "bin/fm-duration.py" 0
  h1=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$h1"
  rc=0
  out=$(python3 - "$case_dir" "$ROOT" "$MP_URL" "$h1" <<'PY'
import os, pty, subprocess, sys
cd, root, url, head = sys.argv[1:5]
env = {**os.environ, "FM_HOME": f"{cd}/home", "FM_STATE_OVERRIDE": f"{cd}/state", "FM_ROOT_OVERRIDE": root, "FM_TEST_SKIP_ORPHAN_REAP": "1"}
for k in ("FM_TASK_ID", "FM_AUTONOMOUS_LOOP", "FM_PR_AUTO_REVIEW_ACTIVE", "FM_SUPERVISION_ACTOR"): env.pop(k, None)
m, s = pty.openpty()
subprocess.run([sys.executable, f"{root}/bin/fm-review-record.py", "captain-word", "--pr", url, "--head", head,
                "--words", "Owner approved repair merge", "--interactive-override"], stdin=s, env=env, check=True)
for flag in ("--allow-captain-word", "--attended-override"):
    cmd = f". '{root}/tests/fm-pr-merge-helpers.sh'; run_pr_merge '{cd}' task-x1 '{url}' --repair-lane {flag}"
    p = subprocess.Popen(["bash", "-c", cmd], stdin=s, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
    res = p.communicate()[0].decode()
    if p.returncode == 0:
        os.close(s); os.close(m); print(f"UNEXPECTED_PASS {flag}: {res}"); raise SystemExit(1)
os.close(s); os.close(m)
p2 = subprocess.run([sys.executable, f"{root}/bin/fm_merge_policy.py", "enforce-pr", "--home", f"{cd}/home",
                     "--lane", "repair", "--pr", url, "--head", head, "--attended", "true",
                     "--fast-guards-passed", "true", "--green-ci", "true", "--verification", "review: captain-word"],
                    capture_output=True, text=True, env=env)
assert p2.returncode != 0, f"enforce-pr accepted captain-word on repair lane: {p2.stdout} {p2.stderr}"
PY
  ) || rc=$?
  expect_code 0 "$rc" "c04-repair-cw: captain-word must be refused on repair lane ($out)"
  expect_code 0 "$(grep -c '^pr merge ' "$case_dir/gh.log" || true)" "c04-repair-cw: 0 forge merges on captain-word"
  auto_report "$case_dir/pass.md" "$h1" PASS 'Protected class: no - ok'
  auto_record_external "$case_dir" "$case_dir/pass.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$MP_URL" "$h1"
  rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" --repair-lane 2>&1) || rc=$?
  expect_code 0 "$rc" "c04-repair-cw: qualifying PASS must merge on direct --repair-lane ($out)"
  expect_code 1 "$(grep -c '^pr merge ' "$case_dir/gh.log" || true)" "c04-repair-cw: 1 forge merge on PASS"

  # 6. Multi-forge (GitLab + Forgejo) + GitHub corrupt override fails closed at enforce_merge_policy across all 4 routes, and compliant gh-std merges when restored
  for forge in gh-std gh-repair gitlab forgejo; do
    case "$forge" in
      gh-std) case_dir=$(make_case "c04-$forge"); h1=$(git -C "$case_dir/wt" rev-parse HEAD); add_gh_mocks "$case_dir" "$h1"; pc_url=$MP_URL ;;
      gh-repair) case_dir=$(make_case "c04-$forge"); mp_setup_repair_checkout "$case_dir" "bin/fm-test-size-guard.sh" 0; add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"; pc_url=$MP_URL ;;
      gitlab) case_dir=$(make_gitlab_case "c04-$forge"); h1=$("$JQ_BIN" -r .sha "$case_dir/mr.json"); pc_url=$mr_url ;;
      forgejo) case_dir=$(make_forgejo_case "c04-$forge"); h1=$("$JQ_BIN" -r .head.sha "$case_dir/pr.json"); pc_url=$f_url ;;
    esac
    : > "$case_dir/explicit-review"; mkdir -p "$case_dir/home/config"; printf '{corrupt-policy\n' > "$case_dir/home/config/merge-policy.json"
    if [ "$forge" != gh-repair ]; then
      auto_report "$case_dir/rep.md" "$h1" PASS 'Protected class: no - ok'
      auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$pc_url" "$h1"
    fi
    rc=0
    if [ "$forge" = gh-repair ]; then out=$(run_pr_merge "$case_dir" task-x1 "$pc_url" --repair-lane 2>&1) || rc=$?
    else out=$(run_pr_merge "$case_dir" task-x1 "$pc_url" 2>&1) || rc=$?; fi
    [ "$rc" -ne 0 ] || fail "c04-$forge: corrupt merge-policy.json must fail closed"
    case "$out" in *"refusing merge (merge-policy):"*) ;; *) fail "c04-$forge: expected merge-policy refusal, got: $out" ;; esac
    expect_code 0 "$(mp_forge_merges "$forge" "$case_dir")" "c04-$forge: corrupt policy must produce 0 forge merges"
    if [ "$forge" = gh-std ]; then
      rm -f "$case_dir/home/config/merge-policy.json"; rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$pc_url" 2>&1) || rc=$?
      expect_code 0 "$rc" "c04-gh-std: compliant seeded PASS must merge once corrupt override is removed ($out)"
      expect_code 1 "$(mp_forge_merges gh-std "$case_dir")" "c04-gh-std: expected 1 forge merge once policy restored"
    fi
  done
  pass "R2/C04-corrupt-forges: corrupt merge-policy.json refused by merge-policy with 0 forge merges across gh-std/gh-repair/gitlab/forgejo, and compliant gh-std merges when restored"
  # 7. GitLab & Forgejo hold_on_protected_class=true refuses Protected class: yes directly
  for forge in gl-pc fj-pc; do
    if [ "$forge" = gl-pc ]; then
      case_dir=$(make_gitlab_case "c04-$forge"); h1=$("$JQ_BIN" -r .sha "$case_dir/mr.json"); pc_url=$mr_url
    else
      case_dir=$(make_forgejo_case "c04-$forge"); h1=$("$JQ_BIN" -r .head.sha "$case_dir/pr.json"); pc_url=$f_url
    fi
    : > "$case_dir/explicit-review"
    mp_write_policy "$case_dir/home/config/merge-policy.json" true true false '[]' false
    auto_report "$case_dir/rep.md" "$h1" PASS 'Protected class: yes - security-sensitive fixture'
    auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$pc_url" "$h1"
    rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$pc_url" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "c04-$forge: hold_on_protected_class=true must refuse direct $forge merge"
  done

  # 8. Earlier exact-head FAIL with Protected class: yes or widens_guard=yes + later PASS with no holds on direct merge across GitHub/GitLab/Forgejo, while all-no merges
  for forge in gh gl fj; do
    case "$forge" in
      gh) case_dir=$(make_case "c04-f1-$forge"); h1=$(git -C "$case_dir/wt" rev-parse HEAD); add_gh_mocks "$case_dir" "$h1"; pc_url=$MP_URL ;;
      gl) case_dir=$(make_gitlab_case "c04-f1-$forge"); h1=$("$JQ_BIN" -r .sha "$case_dir/mr.json"); pc_url=$mr_url ;;
      fj) case_dir=$(make_forgejo_case "c04-f1-$forge"); h1=$("$JQ_BIN" -r .head.sha "$case_dir/pr.json"); pc_url=$f_url ;;
    esac
    : > "$case_dir/explicit-review"
    auto_report "$case_dir/fail-rep.md" "$h1" FAIL 'Protected class: yes - earlier fail protected'
    PATH="$case_dir/fakebin:$PATH" HOME="$case_dir/user-home" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
      "$ROOT/bin/fm-review-record.py" review --pr "$pc_url" --head "$h1" --verdict FAIL --reader-model "$AUTO_SONNET" \
      --author-groups '{"all":["gpt-5.1-codex"]}' --covered-groups '["all"]' \
      --loosens-deny-allow-list no --widens-guard yes --customer-data-billing-spend no --report "$case_dir/fail-rep.md" >/dev/null
    auto_report "$case_dir/pass-rep.md" "$h1" PASS 'Protected class: no - later pass routine'
    auto_record_external "$case_dir" "$case_dir/pass-rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$pc_url" "$h1"
    mp_write_policy "$case_dir/home/config/merge-policy.json" true false false '[]' false
    rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$pc_url" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "c04-f1-$forge-prot: earlier FAIL Protected class yes must refuse direct merge"
    case "$out" in *"protected class yes - earlier fail protected"*) ;; *) fail "c04-f1-$forge-prot: unexpected stderr: $out" ;; esac
    mp_write_policy "$case_dir/home/config/merge-policy.json" false false false '["widens_guard"]' false
    rc=0; out=$(run_pr_merge "$case_dir" task-x1 "$pc_url" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "c04-f1-$forge-fact: earlier FAIL widens_guard=yes must refuse direct merge"
    case "$out" in *"report fact widens_guard is yes"*) ;; *) fail "c04-f1-$forge-fact: unexpected stderr: $out" ;; esac
  done
  case_dir=$(make_case c04-f1-all-no)
  : > "$case_dir/explicit-review"
  h1=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$h1"
  mp_write_policy "$case_dir/home/config/merge-policy.json" true true false '["widens_guard"]' false
  auto_report "$case_dir/fail-no.md" "$h1" FAIL 'Protected class: no - routine fail'
  auto_record_external "$case_dir" "$case_dir/fail-no.md" FAIL "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$MP_URL" "$h1"
  auto_report "$case_dir/pass-no.md" "$h1" PASS 'Protected class: no - routine pass'
  auto_record_external "$case_dir" "$case_dir/pass-no.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$MP_URL" "$h1"
  run_pr_merge "$case_dir" task-x1 "$MP_URL" >/dev/null 2>&1 || fail "c04-f1-all-no: all-no FAIL then PASS must merge"
  pass "R2/C04: JSON overrides, earlier-FAIL/later-PASS hold propagation, carried PASS, attended override / captain-word, repair-lane E2E + fast guards, and multi-forge fail-closed verified"
}

test_c06_enforcement_plane_custody() {
  local case_dir rc target
  case_dir=$(make_case mp-c06-ep)
  printf '# Contract\n- Scope: \x60README.md\x60\n' > "$case_dir/c.md"
  python3 "$ROOT/bin/fm_merge_policy.py" query --field rule_id >/dev/null
  for target in bin/fm_merge_policy.py docs/merge-policy.json; do
    rc=0
    python3 "$ROOT/bin/fm-enforcement-plane.py" check-scope --contract "$case_dir/c.md" --owned-paths "$target" --repo "$ROOT" --json >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "uncontracted claim on $target alone must fail closed"
  done
  pass "R3/C06: independent per-path FM_PROTECTED_FILES custody over bin/fm_merge_policy.py and docs/merge-policy.json verified"
}

test_c07_atomic_decision_point_fault_controls() {
  local case_dir mut_root h1 rc c3 c4 c4_carry c5
  case_dir=$(make_case mp-c07-faults)
  mut_root="$case_dir/mut-root"
  mkdir -p "$mut_root/bin" "$mut_root/docs"
  cp -R "$ROOT/bin"/. "$mut_root/bin/"
  cp "$ROOT/docs/merge-policy.json" "$mut_root/docs/merge-policy.json"

  # D1, D2, D3, D7 isolated single-fault sensitivity controls without pinning production source text
  python3 - "$ROOT" "$mut_root" "$case_dir" <<'PY'
import ast, dataclasses, importlib.util, json, pathlib, sys
from unittest import mock

root, mut, cd = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])

def load_real(rel_path: str, tag: str):
    sp = importlib.util.spec_from_file_location(tag, root / rel_path)
    m = importlib.util.module_from_spec(sp)
    sys.modules[tag] = m
    sp.loader.exec_module(m)
    return m

mp = load_real("bin/fm_merge_policy.py", "mp_real")

# D1: disable boolean floor check AST branches inside _validate_policy_dict -> floor-false loads instead of MergePolicyError
bad_pol = cd / "d1.json"
ssot = json.loads((root / "docs" / "merge-policy.json").read_text(encoding="utf-8"))
ssot["standard_lane"]["require_independent_review_pass"] = False
bad_pol.write_text(json.dumps(ssot), encoding="utf-8")
try:
    mp.load_merge_policy(policy_path=bad_pol)
    raise AssertionError("unmodified load_merge_policy must reject floor=false")
except mp.MergePolicyError:
    pass

class StripFloorChecks(ast.NodeTransformer):
    def visit_If(self, node):
        self.generic_visit(node)
        if isinstance(node.test, ast.BoolOp) and isinstance(node.test.op, ast.Or) and all(
            isinstance(v, ast.UnaryOp) and isinstance(v.op, ast.Not) for v in node.test.values
        ):
            return ast.Pass()
        return node

tree = StripFloorChecks().visit(ast.parse((root / "bin" / "fm_merge_policy.py").read_text(encoding="utf-8")))
ast.fix_missing_locations(tree)
ns = dict(mp.__dict__)
exec(compile(tree, str(cd / "d1_ast.py"), "exec"), ns)
assert ns["load_merge_policy"](policy_path=bad_pol).standard_lane.require_independent_review_pass is False

# D2: clearing report_integrity_errors before evaluate_merge_policy flips hold -> merge
pol = mp.load_merge_policy(policy_path=root / "docs" / "merge-policy.json")
tampered_facts = mp.MergeFacts(green_ci=True, independent_review_pass=True, report_integrity_errors=("tampered",))
assert mp.evaluate_merge_policy(tampered_facts, pol).action == "hold"
assert mp.evaluate_merge_policy(dataclasses.replace(tampered_facts, report_integrity_errors=()), pol).action == "merge"

# D3: runtime wrapper stubbing report_digest to match recorded report_sha256 -> tampered review merges
(mut / "bin" / "fm_merge_policy.py").write_text(
    "#!/usr/bin/env python3\n"
    "import importlib.util, pathlib, sys\n"
    f"sp = importlib.util.spec_from_file_location('mp_real_d3', {str(root / 'bin' / 'fm_merge_policy.py')!r})\n"
    "m = importlib.util.module_from_spec(sp); sys.modules['mp_real_d3'] = m; sp.loader.exec_module(m)\n"
    "orig_load_rec = m._load_record_module\n"
    "orig_eval = m.evaluate_review_ledger\n"
    "def d3_eval(*a, **kw):\n"
    "    r = orig_load_rec()\n"
    "    with __import__('unittest.mock').mock.patch.object(r, 'report_digest', side_effect=lambda p, v, h: __import__('json').loads([ln for ln in open(pathlib.Path(a[0] or r.task_home()) / '..' / 'state' / 'review-records.jsonl') if '\"report\"' in ln][-1])['report_sha256']):\n"
    "        return orig_eval(*a, **kw)\n"
    "m.evaluate_review_ledger = d3_eval\n"
    "raise SystemExit(m.main())\n",
    encoding="utf-8",
)
(mut / "bin" / "fm_merge_policy.py").chmod(0o755)

# D7: independent removal of bin/fm_merge_policy.py and docs/merge-policy.json from FM_PROTECTED_FILES
ep = load_real("bin/fm-enforcement-plane.py", "ep_real")
for protected_target, sibling_target in (
    ("bin/fm_merge_policy.py", "docs/merge-policy.json"),
    ("docs/merge-policy.json", "bin/fm_merge_policy.py"),
):
    assert protected_target in ep.classify_enforcement_paths([protected_target], str(root))["protected"]
    narrowed = [x for x in ep.FM_PROTECTED_FILES if x != protected_target]
    with mock.patch.object(ep, "FM_PROTECTED_FILES", narrowed):
        res_target = ep.classify_enforcement_paths([protected_target], str(root))
        res_sibling = ep.classify_enforcement_paths([sibling_target], str(root))
        assert protected_target not in res_target["protected"], f"D7 fault control must flip {protected_target}"
        assert sibling_target in res_sibling["protected"], f"D7 sibling {sibling_target} must stay protected"
PY

  # Verify D3 runtime fault wrapper actually lets tampered report merge (proving test detects D3 regression)
  c3=$(make_case mp-d3-ctrl)
  : > "$c3/explicit-review"
  h1=$(git -C "$c3/wt" rev-parse HEAD)
  add_gh_mocks "$c3" "$h1"
  auto_report "$c3/rep.md" "$h1" PASS 'Protected class: no - ok'
  auto_record_external "$c3" "$c3/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]'
  auto_report "$c3/rep.md" "$h1" PASS 'Protected class: no - tampered-body'
  AUTO_BIN="$mut_root/bin" PR_MERGE="$mut_root/bin/fm-pr-merge.sh" \
    run_pr_merge "$c3" task-x1 "$MP_URL" >/dev/null 2>&1 || fail "D3 fault control: skipping report_digest must flip failure to exit 0"
  cp "$ROOT/bin/fm_merge_policy.py" "$mut_root/bin/fm_merge_policy.py"

  # D4 + D5 runtime wrapper faults in isolated fm-pr-auto-review.py copy (zero source-text matching)
  local mut_ar="$mut_root/bin/fm-pr-auto-review.py"
  python3 - "$ROOT/bin/fm-pr-auto-review.py" "$mut_ar" <<'PY'
import pathlib, sys
real_ar = pathlib.Path(sys.argv[1])
out_ar = pathlib.Path(sys.argv[2])
out_ar.write_text(
    "#!/usr/bin/env python3\n"
    "import dataclasses, importlib.util, sys\n"
    f"sp = importlib.util.spec_from_file_location('ar_real', {str(real_ar)!r})\n"
    "ar = importlib.util.module_from_spec(sp); sys.modules['ar_real'] = ar; sp.loader.exec_module(ar)\n"
    "ar.__file__ = __file__\n"
    "orig_load = ar.merge_policy.load_merge_policy\n"
    "def faulted_policy(*a, **kw):\n"
    "    p = orig_load(*a, **kw)\n"
    "    return dataclasses.replace(\n"
    "        p,\n"
    "        standard_lane=dataclasses.replace(p.standard_lane, require_protected_class_line_on_pass=True),\n"
    "        repair_lane=dataclasses.replace(p.repair_lane, require_independent_review_pass=False),\n"
    "    )\n"
    "ar.merge_policy.load_merge_policy = faulted_policy\n"
    "def __getattr__(name): return getattr(ar, name)\n"
    "if __name__ == '__main__':\n"
    "    raise SystemExit(ar.main(sys.argv))\n",
    encoding="utf-8",
)
out_ar.chmod(0o755)
PY
  c4=$(auto_case mp-d4-ctrl)
  auto_mode "$c4" "$AUTO_SONNET" protected-missing
  AUTO_BIN="$mut_root/bin" auto_step "$c4"; AUTO_BIN="$mut_root/bin" auto_wait "$c4"; AUTO_BIN="$mut_root/bin" auto_step "$c4"
  expect_code 0 "$(auto_reviews "$c4")" "D4 fault control must refuse recording missing-line PASS under active default"
  c4_carry=$(auto_case mp-d4-carry)
  h1=$(auto_sha "$c4_carry" h1)
  mp_seed_dod_registry "$c4_carry" "$h1" ""
  rc=$(mp_dod_carryover "$mut_ar" "$c4_carry" "$MP_URL" "$h1")
  expect_code "none" "$rc" "D4 carryover fault control must flip carried -> none"

  c5=$(auto_case mp-d5-ctrl)
  mp_write_policy "$c5/home/config/merge-policy.json" false false false '[]' true
  mp_setup_repair_checkout "$c5" "bin/fm-test-size-guard.sh" 0
  add_gh_mocks "$c5" "$(git -C "$c5/wt" rev-parse HEAD)"
  auto_publish_head "$c5" h1
  printf 'mode=repair-lane\n' >> "$c5/state/task-x1.meta"
  AUTO_BIN="$mut_root/bin" auto_step "$c5"
  expect_code 0 "$(auto_calls "$c5")" "D5 fault control skips review despite repair_lane.require_independent_review_pass=true"

  # D6 fault across ALL 4 fm-pr-merge.sh call paths: keep real fm_merge_policy.py, mutate only mut/bin/fm-pr-merge.sh enforce_merge_policy error propagation to fail open
  cp "$ROOT/bin/fm_merge_policy.py" "$mut_root/bin/fm_merge_policy.py"; cp "$ROOT/bin/fm-pr-merge.sh" "$mut_root/bin/fm-pr-merge.sh"
  python3 -c 'import pathlib, re, sys; p = pathlib.Path(sys.argv[1]); s = p.read_text(encoding="utf-8"); m, n = re.subn(r"(?m)^(\s*enforce_merge_policy\b[^\n]*?)\s*\|\|.*$", r"\1 || true", s); assert n >= 2, n; p.write_text(m, encoding="utf-8")' "$mut_root/bin/fm-pr-merge.sh"
  chmod +x "$mut_root/bin/fm-pr-merge.sh"
  local d6_url d6_out
  for forge in gh-std gh-repair gitlab forgejo; do
    case "$forge" in
      gh-std) case_dir=$(make_case "d6-$forge"); h1=$(git -C "$case_dir/wt" rev-parse HEAD); add_gh_mocks "$case_dir" "$h1"; d6_url=$MP_URL ;;
      gh-repair) case_dir=$(make_case "d6-$forge"); mp_setup_repair_checkout "$case_dir" "bin/fm-test-size-guard.sh" 0; add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"; d6_url=$MP_URL ;;
      gitlab) case_dir=$(make_gitlab_case "d6-$forge"); h1=$("$JQ_BIN" -r .sha "$case_dir/mr.json"); d6_url="https://gitlab.example/group/proj/-/merge_requests/11" ;;
      forgejo) case_dir=$(make_forgejo_case "d6-$forge"); h1=$("$JQ_BIN" -r .head.sha "$case_dir/pr.json"); d6_url="https://forgejo.example/org/repo/pulls/12" ;;
    esac
    : > "$case_dir/explicit-review"; mkdir -p "$case_dir/home/config"; printf '{corrupt\n' > "$case_dir/home/config/merge-policy.json"
    if [ "$forge" != gh-repair ]; then
      auto_report "$case_dir/rep.md" "$h1" PASS 'Protected class: no - ok'
      auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$d6_url" "$h1"
    fi
    # Unmutated bin/fm-pr-merge.sh must refuse via merge-policy with 0 forge merges
    rc=0; if [ "$forge" = gh-repair ]; then d6_out=$(run_pr_merge "$case_dir" task-x1 "$d6_url" --repair-lane 2>&1) || rc=$?; else d6_out=$(run_pr_merge "$case_dir" task-x1 "$d6_url" 2>&1) || rc=$?; fi
    [ "$rc" -ne 0 ] || fail "D6 baseline ($forge): unmutated fm-pr-merge.sh must refuse corrupt policy"
    case "$d6_out" in *"refusing merge (merge-policy):"*) ;; *) fail "D6 baseline ($forge): expected merge-policy refusal, got: $d6_out" ;; esac
    expect_code 0 "$(mp_forge_merges "$forge" "$case_dir")" "D6 baseline ($forge): unmutated refusal must produce 0 forge merges"
    # Fail-open mutated mut/bin/fm-pr-merge.sh runs real fm_merge_policy.py (which still reports refusal) but swallows exit status and merges
    rc=0; if [ "$forge" = gh-repair ]; then d6_out=$(PR_MERGE="$mut_root/bin/fm-pr-merge.sh" run_pr_merge "$case_dir" task-x1 "$d6_url" --repair-lane 2>&1) || rc=$?; else d6_out=$(PR_MERGE="$mut_root/bin/fm-pr-merge.sh" run_pr_merge "$case_dir" task-x1 "$d6_url" 2>&1) || rc=$?; fi
    [ "$rc" -eq 0 ] || fail "D6 fault control ($forge): fail-open enforce_merge_policy propagation should flip refusal to exit 0 (got $rc: $d6_out)"
    case "$d6_out" in *"refusing merge (merge-policy):"*) ;; *) fail "D6 fault control ($forge): real fm_merge_policy.py did not run: $d6_out" ;; esac
    expect_code 1 "$(mp_forge_merges "$forge" "$case_dir")" "D6 fault control ($forge): fail-open mutation must erroneously produce 1 forge merge"
  done
  case_dir=$(make_case d6-gh-std-ok); h1=$(git -C "$case_dir/wt" rev-parse HEAD); add_gh_mocks "$case_dir" "$h1"; : > "$case_dir/explicit-review"
  auto_report "$case_dir/rep.md" "$h1" PASS 'Protected class: no - ok'; auto_record_external "$case_dir" "$case_dir/rep.md" PASS "$AUTO_SONNET" '{"all":["gpt-5.1-codex"]}' '["all"]' "$MP_URL" "$h1"
  rc=0; d6_out=$(run_pr_merge "$case_dir" task-x1 "$MP_URL" 2>&1) || rc=$?
  expect_code 0 "$rc" "D6 compliant gh-std must merge cleanly under unmutated bin/fm-pr-merge.sh ($d6_out)"
  expect_code 1 "$(mp_forge_merges gh-std "$case_dir")" "D6 compliant gh-std must produce 1 forge merge"
  pass "R2/C07-d6-failopen: real fm_merge_policy.py refuses corrupt policy with 0 merges unmutated, compliant gh-std merges with 1 merge, and fail-open shell propagation in mut/bin/fm-pr-merge.sh erroneously merges all 4 forge paths"
  pass "R2/C07: atomic 1-to-1 fault controls D1-D7 verified across loader, evaluator, auto-review, carryover, repair-lane, all 4 forge paths, and enforcement plane"
}

auto_hold_protected() {
  mp_write_policy "$1/home/config/merge-policy.json" true true false '[]' false
}

test_auto_review_protected_class_counts_every_recorded_review() {
  local case_dir head authors='{"ship":["gpt-5.1-codex"]}'
  case_dir=$(auto_case prot-ext-yes); auto_hold_protected "$case_dir"
  head=$(auto_sha "$case_dir" h1)
  auto_report "$case_dir/external.md" "$head" PASS 'Protected class: yes - security-sensitive fixture'
  auto_record_external "$case_dir" "$case_dir/external.md" PASS "$AUTO_TERRA" "$authors" '["ship"]'
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "prot-ext-yes: the lane reads only the family the external PASS left uncovered"
  expect_code 2 "$(auto_reviews "$case_dir")" "prot-ext-yes: the covering PASS is recorded beside the external one"
  expect_code 0 "$(auto_merges "$case_dir")" "prot-ext-yes: a later 'no' must not merge a head an earlier review marked protected"
  case $(auto_state "$case_dir") in "held: protected class yes - security-sensitive fixture"*) ;;
    *) fail "prot-ext-yes: current state should name the earlier answer, got: $(auto_state "$case_dir")" ;; esac
  expect_code 1 "$(auto_count ':protected' "$case_dir/state/.wake-queue")" "prot-ext-yes: Main is woken once for the hold"
  auto_dump "$case_dir" "F1 earlier recorded review said yes, later lane review said no"
  case_dir=$(auto_case prot-ext-no)
  head=$(auto_sha "$case_dir" h1)
  auto_report "$case_dir/external.md" "$head" PASS 'Protected class: no - routine'
  auto_record_external "$case_dir" "$case_dir/external.md" PASS "$AUTO_TERRA" "$authors" '["ship"]'
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 2 "$(auto_reviews "$case_dir")" "prot-ext-no: both reviews are recorded"
  expect_code 1 "$(auto_merges "$case_dir")" "prot-ext-no: every recorded answer is no, so the covering PASS merges"
  auto_dump "$case_dir" "F1 every recorded review said no"
  case_dir=$(auto_case prot-ext-missing); auto_hold_protected "$case_dir"
  head=$(auto_sha "$case_dir" h1)
  auto_report "$case_dir/external.md" "$head" PASS ''
  auto_record_external "$case_dir" "$case_dir/external.md" PASS "$AUTO_TERRA" "$authors" '["ship"]'
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_merges "$case_dir")" "prot-ext-missing: an external review with no protected-class answer holds the merge"
  assert_grep 'protected class line missing' "$(auto_event_file "$case_dir")" "prot-ext-missing: the hold does not say what is missing"
  pass "every exact-head recorded review counts: any yes or missing protected-class answer holds, and all-no evidence merges"
}

test_auto_review_reaches_the_merge_gate_on_a_recorded_routine_pass() {
  local case_dir scenario report
  case_dir=$(auto_case prot-recorded-routine)
  auto_step "$case_dir"; auto_wait "$case_dir"
  jq '.statusCheckRollup[0].status = "IN_PROGRESS"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
  auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "prot-recorded-routine: the PASS is recorded while a check is pending"
  expect_code 0 "$(auto_merges "$case_dir")" "prot-recorded-routine: nothing merges while a check is pending"
  rm -f "$case_dir/state/.pr-auto-review/task-x1.json"
  jq '.statusCheckRollup[0].status = "COMPLETED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
  auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "prot-recorded-routine: a recorded routine PASS with an explicit 'no' reaches the merge gate"
  expect_code 1 "$(auto_calls "$case_dir")" "prot-recorded-routine: no second read is requested"
  auto_dump "$case_dir" "F5 recorded routine PASS, no sidecar attempt"
  for scenario in tampered gone; do
    case_dir=$(auto_case "prot-recorded-$scenario")
    auto_step "$case_dir"; auto_wait "$case_dir"
    jq '.statusCheckRollup[0].status = "IN_PROGRESS"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
    auto_step "$case_dir"
    rm -f "$case_dir/state/.pr-auto-review/task-x1.json"
    jq '.statusCheckRollup[0].status = "COMPLETED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
    for report in "$case_dir"/state/.pr-auto-review/task-x1.d/*/review.md; do
      if [ "$scenario" = tampered ]; then sed -i.bak 's/read the pack/read another pack/' "$report"; else rm -f "$report"; fi
    done
    auto_step "$case_dir"; auto_step "$case_dir"
    expect_code 0 "$(auto_merges "$case_dir")" "prot-recorded-$scenario: unverifiable report evidence must hold the merge"
    case $(auto_state "$case_dir") in "held: "*) ;; *) fail "prot-recorded-$scenario: current state should be a hold, got: $(auto_state "$case_dir")" ;; esac
    expect_code 1 "$(auto_count ':review-integrity:' "$case_dir/state/.wake-queue")" "prot-recorded-$scenario: Main is woken once"
  done
  pass "a recorded routine PASS that verify accepts reaches the merge gate with no sidecar attempt, and unverifiable report evidence holds"
}

fm_test_run_cases \
  test_c01_loader_schema_fallback_and_fail_closed \
  test_c02_active_rule_merges_protected_and_missing_line_and_fact_yes \
  test_c03_integrity_errors_always_hold_and_ignore_override \
  test_c04_json_overrides_zero_code_edits_and_multi_forge \
  test_c06_enforcement_plane_custody \
  test_c07_atomic_decision_point_fault_controls \
  test_auto_review_protected_class_counts_every_recorded_review \
  test_auto_review_reaches_the_merge_gate_on_a_recorded_routine_pass \
  -- "$@"
