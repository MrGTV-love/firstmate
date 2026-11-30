#!/usr/bin/env bash
# Live drive of `bin/fm-control.sh <task> rerecord-branch` against a disposable
# lab FM_HOME (bin/fm-lab-home.sh) with real git repos, real linked worktrees,
# and this session holding the lab's session lock. No fakes on PATH.
# Usage: live-drive.sh <repo-root>
set -u
REPO=$1
CONTROL=$REPO/bin/fm-control.sh
eval "$("$REPO/bin/fm-lab-home.sh" env 2>/dev/null)"
LAB=$FM_HOME
export HOME="$LAB/user-home"
mkdir -p "$HOME"
git config --global user.name lab
git config --global user.email lab@example.invalid
git config --global init.defaultBranch main
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-rb-work.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
ANCHOR=$(bash -c ". '$REPO/bin/fm-session-lock-lib.sh'; fm_session_lock_anchor_pid")
printf '%s\n' "$ANCHOR" > "$LAB/state/.lock"
echo "# lab FM_HOME=$LAB  work=$WORK  session-lock anchor pid=$ANCHOR"

SEQ=0
# setup <id> [kind]: project repo, linked worktree on fm/<id>-a with a commit,
# then a new branch fm/<id>-b (descendant) checked out in that worktree.
setup() {
  local id=$1 kind=${2:-ship}
  SEQ=$((SEQ + 1))
  ID=$id
  P=$WORK/$id/proj
  C=$WORK/$id/copy
  OLD=fm/$id-a
  NEW=fm/$id-b
  mkdir -p "$P"
  git -C "$P" init -q
  printf 'ignored.log\n' > "$P/.gitignore"
  printf 'base\n' > "$P/README"
  git -C "$P" add . && git -C "$P" commit -qm base
  git -C "$P" worktree add -q -b "$OLD" "$C"
  printf 'work\n' > "$C/work.txt"
  git -C "$C" add work.txt && git -C "$C" commit -qm 'old branch work'
  git -C "$C" checkout -qb "$NEW"
  git -C "$C" commit -q --allow-empty -m 'new branch work'
  mkdir -p "$LAB/data/$id"
  printf '%s\n' "# Task" "## Captain's intent" "Live drive for $id." "" "# Definition of done" \
    "Delivery contract: mode=no-mistakes" "Ship branch: $OLD" "" \
    "Commit on your branch \`$OLD\` and append \`done $id: ready in branch $OLD\`." > "$LAB/data/$id/brief.md"
  printf '%s\n' "window=fmses:fm-$id" "endpoint_task_id=$id" "worktree=$C" "project=$P" \
    "harness=claude" "kind=$kind" "mode=no-mistakes" "yolo=off" "branch=$OLD" \
    "tasktmp=/tmp/fm-$id" "model=default" "effort=default" "spawn_gen=s1.1.1" > "$LAB/state/$id.meta"
}

snap() {
  cp "$LAB/state/$ID.meta" "$WORK/$ID/prior.meta"
  cp "$LAB/data/$ID/brief.md" "$WORK/$ID/prior.brief"
  { git -C "$P" for-each-ref --format='%(refname) %(objectname)'; git -C "$P" worktree list --porcelain;
    git -C "$C" status --porcelain=v1 --untracked-files=all --ignored; } > "$WORK/$ID/prior.git"
}

run() {  # [env assignments via `env`] args...
  echo "\$ fm-control.sh $ID rerecord-branch $*"
  RC=0
  OUT=$(env -u FM_TASK_ID -u FM_SUPERVISION_ACTOR FM_HOME="$LAB" "$CONTROL" "$ID" rerecord-branch "$@" 2>&1) || RC=$?
  printf '%s\n' "$OUT" | sed 's/^/  | /'
  echo "  exit=$RC"
}

unchanged() {
  local ok=1
  cmp -s "$WORK/$ID/prior.meta" "$LAB/state/$ID.meta" || { echo "  !! meta changed"; ok=0; }
  cmp -s "$WORK/$ID/prior.brief" "$LAB/data/$ID/brief.md" || { echo "  !! brief changed"; ok=0; }
  { git -C "$P" for-each-ref --format='%(refname) %(objectname)'; git -C "$P" worktree list --porcelain;
    git -C "$C" status --porcelain=v1 --untracked-files=all --ignored; } > "$WORK/$ID/after.git"
  cmp -s "$WORK/$ID/prior.git" "$WORK/$ID/after.git" || { echo "  !! git state changed"; ok=0; }
  [ "$ok" = 1 ] && echo "  => meta, brief and git state byte-identical"
}

git_unchanged() {
  { git -C "$P" for-each-ref --format='%(refname) %(objectname)'; git -C "$P" worktree list --porcelain;
    git -C "$C" status --porcelain=v1 --untracked-files=all --ignored; } > "$WORK/$ID/after.git"
  if cmp -s "$WORK/$ID/prior.git" "$WORK/$ID/after.git"; then echo "  => git refs, worktrees, status unchanged"; else echo "  !! git state changed"; fi
}

show_diff() {
  echo "  --- meta diff (prior -> now)"
  diff "$WORK/$ID/prior.meta" "$LAB/state/$ID.meta" | sed 's/^/  /'
  echo "  --- brief diff (prior -> now)"
  diff "$WORK/$ID/prior.brief" "$LAB/data/$ID/brief.md" | sed 's/^/  /'
}

section() { echo; echo "================ $* ================"; }

section "S1 success: copy on descendant branch"
setup s1
snap; run; show_diff; git_unchanged
echo "  --- newest brief (what a relaunch reads)"; sed 's/^/  > /' "$LAB/data/$ID/brief.md"
echo "  Ship branch lines: $(grep -c '^Ship branch: ' "$LAB/data/$ID/brief.md") -> $(grep '^Ship branch: ' "$LAB/data/$ID/brief.md")"

section "S2 idempotent rerun: already recorded, no second note"
snap; run; unchanged
echo "  re-record notes in brief: $(grep -c '^## Branch re-record' "$LAB/data/$ID/brief.md")"

section "S3 divergent branch without drop words refuses"
setup s3
git -C "$C" reset -q --hard "$OLD^"; git -C "$C" commit -q --allow-empty -m divergent
snap; run; unchanged

section "S4 divergent + bare-token drop words succeeds and retains exact bytes"
printf 'Captain: drop %s and keep %s as recorded.\n' "$OLD" "$NEW" > "$WORK/$ID/words.txt"
snap; run --drop-file "$WORK/$ID/words.txt"; show_diff; git_unchanged
for f in "$LAB/data/$ID"/branch-rerecord-drop.*; do
  cmp -s "$f" "$WORK/$ID/words.txt" && echo "  => retained $(basename "$f") is byte-identical to the supplied words"
done

section "S5 divergent + backtick-token drop words succeeds"
setup s5
git -C "$C" reset -q --hard "$OLD^"; git -C "$C" commit -q --allow-empty -m divergent
printf 'Approved: drop `%s` for `%s` as recorded\n' "$OLD" "$NEW" > "$WORK/$ID/words.txt"
echo "  words file: $(cat "$WORK/$ID/words.txt")"
snap; run --drop-file "$WORK/$ID/words.txt"; show_diff
ls "$LAB/data/$ID" | sed 's/^/  data: /'
printf 'Approved: drop `%s` for `%s`.\n' "$OLD" "$NEW" > "$WORK/$ID/w2.txt"
echo "  (control) same words with a period attached to the second name: $(cat "$WORK/$ID/w2.txt")"
setup s5c; git -C "$C" reset -q --hard "$OLD^"; git -C "$C" commit -q --allow-empty -m divergent
printf 'Approved: drop `%s` for `%s`.\n' "$OLD" "$NEW" > "$WORK/$ID/w2.txt"
snap; run --drop-file "$WORK/$ID/w2.txt"; unchanged

section "S6 drop words that do not cover the gap refuse"
setup s6
git -C "$C" reset -q --hard "$OLD^"; git -C "$C" commit -q --allow-empty -m divergent
w=$WORK/$ID/w.txt
for words in "hello" "drop $OLD only" "drop fm/s6 and fm/s6-b-x" "drop \"$OLD\" and \"$NEW\"" "drop '$OLD' and '$NEW'" "drop $OLD, keep $NEW." "drop ($OLD) for $NEW"; do
  printf '%s\n' "$words" > "$w"; echo "  words file: $words"
  snap; run --drop-file "$w"; unchanged
done
echo "  retained word files: $(ls "$LAB/data/$ID" | grep -c branch-rerecord-drop || true)"

section "S7 bad drop files refuse"
rm -f "$w"; snap; run --drop-file "$w"; unchanged
: > "$w"; snap; run --drop-file "$w"; unchanged
printf '  \n\t\n' > "$w"; snap; run --drop-file "$w"; unchanged
printf 'drop %s for %s\n' "$OLD" "$NEW" > "$WORK/$ID/real.txt"; rm -f "$w"; ln -s "$WORK/$ID/real.txt" "$w"
snap; run --drop-file "$w"; unchanged; rm -f "$w"
{ printf 'drop %s for %s ' "$OLD" "$NEW"; head -c 8200 /dev/zero | tr '\0' x; } > "$w"; snap; run --drop-file "$w"; unchanged
printf 'drop %s for %s\0\n' "$OLD" "$NEW" > "$w"; snap; run --drop-file "$w"; unchanged

section "S8 absent old ref refuses even with drop words; recreate it and retry"
setup s8
OLD_HEAD=$(git -C "$C" rev-parse "$OLD")
git -C "$P" branch -D -q "$OLD"
printf 'drop %s for %s\n' "$OLD" "$NEW" > "$WORK/$ID/words.txt"
snap; run --drop-file "$WORK/$ID/words.txt"; unchanged
echo "  retained word files: $(ls "$LAB/data/$ID" | grep -c branch-rerecord-drop || true)"
echo "\$ git branch $OLD $OLD_HEAD"; git -C "$P" branch "$OLD" "$OLD_HEAD"
snap; run; show_diff

section "S9 dirty copy refuses (tracked, staged, untracked), drop words do not waive"
setup s9
printf 'edit\n' >> "$C/work.txt"; snap; run; unchanged
printf 'drop %s for %s\n' "$OLD" "$NEW" > "$WORK/$ID/words.txt"; snap; run --drop-file "$WORK/$ID/words.txt"; unchanged
git -C "$C" add work.txt; snap; run; unchanged
git -C "$C" reset -q --hard
printf 'new\n' > "$C/untracked.txt"; snap; run; unchanged
rm -f "$C/untracked.txt"

section "S10 ignored file is not dirt: succeeds"
printf 'log\n' > "$C/ignored.log"; snap; run; show_diff

section "S11 foreign copies refuse: primary checkout, another task's worktree"
setup s11
sed -i '' "s#^worktree=.*#worktree=$P#" "$LAB/state/$ID.meta"
git -C "$P" checkout -q -b fm/s11-primary
snap; run; unchanged
git -C "$P" checkout -q main
sed -i '' "s#^worktree=.*#worktree=$C#" "$LAB/state/$ID.meta"
printf '%s\n' "kind=ship" "project=$P" "worktree=$C" "branch=$NEW" > "$LAB/state/peer.meta"
snap; run; unchanged
printf 'drop %s for %s\n' "$OLD" "$NEW" > "$WORK/$ID/words.txt"; snap; run --drop-file "$WORK/$ID/words.txt"; unchanged
rm -f "$LAB/state/peer.meta"

section "S12 detached HEAD and scout record refuse"
setup s12
git -C "$C" checkout -q --detach; snap; run; unchanged
setup s12b scout
snap; run; unchanged

section "S13 callers without authority refuse"
setup s13
snap
echo "\$ FM_TASK_ID=s13 fm-control.sh s13 rerecord-branch   (worker)"
RC=0; OUT=$(FM_TASK_ID=s13 FM_HOME="$LAB" "$CONTROL" s13 rerecord-branch 2>&1) || RC=$?; echo "  | $OUT"; echo "  exit=$RC"; unchanged
printf '1\n' > "$LAB/state/.lock"
echo "  (session lock now names pid 1, not this session)"; run; unchanged
printf '%s\n' "$ANCHOR" > "$LAB/state/.lock"
echo "\$ fm-control.sh s13 relaunch --drop-file x   (flag on another verb)"
RC=0; OUT=$(FM_HOME="$LAB" "$CONTROL" s13 relaunch --drop-file x 2>&1) || RC=$?; echo "  | $OUT"; echo "  exit=$RC"; unchanged

section "S14 tracked file mode change counts as dirt"
setup s14
chmod +x "$C/work.txt"; snap; run; unchanged
chmod -x "$C/work.txt"

section "S15 index flags that can hide changes refuse (assume-unchanged, skip-worktree)"
git -C "$C" update-index --assume-unchanged work.txt; snap; run; unchanged
git -C "$C" update-index --no-assume-unchanged work.txt
git -C "$C" update-index --skip-worktree work.txt; snap; run; unchanged
git -C "$C" update-index --no-skip-worktree work.txt

section "S16 second re-record B -> C leaves two notes; newest names only C"
snap; run; show_diff
git -C "$C" checkout -q -b fm/s14-c; git -C "$C" commit -q --allow-empty -m 'third branch work'
snap; run; show_diff
echo "  --- newest brief"; sed 's/^/  > /' "$LAB/data/$ID/brief.md"
echo "  Ship branch lines: $(grep -c '^Ship branch: ' "$LAB/data/$ID/brief.md") -> $(grep '^Ship branch: ' "$LAB/data/$ID/brief.md"); notes: $(grep -c '^## Branch re-record' "$LAB/data/$ID/brief.md"); last note line: $(grep 'This task.s branch is now' "$LAB/data/$ID/brief.md" | tail -n1)"

section "teardown"
TEARDOWN_LAB=$LAB
rm -rf "$WORK"
"$REPO/bin/fm-lab-home.sh" teardown "$TEARDOWN_LAB" && rm -rf "$TEARDOWN_LAB" && echo "lab home and work dir removed"
