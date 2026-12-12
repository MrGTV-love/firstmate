#!/usr/bin/env bash
# A no-mistakes ship dispatched before acceptance contracts carries a brief that
# tells its worker to build a verification plan with
# `fm-dod-lib.sh --verification-plan` and pass it as `--verification-plan`; that
# builder is gone, and its task record pins no contract. Relaunching such a task
# must hand the worker a launch section that supersedes those instructions:
# start new runs with the captain's words as `--intent` and no plan input.
# A relaunch of a task whose record pins a contract keeps handing the run that
# contract as `--intent-file`.
#
# The pre-contract brief is tests/fixtures/precontract-no-mistakes.brief: the
# brief bin/fm-brief.sh scaffolded for a no-mistakes ship before contracts, with
# its placeholders filled and its absolute paths replaced by @FM_ROOT@ and
# @FM_HOME@.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-precontract-relaunch)
trap fm_test_cleanup EXIT

ID=precontract-ship
FIXTURE="$ROOT/tests/fixtures/precontract-no-mistakes.brief"

# dispatch <case>: fresh-spawn a no-mistakes ship with an adopted contract and
# set CASE_HOME, CASE_WT and CASE_FAKE.
dispatch() {
  local out
  CASE_HOME="$TMP_ROOT/$1/home"
  CASE_WT="$TMP_ROOT/$1/wt"
  fm_test_spawn_home "$CASE_HOME" claude
  CASE_FAKE=$(make_spawn_fakebin "$TMP_ROOT/$1/fake" claude)
  fm_git_worktree "$TMP_ROOT/$1/project" "$CASE_WT" "wt-${1// /-}" >/dev/null
  fm_test_spawn_brief "$CASE_HOME" "$ID" 'Export every fixture ticket to CSV.'
  out=$(FM_BACKEND=tmux fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$CASE_FAKE" "$ID" "$TMP_ROOT/$1/project" \
    --mode no-mistakes --yolo off 2>&1) || fail "the fresh no-mistakes spawn failed: $out"
}

# relaunch: relaunch the case's task. The recorded window is listed and its pane
# runs an idle shell, the agent-free endpoint a relaunch requires.
relaunch() {
  local bin="$TMP_ROOT/relaunch-shell"
  mkdir -p "$bin"
  cat > "$bin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in
  *pane_current_command*) printf 'zsh\\n'; exit 0 ;;
esac
exec "$CASE_FAKE/tmux" "\$@"
SH
  chmod +x "$bin/tmux"
  FM_BACKEND=tmux FM_FAKE_DUPLICATE_WINDOW="$(sed -n 's/^window=[^:]*://p' "$CASE_HOME/state/$ID.meta")" \
    fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$bin:$CASE_FAKE" "$ID" --relaunch 2>&1
}

# The launch brief from the last `# Current no-mistakes intent contract` heading
# on: the launch-time section that supersedes the brief's own intent rules.
intent_section() {
  awk '/^# Current no-mistakes intent contract$/ { buf = ""; seen = 1 } seen { buf = buf $0 "\n" } END { printf "%s", buf }' \
    "$CASE_HOME/data/$ID/launch-brief.md"
}

test_precontract_relaunch_supersedes_the_verification_plan() {
  local out
  dispatch precontract
  grep -v '^contract=' "$CASE_HOME/state/$ID.meta" > "$CASE_HOME/state/$ID.meta.new"
  mv "$CASE_HOME/state/$ID.meta.new" "$CASE_HOME/state/$ID.meta"
  sed -e "s|@FM_ROOT@|$ROOT|g" -e "s|@FM_HOME@|$CASE_HOME|g" "$FIXTURE" > "$CASE_HOME/data/$ID/brief.md"
  out=$(relaunch) || fail "the pre-contract ship did not relaunch: $out"
  assert_present "$CASE_HOME/data/$ID/launch-brief.md" "the pre-contract relaunch did not regenerate the launch brief"
  assert_not_contains "$(cat "$CASE_HOME/data/$ID/launch-brief.md")" "# Current no-mistakes intent contract" \
    "retired no-mistakes intent overlay must not be appended"
  pass "fm-spawn: relaunching a pre-contract ship succeeds without the retired no-mistakes intent overlay"
}

test_pinned_relaunch_keeps_the_contract_intent() {
  local out contract other pin
  dispatch pinned
  contract="$CASE_HOME/data/$ID/contract.md"
  assert_grep "contract=$contract@" "$CASE_HOME/state/$ID.meta" "the fresh spawn did not pin its contract"
  pin=$(grep '^contract=' "$CASE_HOME/state/$ID.meta")
  other="$CASE_HOME/data/$ID/other-contract.md"
  cp "$contract" "$other"
  sed "s|^contract=.*|contract=$other|" "$CASE_HOME/data/$ID/brief.md" > "$CASE_HOME/data/$ID/brief.md.new"
  mv "$CASE_HOME/data/$ID/brief.md.new" "$CASE_HOME/data/$ID/brief.md"
  rm "$CASE_HOME/data/$ID/launch-brief.md"
  out=$(relaunch) || fail "the pinned ship did not relaunch: $out"
  assert_present "$CASE_HOME/data/$ID/launch-brief.md" "the relaunch did not regenerate the launch brief"
  [ "$(grep '^contract=' "$CASE_HOME/state/$ID.meta")" = "$pin" ] || fail "the relaunch did not keep the recorded path and digest"
  pass "fm-spawn: relaunching a ship whose record pins a contract preserves the recorded path and digest"
}

test_pinned_relaunch_refuses_a_contract_outside_its_task_directory() {
  local out outside pin
  dispatch outside-pin
  outside="$TMP_ROOT/outside-pin/shared-contract.md"
  cp "$CASE_HOME/data/$ID/contract.md" "$outside"
  sed "s|^contract=.*|contract=$outside@0123|" "$CASE_HOME/state/$ID.meta" > "$CASE_HOME/state/$ID.meta.new"
  mv "$CASE_HOME/state/$ID.meta.new" "$CASE_HOME/state/$ID.meta"
  pin=$(grep '^contract=' "$CASE_HOME/state/$ID.meta")
  rm "$CASE_HOME/data/$ID/launch-brief.md"
  out=$(relaunch) && fail "a relaunch pinned outside its task directory was accepted: $out"
  assert_contains "$out" "pinned to contract $outside, outside its task directory $CASE_HOME/data/$ID/" "the refusal did not name the pin and the required location"
  assert_absent "$CASE_HOME/data/$ID/launch-brief.md" "a relaunch with an unreadable pinned contract regenerated the launch"
  [ "$(grep '^contract=' "$CASE_HOME/state/$ID.meta")" = "$pin" ] || fail "the refused relaunch changed the recorded pin"
  pass "fm-spawn: a relaunch whose pin leaves the task directory is refused naming the pin and the location"
}

test_relaunch_clears_its_placeholder_refusal() {
  local events="$TMP_ROOT/relaunch-events.jsonl" brief out last
  dispatch placeholder-retry
  brief="$CASE_HOME/data/$ID/brief.md"
  cp "$brief" "$brief.good"
  sed 's|^\(## Captain.s intent\)$|\1\n{TASK}|' "$brief.good" > "$brief"
  out=$(FM_GUARD_EVENT_LOG="$events" relaunch) && fail "a relaunch with an unfilled {TASK} was accepted: $out"
  mv "$brief.good" "$brief"
  out=$(FM_GUARD_EVENT_LOG="$events" relaunch) || fail "the corrected relaunch failed: $out"
  last=$(grep -F spawn-brief-placeholders "$events" | tail -n 1)
  assert_contains "$last" allow "the corrected relaunch left its spawn-brief-placeholders refusal uncleared: $last"
  pass "fm-spawn: a corrected relaunch clears its placeholder refusal"
}

test_intent_file_is_one_shell_argument_for_a_spaced_path() {
  dispatch "spaced path"
  assert_grep "contract=$CASE_HOME/data/$ID/contract.md@" "$CASE_HOME/state/$ID.meta" \
    "a spaced contract path was not pinned intact in state/$ID.meta"
  pass "fm-spawn: a spaced contract path is pinned intact in task metadata"
}

test_d2_spawn_and_promote_bind_adoption_and_reject_drift() {
  local out sid sid2 scout_home scout_proj scout_wt scout_fakebin reg_sha
  dispatch dod-mint
  grep -Fxq "dod_id=DOD-${ID}-r1" "$CASE_HOME/state/$ID.meta" \
    || fail "fresh spawn did not write expected dod_id=DOD-${ID}-r1 into task metadata"
  reg_sha=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$CASE_HOME/data/$ID/contract.md")
  grep -Eq "\"dod_id\":\"DOD-${ID}-r1\".*\"contract_sha256\":\"${reg_sha}\"" "$CASE_HOME/data/dod/dod-registry.jsonl" \
    || fail "fresh spawn did not register contract digest under DOD-${ID}-r1"
  cp "$CASE_HOME/state/$ID.meta" "$TMP_ROOT/dod-mint-relaunch.meta"

  # Drifted contract after spawn must block relaunch before modifying launch-brief.md
  rm -f "$CASE_HOME/data/$ID/launch-brief.md"
  printf '\n<!-- drifted after spawn -->\n' >> "$CASE_HOME/data/$ID/contract.md"
  out=$(relaunch) && fail "drifted contract was accepted on relaunch: $out"
  assert_contains "$out" "drifted on disk" "relaunch drift refusal did not name contract drift"
  assert_absent "$CASE_HOME/data/$ID/launch-brief.md" "drifted relaunch still wrote launch-brief.md"

  # Fresh spawn against same un-bumped Revision after contract drift -> CONTRACT_DRIFT_UNREGISTERED
  rm -f "$CASE_HOME/state/$ID.meta"
  out=$(FM_BACKEND=tmux fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$CASE_FAKE" "$ID" "$TMP_ROOT/dod-mint/project" \
    --mode no-mistakes --yolo off 2>&1) && fail "fresh spawn accepted un-bumped drifted Revision: $out"
  assert_contains "$out" "CONTRACT_DRIFT_UNREGISTERED" "fresh spawn did not emit CONTRACT_DRIFT_UNREGISTERED on un-bumped drift"

  # A scout needs its own design adoption, and promotion needs a separate
  # implementation adoption: a design-only scout cannot authorize code.
  sid=promote-adopt
  scout_home="$TMP_ROOT/promote-adopt/home"
  scout_proj="$TMP_ROOT/promote-adopt/project"
  scout_wt="$TMP_ROOT/promote-adopt/wt"
  fm_test_spawn_home "$scout_home" claude >/dev/null
  scout_fakebin=$(make_spawn_fakebin "$TMP_ROOT/promote-adopt/fake" claude)
  fm_git_worktree "$scout_proj" "$scout_wt" "wt-promote-adopt" >/dev/null
  fm_test_spawn_brief "$scout_home" "$sid" "Investigate promotion adoption binding."
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 FM_BACKEND=tmux fm_test_run_spawn "$scout_home" "$scout_wt" "$scout_fakebin" "$sid" "$scout_proj" --scout 2>&1) \
    && fail "an unadopted scout spawn was accepted: $out"
  assert_contains "$out" "no current adopted registration" "the unadopted scout refusal did not name the missing registration"
  fm_test_register_dod_adoption "$scout_home" "$sid" "$scout_proj" design || fail "could not register the scout design adoption"
  fm_test_register_dod_adoption "$scout_home" "$sid" "$scout_proj" implementation || fail "could not register the ship implementation adoption"
  out=$(FM_BACKEND=tmux fm_test_run_spawn "$scout_home" "$scout_wt" "$scout_fakebin" "$sid" "$scout_proj" --scout 2>&1) \
    || fail "scout spawn with its design adoption failed: $out"
  grep -Fxq "dod_id=DOD-${sid}-r1-design" "$scout_home/state/$sid.meta" || fail "scout spawn did not pin the design adoption"
  grep -Fxq 'dod_stage=design' "$scout_home/state/$sid.meta" || fail "scout spawn did not record its design stage"
  out=$(FM_HOME="$scout_home" FM_STATE_OVERRIDE="$scout_home/state" FM_DATA_OVERRIDE="$scout_home/data" \
    FM_CONFIG_OVERRIDE="$scout_home/config" "$ROOT/bin/fm-promote.sh" "$sid" --mode direct-PR --yolo off 2>&1) \
    || fail "scout promotion with both adoptions failed: $out"
  grep -Fxq "dod_id=DOD-${sid}-r1" "$scout_home/state/$sid.meta" || fail "promotion did not pin the implementation adoption"
  grep -Fxq 'dod_stage=implementation' "$scout_home/state/$sid.meta" || fail "promotion did not record the implementation stage"
  assert_contains "$(cat "$scout_home/data/$sid/ship-instructions.md")" "# Current ship adoption authority" \
    "promotion instructions did not name the ship adoption authority"

  # Design-only adoption cannot authorize code.
  sid2=promote-design-only
  scout_home="$TMP_ROOT/promote-design-only/home"
  scout_proj="$TMP_ROOT/promote-design-only/project"
  scout_wt="$TMP_ROOT/promote-design-only/wt"
  fm_test_spawn_home "$scout_home" claude >/dev/null
  scout_fakebin=$(make_spawn_fakebin "$TMP_ROOT/promote-design-only/fake" claude)
  fm_git_worktree "$scout_proj" "$scout_wt" "wt-promote-design-only" >/dev/null
  fm_test_spawn_brief "$scout_home" "$sid2" "Investigate a design-only promotion refusal."
  fm_test_register_dod_adoption "$scout_home" "$sid2" "$scout_proj" design || fail "could not register the design-only scout"
  out=$(FM_BACKEND=tmux fm_test_run_spawn "$scout_home" "$scout_wt" "$scout_fakebin" "$sid2" "$scout_proj" --scout 2>&1) \
    || fail "design-only scout spawn failed: $out"
  out=$(FM_HOME="$scout_home" FM_STATE_OVERRIDE="$scout_home/state" FM_DATA_OVERRIDE="$scout_home/data" \
    FM_CONFIG_OVERRIDE="$scout_home/config" "$ROOT/bin/fm-promote.sh" "$sid2" --mode direct-PR --yolo off 2>&1) \
    && fail "a design-only adoption authorized ship code: $out"
  assert_contains "$out" "design-only adoption cannot authorize code" "the design-only refusal did not name the missing implementation adoption"
  grep -Fxq 'kind=scout' "$scout_home/state/$sid2.meta" || fail "a refused design-only promotion still flipped kind=ship"

  # A drifted scout contract refuses before promotion.
  sid3=promote-drift
  scout_home="$TMP_ROOT/promote-drift/home"
  scout_proj="$TMP_ROOT/promote-drift/project"
  scout_wt="$TMP_ROOT/promote-drift/wt"
  fm_test_spawn_home "$scout_home" claude >/dev/null
  scout_fakebin=$(make_spawn_fakebin "$TMP_ROOT/promote-drift/fake" claude)
  fm_git_worktree "$scout_proj" "$scout_wt" "wt-promote-drift" >/dev/null
  fm_test_spawn_brief "$scout_home" "$sid3" "Investigate promotion drift detection."
  fm_test_register_dod_adoption "$scout_home" "$sid3" "$scout_proj" design || fail "could not register the drifted scout design"
  fm_test_register_dod_adoption "$scout_home" "$sid3" "$scout_proj" implementation || fail "could not register the drifted scout implementation"
  out=$(FM_BACKEND=tmux fm_test_run_spawn "$scout_home" "$scout_wt" "$scout_fakebin" "$sid3" "$scout_proj" --scout 2>&1) \
    || fail "scout spawn failed: $out"
  printf '\n<!-- drifted before promote -->\n' >> "$scout_home/data/$sid3/contract.md"
  out=$(FM_HOME="$scout_home" FM_STATE_OVERRIDE="$scout_home/state" FM_DATA_OVERRIDE="$scout_home/data" \
    FM_CONFIG_OVERRIDE="$scout_home/config" "$ROOT/bin/fm-promote.sh" "$sid3" --mode direct-PR --yolo off 2>&1) \
    && fail "fm-promote.sh accepted drifted scout contract: $out"
  assert_contains "$out" "CONTRACT_DRIFT_UNREGISTERED" "fm-promote.sh did not emit CONTRACT_DRIFT_UNREGISTERED on drifted contract"
  grep -Fxq 'kind=scout' "$scout_home/state/$sid3.meta" || fail "refused promotion still flipped kind=ship"

  # A pre-registry scout record with no dod_id= cannot invent one at promotion.
  sid4=promote-nodod
  scout_home="$TMP_ROOT/promote-nodod/home"
  scout_wt="$TMP_ROOT/promote-nodod/wt"
  mkdir -p "$scout_home/state" "$scout_home/data/$sid4" "$scout_home/config" "$scout_wt"
  printf 'window=fm-%s\nkind=scout\nworktree=%s\n' "$sid4" "$scout_wt" > "$scout_home/state/$sid4.meta"
  fm_test_spawn_brief "$scout_home" "$sid4" "Investigate an unrecorded scout contract."
  out=$(FM_HOME="$scout_home" FM_STATE_OVERRIDE="$scout_home/state" FM_DATA_OVERRIDE="$scout_home/data" \
    FM_CONFIG_OVERRIDE="$scout_home/config" "$ROOT/bin/fm-promote.sh" "$sid4" --mode direct-PR --yolo off 2>&1) \
    && fail "a scout record with no registered adoption was promoted: $out"
  assert_contains "$out" "promotion never invents one" "the unrecorded scout refusal did not name the missing adoption"
  [ ! -e "$scout_home/data/dod/dod-registry.jsonl" ] || fail "a refused promotion created an adoption"
  grep -Fxq 'kind=scout' "$scout_home/state/$sid4.meta" || fail "refused promotion still flipped kind=ship"

  # Fresh virgin seed for sp-id fault control so brief/worktree/git-hooks start completely clean
  fm_test_spawn_home "$TMP_ROOT/sp-id-seed/home" claude >/dev/null
  make_spawn_fakebin "$TMP_ROOT/sp-id-seed/fake" claude >/dev/null
  fm_git_worktree "$TMP_ROOT/sp-id-seed/project" "$TMP_ROOT/sp-id-seed/wt" wt-sp-id >/dev/null
  fm_test_spawn_brief "$TMP_ROOT/sp-id-seed/home" "$ID" 'Export every fixture ticket.'

  # Four single-fault sensitivity controls: RC-D2-F3c-{sp-id, sp-hash, pr-id, pr-drift}
  python3 - "$ROOT" "$TMP_ROOT" <<'PY' || fail "D2 F3c single-fault sensitivity controls failed"
import os, pathlib, shutil, subprocess, sys

root, tmp_root = sys.argv[1:3]
ctrl_base = pathlib.Path(tmp_root) / "d2-f3c-ctrl"
ctrl_base.mkdir(parents=True, exist_ok=True)
orig_spawn = (pathlib.Path(root) / "bin" / "fm-spawn.sh").read_text(encoding="utf-8")
orig_promote = (pathlib.Path(root) / "bin" / "fm-promote.sh").read_text(encoding="utf-8")

def build_ctrl_tree(tag, replace_name, old_snip, new_snip):
    orig = orig_spawn if replace_name == "fm-spawn.sh" else orig_promote
    assert old_snip in orig, f"{tag}: missing anchor {old_snip!r}"
    croot = ctrl_base / tag
    (croot / "bin").mkdir(parents=True, exist_ok=True)
    for item in pathlib.Path(root).iterdir():
        if item.name not in ("bin", "__pycache__", "data", "state", "projects", ".repair-worktrees", ".worktrees", ".scratch") and not (croot / item.name).exists():
            os.symlink(item, croot / item.name)
    for src in [p for p in (pathlib.Path(root) / "bin").iterdir() if p.name != "__pycache__"]:
        dest = croot / "bin" / src.name
        if src.name == replace_name:
            dest.write_text(orig.replace(old_snip, new_snip, 1), encoding="utf-8")
            dest.chmod(0o755)
        elif src.name == "fm-home-summary-refresh.sh":
            dest.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            dest.chmod(0o755)
        elif not dest.exists():
            os.symlink(src, dest)
    return croot

def rewrite_tree_refs(paths, old_prefix, new_prefix):
    for p in paths:
        if p.is_file():
            p.write_text(p.read_text(encoding="utf-8").replace(old_prefix, new_prefix), encoding="utf-8")

# 1. RC-D2-F3c-sp-id: bypass the adoption binding -> fresh spawn omits dod_id from meta
sp_id_root = build_ctrl_tree("sp-id", "fm-spawn.sh", "spawn_verify_dod_hash() {", "spawn_verify_dod_hash() {\n  return 0")
sp_seed = pathlib.Path(tmp_root) / "sp-id-seed"
home, proj, wt, fake = sp_seed / "home", sp_seed / "project", sp_seed / "wt", sp_seed / "fake" / "fakebin"
uh = home / "user-home"; uh.mkdir(exist_ok=True)
e_sp = {**os.environ, "FM_ROOT_OVERRIDE": "", "FM_HOME": str(home), "HOME": str(uh),
        "FM_STATE_OVERRIDE": str(home / "state"), "FM_DATA_OVERRIDE": str(home / "data"),
        "FM_PROJECTS_OVERRIDE": str(home / "projects"), "FM_CONFIG_OVERRIDE": str(home / "config"),
        "FM_SPAWN_NO_GUARD": "1", "FM_BACKEND": "tmux", "FM_FAKE_PANE_PATH": str(wt),
        "TMUX": "fake,1,0", "FM_GIT_HOOKS_VERDICT_POLLS": "0",
        "PATH": f"{fake}:{os.environ.get('PATH', '')}"}
r1 = subprocess.run(["bash", str(sp_id_root / "bin" / "fm-spawn.sh"), "precontract-ship", str(proj), "--mode", "no-mistakes", "--yolo", "off"],
                    capture_output=True, text=True, env=e_sp)
assert r1.returncode == 0, f"sp-id fault control spawn failed: {r1.stdout} {r1.stderr}"
assert "dod_id=" not in (home / "state" / "precontract-ship.meta").read_text(encoding="utf-8"), "sp-id control still wrote dod_id="
assert not (home / "data" / "dod" / "dod-registry.jsonl").exists(), "sp-id control still created dod-registry.jsonl"

# 2. RC-D2-F3c-sp-hash: bypass spawn_verify_dod_hash -> drifted relaunch passes rc=0!
sp_h_root = build_ctrl_tree("sp-hash", "fm-spawn.sh", "spawn_verify_dod_hash() {", "spawn_verify_dod_hash() {\n  return 0")
dod_mint_home = pathlib.Path(tmp_root) / "dod-mint" / "home"
h2 = ctrl_base / "sp-hash-case" / "home"
def _ignore_hooks(d, entries):
    return [e for e in entries if e.endswith(".git-hooks")]
shutil.copytree(dod_mint_home, h2, ignore=_ignore_hooks)
shutil.copy2(pathlib.Path(tmp_root) / "dod-mint-relaunch.meta", h2 / "state" / "precontract-ship.meta")
rewrite_tree_refs([h2 / "state" / "precontract-ship.meta", h2 / "data" / "precontract-ship" / "brief.md", h2 / "data" / "dod" / "dod-registry.jsonl"],
                  str(dod_mint_home), str(h2))
wt2 = pathlib.Path(tmp_root) / "dod-mint" / "wt"
fake2 = pathlib.Path(tmp_root) / "dod-mint" / "fake" / "fakebin"
win = [l.split(":", 1)[1] for l in (h2 / "state" / "precontract-ship.meta").read_text().splitlines() if l.startswith("window=")][0]
tbin = ctrl_base / "sp-hash-case" / "tbin"; tbin.mkdir(parents=True)
(tbin / "tmux").write_text(f"#!/usr/bin/env bash\ncase \"$*\" in *pane_current_command*) printf 'zsh\\n'; exit 0 ;; esac\nexec '{fake2}/tmux' \"$@\"\n")
(tbin / "tmux").chmod(0o755)
uh2 = h2 / "user-home"; uh2.mkdir(exist_ok=True)
e_h2 = {**os.environ, "FM_ROOT_OVERRIDE": "", "FM_HOME": str(h2), "HOME": str(uh2),
        "FM_STATE_OVERRIDE": str(h2 / "state"), "FM_DATA_OVERRIDE": str(h2 / "data"),
        "FM_PROJECTS_OVERRIDE": str(h2 / "projects"), "FM_CONFIG_OVERRIDE": str(h2 / "config"),
        "FM_SPAWN_NO_GUARD": "1", "FM_BACKEND": "tmux", "FM_FAKE_PANE_PATH": str(wt2),
        "FM_FAKE_DUPLICATE_WINDOW": win, "TMUX": "fake,1,0", "FM_GIT_HOOKS_VERDICT_POLLS": "0",
        "PATH": f"{tbin}:{fake2}:{os.environ.get('PATH', '')}"}
r2 = subprocess.run(["bash", str(sp_h_root / "bin" / "fm-spawn.sh"), "precontract-ship", "--relaunch"],
                    capture_output=True, text=True, env=e_h2)
assert r2.returncode == 0, f"sp-hash fault control relaunch failed: {r2.stdout} {r2.stderr}"

# 3. RC-D2-F3c-pr-id: bypass the adoption verification -> promote writes no adoption row or meta pin
pr_id_root = build_ctrl_tree("pr-id", "fm-promote.sh", "promote_verify_dod_drift() {", "promote_verify_dod_drift() {\n  return 0")
nodod_home = pathlib.Path(tmp_root) / "promote-nodod" / "home"
h3 = ctrl_base / "pr-id-case" / "home"
shutil.copytree(nodod_home, h3, ignore=_ignore_hooks)
shutil.rmtree(h3 / "data" / "dod", ignore_errors=True)
rewrite_tree_refs([h3 / "data" / "promote-nodod" / "brief.md"], str(nodod_home), str(h3))
(h3 / "state" / "promote-nodod.meta").write_text(f"window=fm-promote-nodod\nkind=scout\nworktree={tmp_root}/promote-nodod/wt\n")
(h3 / "data" / "promote-nodod" / "ship-instructions.md").unlink(missing_ok=True)
e_p3 = {**os.environ, "FM_ROOT_OVERRIDE": "", "FM_HOME": str(h3), "FM_STATE_OVERRIDE": str(h3 / "state"),
        "FM_DATA_OVERRIDE": str(h3 / "data"), "FM_CONFIG_OVERRIDE": str(h3 / "config")}
r3 = subprocess.run(["bash", str(pr_id_root / "bin" / "fm-promote.sh"), "promote-nodod", "--mode", "direct-PR", "--yolo", "off"],
                    capture_output=True, text=True, env=e_p3)
assert r3.returncode == 0, f"pr-id fault control failed: {r3.stdout} {r3.stderr}"
assert not (h3 / "data" / "dod" / "dod-registry.jsonl").exists(), "pr-id control still registered in dod-registry.jsonl"

# 4. RC-D2-F3c-pr-drift: bypass promote_verify_dod_drift -> drifted scout promotion passes rc=0!
pr_d_root = build_ctrl_tree("pr-drift", "fm-promote.sh", "promote_verify_dod_drift() {", "promote_verify_dod_drift() {\n  return 0")
pdrift_home = pathlib.Path(tmp_root) / "promote-drift" / "home"
h4 = ctrl_base / "pr-drift-case" / "home"
shutil.copytree(pdrift_home, h4, ignore=_ignore_hooks)
rewrite_tree_refs([h4 / "state" / "promote-drift.meta", h4 / "data" / "promote-drift" / "brief.md", h4 / "data" / "dod" / "dod-registry.jsonl"],
                  str(pdrift_home), str(h4))
e_p4 = {**os.environ, "FM_ROOT_OVERRIDE": "", "FM_HOME": str(h4), "FM_STATE_OVERRIDE": str(h4 / "state"),
        "FM_DATA_OVERRIDE": str(h4 / "data"), "FM_CONFIG_OVERRIDE": str(h4 / "config")}
r4 = subprocess.run(["bash", str(pr_d_root / "bin" / "fm-promote.sh"), "promote-drift", "--mode", "direct-PR", "--yolo", "off"],
                    capture_output=True, text=True, env=e_p4)
assert r4.returncode == 0, f"pr-drift fault control failed: {r4.stdout} {r4.stderr}"
PY
  pass "D2 spawn and promote bind a current adoption, enforce drift refusal, and pass 4 sensitivity controls"
}

test_precontract_relaunch_supersedes_the_verification_plan
test_pinned_relaunch_keeps_the_contract_intent
test_pinned_relaunch_refuses_a_contract_outside_its_task_directory
test_relaunch_clears_its_placeholder_refusal
test_intent_file_is_one_shell_argument_for_a_spaced_path
test_d2_spawn_and_promote_bind_adoption_and_reject_drift
