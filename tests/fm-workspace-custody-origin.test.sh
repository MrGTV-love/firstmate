#!/usr/bin/env bash
# Behavior specification for the origin address in bin/fm-workspace-custody-lib.sh:
# sign-in details in a project's origin never reach a custody store, never change
# the store's name, and never disconnect copies an earlier name already holds.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE CONFIG CONFIG_DIR
TMP_ROOT=$(fm_test_tmproot fm-custody-origin)
fm_git_identity fmtest fmtest@example.invalid
# shellcheck source=bin/fm-workspace-custody-lib.sh
. "$ROOT/bin/fm-workspace-custody-lib.sh"

CLEAN=https://forge.example/acme/widgets.git
SECRET=not-a-real-token
FM_HOME="$TMP_ROOT/home"
export FM_HOME
CUSTODY="$TMP_ROOT/custody"
mkdir -p "$FM_HOME/config" "$CUSTODY/repos"
printf '%s\n' "$CUSTODY" > "$FM_HOME/config/workspace-custody-root"

make_project() {  # <dir> [<origin>]
  git init -q -b main "$1"
  git -C "$1" commit -q --allow-empty -m init
  [ $# -lt 2 ] || git -C "$1" remote add origin "$2"
}

make_copy() {  # <store> <origin> <copy>: a store and one copy checked out of it
  git clone -q --bare "$PROJECT" "$1"
  git -C "$1" remote remove origin 2>/dev/null || true
  git -C "$1" remote add origin "$2"
  git -C "$1" worktree add -q --detach "$3" main
}

PROJECT="$TMP_ROOT/widgets"
make_project "$PROJECT" "$CLEAN"
[ "$(fm_custody_cow_root)" -ef "$CUSTODY" ] || fail "fixture: the custody root does not resolve to $CUSTODY"

test_origin_url_drops_sign_in_details() {
  local given want got
  while IFS='|' read -r given want; do
    git -C "$PROJECT" remote set-url origin "$given"
    got=$(fm_custody_origin_url "$PROJECT")
    [ "$got" = "$want" ] || fail "origin $given read as '$got', want '$want'"
  done <<ROWS
https://x-access-token:$SECRET@forge.example/acme/widgets.git|$CLEAN
https://$SECRET@forge.example/acme/widgets.git|$CLEAN
http://user:p@ss@forge.example:8443/acme/widgets.git|http://forge.example:8443/acme/widgets.git
$CLEAN|$CLEAN
https://forge.example/acme/w@v2.git|https://forge.example/acme/w@v2.git
https://forge.example?contact=a@b|https://forge.example?contact=a@b
https://forge.example#a@b|https://forge.example#a@b
https://user:$SECRET@forge.example?contact=a@b|https://forge.example?contact=a@b
git@forge.example:acme/widgets.git|git@forge.example:acme/widgets.git
ssh://git@forge.example/acme/widgets.git|ssh://git@forge.example/acme/widgets.git
/srv/git/a@b/widgets.git|/srv/git/a@b/widgets.git
ROWS
  git -C "$PROJECT" remote set-url origin "$CLEAN"
  pass "an http origin loses its sign-in details and every other form is unchanged"
}

test_store_name_ignores_sign_in_details() {
  local clean first second
  clean=$(fm_custody_repo_id "$PROJECT")
  # The name a clean address always had, so existing stores of clean projects keep theirs.
  [ "$clean" = "widgets-$(python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:8])' "$CLEAN")" ] || fail "a clean origin's store name changed to $clean"
  git -C "$PROJECT" remote set-url origin "https://x-access-token:$SECRET@forge.example/acme/widgets.git"
  first=$(fm_custody_repo_id "$PROJECT")
  git -C "$PROJECT" remote set-url origin "https://x-access-token:rotated-$SECRET@forge.example/acme/widgets.git"
  second=$(fm_custody_repo_id "$PROJECT")
  git -C "$PROJECT" remote set-url origin "$CLEAN"
  [ "$first" = "$clean" ] && [ "$second" = "$clean" ] || fail "sign-in details changed the store name: $clean, $first, $second"
  pass "adding, replacing or removing a token never changes the store name"
}

test_copy_in_an_earlier_named_store_still_matches() {
  make_copy "$CUSTODY/repos/widgets-0a1b2c3d.git" "https://x-access-token:$SECRET@forge.example/acme/widgets.git" "$TMP_ROOT/old-copy"
  fm_custody_slot_repo_matches "$PROJECT" "$TMP_ROOT/old-copy" || fail "a copy from a store named before the address was cleaned is refused"
  make_copy "$CUSTODY/repos/$(fm_custody_repo_id "$PROJECT").git" "$CLEAN" "$TMP_ROOT/new-copy"
  fm_custody_slot_repo_matches "$PROJECT" "$TMP_ROOT/new-copy" || fail "a copy from the current store is refused"
  fm_custody_slot_repo_matches "$PROJECT" "$TMP_ROOT/old-copy" || fail "the earlier store stops matching once the current store exists"
  pass "copies in the current and the earlier-named store both match their project"
}

test_other_repositories_never_match() {
  local label store origin n=0
  while IFS='|' read -r label store origin; do
    n=$((n + 1))
    mkdir -p "$(dirname "$store")"
    make_copy "$store" "$origin" "$TMP_ROOT/foreign-$n"
    ! fm_custody_slot_repo_matches "$PROJECT" "$TMP_ROOT/foreign-$n" || fail "$label matched"
  done <<ROWS
a store of another repository|$CUSTODY/repos/widgets-11111111.git|https://forge.example/acme/gadgets.git
a store of the same address for another project folder|$CUSTODY/repos/other-22222222.git|$CLEAN
a store outside the custody root|$TMP_ROOT/elsewhere/repos/widgets-33333333.git|$CLEAN
a store name with no id|$CUSTODY/repos/widgets.git|$CLEAN
ROWS
  # Without an origin an earlier-named store has no address to agree on, while the store
  # named for the project's own path is still its store.
  make_project "$TMP_ROOT/local/widgets"
  make_copy "$CUSTODY/repos/widgets-44444444.git" "$CLEAN" "$TMP_ROOT/foreign-local"
  git -C "$CUSTODY/repos/widgets-44444444.git" remote remove origin
  ! fm_custody_slot_repo_matches "$TMP_ROOT/local/widgets" "$TMP_ROOT/foreign-local" || fail "two repositories without an origin matched"
  make_copy "$CUSTODY/repos/$(fm_custody_repo_id "$TMP_ROOT/local/widgets").git" "$CLEAN" "$TMP_ROOT/own-local"
  git -C "$CUSTODY/repos/$(fm_custody_repo_id "$TMP_ROOT/local/widgets").git" remote remove origin
  fm_custody_slot_repo_matches "$TMP_ROOT/local/widgets" "$TMP_ROOT/own-local" || fail "a project without an origin no longer matches its own store"
  pass "another repository, project folder, root or unnamed store is still refused"
}

test_origin_url_drops_sign_in_details
test_store_name_ignores_sign_in_details
test_copy_in_an_earlier_named_store_still_matches
test_other_repositories_never_match
