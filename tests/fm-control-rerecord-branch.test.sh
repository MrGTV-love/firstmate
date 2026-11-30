#!/usr/bin/env bash
# The public rerecord-branch command over actual linked Git worktrees and ship records.
set -eu

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
CONTROL=${FM_RB_CONTROL:-$ROOT/bin/fm-control.sh}
TMP_ROOT=$(fm_test_tmproot fm-control-rerecord-branch)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
# shellcheck source=tests/fm-control-reassociate-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-reassociate-helpers.sh"

rb_fixture() {
  printf 'case: %s\n' "${1//-/_}"
  RB_DIR=$(new_case "$1" ship)
  RB_PROJECT=$RB_DIR/proj
  RB_COPY=$RB_DIR/old
  RB_META=$RB_DIR/home/state/ship.meta
  RB_BRIEF=$RB_DIR/home/data/ship/brief.md
  RB_DROP=$RB_DIR/words.txt
  RB_OLD=fm/ship
  RB_NEW=fm/next.v2
  RB_EXTRA_REPO=
  mkdir -p "$RB_DIR/user-home"
  git -C "$RB_COPY" checkout -qb "$RB_NEW"
  git -C "$RB_COPY" commit -q --allow-empty -m 'New branch work'
  printf 'not-a-branch=preserve    trailing space \r\nopaque=final bytes without LF' >> "$RB_META"
  printf '\nUnrelated paragraph mentioning %s.\n\nLast brief bytes, no LF' "$RB_OLD" >> "$RB_BRIEF"
  printf 'Recorded backlog row; do not mutate.\n' > "$RB_DIR/home/data/backlog.md"
  printf 'Unrelated endpoint state; do not remove.\n' > "$RB_DIR/home/state/ship.composer-dialog"
}

rb_git_state() {
  local -a repos=("$RB_PROJECT" "$RB_COPY")
  [ -z "${RB_EXTRA_REPO:-}" ] || repos+=("$RB_EXTRA_REPO")
  git -C "$RB_PROJECT" for-each-ref --format='%(refname) %(objectname) %(symref)'
  git -C "$RB_PROJECT" worktree list --porcelain
  git -C "$RB_COPY" for-each-ref --format='%(refname) %(objectname) %(symref)'
  GIT_OPTIONAL_LOCKS=0 copy_fingerprint "$RB_COPY"
  [ ! -f "$RB_COPY/.git" ] || cksum < "$RB_COPY/.git"
  [ -z "${RB_EXTRA_REPO:-}" ] || GIT_OPTIONAL_LOCKS=0 copy_fingerprint "$RB_EXTRA_REPO"
  python3 - "${repos[@]}" <<'PY'
import hashlib, os, pathlib, subprocess, sys
roots = set()
for path in sys.argv[1:]:
    gitdir = subprocess.check_output(['git', '-C', path, 'rev-parse', '--path-format=absolute', '--git-common-dir'])
    roots.add(pathlib.Path(os.fsdecode(gitdir.rstrip(b'\n'))))
for root in sorted(roots):
    for path in sorted(root.rglob('*')):
        if path.is_symlink():
            print(path, 'link', path.readlink())
        elif path.is_file():
            print(path, hashlib.sha256(path.read_bytes()).hexdigest())
PY
}

rb_snapshot() {
  cp "$RB_META" "$RB_DIR/prior.meta"
  cp "$RB_BRIEF" "$RB_DIR/prior.brief"
  cp "$RB_DIR/home/data/backlog.md" "$RB_DIR/prior.backlog"
  cp "$RB_DIR/home/state/ship.composer-dialog" "$RB_DIR/prior.dialog"
  if [ -e "$RB_DIR/home/state/peer.meta" ] && [ -r "$RB_DIR/home/state/peer.meta" ]; then
    cp "$RB_DIR/home/state/peer.meta" "$RB_DIR/prior.peer"
  fi
  rb_git_state > "$RB_DIR/prior.git"
}

rb_no_runtime_effect() {
  cmp -s "$RB_DIR/prior.backlog" "$RB_DIR/home/data/backlog.md" || fail 'backlog changed'
  cmp -s "$RB_DIR/prior.dialog" "$RB_DIR/home/state/ship.composer-dialog" || fail 'endpoint record changed'
  [ ! -s "$RB_DIR/fake/endpoint-calls" ] || fail 'the endpoint was contacted'
  if [ -f "$RB_DIR/prior.peer" ]; then
    cmp -s "$RB_DIR/prior.peer" "$RB_DIR/home/state/peer.meta" || fail 'another task record changed'
  fi
}

rb_no_external_effect() {
  local expected=${1:-$RB_DIR/prior.git}
  rb_no_runtime_effect
  rb_git_state > "$RB_DIR/after.git"
  diff -u "$expected" "$RB_DIR/after.git" || fail 'a Git ref, worktree registration, file, or index changed'
}

rb_pair_unchanged() {
  cmp -s "$RB_DIR/prior.meta" "$RB_META" || fail 'refusal changed the task record'
  cmp -s "$RB_DIR/prior.brief" "$RB_BRIEF" || fail 'refusal changed the brief'
}

rb_words_count() {
  local f count=0
  for f in "$RB_DIR/home/data/ship"/branch-rerecord-drop.*; do
    [ -f "$f" ] || continue
    count=$((count + 1))
  done
  printf '%s\n' "$count"
}

rb_no_words() { [ "$(rb_words_count)" = 0 ] || fail 'unexpected retained drop words'; }

rb_run() {
  RB_RC=0
  RB_OUT=$(run_control "$RB_DIR" ship rerecord-branch "$@") || RB_RC=$?
}

rb_expect_refusal() {
  [ "$RB_RC" = 1 ] || fail "expected refusal, got exit $RB_RC: $RB_OUT"
  assert_contains "$RB_OUT" "$1" 'refusal must name the missing proof'
  rb_pair_unchanged
  rb_no_runtime_effect
}

rb_refuse() {
  local reason=$1
  shift
  rb_snapshot
  rb_run "$@"
  rb_expect_refusal "$reason"
  rb_no_external_effect
  rb_no_words
  pass "$reason; meta, brief, Git, backlog and endpoint unchanged"
}

rb_assert_success() {
  [ "$RB_RC" = 0 ] || fail "expected success, got exit $RB_RC: $RB_OUT"
  assert_contains "$RB_OUT" "$RB_OLD" 'success must name the former branch'
  assert_contains "$RB_OUT" "$RB_NEW" 'success must name the current branch'
  case "$RB_OUT" in *$'\n'*) fail "expected a one-line outcome: $RB_OUT" ;; esac
  python3 - "$RB_DIR" "$RB_META" "$RB_BRIEF" "$RB_OLD" "$RB_NEW" <<'PY' || fail 'publication differs from the two exact line replacements'
from pathlib import Path
import re, sys
root, meta, brief, old, new = sys.argv[1:]
for target, before, prefix in [(meta, 'prior.meta', b'branch='), (brief, 'prior.brief', b'Ship branch: ')]:
    prior = (Path(root) / before).read_bytes()
    old_line = re.compile(b'^' + re.escape(prefix + old.encode()) + rb'\r?$', re.M)
    expected, matches = old_line.subn(lambda _: prefix + new.encode(), prior)
    assert matches == 1, prior
    assert Path(target).read_bytes() == expected, target
PY
  rb_no_external_effect
}

rb_success() {
  rb_snapshot
  rb_run "$@"
  rb_assert_success
}

rb_diverge() {
  git -C "$RB_COPY" reset -q --hard "$RB_OLD^"
  git -C "$RB_COPY" commit -q --allow-empty -m 'Divergent branch work'
}

rb_replace_copy() {
  RB_COPY=$1
  awk -v copy="$RB_COPY" '/^worktree=/ { $0="worktree=" copy } {print}' "$RB_META" > "$RB_DIR/fixture.meta"
  mv "$RB_DIR/fixture.meta" "$RB_META"
}

rb_peer() {
  fm_write_meta "$RB_DIR/home/state/peer.meta" kind=ship "project=$RB_PROJECT" "worktree=$1" "branch=$RB_NEW"
}

rb_foreign() {
  local foreign=$RB_DIR/peer
  git -C "$RB_PROJECT" worktree add -qb fm/peer "$foreign" "$RB_NEW"
  rb_replace_copy "$foreign"
  RB_NEW=fm/peer
  rb_peer "$foreign"
}

rb_slot() {
  local slot
  RB_NEW=fm/slot-next
  slot=$(add_pool_slot "$RB_DIR" 1 "$RB_NEW")
  git -C "$slot" merge -q --ff-only "$RB_OLD"
  rb_replace_copy "$slot"
}

rb_mark_record_current() {
  awk -v branch="$RB_NEW" '/^branch=/ { $0="branch=" branch } {print}' "$RB_META" > "$RB_DIR/fixture.meta"
  mv "$RB_DIR/fixture.meta" "$RB_META"
  if [ "${1:-}" != meta-only ]; then
    awk -v branch="$RB_NEW" '/^Ship branch: / { $0="Ship branch: " branch } {print}' "$RB_BRIEF" > "$RB_DIR/fixture.brief"
    mv "$RB_DIR/fixture.brief" "$RB_BRIEF"
  fi
}

rb_valid_drop() { printf "Approved: drop the old \`%s\` in favor of \"%s\".\n\n" "$RB_OLD" "$RB_NEW" > "$RB_DROP"; }

rb_git_fault() {
  export RB_REAL_GIT RB_GIT_FAULT=$1
  RB_REAL_GIT=$(command -v git)
  cat > "$RB_DIR/fakebin/git" <<'SH'
#!/usr/bin/env bash
for arg; do
  if [ "$arg" = "$RB_GIT_FAULT" ]; then exit 129; fi
done
exec "$RB_REAL_GIT" "$@"
SH
  chmod +x "$RB_DIR/fakebin/git"
}

rb_mv_fault() {
  export RB_FAULT=$1 RB_META RB_BRIEF RB_COPY RB_PROJECT RB_DIR RB_OLD RB_DROP
  export -f rb_git_state copy_fingerprint
  cat > "$RB_DIR/fakebin/mv" <<'SH'
#!/usr/bin/env bash
set -eu
for target; do :; done
if [ ! -e "$RB_DIR/fault-ran" ]; then
  case "$RB_FAULT:$target" in
    before-brief:"$RB_BRIEF")
      : > "$RB_DIR/fault-ran"
      exit 1
      ;;
    after-brief:"$RB_BRIEF")
      /bin/mv "$@"
      : > "$RB_DIR/fault-ran"
      exit 1
      ;;
    rollback-fails:"$RB_META")
      : > "$RB_DIR/fault-ran"
      exit 1
      ;;
    before-meta:"$RB_META")
      : > "$RB_DIR/fault-ran"
      exit 1
      ;;
    after-meta:"$RB_META")
      /bin/mv "$@"
      : > "$RB_DIR/fault-ran"
      exit 1
      ;;
    branch-moved:"$RB_BRIEF")
      /bin/mv "$@"
      git -C "$RB_COPY" checkout -q fm/drift
      rb_git_state > "$RB_DIR/injected.git"
      : > "$RB_DIR/fault-ran"
      exit 0
      ;;
    old-ref-moved:"$RB_META")
      /bin/mv "$@"
      git -C "$RB_COPY" update-ref "refs/heads/$RB_OLD" refs/heads/fm/drift
      rb_git_state > "$RB_DIR/injected.git"
      : > "$RB_DIR/fault-ran"
      exit 0
      ;;
    late-dirt:"$RB_BRIEF"|final-dirt:"$RB_META")
      /bin/mv "$@"
      printf 'late dirt\n' > "$RB_COPY/late.txt"
      rb_git_state > "$RB_DIR/injected.git"
      : > "$RB_DIR/fault-ran"
      exit 0
      ;;
    late-owner:"$RB_BRIEF"|final-owner:"$RB_META")
      /bin/mv "$@"
      printf 'kind=ship\nworktree=%s\n' "$RB_COPY" > "$RB_DIR/home/state/peer.meta"
      rb_git_state > "$RB_DIR/injected.git"
      : > "$RB_DIR/fault-ran"
      exit 0
      ;;
    late-head:"$RB_META")
      /bin/mv "$@"
      git -C "$RB_COPY" commit -q --allow-empty -m 'Late commit'
      rb_git_state > "$RB_DIR/injected.git"
      : > "$RB_DIR/fault-ran"
      exit 0
      ;;
    late-branch:"$RB_META")
      /bin/mv "$@"
      git -C "$RB_COPY" checkout -q fm/drift
      rb_git_state > "$RB_DIR/injected.git"
      : > "$RB_DIR/fault-ran"
      exit 0
      ;;
    words-source-changed:"${RB_BRIEF%/*}"/branch-rerecord-drop.*)
      printf 'unrelated words\n' > "$RB_DROP"
      : > "$RB_DIR/fault-ran"
      ;;
    brief-changed-before-publish:"${RB_BRIEF%/*}"/branch-rerecord-drop.*)
      printf '\nConcurrent brief edit.\n' >> "$RB_BRIEF"
      : > "$RB_DIR/fault-ran"
      ;;
    retain-fails:"${RB_BRIEF%/*}"/branch-rerecord-drop.*)
      : > "$RB_DIR/fault-ran"
      exit 1
      ;;
    retain-precedes-meta:"$RB_META")
      for retained in "${RB_BRIEF%/*}"/branch-rerecord-drop.*; do
        if cmp -s "$retained" "$RB_DROP"; then : > "$RB_DIR/fault-ran"; break; fi
      done
      ;;
  esac
elif [ "$RB_FAULT" = rollback-fails ] && [ "$target" = "$RB_BRIEF" ]; then
  exit 1
fi
exec /bin/mv "$@"
SH
  chmod +x "$RB_DIR/fakebin/mv"
}

rb_fault_ran() { [ -e "$RB_DIR/fault-ran" ] || fail 'the named publication fault did not run'; }

rb_drop_check() {
  [ "$(rb_words_count)" = 1 ] || fail 'expected exactly one retained words file'
  local f
  for f in "$RB_DIR/home/data/ship"/branch-rerecord-drop.*; do
    if [ -L "$f" ] || ! cmp -s "$f" "$RB_DROP"; then fail 'retained words differ from the supplied bytes'; fi
  done
}

test_descendant() {
  rb_fixture descendant
  rb_peer "$RB_DIR/missing-peer-copy"
  rb_success
  rb_no_words
  pass 'descendant changed exactly two branch lines without other effects'
}

test_no_op() {
  rb_fixture no-op
  rb_success
  ln "$RB_META" "$RB_DIR/already.meta"
  ln "$RB_BRIEF" "$RB_DIR/already.brief"
  rb_snapshot
  rb_run
  [ "$RB_RC" = 0 ] || fail "second invocation exited $RB_RC: $RB_OUT"
  assert_contains "$RB_OUT" 'already recorded' 'no-op outcome'
  [ "$RB_META" -ef "$RB_DIR/already.meta" ] && [ "$RB_BRIEF" -ef "$RB_DIR/already.brief" ] || fail 'idempotent run replaced a file'
  rb_pair_unchanged
  rb_no_external_effect
  rb_no_words
  pass 'second invocation changed nothing'
}

test_foreign() { rb_fixture foreign; rb_foreign; rb_refuse 'own worktree'; }
test_primary() {
  rb_fixture primary
  git -C "$RB_PROJECT" merge -q --ff-only "$RB_OLD"
  rb_replace_copy "$RB_PROJECT"
  rb_refuse 'project checkout'
}
test_shared_slot() { rb_fixture shared-slot; rb_slot; rb_peer "$(dirname "$RB_COPY")"; rb_refuse 'own worktree'; }
test_foreign_claim() {
  rb_fixture foreign-claim
  rb_slot
  printf 'task=peer\nhome=%s\n' "$RB_DIR/home" > "$(dirname "$RB_COPY")/.fm-slot-owner"
  rb_refuse 'claimed by task peer'
}
test_same_id_foreign_home() {
  rb_fixture same-id-foreign-home
  rb_slot
  mkdir "$RB_DIR/other-home"
  printf 'task=ship\nhome=%s\n' "$RB_DIR/other-home" > "$(dirname "$RB_COPY")/.fm-slot-owner"
  rb_refuse 'another home'
}
test_peer_unreadable() (
  rb_fixture peer-unreadable
  rb_peer "$RB_COPY"
  chmod 000 "$RB_DIR/home/state/peer.meta"
  if [ -r "$RB_DIR/home/state/peer.meta" ]; then
    export RB_DIR BASH_ENV="$RB_DIR/unreadable-peer.sh"
    cat > "$BASH_ENV" <<'SH'
function [ {
  if [[ "$#" = 3 && "$1" = -r && "$2" = "$RB_DIR/home/state/peer.meta" ]]; then return 1; fi
  builtin [ "$@"
}
SH
  fi
  rb_refuse 'could not be read'
)
test_other_repository() {
  rb_fixture other-repository
  fm_git_worktree "$RB_DIR/unrelated" "$RB_DIR/unrelated-copy" "$RB_NEW"
  git -C "$RB_DIR/unrelated" branch "$RB_OLD"
  rb_replace_copy "$RB_DIR/unrelated-copy"
  rb_refuse 'repository'
}
test_matching_foreign() { rb_fixture matching-foreign; rb_foreign; rb_mark_record_current; rb_refuse 'own worktree'; }
test_drop_foreign() { rb_fixture drop-foreign; rb_diverge; rb_foreign; rb_valid_drop; rb_refuse 'own worktree' --drop-file "$RB_DROP"; }

test_tracked() { rb_fixture tracked; printf 'edit\n' >> "$RB_COPY/work.txt"; rb_refuse 'work.txt'; }
test_staged() { rb_fixture staged; printf 'edit\n' >> "$RB_COPY/work.txt"; git -C "$RB_COPY" add work.txt; rb_refuse 'work.txt'; }
test_untracked() { rb_fixture untracked; printf 'new\n' > "$RB_COPY/untracked.txt"; rb_refuse 'untracked.txt'; }
test_hidden_index() {
  rb_fixture hidden-index
  git -C "$RB_COPY" update-index --assume-unchanged work.txt
  printf 'hidden edit\n' >> "$RB_COPY/work.txt"
  [ -z "$(git -C "$RB_COPY" status --porcelain)" ] || fail 'the index flag did not conceal the change'
  rb_refuse 'index'
}
test_status_unreadable() (
  rb_fixture status-unreadable
  rb_git_fault status
  rb_refuse 'clean'
)
test_inherited_index() (
  rb_fixture inherited-index
  cp "$(git -C "$RB_COPY" rev-parse --path-format=absolute --git-path index)" "$RB_DIR/clean.index"
  printf 'staged only\n' >> "$RB_COPY/work.txt"
  git -C "$RB_COPY" add work.txt
  git -C "$RB_COPY" show HEAD:work.txt > "$RB_COPY/work.txt"
  [ -z "$(GIT_INDEX_FILE="$RB_DIR/clean.index" git -C "$RB_COPY" status --porcelain)" ] || fail 'alternate index does not hide dirt'
  rb_snapshot
  GIT_INDEX_FILE="$RB_DIR/clean.index" rb_run
  rb_expect_refusal 'work.txt'
  rb_no_external_effect
  rb_no_words
  pass 'alternate index does not mask staged dirt in the real copy'
)
test_ignored() {
  rb_fixture ignored
  printf 'ignored.txt\n' >> "$(git -C "$RB_COPY" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'ignored bytes\n' > "$RB_COPY/ignored.txt"
  rb_success
  rb_no_words
  pass 'ignored-only content did not prevent branch re-recording'
}
test_matching_dirty() { rb_fixture matching-dirty; rb_mark_record_current; printf 'edit\n' >> "$RB_COPY/work.txt"; rb_refuse 'work.txt'; }
test_drop_dirty() { rb_fixture drop-dirty; rb_diverge; rb_valid_drop; printf 'dirt\n' > "$RB_COPY/dirt.txt"; rb_refuse 'dirt.txt' --drop-file "$RB_DROP"; }

test_divergent() { rb_fixture divergent; rb_diverge; rb_refuse 'not an ancestor'; }
test_absent_old_ref() {
  rb_fixture absent-old-ref
  git -C "$RB_COPY" branch -D "$RB_OLD" >/dev/null
  git -C "$RB_COPY" tag "refs/heads/$RB_OLD" HEAD^
  rb_valid_drop
  rb_refuse 'old branch' --drop-file "$RB_DROP"
}
test_unreadable_ancestry() (
  rb_fixture unreadable-ancestry
  rb_valid_drop
  rb_git_fault merge-base
  rb_refuse 'ancestry' --drop-file "$RB_DROP"
)
test_detached() { rb_fixture detached; git -C "$RB_COPY" checkout -q --detach; rb_refuse 'detached HEAD'; }
test_scout() {
  rb_fixture scout
  awk '/^kind=/ { $0="kind=scout" } {print}' "$RB_META" > "$RB_DIR/fixture.meta"
  mv "$RB_DIR/fixture.meta" "$RB_META"
  rb_refuse 'ship task'
}
test_remote() { rb_fixture remote; printf '\nremote_host=not-local\n' >> "$RB_META"; rb_refuse 'local'; }
test_worker() { rb_fixture worker; FM_FAKE_TASK_ID=a-worker rb_refuse 'workers cannot'; }
test_bad_branch_option() { rb_fixture bad-branch-option; rb_refuse 'unexpected argument' --branch bogus; }

test_drop_accepted() {
  rb_fixture drop-accepted
  rb_diverge
  rb_valid_drop
  rb_success --drop-file "$RB_DROP"
  rb_drop_check
  pass 'divergent old tip allowed only with the exact retained words'
}
test_drop_unused() {
  rb_fixture drop-unused
  rb_success --drop-file "$RB_DROP"
  rb_no_words
  pass 'proof of ancestry needed no evidence file and retained nothing extra'
}
rb_bad_drop() { rb_refuse 'drop file' --drop-file "$RB_DROP"; }
test_drop_missing() { rb_fixture drop-missing; rb_diverge; rb_bad_drop; }
test_drop_empty() { rb_fixture drop-empty; rb_diverge; : > "$RB_DROP"; rb_bad_drop; }
test_drop_whitespace() { rb_fixture drop-whitespace; rb_diverge; printf ' \t\n\r\n' > "$RB_DROP"; rb_bad_drop; }
test_drop_symlink() { rb_fixture drop-symlink; rb_diverge; rb_valid_drop; mv "$RB_DROP" "$RB_DROP.real"; ln -s "$RB_DROP.real" "$RB_DROP"; rb_bad_drop; }
test_drop_oversize() {
  rb_fixture drop-oversize
  rb_diverge
  rb_valid_drop
  printf '%8192s' x >> "$RB_DROP"
  rb_bad_drop
}
test_drop_nul() { rb_fixture drop-nul; rb_diverge; rb_valid_drop; printf '\000' >> "$RB_DROP"; rb_bad_drop; }
test_drop_neither() { rb_fixture drop-neither; rb_diverge; printf 'hello\n' > "$RB_DROP"; rb_refuse 'name both' --drop-file "$RB_DROP"; }
test_drop_one() { rb_fixture drop-one; rb_diverge; printf 'Drop %s.\n' "$RB_OLD" > "$RB_DROP"; rb_refuse 'name both' --drop-file "$RB_DROP"; }
test_drop_substrings() {
  rb_fixture drop-substrings
  rb_diverge
  printf 'Drop refs/heads/%s in favor of %s.extra.\n' "$RB_OLD" "$RB_NEW" > "$RB_DROP"
  rb_refuse 'name both' --drop-file "$RB_DROP"
}
test_retention_failure() (
  rb_fixture retention-failure
  rb_diverge
  rb_valid_drop
  rb_mv_fault retain-fails
  rb_refuse 'retain' --drop-file "$RB_DROP"
  rb_fault_ran
)
test_retention_before_publish() (
  rb_fixture retention-before-publish
  rb_diverge
  rb_valid_drop
  rb_mv_fault retain-precedes-meta
  rb_success --drop-file "$RB_DROP"
  rb_fault_ran
  rb_drop_check
  pass 'the exact audit bytes were already retained when metadata was published'
)

test_brief_mismatch() { rb_fixture brief-mismatch; printf '\nShip branch: unrelated\n' >> "$RB_BRIEF"; rb_refuse 'Ship branch'; }
rb_injected_publication_failure() (
  rb_fixture "$1"
  rb_mv_fault "$2"
  rb_refuse 'publication failed'
  rb_fault_ran
  rb_success
  pass 'the failed publication restored both files and a fresh attempt worked'
)
test_publish_failure() { rb_injected_publication_failure publish-failure before-meta; }
test_post_publish_failure() { rb_injected_publication_failure post-publish-failure after-meta; }
test_branch_moved() (
  rb_fixture branch-moved
  git -C "$RB_COPY" branch fm/drift
  rb_mv_fault branch-moved
  rb_snapshot
  rb_run
  rb_expect_refusal 'branch changed'
  rb_fault_ran
  rb_no_external_effect "$RB_DIR/injected.git"
  [ "$(git -C "$RB_COPY" branch --show-current)" = fm/drift ] || fail 'the external branch change was lost'
  rb_no_words
  pass 'a branch switch between brief and meta publication did not change either record'
)
test_old_ref_moved() (
  rb_fixture old-ref-moved
  git -C "$RB_COPY" branch fm/drift "$RB_OLD^"
  git -C "$RB_COPY" checkout -q fm/drift
  git -C "$RB_COPY" commit -q --allow-empty -m 'Unreachable old branch advancement'
  git -C "$RB_COPY" checkout -q "$RB_NEW"
  rb_mv_fault old-ref-moved
  rb_snapshot
  rb_run
  rb_expect_refusal 'old branch'
  rb_fault_ran
  rb_no_external_effect "$RB_DIR/injected.git"
  [ "$(git -C "$RB_COPY" branch --show-current)" = "$RB_NEW" ] || fail 'test did not preserve the branch name'
  [ "$(git -C "$RB_COPY" rev-parse "$RB_OLD")" = "$(git -C "$RB_COPY" rev-parse fm/drift)" ] || fail 'old branch ref was not advanced'
  rb_no_words
  pass 'old tip moved during publication without either branch name changing; prior pair restored'
)
test_lock_busy() {
  rb_fixture lock-busy
  local lock=$RB_DIR/home/state/.control-ship.lock
  mkdir "$lock"
  printf '%s\n' "$$" > "$lock/pid"
  rb_refuse 'another lifecycle action'
  [ "$(cat "$lock/pid")" = "$$" ] || fail 'other action lost control lock'
}

test_behind() { rb_fixture behind; git -C "$RB_COPY" reset -q --hard "$RB_OLD^"; rb_refuse 'not an ancestor'; }
test_tag_collision() {
  rb_fixture tag-collision
  git -C "$RB_COPY" tag "$RB_OLD" "refs/heads/$RB_OLD^"
  git -C "$RB_COPY" tag "$RB_NEW" "refs/heads/$RB_OLD^"
  rb_success
  rb_no_words
  pass 'same-named tags did not affect either branch proof'
}
test_noncommit_old_ref() {
  rb_fixture noncommit-old-ref
  git -C "$RB_COPY" rev-parse HEAD:README.md > "$RB_PROJECT/.git/refs/heads/$RB_OLD"
  rb_valid_drop
  rb_refuse 'old branch' --drop-file "$RB_DROP"
}
rb_add_false_parent() {
  local mode=$1 tip old replacement
  tip=$(git -C "$RB_COPY" rev-parse HEAD)
  old=$(git -C "$RB_COPY" rev-parse "$RB_OLD")
  if [ "$mode" = replace ]; then
    replacement=$(git -C "$RB_COPY" commit-tree 'HEAD^{tree}' -p "$old" -m 'False parent')
    git -C "$RB_COPY" replace "$tip" "$replacement"
  else
    printf '%s %s\n' "$tip" "$old" > "$RB_PROJECT/.git/info/grafts"
  fi
  git -C "$RB_COPY" merge-base --is-ancestor "$old" HEAD 2>/dev/null || fail 'fixture did not supply false ancestry'
}
test_replace_history() { rb_fixture replace-history; rb_diverge; rb_add_false_parent replace; rb_refuse 'not an ancestor'; }
test_graft_history() { rb_fixture graft-history; rb_diverge; rb_add_false_parent graft; rb_refuse 'not an ancestor'; }

test_brief_publish_failure() { rb_injected_publication_failure brief-publish-failure before-brief; }
test_brief_post_publish_failure() { rb_injected_publication_failure brief-post-publish-failure after-brief; }
test_rollback_failure() (
  rb_fixture rollback-failure
  rb_mv_fault rollback-fails
  rb_snapshot
  rb_run
  [ "$RB_RC" = 1 ] || fail "expected refusal, got exit $RB_RC: $RB_OUT"
  rb_fault_ran
  cmp -s "$RB_DIR/prior.meta" "$RB_META" || fail 'failed rollback changed the old record'
  rb_no_external_effect
  local recovered=0 f
  while IFS= read -r f; do
    case "$RB_OUT" in
      *"$f"*) if cmp -s "$RB_DIR/prior.brief" "$f"; then recovered=1; fi ;;
    esac
  done < <(find "${RB_BRIEF%/*}" -type f ! -name brief.md)
  [ "$recovered" = 1 ] || fail "no recoverable prior instructions named: $RB_OUT"
  pass 'failed restoration names the preserved prior instructions'
)
rb_late_refusal() (
  rb_fixture "$1"
  git -C "$RB_COPY" branch fm/drift
  rb_mv_fault "$1"
  rb_snapshot
  rb_run
  rb_expect_refusal "$2"
  rb_fault_ran
  rb_no_external_effect "$RB_DIR/injected.git"
  rb_no_words
  case "$1" in
    late-dirt|final-dirt) [ "$(cat "$RB_COPY/late.txt")" = 'late dirt' ] ;;
    late-owner|final-owner) grep -Fxq "worktree=$RB_COPY" "$RB_DIR/home/state/peer.meta" ;;
    late-head) [ "$(git -C "$RB_COPY" log -1 --format=%s)" = 'Late commit' ] ;;
    late-branch) [ "$(git -C "$RB_COPY" branch --show-current)" = fm/drift ] ;;
  esac || fail 'the external change was overwritten'
  pass "$1 preserved the external change and restored the record pair"
)
test_late_dirt() { rb_late_refusal late-dirt 'late.txt'; }
test_late_owner() { rb_late_refusal late-owner 'own worktree'; }
test_final_dirt() { rb_late_refusal final-dirt 'late.txt'; }
test_final_owner() { rb_late_refusal final-owner 'own worktree'; }
test_late_head() { rb_late_refusal late-head 'head changed'; }
test_late_branch() { rb_late_refusal late-branch 'branch changed'; }

test_skip_worktree() {
  rb_fixture skip-worktree
  git -C "$RB_COPY" update-index --skip-worktree work.txt
  printf 'hidden edit\n' >> "$RB_COPY/work.txt"
  [ -z "$(git -C "$RB_COPY" status --porcelain)" ] || fail 'the index flag did not conceal the change'
  rb_refuse 'index'
}
test_hidden_untracked_config() {
  rb_fixture hidden-untracked-config
  git -C "$RB_COPY" config status.showUntrackedFiles no
  printf 'hidden untracked\n' > "$RB_COPY/untracked.txt"
  rb_refuse 'untracked.txt'
}
test_hidden_filemode_config() {
  rb_fixture hidden-filemode-config
  git -C "$RB_COPY" config core.fileMode false
  chmod +x "$RB_COPY/work.txt"
  [ -z "$(git -C "$RB_COPY" status --porcelain)" ] || fail 'fixture setting did not hide the mode-only change'
  rb_refuse 'work.txt'
  [ -x "$RB_COPY/work.txt" ] || fail 'the tracked mode change was overwritten'
}
rb_inherited_repository() (
  rb_fixture "$1"
  RB_EXTRA_REPO=$RB_DIR/unrelated
  fm_git_init_commit "$RB_EXTRA_REPO"
  printf 'local dirt\n' >> "$RB_COPY/work.txt"
  rb_snapshot
  GIT_DIR="$RB_DIR/unrelated/.git" GIT_WORK_TREE="$RB_DIR/unrelated" rb_run
  rb_expect_refusal 'work.txt'
  rb_no_external_effect
  rb_no_words
  pass 'inherited repository location did not change the proof target'
)
test_inherited_repository() { rb_inherited_repository inherited-repository; }
test_inherited_objects() (
  rb_fixture inherited-objects
  rb_snapshot
  mkdir "$RB_DIR/empty-objects"
  GIT_OBJECT_DIRECTORY="$RB_DIR/empty-objects" rb_run
  rb_assert_success
  rb_no_words
  pass "inherited object storage did not replace the copy's object database"
)
test_primary_alias() {
  rb_fixture primary-alias
  git -C "$RB_PROJECT" merge -q --ff-only "$RB_OLD"
  ln -s "$RB_PROJECT" "$RB_DIR/project-alias"
  rb_replace_copy "$RB_DIR/project-alias"
  rb_refuse 'project checkout'
}

test_drop_fifo() { rb_fixture drop-fifo; rb_diverge; mkfifo "$RB_DROP"; rb_bad_drop; }
test_drop_directory() { rb_fixture drop-directory; rb_diverge; mkdir "$RB_DROP"; rb_bad_drop; }
test_drop_device() { rb_fixture drop-device; rb_diverge; RB_DROP=/dev/null; rb_bad_drop; }
test_words_source_changed() (
  rb_fixture words-source-changed
  rb_diverge
  rb_valid_drop
  cp "$RB_DROP" "$RB_DIR/original-words"
  rb_mv_fault words-source-changed
  rb_success --drop-file "$RB_DROP"
  rb_fault_ran
  ! cmp -s "$RB_DIR/original-words" "$RB_DROP" || fail 'source was not changed'
  RB_DROP=$RB_DIR/original-words rb_drop_check
  pass 'replacing the source did not replace the accepted evidence snapshot'
)
test_retained_after_failure() (
  rb_fixture retained-after-failure
  rb_diverge
  rb_valid_drop
  printf 'existing evidence\n' > "${RB_BRIEF%/*}/branch-rerecord-drop.earlier"
  rb_mv_fault before-meta
  rb_snapshot
  rb_run --drop-file "$RB_DROP"
  rb_expect_refusal 'publication failed'
  rb_fault_ran
  rb_no_external_effect
  local f
  [ "$(rb_words_count)" = 2 ] || fail 'both sets of words must be retained'
  for f in "${RB_BRIEF%/*}"/branch-rerecord-drop.*; do
    if [ "${f##*.}" = earlier ]; then
      [ "$(cat "$f")" = 'existing evidence' ] || fail 'previous evidence changed'
    else
      cmp -s "$f" "$RB_DROP" || fail 'new retained words differ'
    fi
  done
  pass 'failed write preserved old and new evidence and did not publish either record'
)

rb_corrupt_field() {
  local path=$1 prefix=$2 variant=$3
  awk -v prefix="$prefix" -v variant="$variant" '
    index($0, prefix) == 1 { if (variant == "missing") next; print }
    { print }
  ' "$path" > "$RB_DIR/fixture-record"
  mv "$RB_DIR/fixture-record" "$path"
}
test_missing_record_branch() { rb_fixture missing-record-branch; rb_corrupt_field "$RB_META" branch= missing; rb_refuse 'recorded branch'; }
test_duplicate_record_branch() { rb_fixture duplicate-record-branch; rb_corrupt_field "$RB_META" branch= duplicate; rb_refuse 'recorded branch'; }
test_missing_brief_branch() { rb_fixture missing-brief-branch; rb_corrupt_field "$RB_BRIEF" 'Ship branch: ' missing; rb_refuse 'Ship branch'; }
test_duplicate_brief_branch() { rb_fixture duplicate-brief-branch; rb_corrupt_field "$RB_BRIEF" 'Ship branch: ' duplicate; rb_refuse 'Ship branch'; }
test_exact_record_bytes() {
  rb_fixture exact-record-bytes
  local prior=$RB_OLD
  git -C "$RB_COPY" branch -m "$RB_OLD" 'fm/old.&$'
  git -C "$RB_COPY" branch -m 'fm/next.$&'
  RB_OLD='fm/old.&$'
  RB_NEW='fm/next.$&'
  python3 - "$RB_META" "$RB_BRIEF" "$prior" "$RB_OLD" <<'PY'
from pathlib import Path
import sys
meta, brief = map(Path, sys.argv[1:3])
old, new = [name.encode() for name in sys.argv[3:]]
meta.write_bytes(meta.read_bytes().replace(b'branch=' + old + b'\n', b'pr_branch=' + new + b'\r\nbranch=' + new + b'\r\n'))
brief.write_bytes(brief.read_bytes().replace(b'Ship branch: ' + old + b'\n', b'Ship branch: ' + new + b'\r\n') + b' including ' + new)
PY
  rb_success
  rb_no_words
  (
    # Relaunch reads these exact values from the published record and brief.
    # shellcheck source=bin/fm-backend.sh
    . "$ROOT/bin/fm-backend.sh"
    local recorded_branch brief_branch
    recorded_branch=$(fm_meta_get "$RB_META" branch)
    brief_branch=$(sed -n 's/^Ship branch: //p' "$RB_BRIEF" | head -n 1)
    git check-ref-format --branch "$recorded_branch" >/dev/null || fail 'relaunch cannot read the recorded branch'
    [ "$recorded_branch" = "$brief_branch" ] || fail 'relaunch sees different branch declarations'
  )
  pass 'literal branch names are relaunch-readable and unrelated CRLF, prose and prefix fields survived'
}

test_index_stat_unchanged() {
  rb_fixture index-stat-unchanged
  touch -t 200001010000 "$RB_COPY/work.txt"
  rb_success
  rb_no_words
  pass 'identical working bytes with stale stat data did not rewrite the index'
}
test_matching_brief_mismatch() {
  rb_fixture matching-brief-mismatch
  rb_mark_record_current meta-only
  rb_refuse 'Ship branch'
}

test_unregistered_copy() {
  rb_fixture unregistered-copy
  cp -R "$RB_COPY" "$RB_DIR/unregistered"
  rb_replace_copy "$RB_DIR/unregistered"
  rb_refuse 'registered worktree'
}
test_registered_wrong_pointer() {
  rb_fixture registered-wrong-pointer
  local peer=$RB_DIR/peer
  git -C "$RB_PROJECT" worktree add -qb fm/peer "$peer" "$RB_NEW"
  rb_peer "$peer"
  cp "$peer/.git" "$RB_COPY/.git"
  rb_refuse 'registered worktree'
}
test_brief_foreign_parent() {
  rb_fixture brief-foreign-parent
  local task_data=${RB_BRIEF%/*}
  mv "$task_data" "$RB_DIR/home/data/peer"
  ln -s "$RB_DIR/home/data/peer" "$task_data"
  rb_refuse 'task brief directory'
}
test_drop_ref_tokens() {
  rb_fixture drop-ref-tokens
  rb_diverge
  git -C "$RB_COPY" branch "$RB_OLD," "$RB_OLD"
  git -C "$RB_COPY" branch "$RB_NEW!" "$RB_NEW"
  printf 'Drop %s, in favor of %s!\n' "$RB_OLD" "$RB_NEW" > "$RB_DROP"
  rb_refuse 'name both' --drop-file "$RB_DROP"
}

rb_checkout_invalid_branch() {
  git -C "$1" update-ref refs/heads/-x HEAD
  git -C "$1" symbolic-ref HEAD refs/heads/-x
  if git -C "$1" check-ref-format --branch -x >/dev/null 2>&1; then
    fail 'fixture branch unexpectedly satisfies the Git branch-name rule'
  fi
}

test_invalid_checked_out_branch() {
  rb_fixture invalid-checked-out-branch
  rb_checkout_invalid_branch "$RB_COPY"
  rb_refuse 'not a valid branch name'
}

test_invalid_recorded_branch() {
  rb_fixture invalid-recorded-branch
  git -C "$RB_COPY" update-ref refs/heads/-x "refs/heads/$RB_OLD"
  local current=$RB_NEW
  RB_NEW=-x
  rb_mark_record_current
  RB_NEW=$current
  rb_refuse 'not a valid branch name'
}

test_reassociate_invalid_branch() {
  rb_fixture reassociate-invalid-branch
  RB_EXTRA_REPO=$RB_DIR/replacement
  git -C "$RB_PROJECT" worktree add -q --detach "$RB_EXTRA_REPO" "$RB_NEW"
  rb_checkout_invalid_branch "$RB_EXTRA_REPO"
  rb_snapshot
  RB_RC=0
  RB_OUT=$(run_control "$RB_DIR" ship reassociate --worktree "$RB_EXTRA_REPO" --note 'fixture replacement') || RB_RC=$?
  [ "$RB_RC" = 1 ] || fail "expected reassociation refusal, got exit $RB_RC: $RB_OUT"
  assert_contains "$RB_OUT" 'not a valid branch name' 'reassociation still enforces the Git branch-name rule'
  rb_pair_unchanged
  rb_git_state > "$RB_DIR/after.git"
  diff -u "$RB_DIR/prior.git" "$RB_DIR/after.git" || fail 'reassociation refusal changed Git state'
  [ ! -s "$RB_DIR/fake/endpoint-calls" ] || fail 'reassociation contacted the endpoint'
}

test_brief_changed_before_publish() (
  rb_fixture brief-changed-before-publish
  rb_diverge
  rb_valid_drop
  rb_mv_fault brief-changed-before-publish
  rb_snapshot
  rb_run --drop-file "$RB_DROP"
  [ "$RB_RC" = 1 ] || fail "expected refusal, got exit $RB_RC: $RB_OUT"
  assert_contains "$RB_OUT" 'brief changed' 'refusal must name the concurrent brief edit'
  rb_fault_ran
  cmp -s "$RB_DIR/prior.meta" "$RB_META" || fail 'refusal changed the task record'
  { cat "$RB_DIR/prior.brief"; printf '\nConcurrent brief edit.\n'; } > "$RB_DIR/edited.brief"
  cmp -s "$RB_DIR/edited.brief" "$RB_BRIEF" || fail 'the concurrent brief edit was lost'
  rb_no_external_effect
  rb_drop_check
)

test_foreign_alias() {
  rb_fixture foreign-alias
  rb_foreign
  ln -s "$RB_COPY" "$RB_DIR/alias"
  rb_replace_copy "$RB_DIR/alias"
  rb_refuse 'own worktree'
}

test_project_lock_busy() {
  rb_fixture project-lock-busy
  local lock
  lock=$(
    FM_HOME=$RB_DIR/home
    # shellcheck source=bin/fm-wake-lib.sh
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_treehouse_project_lock_path "$RB_PROJECT"
  ) || fail 'could not resolve the fixture project lock'
  mkdir "$lock"
  printf '%s\n' "$$" > "$lock/pid"
  rb_refuse 'refusing to race'
  [ "$(cat "$lock/pid")" = "$$" ] || fail 'other action lost its project lock'
}

cases=(
  test_invalid_checked_out_branch test_invalid_recorded_branch test_reassociate_invalid_branch
  test_brief_changed_before_publish test_foreign_alias test_project_lock_busy
  test_descendant test_no_op test_exact_record_bytes test_index_stat_unchanged test_matching_brief_mismatch
  test_unregistered_copy test_registered_wrong_pointer test_brief_foreign_parent test_drop_ref_tokens test_lock_busy test_drop_accepted
  test_behind test_tag_collision test_noncommit_old_ref test_replace_history test_graft_history
  test_brief_publish_failure test_brief_post_publish_failure test_rollback_failure
  test_late_dirt test_late_owner test_final_dirt test_final_owner test_late_head test_late_branch
  test_skip_worktree test_hidden_untracked_config test_hidden_filemode_config test_inherited_repository test_inherited_objects test_primary_alias
  test_drop_fifo test_drop_directory test_drop_device test_words_source_changed test_retained_after_failure
  test_missing_record_branch test_duplicate_record_branch test_missing_brief_branch test_duplicate_brief_branch
  test_foreign test_primary test_shared_slot test_foreign_claim test_other_repository
  test_matching_foreign test_drop_foreign test_peer_unreadable test_same_id_foreign_home
  test_tracked test_staged test_untracked test_hidden_index test_status_unreadable test_inherited_index
  test_ignored test_matching_dirty test_drop_dirty
  test_divergent test_absent_old_ref test_unreadable_ancestry
  test_detached test_scout test_remote test_worker test_bad_branch_option
  test_drop_unused test_drop_missing test_drop_empty test_drop_whitespace
  test_drop_symlink test_drop_oversize test_drop_nul test_drop_neither test_drop_one test_drop_substrings
  test_retention_failure test_retention_before_publish
  test_brief_mismatch test_publish_failure test_post_publish_failure test_branch_moved test_old_ref_moved
)
fm_test_run_cases "${cases[@]}" -- "$@"
