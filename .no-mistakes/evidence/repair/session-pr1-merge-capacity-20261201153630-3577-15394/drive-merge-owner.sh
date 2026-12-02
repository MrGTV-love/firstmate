#!/usr/bin/env bash
# Throwaway live driver: runs the real bin/fm-pr-merge.sh against disposable
# homes. Only the forge CLI (gh) is a stub. Usage: drive-merge-owner.sh <worktree>
W=$1
SRC=$(mktemp -d "${TMPDIR:-/tmp}/fm-drive-merge.XXXXXX")
sed -e '/^pr_merge_test_cases=/,$d' \
    -e "s#\$(dirname \"\${BASH_SOURCE\[0\]}\")#$W/tests#g" \
    "$W/tests/fm-pr-merge-designated-owner.test.sh" > "$SRC/funcs.sh"
# shellcheck disable=SC1090
. "$SRC/funcs.sh"
url=https://github.com/example/repo/pull/9

show() {  # <label> <case-dir> <rc>
  printf -- '--- %s\n    exit code: %s\n' "$1" "$3"
  sed 's/^/    stderr: /' "$2/stderr"
  printf '    forge merge calls so far: %s\n' "$(n=$(grep -c "pr merge " "$2/gh.log" 2>/dev/null); echo "${n:-0}")"
}
new_main() {  # <name> -> case dir; Main home at <case>/wt with maintainer role
  local c m
  c=$(make_case "$1"); m="$c/wt"
  git -C "$m" remote add origin https://github.com/Example/Repo.git
  mkdir -p "$m/state" "$m/config" "$m/data"
  fm_test_tasks_toml "$m/.tasks.toml"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$m/data/backlog.md"
  printf 'maintainer %s\n' github.com/example/repo > "$m/config/firstmate-role"
  printf '%s\n' "$c"
}
meta() {  # <home> <main>
  fm_write_meta "$1/state/task-x1.meta" "window=fm-task-x1" "worktree=$2" "project=$2" \
    'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes'
}
merge_from() {  # <case> <home>
  local rc=0
  FM_TEST_CODE_ROOT="$2" FM_TEST_HOME="$2" FM_TEST_STATE="$2/state" \
    run_pr_merge "$1" task-x1 "$url" > "$1/stdout" 2> "$1/stderr" || rc=$?
  return $rc
}

echo "== S1: no config/firstmate-merge-owner -> Main lands as before"
c=$(new_main s1); m="$c/wt"; add_gh_mocks "$c" "$(git -C "$m" rev-parse HEAD)"; meta "$m" "$m"
rc=0; merge_from "$c" "$m" || rc=$?; show "Main merges" "$c" "$rc"
echo "    Main meta pr= line: $(grep '^pr=' "$m/state/task-x1.meta")"

echo "== S2: owner file names fm-machinery"
c=$(new_main s2); m="$c/wt"
sm=$(setup_designated_secondmate "$c" "$m" fm-machinery)
other=$(setup_designated_secondmate "$c" "$m" fm-other)
add_gh_mocks "$c" "$(git -C "$m" rev-parse HEAD)"
mr=$(cd "$m" && pwd -P)
printf '# single owner\nfm-machinery\n' > "$m/config/firstmate-merge-owner"
meta "$m" "$m"; meta "$other" "$m"; meta "$sm" "$m"
rc=0; merge_from "$c" "$m" || rc=$?; show "Main tries to merge" "$c" "$rc"
rc=0; merge_from "$c" "$other" || rc=$?; show "sibling fm-other tries to merge" "$c" "$rc"
cat > "$c/record-lock" <<SH
#!/usr/bin/env bash
if [ -e "$mr/state/.firstmate-landing.lock" ] || [ -L "$mr/state/.firstmate-landing.lock" ]; then echo held; else echo free; fi > "$c/root-lock-at-merge"
SH
chmod +x "$c/record-lock"
rc=0; FM_TEST_AWAY_MUTATE_AT_MERGE="$c/record-lock" merge_from "$c" "$sm" || rc=$?
show "designated fm-machinery merges" "$c" "$rc"
echo "    Main root landing lock while forge merge ran: $(cat "$c/root-lock-at-merge" 2>/dev/null)"
echo "    Main root landing lock after: $([ -e "$m/state/.firstmate-landing.lock" ] && echo present || echo released)"
echo "    forge merge call: $(grep 'pr merge ' "$c/gh.log")"
echo "    fm-machinery meta pr= line: $(grep '^pr=' "$sm/state/task-x1.meta")"

echo "== S3: adversarial owner files (each must refuse, no forge merge)"
adv() {  # <name> <label> ; body sets up after base
  c=$(new_main "$1"); m="$c/wt"
  sm=$(setup_designated_secondmate "$c" "$m" fm-machinery)
  add_gh_mocks "$c" "$(git -C "$m" rev-parse HEAD)"
  printf 'fm-machinery\n' > "$m/config/firstmate-merge-owner"
  meta "$m" "$m"; meta "$sm" "$m"
}
adv s3a; printf '\n# tampered\n' >> "$sm/config/firstmate-role"
rc=0; merge_from "$c" "$sm" || rc=$?; show "role file changed after receipt (stale receipt)" "$c" "$rc"

adv s3b; printf 'not-a-receipt\n' > "$sm/config/.fm-inherit-firstmate-role.generation"
rc=0; merge_from "$c" "$sm" || rc=$?; show "garbage receipt" "$c" "$rc"

adv s3c; rm -f "$sm/config/.fm-inherit-firstmate-role.generation"
rc=0; merge_from "$c" "$sm" || rc=$?; show "receipt missing" "$c" "$rc"

adv s3d
grep -v '^- fm-machinery ' "$m/data/secondmates.md" > "$c/reg" ; cat "$c/reg" > "$m/data/secondmates.md"
printf -- '- fm-machinery - Remote owner (host: far.example; root: /srv/fm; home: /srv/fm/home; scope: Firstmate PRs; projects: ; added 2026-12-01)\n' >> "$m/data/secondmates.md"
rc=0; merge_from "$c" "$sm" || rc=$?; show "owner is a remote secondmate (from its home)" "$c" "$rc"
rc=0; merge_from "$c" "$m" || rc=$?; show "owner is a remote secondmate (from Main)" "$c" "$rc"

adv s3e; printf 'fm-ghost\n' > "$m/config/firstmate-merge-owner"
rc=0; merge_from "$c" "$m" || rc=$?; show "owner not in registry" "$c" "$rc"

adv s3f; printf 'fm-machinery\nmain\n' > "$m/config/firstmate-merge-owner"
rc=0; merge_from "$c" "$sm" || rc=$?; show "two owners named" "$c" "$rc"

adv s3g; rm -f "$m/config/firstmate-merge-owner"; ln -s /etc/hosts "$m/config/firstmate-merge-owner"
rc=0; merge_from "$c" "$m" || rc=$?; show "owner file is a symlink" "$c" "$rc"

adv s3h; printf 'main\n' > "$m/config/firstmate-merge-owner"
rc=0; merge_from "$c" "$sm" || rc=$?; show "owner file says main; secondmate tries" "$c" "$rc"
rc=0; merge_from "$c" "$m" || rc=$?; show "owner file says main; Main merges" "$c" "$rc"

echo "== S4: data/landing-train.txt order (PR 8 before PR 9)"
c=$(setup_train_case s4 https://github.com/example/repo/pull/8 https://github.com/Example/Repo/pull/9)
echo "    train file:"; sed 's/^/      /' "$c/wt/data/landing-train.txt"
for st in OPEN CLOSED MERGED; do
  printf '%s\n' "$st" > "$c/pred-state"
  rc=0; run_train_merge "$c" "$url" || rc=$?; show "predecessor PR 8 is $st" "$c" "$rc"
  echo "    landing lock after: $([ -e "$c/wt/state/.firstmate-landing.lock" ] && echo present || echo released)"
done
c=$(setup_train_case s4b "$url" 'not a url')
rc=0; run_train_merge "$c" "$url" || rc=$?; show "malformed line later in train" "$c" "$rc"
rm -rf "$SRC"
