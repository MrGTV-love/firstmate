#!/usr/bin/env bash
# Behavior tests for remote.<name>.gh-resolved target resolution under
# bin/fm-role-lib.sh and bin/fm-role.sh.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-role-lib.sh"

ROLE="$ROOT/bin/fm-role.sh"
TMP_ROOT=$(fm_test_tmproot fm-self-repo-role-gh-resolved)
export FM_GUARD_EVENT_LOG="$TMP_ROOT/guard-events.jsonl"
export FM_BACKEND=tmux

export NM_HOME="$TMP_ROOT/nm-home"
mkdir -p "$NM_HOME"
python3 -I - "$NM_HOME/state.sqlite" <<'PY' || fail "could not create the fixture no-mistakes registry"
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE, upstream_url TEXT NOT NULL, fork_url TEXT)")
con.commit()
PY

nm_register() {
  python3 -I - "$NM_HOME/state.sqlite" "$1" "$2" <<'PY' || fail "could not register $1 in the fixture registry"
import sqlite3, sys, uuid
con = sqlite3.connect(sys.argv[1])
con.execute("INSERT OR REPLACE INTO repos (id, working_path, upstream_url) VALUES (?, ?, ?)", (uuid.uuid4().hex[:12], sys.argv[2], sys.argv[3]))
con.commit()
PY
}

make_role_home() {
  local name=$1 content=${2-} home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/config" "$home/state" "$home/data"
  if [ $# -ge 2 ]; then
    printf '%s\n' "$content" > "$home/config/firstmate-role"
  fi
  printf '%s\n' "$home"
}

run_role() {
  local home=$1
  shift
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" \
    "$ROLE" "$@" 2>&1
}

make_two_remote_project() {
  local proj="$TMP_ROOT/$1"
  git clone -q --shared --no-checkout "$ROOT" "$proj" 2>/dev/null || fail "could not clone $ROOT for fixture $1"
  git -C "$proj" remote set-url origin "$2" 2>/dev/null || git -C "$proj" remote add origin "$2"
  [ -z "${3:-}" ] || git -C "$proj" remote add upstream "$3"
  fm_role_self_repo "$proj" "$ROOT" || fail "fixture $1 does not share this checkout's lineage (full history required)"
  [ "${4:-}" = none ] || nm_register "$proj" "${4:-$2}"
  printf '%s\n' "$proj"
}

test_gh_resolved_base_and_slugs_resolve_fork_target() {
  local proj maint_home user_home other_home target out rc

  proj=$(make_two_remote_project gh-resolved-fork \
    https://github.com/MrGTV-love/firstmate.git \
    https://github.com/kunchenguid/firstmate.git)
  git -C "$proj" config --local remote.origin.gh-resolved base

  target=$(fm_role_publication_target "$proj")
  assert_equals "github.com/mrgtv-love/firstmate" "$target" \
    "remote.origin.gh-resolved=base must select origin over upstream"

  maint_home=$(make_role_home gh-resolved-maint "maintainer github.com/MrGTV-love/firstmate")
  user_home=$(make_role_home gh-resolved-user)
  other_home=$(make_role_home gh-resolved-other "maintainer github.com/other/firstmate")

  out=$(FM_HOME="$maint_home" FM_ROOT_OVERRIDE="$ROOT" \
    fm_role_gate_self_publish "$maint_home" "$maint_home/config" "$proj" "$ROOT" "" direct-PR 2>&1); rc=$?
  expect_code 0 "$rc" "matching maintainer scope must authorize gh-resolved=base fork (got: $out)"

  out=$(run_role "$maint_home" check "$proj" mode direct-PR); rc=$?
  expect_code 0 "$rc" "fm-role.sh check must authorize gh-resolved=base fork (got: $out)"
  assert_contains "$out" "authorized: maintainer scope github.com/mrgtv-love/firstmate" \
    "authorized output must name the fork publication target"

  rc=0
  fm_role_gate_self_publish "$user_home" "$user_home/config" "$proj" "$ROOT" "" direct-PR >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "user role must still be refused on gh-resolved=base fork"

  rc=0
  fm_role_gate_self_publish "$other_home" "$other_home/config" "$proj" "$ROOT" "" direct-PR >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "mismatched maintainer scope must still be refused on gh-resolved=base fork"

  # Explicit two-segment and three-segment values resolve and normalize.
  git -C "$proj" config --local remote.origin.gh-resolved MrGTV-love/firstmate
  target=$(fm_role_publication_target "$proj")
  assert_equals "github.com/mrgtv-love/firstmate" "$target" \
    "explicit owner/repo gh-resolved must normalize to github.com/<owner>/<repo>"

  git -C "$proj" config --local remote.origin.gh-resolved github.com/MrGTV-love/firstmate
  target=$(fm_role_publication_target "$proj")
  assert_equals "github.com/mrgtv-love/firstmate" "$target" \
    "explicit host/owner/repo gh-resolved must normalize to lowercase host/owner/repo"

  # gh-resolved=false on another remote is ignored; false-only falls back to upstream.
  git -C "$proj" config --local remote.origin.gh-resolved base
  git -C "$proj" config --local remote.upstream.gh-resolved false
  target=$(fm_role_publication_target "$proj")
  assert_equals "github.com/mrgtv-love/firstmate" "$target" \
    "gh-resolved=false on another remote must be ignored"
  rc=0
  fm_role_gate_self_publish "$maint_home" "$maint_home/config" "$proj" "$ROOT" "" direct-PR >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "maintainer scope must pass when non-target remote has gh-resolved=false"

  git -C "$proj" config --local remote.origin.gh-resolved false
  target=$(fm_role_publication_target "$proj")
  assert_equals "github.com/kunchenguid/firstmate" "$target" \
    "false-only gh-resolved entries must preserve upstream fallback"

  git -C "$proj" config --local --unset remote.origin.gh-resolved
  git -C "$proj" config --local --unset remote.upstream.gh-resolved
  target=$(fm_role_publication_target "$proj")
  assert_equals "github.com/kunchenguid/firstmate" "$target" \
    "absent gh-resolved must keep upstream fallback"
  pass "fm-role-lib.sh: remote.<name>.gh-resolved honors base, 2-seg, 3-seg, and false ignore"
}

test_gh_resolved_no_mistakes_mode_keeps_origin() {
  local proj fork_home upstream_home target out rc

  proj=$(make_two_remote_project gh-resolved-nm \
    https://github.com/MrGTV-love/firstmate.git \
    https://github.com/kunchenguid/firstmate.git)
  git -C "$proj" config --local remote.upstream.gh-resolved kunchenguid/firstmate

  target=$(fm_role_publication_target "$proj" no-mistakes)
  assert_equals "github.com/mrgtv-love/firstmate" "$target" \
    "mode=no-mistakes must resolve origin even when remote.upstream.gh-resolved differs"

  fork_home=$(make_role_home gh-resolved-nm-fork "maintainer github.com/MrGTV-love/firstmate")
  upstream_home=$(make_role_home gh-resolved-nm-up "maintainer github.com/kunchenguid/firstmate")

  out=$(run_role "$fork_home" check "$proj" mode no-mistakes); rc=$?
  expect_code 0 "$rc" "mode=no-mistakes must authorize origin maintainer scope (got: $out)"
  assert_contains "$out" "authorized: maintainer scope github.com/mrgtv-love/firstmate" \
    "mode=no-mistakes authorized output must name origin"

  out=$(run_role "$upstream_home" check "$proj" mode no-mistakes); rc=$?
  expect_code 1 "$rc" "mode=no-mistakes must refuse upstream-only scope even with remote.upstream.gh-resolved (got: $out)"
  assert_contains "$out" "no publication authority for github.com/mrgtv-love/firstmate" \
    "mode=no-mistakes refusal must name origin"
  pass "fm-role-lib.sh: mode=no-mistakes keeps origin over remote.upstream.gh-resolved"
}

test_gh_resolved_unreadable_and_malformed_git_config_fail_closed() {
  local proj maint_home target rc saved_cfg

  # (a) Unreadable .git/config (chmod 000) must fail closed in both gh and no-mistakes modes without fallback.
  proj=$(make_two_remote_project gh-resolved-unreadable \
    https://github.com/MrGTV-love/firstmate.git \
    https://github.com/kunchenguid/firstmate.git)
  maint_home=$(make_role_home gh-resolved-unreadable-maint "maintainer github.com/MrGTV-love/firstmate")
  chmod 000 "$proj/.git/config"
  target=$(fm_role_publication_target "$proj" direct-PR)
  assert_equals "" "$target" "unreadable .git/config must return empty target in direct-PR mode"
  target=$(fm_role_publication_target "$proj" no-mistakes)
  assert_equals "" "$target" "unreadable .git/config must return empty target in no-mistakes mode"
  rc=0
  fm_role_gate_self_publish "$maint_home" "$maint_home/config" "$proj" "$ROOT" "" direct-PR >/dev/null 2>&1 || rc=$?
  chmod 644 "$proj/.git/config"
  [ "$rc" -ne 0 ] || fail "unreadable .git/config must fail closed in fm_role_gate_self_publish without fallback"

  # (b) Syntactically malformed .git/config must fail closed in both modes without fallback.
  saved_cfg=$(cat "$proj/.git/config")
  printf '[remote "origin"\n\turl = https://github.com/MrGTV-love/firstmate.git\n' > "$proj/.git/config"
  target=$(fm_role_publication_target "$proj" direct-PR)
  assert_equals "" "$target" "malformed .git/config must return empty target in direct-PR mode"
  target=$(fm_role_publication_target "$proj" no-mistakes)
  assert_equals "" "$target" "malformed .git/config must return empty target in no-mistakes mode"
  rc=0
  fm_role_gate_self_publish "$maint_home" "$maint_home/config" "$proj" "$ROOT" "" direct-PR >/dev/null 2>&1 || rc=$?
  printf '%s\n' "$saved_cfg" > "$proj/.git/config"
  [ "$rc" -ne 0 ] || fail "malformed .git/config must fail closed in fm_role_gate_self_publish without fallback"
  pass "fm-role-lib.sh: unreadable and malformed .git/config fail closed without fallback"
}

test_gh_resolved_conflicting_missing_url_and_malformed_slug_fail_closed() {
  local proj maint_home target rc

  proj=$(make_two_remote_project gh-resolved-faults \
    https://github.com/MrGTV-love/firstmate.git \
    https://github.com/kunchenguid/firstmate.git)
  maint_home=$(make_role_home gh-resolved-faults-maint "maintainer github.com/MrGTV-love/firstmate")

  # Conflicting multi-remote gh-resolved targets fail closed.
  git -C "$proj" config --local remote.origin.gh-resolved base
  git -C "$proj" config --local remote.upstream.gh-resolved base
  target=$(fm_role_publication_target "$proj")
  assert_equals "" "$target" "conflicting gh-resolved=base across remotes must return empty target"
  rc=0
  fm_role_gate_self_publish "$maint_home" "$maint_home/config" "$proj" "$ROOT" "" direct-PR >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "conflicting gh-resolved targets must fail closed"

  # gh-resolved=base on a remote with no URL fails closed.
  git -C "$proj" config --local --unset remote.origin.gh-resolved
  git -C "$proj" config --local --unset remote.upstream.gh-resolved
  git -C "$proj" config --local remote.missing.gh-resolved base
  target=$(fm_role_publication_target "$proj")
  assert_equals "" "$target" "gh-resolved=base on a remote with no URL must return empty target"
  rc=0
  fm_role_gate_self_publish "$maint_home" "$maint_home/config" "$proj" "$ROOT" "" direct-PR >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "gh-resolved=base without a remote URL must fail closed"
  git -C "$proj" config --local --unset remote.missing.gh-resolved

  # Malformed, explicitly empty, and over-segmented (>=4-segment) gh-resolved values fail closed without fallback.
  for bad_val in "" "badslug" "github.com/a/b/c" "a/b/c/d"; do
    git -C "$proj" config --local remote.origin.gh-resolved "$bad_val"
    target=$(fm_role_publication_target "$proj")
    assert_equals "" "$target" "gh-resolved='$bad_val' must return empty target without upstream fallback"
    rc=0
    fm_role_gate_self_publish "$maint_home" "$maint_home/config" "$proj" "$ROOT" "" direct-PR >/dev/null 2>&1 || rc=$?
    expect_code 1 "$rc" "gh-resolved='$bad_val' must fail closed"
  done
  pass "fm-role-lib.sh: conflicting, URL-less base, empty, and malformed/over-segmented gh-resolved fail closed"
}

if [ "$#" -gt 0 ]; then
  fm_test_run_cases -- "$@"
  exit 0
fi

test_gh_resolved_base_and_slugs_resolve_fork_target
test_gh_resolved_no_mistakes_mode_keeps_origin
test_gh_resolved_unreadable_and_malformed_git_config_fail_closed
test_gh_resolved_conflicting_missing_url_and_malformed_slug_fail_closed

echo "# all fm-self-repo-role-gh-resolved tests passed"
