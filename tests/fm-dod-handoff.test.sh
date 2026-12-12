#!/usr/bin/env bash
# D2 handoff behavior: a delegated launch binds only the current adopted
# registration for its task, stage and digest, and never mints one.
#
# The suites drive the real bin/fm-spawn.sh and bin/fm-promote.sh against a fake
# pane and isolated git worktrees, then read the task record, the launch brief
# and the registry. Each negative case removes exactly one fact (the adoption,
# the implementation stage, or the pinned revision's currency) and expects the
# launch or promotion to refuse before it writes worker instructions.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-dod-handoff)
trap fm_test_cleanup EXIT

ID=dod-handoff

# new_case <name> <captain-intent>: build an isolated home, project, worktree,
# brief and fake spawn toolchain for one launch.
new_case() {
  local name=$1 intent=${2:-Exercise the adopted handoff.}
  CASE_DIR="$TMP_ROOT/$name"
  CASE_HOME="$CASE_DIR/home"
  CASE_PROJ="$CASE_DIR/project"
  CASE_WT="$CASE_DIR/wt"
  fm_test_spawn_home "$CASE_HOME" claude >/dev/null
  CASE_FAKE=$(make_spawn_fakebin "$CASE_DIR/fake" claude)
  fm_git_worktree "$CASE_PROJ" "$CASE_WT" "wt-$name" >/dev/null
  fm_test_spawn_brief "$CASE_HOME" "$ID" "$intent"
}

ship_spawn() {
  FM_BACKEND=tmux fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$CASE_FAKE" "$ID" "$CASE_PROJ" --mode no-mistakes --yolo off 2>&1
}

scout_spawn() {
  FM_BACKEND=tmux fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$CASE_FAKE" "$ID" "$CASE_PROJ" --scout 2>&1
}

promote() {
  FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_HOME/state" FM_DATA_OVERRIDE="$CASE_HOME/data" \
    FM_CONFIG_OVERRIDE="$CASE_HOME/config" "$ROOT/bin/fm-promote.sh" "$ID" --mode direct-PR --yolo off 2>&1
}

# relaunch: the recorded window is listed and its pane runs an idle shell, the
# agent-free endpoint a relaunch requires.
relaunch() {
  local bin="$CASE_DIR/relaunch-bin"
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

register_adoption() {  # <stage>
  fm_test_register_dod_adoption "$CASE_HOME" "$ID" "$CASE_PROJ" "$1"
}

verify_recovery_command() {  # <doc-file> <expected-dod-id> <contract-file>
  local doc=$1 expected_did=$2 contract_file=$3 cmd expected_sha out
  expected_sha=$(shasum -a 256 "$contract_file" | awk '{print $1}')
  cmd=$(awk '
    /^Before you rely on the contract, and again after any context loss or handoff, recover the verified bytes with:$/ { want=1; next }
    want { gsub(/^`|`$/, ""); print; exit }
  ' "$doc")
  [ -n "$cmd" ] || fail "could not extract recovery command from $doc"
  out=$(FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_HOME/state" FM_DATA_OVERRIDE="$CASE_HOME/data" \
    FM_CONFIG_OVERRIDE="$CASE_HOME/config" eval "$cmd" 2>&1) \
    || fail "recovery command failed ($cmd): $out"
  assert_contains "$out" "$expected_did" "recovery command output did not contain dod_id $expected_did"
  assert_contains "$out" "$expected_sha" "recovery command output did not contain contract_sha256 $expected_sha"
}

test_ship_spawn_binds_the_implementation_adoption() {
  local out
  new_case ship-bind
  register_adoption implementation || fail "could not register the ship adoption"
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 ship_spawn) || fail "ship spawn with a current implementation adoption failed: $out"
  assert_grep "dod_id=DOD-${ID}-r1" "$CASE_HOME/state/$ID.meta" "ship spawn did not pin the implementation adoption"
  assert_grep "dod_stage=implementation" "$CASE_HOME/state/$ID.meta" "ship spawn did not record the implementation stage"
  assert_grep "dod_repo=$(basename "$CASE_PROJ")" "$CASE_HOME/state/$ID.meta" "ship spawn did not record the repo"
  assert_contains "$(cat "$CASE_HOME/data/$ID/launch-brief.md")" "# Current adopted contract recovery" \
    "the launch brief did not carry the recovery section"
  assert_contains "$(cat "$CASE_HOME/data/$ID/launch-brief.md")" "--task-id $ID --stage implementation --dod-id DOD-${ID}-r1" \
    "the recovery command did not name the bound adoption"
  verify_recovery_command "$CASE_HOME/data/$ID/launch-brief.md" "DOD-${ID}-r1" "$CASE_HOME/data/$ID/contract.md"
  pass "spawn: a ship launch binds the current implementation adoption and tells the worker how to recover it"
}

test_unadopted_ship_spawn_refuses() {
  local out
  new_case ship-none
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 ship_spawn) && fail "an unadopted ship spawn was accepted: $out"
  assert_contains "$out" "no current adopted registration" "the unadopted ship refusal did not name the missing registration"
  assert_absent "$CASE_HOME/state/$ID.meta" "a refused unadopted spawn still wrote a task record"
  assert_absent "$CASE_HOME/data/$ID/launch-brief.md" "a refused unadopted spawn still wrote worker instructions"
  [ ! -e "$CASE_HOME/data/dod/dod-registry.jsonl" ] || fail "a refused spawn registered an adoption"
  pass "spawn: a ship launch with no adoption refuses without writing a task record or a registration"
}

test_design_only_does_not_authorize_ship_code() {
  local out
  new_case ship-design-only
  register_adoption design || fail "could not register the design adoption"
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 ship_spawn) && fail "a design-only adoption authorized a ship launch: $out"
  assert_contains "$out" "no current adopted registration matches this contract at stage implementation" \
    "the ship refusal did not name the missing implementation-stage adoption"
  pass "spawn: a design-only adoption cannot authorize a ship launch"
}

test_scout_spawn_binds_the_design_adoption() {
  local out
  new_case scout-bind "Investigate the design adoption."
  register_adoption design || fail "could not register the scout design adoption"
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 scout_spawn) || fail "scout spawn with a current design adoption failed: $out"
  assert_grep "dod_id=DOD-${ID}-r1-design" "$CASE_HOME/state/$ID.meta" "scout spawn did not pin the design adoption"
  assert_grep "dod_stage=design" "$CASE_HOME/state/$ID.meta" "scout spawn did not record the design stage"
  verify_recovery_command "$CASE_HOME/data/$ID/launch-brief.md" "DOD-${ID}-r1-design" "$CASE_HOME/data/$ID/contract.md"
  pass "spawn: a scout launch binds the design-stage adoption"
}

test_promotion_requires_and_pins_the_implementation_adoption() {
  local out brief_line
  new_case promote-bind "Investigate then ship the fix."
  register_adoption design || fail "could not register the scout design adoption"
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 scout_spawn) || fail "scout spawn failed: $out"
  out=$(promote) && fail "a design-only adoption authorized a promotion: $out"
  assert_contains "$out" "design-only adoption cannot authorize code" "the promotion refusal did not name the missing implementation adoption"
  grep -Fxq 'kind=scout' "$CASE_HOME/state/$ID.meta" || fail "a refused promotion still flipped kind=ship"

  register_adoption implementation || fail "could not register the ship implementation adoption"
  out=$(promote) || fail "promotion with both adoptions failed: $out"
  assert_grep "dod_id=DOD-${ID}-r1" "$CASE_HOME/state/$ID.meta" "promotion did not pin the implementation adoption"
  assert_grep "dod_stage=implementation" "$CASE_HOME/state/$ID.meta" "promotion did not record the implementation stage"
  brief_line=$(sed -n 's/^contract=//p' "$CASE_HOME/data/$ID/brief.md" | head -n 1)
  [ "$brief_line" = "$CASE_HOME/data/$ID/contract.md" ] \
    || fail "the promoted brief kept the scout contract rather than the implementation contract: $brief_line"
  assert_contains "$(cat "$CASE_HOME/data/$ID/ship-instructions.md")" "# Current ship adoption authority" \
    "promotion instructions did not name the ship adoption authority"
  assert_contains "$(cat "$CASE_HOME/data/$ID/ship-instructions.md")" "--stage implementation --dod-id DOD-${ID}-r1" \
    "the promoted recovery command did not name the implementation adoption"
  verify_recovery_command "$CASE_HOME/data/$ID/ship-instructions.md" "DOD-${ID}-r1" "$CASE_HOME/data/$ID/contract.md"
  pass "promote: a design-only adoption is refused and a current implementation adoption is pinned for the ship"
}

test_relaunch_refuses_a_superseded_pin() {
  local out r2 contract
  new_case supersede
  register_adoption implementation || fail "could not register the ship adoption"
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 ship_spawn) || fail "ship spawn failed: $out"
  contract="$CASE_HOME/data/$ID/contract.md"
  r2="$CASE_HOME/data/$ID/contract-r2.md"
  sed 's/^- Revision: example-r1$/- Revision: example-r2/' "$contract" > "$r2"
  printf '\n<!-- r2 amendment -->\n' >> "$r2"
  FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_HOME/state" FM_DATA_OVERRIDE="$CASE_HOME/data" \
    FM_CONFIG_OVERRIDE="$CASE_HOME/config" python3 "$ROOT/bin/fm-dod-registry.py" register \
    --dod-id "DOD-${ID}-r2" --contract "$r2" --stage implementation --repo "$(basename "$CASE_PROJ")" \
    --task-id "$ID" --approved-by fixture --supersedes-dod-id "DOD-${ID}-r1" --json >/dev/null \
    || fail "could not register the linked r2 revision"
  rm -f "$CASE_HOME/data/$ID/launch-brief.md"
  out=$(relaunch) && fail "a relaunch bound to a superseded revision was accepted: $out"
  assert_contains "$out" "no current adopted registration matches this contract" \
    "the superseded-pin refusal did not name the missing current adoption"
  assert_absent "$CASE_HOME/data/$ID/launch-brief.md" "a superseded-pin relaunch still wrote worker instructions"
  pass "spawn: a relaunch whose pinned revision is superseded refuses instead of resuming"
}

test_atomic_spawn_registers_with_contract_approved_by() {
  local out
  new_case atomic-contract-ab
  printf '%s\n' '- Approved-By: captain' >> "$CASE_HOME/data/$ID/contract.md"
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 ship_spawn) || fail "atomic ship spawn with Approved-By in contract failed: $out"
  assert_grep "dod_id=DOD-${ID}-r1" "$CASE_HOME/state/$ID.meta" "atomic spawn did not pin DOD-${ID}-r1"
  assert_grep "dod_stage=implementation" "$CASE_HOME/state/$ID.meta" "atomic spawn did not record implementation stage"
  verify_recovery_command "$CASE_HOME/data/$ID/launch-brief.md" "DOD-${ID}-r1" "$CASE_HOME/data/$ID/contract.md"
  pass "spawn: a valid contract carrying Approved-By registers and binds atomically on spawn"
}

test_atomic_spawn_registers_with_cli_approved_by() {
  local out
  new_case atomic-cli-ab
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 FM_BACKEND=tmux \
    fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$CASE_FAKE" "$ID" "$CASE_PROJ" \
    --mode no-mistakes --yolo off --approved-by captain 2>&1) \
    || fail "atomic ship spawn with --approved-by failed: $out"
  assert_grep "dod_id=DOD-${ID}-r1" "$CASE_HOME/state/$ID.meta" "atomic CLI spawn did not pin DOD-${ID}-r1"
  verify_recovery_command "$CASE_HOME/data/$ID/launch-brief.md" "DOD-${ID}-r1" "$CASE_HOME/data/$ID/contract.md"
  pass "spawn: --approved-by registers and binds a valid contract atomically on spawn"
}

test_atomic_spawn_refuses_unresolved_intake() {
  local out
  new_case atomic-unresolved
  sed 's/^- Intake: clear -.*$/- Intake: unresolved - waiting on owner choice/' \
    "$CASE_HOME/data/$ID/contract.md" > "$CASE_HOME/data/$ID/contract.tmp"
  mv "$CASE_HOME/data/$ID/contract.tmp" "$CASE_HOME/data/$ID/contract.md"
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 FM_BACKEND=tmux \
    fm_test_run_spawn "$CASE_HOME" "$CASE_WT" "$CASE_FAKE" "$ID" "$CASE_PROJ" \
    --mode no-mistakes --yolo off --approved-by captain 2>&1) \
    && fail "atomic spawn accepted Intake: unresolved: $out"
  assert_contains "$out" "INTAKE_UNRESOLVED" "unresolved intake refusal did not name INTAKE_UNRESOLVED"
  assert_absent "$CASE_HOME/state/$ID.meta" "refused unresolved spawn wrote a task record"
  [ ! -s "$CASE_HOME/data/dod/dod-registry.jsonl" ] || fail "refused unresolved spawn registered an adoption"
  pass "spawn: atomic registration refuses Intake: unresolved without writing a task record or registration"
}

test_atomic_promote_registers_with_cli_approved_by() {
  local out
  new_case atomic-promote "Investigate then ship atomically."
  printf '%s\n' '- Approved-By: captain' >> "$CASE_HOME/data/$ID/contract.md"
  out=$(FM_TEST_NO_DOD_REGISTRATION=1 scout_spawn) || fail "atomic scout spawn failed: $out"
  # Design-only bytes with Approved-By in file must still refuse silent promotion without explicit --approved-by.
  out=$(promote) && fail "design-only contract with file Approved-By silently self-promoted: $out"
  assert_contains "$out" "design-only adoption cannot authorize code" "silent promotion refusal did not name design-only boundary"

  # Explicit --approved-by registers the implementation adoption and promotes atomically.
  out=$(FM_HOME="$CASE_HOME" FM_STATE_OVERRIDE="$CASE_HOME/state" FM_DATA_OVERRIDE="$CASE_HOME/data" \
    FM_CONFIG_OVERRIDE="$CASE_HOME/config" "$ROOT/bin/fm-promote.sh" "$ID" --mode direct-PR --yolo off --approved-by captain 2>&1) \
    || fail "atomic promote with --approved-by failed: $out"
  assert_grep "dod_id=DOD-${ID}-r1" "$CASE_HOME/state/$ID.meta" "atomic promote did not pin DOD-${ID}-r1"
  assert_grep "dod_stage=implementation" "$CASE_HOME/state/$ID.meta" "atomic promote did not record implementation stage"
  verify_recovery_command "$CASE_HOME/data/$ID/ship-instructions.md" "DOD-${ID}-r1" "$CASE_HOME/data/$ID/contract.md"
  pass "promote: design-only never self-promotes, and --approved-by registers and binds implementation atomically"
}

test_ship_spawn_binds_the_implementation_adoption
test_unadopted_ship_spawn_refuses
test_design_only_does_not_authorize_ship_code
test_scout_spawn_binds_the_design_adoption
test_promotion_requires_and_pins_the_implementation_adoption
test_relaunch_refuses_a_superseded_pin
test_atomic_spawn_registers_with_contract_approved_by
test_atomic_spawn_registers_with_cli_approved_by
test_atomic_spawn_refuses_unresolved_intake
test_atomic_promote_registers_with_cli_approved_by

echo "all fm-dod-handoff tests passed"
