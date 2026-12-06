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
  fm_git_worktree "$TMP_ROOT/$1/project" "$CASE_WT" "wt-$1" >/dev/null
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
  local out section
  dispatch precontract
  grep -v '^contract=' "$CASE_HOME/state/$ID.meta" > "$CASE_HOME/state/$ID.meta.new"
  mv "$CASE_HOME/state/$ID.meta.new" "$CASE_HOME/state/$ID.meta"
  sed -e "s|@FM_ROOT@|$ROOT|g" -e "s|@FM_HOME@|$CASE_HOME|g" "$FIXTURE" > "$CASE_HOME/data/$ID/brief.md"
  assert_grep "fm-dod-lib.sh --verification-plan" "$CASE_HOME/data/$ID/brief.md" \
    "the pre-contract fixture no longer carries the stale plan instruction this case supersedes"
  out=$(relaunch) || fail "the pre-contract no-mistakes ship did not relaunch: $out"
  section=$(intent_section)
  [ -n "$section" ] || fail "the pre-contract relaunch rendered no launch section superseding the stale verification-plan instructions"
  assert_contains "$section" "pins no acceptance contract" \
    "the launch section does not say the task predates contracts"
  assert_contains "$section" "never pass \`--verification-plan\`" \
    "the launch section does not retire the verification-plan input"
  assert_contains "$section" "only \`--intent" \
    "the launch section does not start runs on the captain's words as --intent"
  assert_not_contains "$section" "--intent-file" \
    "a task with no pinned contract was told to pass a contract file"
  pass "fm-spawn: relaunching a pre-contract no-mistakes ship supersedes its verification-plan instructions with --intent alone"
}

test_pinned_relaunch_keeps_the_contract_intent() {
  local out section contract other pin
  dispatch pinned
  contract="$CASE_HOME/data/$ID/contract.md"
  assert_grep "contract=$contract@" "$CASE_HOME/state/$ID.meta" "the fresh spawn did not pin its contract"
  pin=$(grep '^contract=' "$CASE_HOME/state/$ID.meta")
  other="$CASE_HOME/data/$ID/other-contract.md"
  cp "$contract" "$other"
  sed "s|^contract=.*|contract=$other|" "$CASE_HOME/data/$ID/brief.md" > "$CASE_HOME/data/$ID/brief.md.new"
  mv "$CASE_HOME/data/$ID/brief.md.new" "$CASE_HOME/data/$ID/brief.md"
  rm "$CASE_HOME/data/$ID/launch-brief.md"
  out=$(relaunch) || fail "the pinned no-mistakes ship did not relaunch: $out"
  assert_present "$CASE_HOME/data/$ID/launch-brief.md" "the relaunch did not regenerate the launch brief"
  [ "$(grep '^contract=' "$CASE_HOME/state/$ID.meta")" = "$pin" ] || fail "the relaunch did not keep the recorded path and digest"
  section=$(intent_section)
  assert_contains "$section" "--intent-file $contract" "the pinned relaunch no longer hands the run its contract"
  assert_not_contains "$section" "$other" "the pinned relaunch read the brief's pointer instead of the pin"
  assert_not_contains "$section" "pins no acceptance contract" "a pinned relaunch was treated as pre-contract"
  pass "fm-spawn: relaunching a ship whose record pins a contract keeps passing it as --intent-file"
}

test_precontract_relaunch_supersedes_the_verification_plan
test_pinned_relaunch_keeps_the_contract_intent
