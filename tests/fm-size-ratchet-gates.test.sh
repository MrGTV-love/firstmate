#!/usr/bin/env bash
# End-to-end real-gate behavior tests (R2/R3/C02/C05-C11) driving bin/fm-pr-guards.sh,
# bin/fm-fast-guards.sh, bin/fm-prepush-hook.sh, ci/pr-gate.py, and bin/fm-pr-merge.sh.
# shellcheck disable=SC2034
set -euo pipefail

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

TMP_GATES=$(fm_test_tmproot fm-size-ratchet-gates)

gitg() { git -C "$1" -c user.name=fmtest -c user.email=fmtest@example.invalid -c gc.auto=0 -c maintenance.auto=false "${@:2}"; }

make_lines_file() {
  local path=$1 count=$2 kind=${3:-sh}
  mkdir -p "$(dirname "$path")"
  python3 - "$path" "$count" "$kind" <<'PY'
import sys
from pathlib import Path
p, n, k = Path(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
if k == "py_doc_gen":
    p.write_text('#!/usr/bin/env python3\n"""Auto-generated doc."""\n' + "".join(f"# {i}\n" for i in range(2, n)), encoding="utf-8")
else:
    p.write_text("#!/usr/bin/env bash\n" + "".join(f"# {i}\n" for i in range(1, n)), encoding="utf-8")
PY
}

seed_gate_repo() {
  local dir=$1 with_baseline=${2:-1}
  rm -rf "$dir"; mkdir -p "$dir"
  (cd "$ROOT" && git ls-files -z --cached --others --exclude-standard \
    | while IFS= read -r -d '' p; do
        case "$p" in bin/*|ci/pr-gate.py|ci/tests/test_pr_gate.py|docs/*|CLAUDE.md|.claude/skills|.agents/*|tests/lib.sh|tests/fm-test-run-splits.test.sh|tests/manifests/*)
          if [ -e "$p" ] || [ -L "$p" ]; then printf '%s\0' "$p"; fi ;;
        esac
      done | tar --null -T - -cf -) | tar -C "$dir" -xf -
  mkdir -p "$dir/.github/workflows" "$dir/bin" "$dir/ci/tests" "$dir/tests"
  printf 'name: ci\n' > "$dir/.github/workflows/ci.yml"
  printf '__pycache__/\n*.pyc\n' > "$dir/.gitignore"
  cat > "$dir/bin/fm-tool.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "version" ]; then echo "1.7.12"; exit 0; fi
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
printf '%s\n' "$SELF_DIR/stub-actionlint.sh"
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/stub-actionlint.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-lint-workflows.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-test-run.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-guard-lint.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-guard-refcheck.sh"
  printf '#!/usr/bin/env python3\nimport sys; sys.exit(0)\n' > "$dir/bin/fm-defaults-lint.py"
  printf '#!/usr/bin/env python3\nimport sys; sys.exit(0)\n' > "$dir/bin/fm-correct-lint.py"
  printf '#!/usr/bin/env python3\nimport sys; sys.exit(0)\n' > "$dir/bin/fm-sweep-config-lint.py"
  printf '#!/usr/bin/env python3\nimport sys; sys.exit(0)\n' > "$dir/bin/fm-duration.py"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-doc-audience-check.sh"
  cat > "$dir/ci/tests/test_pr_gate.py" <<'PY'
import unittest
class T(unittest.TestCase):
    def test_ok(self): self.assertTrue(True)
PY
  cat > "$dir/tests/fm-test-run-splits.test.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$dir/bin/fm-tool.sh" "$dir/bin/stub-actionlint.sh" "$dir/bin/fm-lint-workflows.sh" \
    "$dir/bin/fm-test-run.sh" "$dir/bin/fm-guard-lint.sh" "$dir/bin/fm-guard-refcheck.sh" \
    "$dir/bin/fm-defaults-lint.py" "$dir/bin/fm-correct-lint.py" "$dir/bin/fm-sweep-config-lint.py" \
    "$dir/bin/fm-duration.py" "$dir/bin/fm-doc-audience-check.sh" "$dir/tests/fm-test-run-splits.test.sh"
  make_lines_file "$dir/bin/legacy.sh" 1200 sh
  if [ "$with_baseline" -eq 0 ]; then
    rm -f "$dir/docs/guards/size-ratchet.baseline.json" "$dir/bin/fm_size_ratchet_baseline.py" "$dir/bin/fm-size-ratchet.py"
  fi
  gitg "$dir" init -q -b main
  gitg "$dir" add . && gitg "$dir" commit -q -m init_tree
  if [ "$with_baseline" -eq 1 ]; then
    python3 "$dir/bin/fm-size-ratchet.py" snapshot-baseline --root "$dir" --base HEAD
    gitg "$dir" add docs/guards/size-ratchet.baseline.json && gitg "$dir" commit -q -m baseline
    gitg "$dir" update-ref refs/heads/main HEAD
  fi
  gitg "$dir" gc --quiet
}

run_both_gates() {
  local dir=$1 base_ref=$2 expect=$3 label=$4 out1='' out2='' rc1=0 rc2=0
  out1=$("$dir/bin/fm-pr-guards.sh" --base "$base_ref" 2>&1) || rc1=$?
  out2=$(python3 "$dir/ci/pr-gate.py" run --repo "$dir" --lane plan-policy --base "$base_ref" --out "$dir/.gate.json" 2>&1) || rc2=$?
  if [ "$expect" -eq 0 ]; then
    [ "$rc1" -eq 0 ] || fail "$label: fm-pr-guards expected rc=0 got $rc1: $out1"
    [ "$rc2" -eq 0 ] || fail "$label: pr-gate expected rc=0 got $rc2: $out2"
  else
    [ "$rc1" -ne 0 ] || fail "$label: fm-pr-guards expected fail got 0: $out1"
    [ "$rc2" -eq 20 ] || fail "$label: pr-gate expected POLICY_REFUSAL 20 got $rc2: $out2"
  fi
}

test_real_gates_c02_c05_double_tamper_c06_bootstrap_and_partial() {
  # Existing-base repo: traps (C02), double-tamper (C05), newline file, mixed-class, deletion-only
  local repo="$TMP_GATES/gates"
  seed_gate_repo "$repo" 1
  gitg "$repo" checkout -q -f -b branch main

  # C02 traps through BOTH real gates
  make_lines_file "$repo/bin/testdata/tool.sh" 801 sh
  gitg "$repo" add . && gitg "$repo" commit -q -m "testdata"
  run_both_gates "$repo" main 1 "C02 bin/testdata/tool.sh"
  gitg "$repo" checkout -q -f -B branch2 main
  make_lines_file "$repo/bin/doc_trap.py" 801 py_doc_gen
  gitg "$repo" add . && gitg "$repo" commit -q -m "doctrap"
  run_both_gates "$repo" main 1 "C02 docstring trap"

  # C05 double-tamper: raise baseline + simultaneously stub HEAD fm_size_ratchet_baseline.py -> blocked by merge_base
  gitg "$repo" checkout -q -f -B double_tamper main
  python3 - "$repo/docs/guards/size-ratchet.baseline.json" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1]); d = json.loads(p.read_text()); d["files"]["bin/legacy.sh"] = 1250; p.write_text(json.dumps(d) + "\n")
PY
  printf '#!/usr/bin/env python3\nimport sys\nsys.exit(0)\n' > "$repo/bin/fm_size_ratchet_baseline.py"
  gitg "$repo" add . && gitg "$repo" commit -q -m "double tamper"
  run_both_gates "$repo" main 1 "C05 simultaneous HEAD checker + baseline tamper"

  # Literal newline filename, mixed-class PR, deletion-only, chmod 000 registry, failing git shim
  gitg "$repo" checkout -q -f -B newline_case main
  make_lines_file "$repo/bin/odd"$'\n'"name.sh" 801 sh
  gitg "$repo" add . && gitg "$repo" commit -q -m "newline"
  run_both_gates "$repo" main 1 "C08 literal newline bin/odd\\nname.sh"

  gitg "$repo" checkout -q -f -B mixed_case main
  make_lines_file "$repo/bin/mixed_bad.sh" 801 sh
  printf '# doc\n' > "$repo/docs/note.md"
  gitg "$repo" add . && gitg "$repo" commit -q -m "mixed"
  run_both_gates "$repo" main 1 "mixed-class bin+docs"

  gitg "$repo" checkout -q -f -B del_case main
  gitg "$repo" rm -q bin/legacy.sh && gitg "$repo" commit -q -m "del only"
  run_both_gates "$repo" main 0 "deletion-only PR"

  # Stale 3-way diverged main + stale mtime
  gitg "$repo" checkout -q -f main
  printf '# diverge\n' > "$repo/bin/diverge.sh"
  gitg "$repo" add . && gitg "$repo" commit -q -m "advance main"
  gitg "$repo" branch -f origin/main main
  gitg "$repo" checkout -q -f -B clean_topic branch~0
  gitg "$repo" checkout -q -f -B clean_topic "$repo" 2>/dev/null || gitg "$repo" checkout -q -f -B clean_topic "$(gitg "$repo" rev-list --max-parents=0 main)"
  gitg "$repo" checkout -q -f -B clean_topic main~1
  touch -t 202001010000 "$repo/docs/guards/size-ratchet.baseline.json" "$repo/docs/guards/registry.json"
  make_lines_file "$repo/bin/ok800.sh" 800 sh
  gitg "$repo" add . && gitg "$repo" commit -q -m "clean off old main"
  # Concurrent execution sanity
  "$repo/bin/fm-pr-guards.sh" --base origin/main >/dev/null &
  local p1=$!
  "$repo/bin/fm-pr-guards.sh" --base origin/main >/dev/null &
  local p2=$!
  wait "$p1" "$p2" || fail "concurrent fm-pr-guards failed"

  # chmod 000 registry -> POLICY_REFUSAL 20; failing git shim -> CI_OUTAGE 30
  chmod 000 "$repo/docs/guards/registry.json"
  local rc_reg=0; python3 "$repo/ci/pr-gate.py" run --repo "$repo" --lane plan-policy --base origin/main --out "$repo/.reg.json" >/dev/null 2>&1 || rc_reg=$?
  chmod 644 "$repo/docs/guards/registry.json"
  [ "$rc_reg" -eq 20 ] || fail "chmod 000 registry expected 20 got $rc_reg"
  local shim="$TMP_GATES/gitshim"; mkdir -p "$shim"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$shim/git"; chmod +x "$shim/git"
  local rc_shim=0; PATH="$shim:$PATH" python3 "$repo/ci/pr-gate.py" run --repo "$repo" --lane plan-policy --base origin/main --out "$repo/.shim.json" >/dev/null 2>&1 || rc_shim=$?
  [ "$rc_shim" -eq 30 ] || fail "failing git shim expected 30 got $rc_shim"

  # C06 initial-bootstrap validation through BOTH real gates
  local boot="$TMP_GATES/boot"
  seed_gate_repo "$boot" 0
  gitg "$boot" checkout -q -f -b add_ratchet main
  cp "$ROOT/bin/fm-size-ratchet.py" "$ROOT/bin/fm_size_ratchet_baseline.py" "$boot/bin/"
  python3 "$boot/bin/fm-size-ratchet.py" snapshot-baseline --root "$boot" --base main
  gitg "$boot" add . && gitg "$boot" commit -q -m "valid bootstrap"
  run_both_gates "$boot" main 0 "C06 valid bootstrap"
  for bad_boot in \
    'd["files"]["bin/legacy.sh"] = 1205' \
    'd["files"]["bin/extra.sh"] = 100' \
    'd["files"].clear()' \
    'd["schema"] = "wrong"' \
    'del d["schema"]' \
    'd["policy"]["cap_prod"] = 900' \
    'RAW:{corrupt'; do
    gitg "$boot" checkout -q -f -B bad_boot add_ratchet
    python3 - "$boot/docs/guards/size-ratchet.baseline.json" "$bad_boot" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1]); op = sys.argv[2]
if op.startswith("RAW:"):
    p.write_text(op[4:])
else:
    d = json.loads(p.read_text()); exec(op); p.write_text(json.dumps(d) + "\n")
PY
    gitg "$boot" add . && gitg "$boot" commit -q -m "bad boot"
    run_both_gates "$boot" main 1 "C06 invalid bootstrap ($bad_boot)"
  done
  pass "C02/C05/C06/C08 real gate parity, double tamper, bootstrap, concurrent runs, and outage checks pass"
}

test_c10_six_seeded_negative_controls() {
  local base_snap="$TMP_GATES/ctl_snap"
  seed_gate_repo "$base_snap" 1

  # (a) new-file cap disabled; (b) +40 legacy ceiling disabled; (c) merge_base raise-check disabled;
  # (d) fm-pr-guards wiring disabled; (e) each of 5 ci/pr-gate.py routes independently disabled; (f) bootstrap check disabled
  for ctl in cap40_a legacy_b raise_c guards_d route_e_bin route_e_ci route_e_citests route_e_tests route_e_baseline bootstrap_f; do
    local w="$TMP_GATES/ctl_$ctl" rc=0 rc_intact=0
    rm -rf "$w"; cp -a "$base_snap" "$w"
    case "$ctl" in
      cap40_a)
        gitg "$w" checkout -q -b intact main
        make_lines_file "$w/bin/x801.sh" 801 sh; gitg "$w" add -- "bin/x801.sh" && gitg "$w" commit -q -m "801"
        python3 "$w/bin/fm-size-ratchet.py" check --root "$w" --base main >/dev/null 2>&1 || rc_intact=$?
        [ "$rc_intact" -ne 0 ] || fail "fault (a) intact check must block 801L"
        gitg "$w" checkout -q main
        python3 - "$w/bin/fm-size-ratchet.py" <<'PY'
import sys; p=sys.argv[1]; t=open(p).read(); n='if lines <= cap:'; assert n in t, n
open(p,'w').write(t.replace(n, 'if True:'))
PY
        gitg "$w" commit -q -am "fault a"; gitg "$w" checkout -q -b topic main
        make_lines_file "$w/bin/x801.sh" 801 sh; gitg "$w" add -- "bin/x801.sh" && gitg "$w" commit -q -m "801"
        python3 "$w/bin/fm-size-ratchet.py" check --root "$w" --base main >/dev/null 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || fail "fault (a) control failed to flip green (got $rc)"
        ;;
      legacy_b)
        gitg "$w" checkout -q -b intact main
        make_lines_file "$w/bin/legacy.sh" 1241 sh; gitg "$w" commit -q -am "1241"
        python3 "$w/bin/fm-size-ratchet.py" check --root "$w" --base main >/dev/null 2>&1 || rc_intact=$?
        [ "$rc_intact" -ne 0 ] || fail "fault (b) intact check must block 1241L"
        gitg "$w" checkout -q main
        python3 - "$w/bin/fm-size-ratchet.py" <<'PY'
import sys; p=sys.argv[1]; t=open(p).read(); n='if lines <= ceiling:'; assert n in t, n
open(p,'w').write(t.replace(n, 'if True:'))
PY
        gitg "$w" commit -q -am "fault b"; gitg "$w" checkout -q -b topic main
        make_lines_file "$w/bin/legacy.sh" 1241 sh; gitg "$w" commit -q -am "1241"
        python3 "$w/bin/fm-size-ratchet.py" check --root "$w" --base main >/dev/null 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || fail "fault (b) control failed to flip green (got $rc)"
        ;;
      raise_c)
        gitg "$w" checkout -q -b intact main
        printf '#!/usr/bin/env python3\nimport sys; sys.exit(0)\n' > "$w/bin/fm_size_ratchet_baseline.py"
        python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["files"]["bin/legacy.sh"]=1299; open(p,"w").write(json.dumps(d))' "$w/docs/guards/size-ratchet.baseline.json"
        gitg "$w" commit -q -am "tamper"; "$w/bin/fm-pr-guards.sh" --base main >/dev/null 2>&1 || rc_intact=$?
        [ "$rc_intact" -ne 0 ] || fail "fault (c) intact gate must block double tamper"
        gitg "$w" checkout -q main
        python3 - "$w/bin/fm-pr-guards.sh" <<'PY'
import sys; p=sys.argv[1]; t=open(p).read(); n='run_check ratchet-baseline run_ratchet_baseline_check'; assert n in t, n
open(p,'w').write(t.replace(n, 'run_check ratchet-baseline python3 "$SCRIPT_DIR/fm_size_ratchet_baseline.py" raise-check --repo "$ROOT" --base "$merge_base"'))
PY
        gitg "$w" commit -q -am "fault c"; gitg "$w" checkout -q -b topic main
        printf '#!/usr/bin/env python3\nimport sys; sys.exit(0)\n' > "$w/bin/fm_size_ratchet_baseline.py"
        python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["files"]["bin/legacy.sh"]=1299; open(p,"w").write(json.dumps(d))' "$w/docs/guards/size-ratchet.baseline.json"
        gitg "$w" commit -q -am "tamper"; "$w/bin/fm-pr-guards.sh" --base main >/dev/null 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || fail "fault (c) control failed to flip green (got $rc)"
        ;;
      guards_d)
        gitg "$w" checkout -q -b intact main
        make_lines_file "$w/bin/x801.sh" 801 sh; gitg "$w" add -- "bin/x801.sh" && gitg "$w" commit -q -m "801"
        "$w/bin/fm-pr-guards.sh" --base main >/dev/null 2>&1 || rc_intact=$?
        [ "$rc_intact" -ne 0 ] || fail "fault (d) intact gate must block 801L"
        gitg "$w" checkout -q main
        python3 - "$w/bin/fm-pr-guards.sh" <<'PY'
import sys; p=sys.argv[1]; t=open(p).read(); n='run_check ratchet '; assert n in t, n
open(p,'w').write(t.replace(n, 'run_check ratchet true # '))
PY
        gitg "$w" commit -q -am "fault d"; gitg "$w" checkout -q -b topic main
        make_lines_file "$w/bin/x801.sh" 801 sh; gitg "$w" add -- "bin/x801.sh" && gitg "$w" commit -q -m "801"
        "$w/bin/fm-pr-guards.sh" --base main >/dev/null 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || fail "fault (d) control failed to flip green (got $rc)"
        ;;
      route_e_*)
        # Disable fast-guards secondary check in fixture so test proves ci/pr-gate.py per-route dispatch itself bites
        printf '#!/usr/bin/env bash\nexit 0\n' > "$w/bin/fm-pr-guards.sh"
        gitg "$w" commit -q -am "neutralize pr-guards secondary check"
        local pat='' f=''
        case "$ctl" in
          route_e_bin) pat='"touches_bin_or_guards", ' ; f="bin/bad.sh:801" ;;
          route_e_ci) pat='"touches_ci", ' ; f="ci/bad.py:801" ;;
          route_e_citests) pat='"touches_ci_tests": any(p.startswith("ci/tests/") for p in lows),' ; f="ci/tests/test_bad.py:1001" ;;
          route_e_tests) pat='"touches_tests", ' ; f="tests/bad.test.sh:1001" ;;
          route_e_baseline) pat='any(p.startswith(bin_prefixes)' ; f="docs/guards/size-ratchet.baseline.json:tamper" ;;
        esac
        IFS=':' read -r rel spec <<< "$f"
        gitg "$w" checkout -q -b intact main
        if [ "$spec" = "tamper" ]; then
          python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["files"]["bin/legacy.sh"]=1299; open(p,"w").write(json.dumps(d))' "$w/$rel"
        else
          make_lines_file "$w/$rel" "$spec" sh
        fi
        gitg "$w" add -- "$rel" && gitg "$w" commit -q -m "violate $rel"
        local out=''
        out=$(python3 "$w/ci/pr-gate.py" run --repo "$w" --lane plan-policy --base main --out "$TMP_GATES/.pi_$ctl.json" 2>&1) || rc_intact=$?
        [ "$rc_intact" -eq 20 ] || fail "fault ($ctl) intact ci/pr-gate expected POLICY_REFUSAL 20 before fault (got $rc_intact): $out"
        gitg "$w" checkout -q main
        python3 - "$w/ci/pr-gate.py" "$ctl" "$pat" <<'PY'
import sys
p, ctl, pat = sys.argv[1], sys.argv[2], sys.argv[3]
t = open(p).read()
rkey = '"touches_size_ratchet", '
assert rkey in t and pat in t, f"missing pattern in {ctl}: {pat!r}"
t = t.replace(rkey, '')
if ctl == "route_e_baseline":
    assert '"touches_bin_or_guards", ' in t
    t = t.replace('"touches_bin_or_guards", ', '').replace(pat, 'any(p.startswith(("bin/",))')
elif ctl == "route_e_citests":
    t = t.replace(pat, '"touches_ci_tests": False,')
else:
    t = t.replace(pat, '')
open(p, 'w').write(t)
PY
        gitg "$w" commit -q -am "fault $ctl"; gitg "$w" checkout -q -b topic main
        if [ "$spec" = "tamper" ]; then
          python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["files"]["bin/legacy.sh"]=1299; open(p,"w").write(json.dumps(d))' "$w/$rel"
        else
          make_lines_file "$w/$rel" "$spec" sh
        fi
        gitg "$w" add -- "$rel" && gitg "$w" commit -q -m "violate $rel"
        out=$(python3 "$w/ci/pr-gate.py" run --repo "$w" --lane plan-policy --base main --out "$TMP_GATES/.p_$ctl.json" 2>&1) || rc=$?
        [ "$rc" -eq 0 ] || fail "fault ($ctl) expected per-route suppression bypass to exit 0 (got $rc): $out"
        ;;
      bootstrap_f)
        local bf="$TMP_GATES/ctl_boot"
        seed_gate_repo "$bf" 0
        gitg "$bf" checkout -q -f -b boot main
        cp "$ROOT/bin/fm-size-ratchet.py" "$ROOT/bin/fm_size_ratchet_baseline.py" "$bf/bin/"
        python3 - "$bf/bin/fm_size_ratchet_baseline.py" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read()
needle = 'if merge_base_governed is None:'
assert needle in t, f"missing {needle!r}"
t = t.replace(needle, 'return problems\n    if merge_base_governed is None:', 1)
open(p, 'w').write(t)
PY
        python3 "$bf/bin/fm-size-ratchet.py" snapshot-baseline --root "$bf" --base main
        python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["files"]["bin/legacy.sh"]=1299; open(p,"w").write(json.dumps(d))' "$bf/docs/guards/size-ratchet.baseline.json"
        gitg "$bf" add . && gitg "$bf" commit -q -m "tampered bootstrap with fault f"
        python3 "$bf/ci/pr-gate.py" run --repo "$bf" --lane plan-policy --base main --out "$bf/.bf.json" >/dev/null 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || fail "fault (f) control failed to flip green"
        ;;
    esac
  done
  pass "C10 all six seeded negative controls + all 5 per-route (e) controls behave cleanly"
}

test_c11_prepush_hook_override_and_layer_b_merge_review() {
  # 1. Pre-push hook push block + FM_ALLOW_UNCHECKED_PUSH=1 override + ci/pr-gate refusal on bare commit
  local hbase="$TMP_GATES/c11_hook" bare="$TMP_GATES/c11_hook/remote.git" work="$TMP_GATES/c11_hook/work"
  seed_gate_repo "$work" 1
  git init -q --bare "$bare"
  gitg "$work" remote add origin "$bare"
  gitg "$work" push -q -u origin main
  bash "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null
  gitg "$work" checkout -q -f -b bad_push
  make_lines_file "$work/bin/bad801.sh" 801 sh
  gitg "$work" add . && gitg "$work" commit -q -m "bad push"
  local rc=0 out=''
  out=$(git -C "$work" push origin bad_push 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C11 installed fm-prepush-hook must block 801L push"
  assert_contains "$out" "SIZE_RATCHET REFUSED" "C11 hook push block must emit size-ratchet refusal"
  ! git -C "$bare" show-ref --verify --quiet refs/heads/bad_push || fail "C11 remote ref advanced on hook block"
  FM_ALLOW_UNCHECKED_PUSH=1 git -C "$work" push -q origin bad_push || fail "C11 override must permit emergency push"
  local rc_ci=0
  python3 "$work/ci/pr-gate.py" run --repo "$work" --lane plan-policy --base origin/main --out "$work/.ci.json" >/dev/null 2>&1 || rc_ci=$?
  [ "$rc_ci" -eq 20 ] || fail "C11 ci/pr-gate must still return 20 after hook override"

  # 2. Layer B verification of untouched existing bin/fm-pr-merge.sh: authorized checker-tamper PR still needs CV-01 PASS
  local mcase; mcase=$(make_case c11_layerb)
  rm -f "$mcase/fakebin/git"
  gitg "$mcase/wt" checkout -q main
  mkdir -p "$mcase/wt/bin" "$mcase/wt/docs/guards" "$mcase/home/data/task-x1"
  cp "$ROOT/bin/fm-size-ratchet.py" "$ROOT/bin/fm_size_ratchet_baseline.py" "$mcase/wt/bin/"
  printf '{"guards":[]}\n' > "$mcase/wt/docs/guards/registry.json"
  gitg "$mcase/wt" add . && gitg "$mcase/wt" commit -q -m init_fm
  gitg "$mcase/wt" update-ref refs/heads/main HEAD
  gitg "$mcase/wt" update-ref refs/remotes/origin/main "$(gitg "$mcase/wt" rev-parse main)"
  gitg "$mcase/wt" rev-parse main > "$mcase/github-base"
  gitg "$mcase/wt" checkout -q -f -b fm/fixture main
  printf '#!/usr/bin/env python3\nprint("SIZE_RATCHET_SUMMARY checked=0 warnings=0 blocked=0")\n' > "$mcase/wt/bin/fm-size-ratchet.py"
  gitg "$mcase/wt" commit -q -am "tamper authorized checker"
  gitg "$mcase/wt" update-ref refs/remotes/origin/fm/fixture "$(gitg "$mcase/wt" rev-parse HEAD)"
  local th; th=$(gitg "$mcase/wt" rev-parse HEAD)
  add_gh_mocks "$mcase" "$th"
  : > "$mcase/explicit-review"
  cat > "$mcase/home/data/task-x1/contract.md" <<'MD'
# Acceptance contract
- Scope: `bin/fm-size-ratchet.py`
MD
  printf '# Standard plan\n' > "$mcase/home/data/task-x1/case-plan.md"
  local csha; csha=$(shasum -a 256 "$mcase/home/data/task-x1/contract.md" | awk '{print $1}')
  fm_write_meta "$mcase/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$mcase/wt" "project=$mcase/project" "kind=ship" "model=gpt-5.1-codex" \
    "branch=fm/fixture" "mode=direct-PR" "yolo=on" "guard_design_scope=standard" "contract=$mcase/home/data/task-x1/contract.md@$csha"
  local url="https://github.com/example/repo/pull/99"
  mkdir -p "$mcase/snap/state" "$mcase/snap/home"
  cp -a "$mcase/state/." "$mcase/snap/state/"
  cp -a "$mcase/home/." "$mcase/snap/home/"

  # 2a. Unreviewed authorized checker-tamper must reach require_recorded_review and refuse specifically for missing review
  rc=0
  run_pr_merge "$mcase" task-x1 "$url" >"$mcase/out1" 2>"$mcase/err1" || rc=$?
  [ "$rc" -ne 0 ] || fail "C11 non-repair-lane fm-pr-merge.sh must refuse authorized checker-tamper PR lacking CV-01 PASS"
  ! grep -q '^pr merge ' "$mcase/gh.log" || fail "C11 merged without independent recorded review"
  assert_contains "$(cat "$mcase/err1")" "fm-review-record.py" "C11 unreviewed refusal must come from require_recorded_review: $(cat "$mcase/err1")"

  # 2b. With a recorded cross-family PASS, the exact same fixture clears mergeability, review, and scope gates to gh pr merge
  : > "$mcase/gh.log"
  record_review "$mcase" "$url" "$th" --author-groups '{"ship":["gpt-5.1-codex"]}' >/dev/null || fail "C11 record cross-family PASS"
  rc=0
  run_pr_merge "$mcase" task-x1 "$url" >"$mcase/out2" 2>"$mcase/err2" || rc=$?
  [ "$rc" -eq 0 ] || fail "C11 recorded cross-family PASS should merge (rc=$rc): $(cat "$mcase/err2")"
  assert_logged_gh_merge "$mcase" 99 example/repo --squash

  # 2c. Counterfactual: disabling require_recorded_review lets the exact unreviewed fixture reach gh pr merge
  rm -rf "${mcase:?}/state" "${mcase:?}/home"; mkdir -p "$mcase/state" "$mcase/home"
  cp -a "$mcase/snap/state/." "$mcase/state/"
  cp -a "$mcase/snap/home/." "$mcase/home/"
  : > "$mcase/gh.log"
  mkdir -p "$mcase/faultbin"
  python3 - "$ROOT" "$mcase/faultbin/fm-pr-merge.sh" <<'PY'
import sys
root, dst = sys.argv[1], sys.argv[2]
src = open(f"{root}/bin/fm-pr-merge.sh").read()
sdir = 'SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"'
needle = 'require_recorded_review || rev_status=$?'
assert sdir in src and needle in src, (sdir in src, needle in src)
src = src.replace(sdir, f'SCRIPT_DIR="{root}/bin"', 1).replace(needle, 'rev_status=0 # fault', 1)
open(dst, 'w').write(src)
PY
  chmod +x "$mcase/faultbin/fm-pr-merge.sh"
  rc=0
  PR_MERGE="$mcase/faultbin/fm-pr-merge.sh" run_pr_merge "$mcase" task-x1 "$url" >"$mcase/out3" 2>"$mcase/err3" || rc=$?
  [ "$rc" -eq 0 ] || fail "C11 counterfactual without require_recorded_review failed to flip green (rc=$rc): $(cat "$mcase/err3")"
  assert_logged_gh_merge "$mcase" 99 example/repo --squash
  pass "C11 pre-push hook override audit and Layer B fm-pr-merge review gate verified"
}

fm_test_run_cases \
  test_real_gates_c02_c05_double_tamper_c06_bootstrap_and_partial \
  test_c10_six_seeded_negative_controls \
  test_c11_prepush_hook_override_and_layer_b_merge_review \
  -- "$@"
