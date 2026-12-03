#!/usr/bin/env bash
# Behavior tests for designated single-owner Firstmate landings and train-order
# deferral in bin/fm-pr-merge.sh (extracted under the 1,000-line test file cap).
#
# Contract validation record:
# 1. Invariant: Exactly one local maintainer home on this installation may land
#    a Firstmate PR at any time (Main by default, or the single local secondmate
#    named in Main's config/firstmate-merge-owner whose inherited role receipt
#    proves the target scope), serialized under Main's state/.firstmate-landing.lock
#    and deferring (exit 75) behind earlier open PRs in Main's data/landing-train.txt.
# 2. Authority: Validated solution.md Seam 2 + docs/guards/registry.json (merge-single-owner).
# 3. Boundary: bin/fm-pr-merge.sh invoked across Main, designated secondmate,
#    non-designated secondmate, unverified-receipt secondmate, and train order.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"
# shellcheck source=bin/fm-config-inherit-lib.sh
. "$ROOT/bin/fm-config-inherit-lib.sh"

setup_designated_secondmate() {  # <case-dir> <main> <sm-id>
  local main=$2 sm_id=$3 sm_home="$1/$3"
  if ! grep -qx 'config/' "$main/.gitignore" 2>/dev/null; then
    printf 'config/\nstate/\ndata/\n.tasks.toml\n' >> "$main/.gitignore"
    git -C "$main" add .gitignore
    git -C "$main" commit -q -m 'gitignore private home dirs'
    git -C "$main" update-ref refs/remotes/origin/fm/fixture "$(git -C "$main" rev-parse HEAD)"
  fi
  git -C "$main" worktree add --quiet --detach "$sm_home"
  mkdir -p "$sm_home/state" "$sm_home/config" "$sm_home/data"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$main" > "$sm_home/.fm-secondmate-parent"
  printf '%s\n' "$sm_id" > "$sm_home/.fm-secondmate-home"
  fm_test_tasks_toml "$sm_home/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$sm_home/data/backlog.md"
  printf -- '- %s - Designated machinery owner (home: %s; scope: Firstmate PRs; projects: ; added 2026-12-01)\n' \
    "$sm_id" "$sm_home" >> "$main/data/secondmates.md"
  propagate_secondmate_inheritance "$main" "$sm_home" "$main/config" "$main/data" >/dev/null
  printf '%s\n' "$sm_home"
}

test_designated_secondmate_owner_lands_under_main_lock_and_blocks_main() {
  local case_dir main main_real sm other head url rc
  case_dir=$(make_case designated-sm-owner)
  main="$case_dir/wt"
  url=https://github.com/example/repo/pull/9
  git -C "$main" remote add origin https://github.com/Example/Repo.git
  mkdir -p "$main/state" "$main/config" "$main/data"
  fm_test_tasks_toml "$main/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$main/data/backlog.md"
  printf 'maintainer %s\n' github.com/example/repo > "$main/config/firstmate-role"

  sm=$(setup_designated_secondmate "$case_dir" "$main" fm-machinery)
  other=$(setup_designated_secondmate "$case_dir" "$main" fm-other)
  head=$(git -C "$main" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  main_real=$(cd "$main" && pwd -P)
  printf '# single owner\nfm-machinery\n' > "$main/config/firstmate-merge-owner"

  fm_write_meta "$main/state/task-x1.meta" "window=fm-task-x1" "worktree=$main" "project=$main" \
    'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes'
  fm_write_meta "$other/state/task-x1.meta" "window=fm-task-x1" "worktree=$main" "project=$main" \
    'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes'
  fm_write_meta "$sm/state/task-x1.meta" "window=fm-task-x1" "worktree=$main" "project=$main" \
    'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes' 'pr_relaunched_gen=s1700000100.1.1'

  # 1. Main itself is refused while fm-machinery holds designated single-owner custody.
  rc=0
  FM_GUARD_EVENT_LOG="$case_dir/guard-main.jsonl" FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "Main must not race its designated secondmate merge owner"
  assert_grep 'designated merge owner is fm-machinery' "$case_dir/stderr" 'refusal names designated secondmate owner'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'refused Main never calls gh pr merge'

  # 2. Non-designated sibling secondmate is also refused.
  rc=0
  FM_TEST_CODE_ROOT="$other" FM_TEST_HOME="$other" FM_TEST_STATE="$other/state" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "non-designated secondmate must be refused"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'non-designated secondmate never calls gh pr merge'

  # 3. Spy on Main's root state/.firstmate-landing.lock while gh pr merge runs from fm-machinery.
  cat > "$case_dir/record-lock" <<SH
#!/usr/bin/env bash
if [ -e "$main_real/state/.firstmate-landing.lock" ] || [ -L "$main_real/state/.firstmate-landing.lock" ]; then echo held; else echo free; fi > "$case_dir/root-lock-at-merge"
SH
  chmod +x "$case_dir/record-lock"

  rc=0
  FM_TEST_AWAY_MUTATE_AT_MERGE="$case_dir/record-lock" FM_TEST_CODE_ROOT="$sm" FM_TEST_HOME="$sm" FM_TEST_STATE="$sm/state" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "designated secondmate owner lands its Firstmate PR directly: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_grep 'held' "$case_dir/root-lock-at-merge" 'designated secondmate holds Main root .firstmate-landing.lock during merge'
  assert_absent "$main/state/.firstmate-landing.lock" 'root landing lock is released after outcome'
  assert_grep "pr=$url" "$sm/state/task-x1.meta" 'designated secondmate records pr= on its own task metadata'
  # Task metadata is the record project capacity counts from.
  assert_grep 'pr_relaunched_gen=s1700000100.1.1' "$sm/state/task-x1.meta" 'a merge-time re-registration must keep the relaunch marker that holds a capacity place'

  # 4. Removing the inheritance receipt fails closed immediately.
  rm -f "$sm/config/.fm-inherit-firstmate-role.generation"
  rc=0
  FM_TEST_CODE_ROOT="$sm" FM_TEST_HOME="$sm" FM_TEST_STATE="$sm/state" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "missing role inheritance receipt must fail closed"
  assert_grep 'lacks a receipt-verified inherited maintainer grant' "$case_dir/stderr" 'missing receipt diagnostic is explicit'

  pass 'designated secondmate owner lands under Main root lock while blocking Main, siblings, and unverified receipts'
}

test_owner_change_while_waiting_for_landing_lock_is_refused() {
  local case_dir main main_real sm head url rc lock holder
  case_dir=$(make_case designated-owner-stale)
  main="$case_dir/wt"
  url=https://github.com/example/repo/pull/9
  git -C "$main" remote add origin https://github.com/Example/Repo.git
  mkdir -p "$main/state" "$main/config" "$main/data"
  fm_test_tasks_toml "$main/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$main/data/backlog.md"
  printf 'maintainer %s\n' github.com/example/repo > "$main/config/firstmate-role"
  sm=$(setup_designated_secondmate "$case_dir" "$main" fm-machinery)
  head=$(git -C "$main" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  main_real=$(cd "$main" && pwd -P)
  printf 'fm-machinery\n' > "$main/config/firstmate-merge-owner"
  fm_write_meta "$sm/state/task-x1.meta" "window=fm-task-x1" "worktree=$main" "project=$main" \
    'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes'

  # Another landing holds Main's lock; Main moves custody back to itself while
  # this merge waits, then the holder releases.
  lock="$main_real/state/.firstmate-landing.lock"
  bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 1; : > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done; fm_lock_release "$2"' \
    _ "$ROOT" "$lock" "$case_dir/lock-held" "$case_dir/lock-release" &
  holder=$!
  wait_for_file "$case_dir/lock-held" || fail 'fixture could not hold the landing lock'
  cat > "$case_dir/lock-tick" <<SH
#!/usr/bin/env bash
case "\$1" in
  */.firstmate-landing.lock)
    printf 'main\n' > "$main/config/firstmate-merge-owner"
    : > "$case_dir/lock-release"
    ;;
esac
SH
  chmod +x "$case_dir/lock-tick"

  rc=0
  FM_LOCK_WAIT_TICK="$case_dir/lock-tick" FM_TEST_CODE_ROOT="$sm" FM_TEST_HOME="$sm" FM_TEST_STATE="$sm/state" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  wait "$holder" || true
  expect_code 1 "$rc" "a merge whose owner designation changed while it waited for the landing lock must be refused"
  assert_grep 'refusing a firstmate landing' "$case_dir/stderr" 'stale owner refusal is explicit'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'a stale designated owner never calls gh pr merge'
  assert_absent "$lock" 'the refused merge releases the landing lock'

  pass 'owner designation is resolved again under the landing lock'
}

wait_for_file() {  # <path>
  local i=0
  while [ ! -e "$1" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || return 1
    sleep 0.05
  done
}

# A designated-owner case with a train file. The fake gh answers the
# predecessor state read for GitHub PR 8 from $case_dir/pred-state.
setup_train_case() {  # <name> <train-line>...
  local case_dir main sm head
  case_dir=$(make_case "$1")
  shift
  main="$case_dir/wt"
  git -C "$main" remote add origin https://github.com/Example/Repo.git
  mkdir -p "$main/state" "$main/config" "$main/data"
  fm_test_tasks_toml "$main/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$main/data/backlog.md"
  printf 'maintainer %s\n' github.com/example/repo > "$main/config/firstmate-role"
  sm=$(setup_designated_secondmate "$case_dir" "$main" fm-machinery)
  head=$(git -C "$main" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  printf 'fm-machinery\n' > "$main/config/firstmate-merge-owner"
  printf '%s\n' '# train order' "$@" > "$main/data/landing-train.txt"
  fm_write_meta "$sm/state/task-x1.meta" "window=fm-task-x1" "worktree=$main" "project=$main" \
    'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes'

  mv "$case_dir/fakebin/gh" "$case_dir/fakebin/gh.orig"
  printf 'OPEN\n' > "$case_dir/pred-state"
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
case " \$* " in
  ' api graphql '*' number=8 '*)
    state=\$(cat "$case_dir/pred-state")
    merged=false
    [ "\$state" != MERGED ] || merged=true
    printf 'state=%s\nmerged=%s\n' "\$state" "\$merged"
    exit 0
    ;;
esac
exec "$case_dir/fakebin/gh.orig" "\$@"
SH
  chmod +x "$case_dir/fakebin/gh"
  printf '%s\n' "$case_dir"
}

run_train_merge() {  # <case-dir> <url>
  local sm="$1/fm-machinery"
  FM_TEST_CODE_ROOT="$sm" FM_TEST_HOME="$sm" FM_TEST_STATE="$sm/state" \
    run_pr_merge "$1" task-x1 "$2" > "$1/stdout" 2> "$1/stderr"
}

test_landing_train_order_defers_behind_open_predecessor() {
  local case_dir url_succ rc
  url_succ=https://github.com/example/repo/pull/9
  # The train spells the successor's repository in another letter case.
  case_dir=$(setup_train_case landing-train-order \
    https://github.com/example/repo/pull/8 https://github.com/Example/Repo/pull/9)

  rc=0
  run_train_merge "$case_dir" "$url_succ" || rc=$?
  expect_code 75 "$rc" "successor PR must defer with exit 75 while predecessor PR 8 is OPEN: $(cat "$case_dir/stderr")"
  assert_grep 'waits behind open predecessor' "$case_dir/stderr" 'deferral names predecessor PR'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'deferred train successor never merges early'
  assert_absent "$case_dir/wt/state/.firstmate-landing.lock" 'a deferred merge releases the landing lock'

  printf 'CLOSED\n' > "$case_dir/pred-state"
  rc=0
  run_train_merge "$case_dir" "$url_succ" || rc=$?
  expect_code 1 "$rc" "a closed, unmerged predecessor must fail closed"
  assert_grep 'is CLOSED (not merged)' "$case_dir/stderr" 'closed predecessor is named'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'a broken train never merges'

  printf 'MERGED\n' > "$case_dir/pred-state"
  rc=0
  run_train_merge "$case_dir" "$url_succ" || rc=$?
  expect_code 0 "$rc" "successor PR lands once predecessor PR 8 is MERGED: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash

  pass 'landing-train.txt matches by PR identity, defers behind an OPEN predecessor, refuses a CLOSED one, and lands once MERGED'
}

test_landing_train_refuses_malformed_entries_and_reads_other_forges() {
  local case_dir url_succ rc
  url_succ=https://github.com/example/repo/pull/9

  # PR 12 is merged, but the entry is not a PR URL: no numeric prefix is accepted.
  case_dir=$(setup_train_case landing-train-malformed \
    https://github.com/example/repo/pull/12x "$url_succ")
  rc=0
  run_train_merge "$case_dir" "$url_succ" || rc=$?
  expect_code 1 "$rc" "a malformed predecessor entry must fail closed"
  assert_grep 'malformed PR URL https://github.com/example/repo/pull/12x' "$case_dir/stderr" 'malformed entry is named'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'a malformed train never merges'

  # A malformed entry after the PR still breaks the train record.
  case_dir=$(setup_train_case landing-train-malformed-tail "$url_succ" 'not a url')
  rc=0
  run_train_merge "$case_dir" "$url_succ" || rc=$?
  expect_code 1 "$rc" "a malformed entry anywhere in the train must fail closed"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'a malformed train tail never merges'

  # A GitLab predecessor is read through glab.
  case_dir=$(setup_train_case landing-train-gitlab \
    https://gitlab.example.com/group/tool/-/merge_requests/4 "$url_succ")
  printf '{"state":"opened"}\n' > "$case_dir/mr-state.json"
  cat > "$case_dir/fakebin/glab" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "\${GITLAB_HOST-}" "\$*" >> "$case_dir/glab.log"
cat "$case_dir/mr-state.json"
SH
  chmod +x "$case_dir/fakebin/glab"
  rc=0
  run_train_merge "$case_dir" "$url_succ" || rc=$?
  expect_code 75 "$rc" "an open GitLab predecessor must defer the successor: $(cat "$case_dir/stderr")"
  assert_grep 'gitlab.example.com mr view 4 -R https://gitlab.example.com/group/tool' "$case_dir/glab.log" \
    'the GitLab predecessor is read from its own instance'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'a successor behind an open GitLab predecessor never merges'

  printf '{"state":"merged"}\n' > "$case_dir/mr-state.json"
  rc=0
  run_train_merge "$case_dir" "$url_succ" || rc=$?
  expect_code 0 "$rc" "the successor lands once the GitLab predecessor is merged: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash

  pass 'landing-train.txt fails closed on malformed entries and reads GitLab predecessors'
}

pr_merge_test_cases=(
test_designated_secondmate_owner_lands_under_main_lock_and_blocks_main
test_owner_change_while_waiting_for_landing_lock_is_refused
test_landing_train_order_defers_behind_open_predecessor
test_landing_train_refuses_malformed_entries_and_reads_other_forges
)
pr_merge_run "$@"
