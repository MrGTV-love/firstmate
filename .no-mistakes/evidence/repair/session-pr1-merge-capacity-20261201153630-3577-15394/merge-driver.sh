#!/usr/bin/env bash
# Throwaway driver: runs the real bin/fm-pr-merge.sh in disposable homes with a fake forge CLI,
# and prints real exit codes and stderr.
WT=$1
. "$WT/tests/fm-pr-merge-helpers.sh"
. "$ROOT/bin/fm-config-inherit-lib.sh"
T="$WT/tests/fm-pr-merge-designated-owner.test.sh"
eval "$(sed -n '/^setup_designated_secondmate() {/,/^}/p' "$T")"
eval "$(sed -n '/^setup_train_case() {/,/^}/p' "$T")"
show() { # <label> <case> <home> <url>
  local rc=0
  FM_TEST_CODE_ROOT="$3" FM_TEST_HOME="$3" FM_TEST_STATE="$3/state" \
    run_pr_merge "$2" task-x1 "$4" > "$2/stdout" 2> "$2/stderr" || rc=$?
  printf '\n### %s\n$ bin/fm-pr-merge.sh task-x1 %s   (home: %s)\nexit=%s\nstderr:\n' "$1" "$4" "${3##*/}" "$rc"
  sed "s#$TMP_ROOT#<tmp>#g" "$2/stderr" | cut -c1-600
  printf 'forge merge calls so far: %s\n' "$(grep -c 'pr merge ' "$2/gh.log" 2>/dev/null || echo 0)"
}
url=https://github.com/example/repo/pull/9
c=$(make_case drv-owner); main="$c/wt"
git -C "$main" remote add origin https://github.com/Example/Repo.git
mkdir -p "$main/state" "$main/config" "$main/data"
fm_test_tasks_toml "$main/.tasks.toml"
printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$main/data/backlog.md"
printf 'maintainer %s\n' github.com/example/repo > "$main/config/firstmate-role"
sm=$(setup_designated_secondmate "$c" "$main" fm-machinery)
other=$(setup_designated_secondmate "$c" "$main" fm-other)
head=$(git -C "$main" rev-parse HEAD); add_gh_mocks "$c" "$head"
for h in "$main" "$sm" "$other"; do
  fm_write_meta "$h/state/task-x1.meta" "window=fm-task-x1" "worktree=$main" "project=$main" 'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes'
done
main_real=$(cd "$main" && pwd -P)

# Adversarial: remote secondmate named as owner.
printf -- '- fm-far - Remote helper (host: far.example; root: /srv/fm; home: /srv/fm/far; scope: Firstmate PRs; projects: ; added 2026-12-01)\n' >> "$main/data/secondmates.md"
printf 'fm-far\n' > "$main/config/firstmate-merge-owner"
show 'A1 owner file names a REMOTE secondmate; Main tries to land' "$c" "$main" "$url"
show 'A2 owner file names a REMOTE secondmate; local secondmate tries to land' "$c" "$sm" "$url"
# Adversarial: two owners named.
printf 'fm-machinery\nfm-other\n' > "$main/config/firstmate-merge-owner"
show 'A3 owner file names TWO owners; fm-machinery tries to land' "$c" "$sm" "$url"
# Adversarial: unregistered owner.
printf 'fm-ghost\n' > "$main/config/firstmate-merge-owner"
show 'A4 owner file names an UNREGISTERED id; Main tries to land' "$c" "$main" "$url"

printf 'fm-machinery\n' > "$main/config/firstmate-merge-owner"
show 'B1 fm-machinery designated; MAIN tries to land' "$c" "$main" "$url"
show 'B2 fm-machinery designated; sibling fm-other tries to land' "$c" "$other" "$url"
cat > "$c/record-lock" <<SH
#!/usr/bin/env bash
if [ -e "$main_real/state/.firstmate-landing.lock" ] || [ -L "$main_real/state/.firstmate-landing.lock" ]; then echo held; else echo free; fi > "$c/root-lock-at-merge"
SH
chmod +x "$c/record-lock"
export FM_TEST_AWAY_MUTATE_AT_MERGE="$c/record-lock"
show 'B3 fm-machinery designated; fm-machinery lands' "$c" "$sm" "$url"
unset FM_TEST_AWAY_MUTATE_AT_MERGE
printf "Main state/.firstmate-landing.lock while the forge merge ran: %s\n" "$(cat "$c/root-lock-at-merge" 2>/dev/null)"
printf "Main state/.firstmate-landing.lock after: %s\n" "$([ -e "$main/state/.firstmate-landing.lock" ] && echo present || echo absent)"
printf "secondmate task record: %s\n" "$(grep '^pr=' "$sm/state/task-x1.meta")"
rm -f "$sm/config/.fm-inherit-firstmate-role.generation"
show 'B4 receipt .fm-inherit-firstmate-role.generation removed; fm-machinery tries again' "$c" "$sm" "$url"

# Train order.
c=$(setup_train_case drv-train https://github.com/example/repo/pull/8 https://github.com/Example/Repo/pull/9)
sm="$c/fm-machinery"
show 'C1 train: PR 8 is OPEN, land PR 9' "$c" "$sm" "$url"
printf 'CLOSED\n' > "$c/pred-state"; show 'C2 train: PR 8 is CLOSED unmerged, land PR 9' "$c" "$sm" "$url"
printf 'MERGED\n' > "$c/pred-state"; show 'C3 train: PR 8 is MERGED, land PR 9' "$c" "$sm" "$url"
c=$(setup_train_case drv-train-bad https://github.com/example/repo/pull/8 'not a url' https://github.com/example/repo/pull/9)
printf 'MERGED\n' > "$c/pred-state"
show 'C4 train file holds a malformed line, land PR 9' "$c" "$c/fm-machinery" "$url"
