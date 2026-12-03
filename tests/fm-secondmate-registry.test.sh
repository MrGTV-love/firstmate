#!/usr/bin/env bash
# Behavioral contract tests for state/homes-manifest.json (fm-homes-manifest.v1)
# produced by bin/fm-secondmate-registry-lib.sh and synced across
# bin/fm-home-seed.sh, bin/fm-remote-home-seed.sh, bin/fm-teardown.sh, and
# bin/fm-bootstrap.sh.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-secondmate-registry)
trap fm_test_cleanup EXIT

# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$ROOT/bin/fm-secondmate-registry-lib.sh"

stat_mtime_inode() {  # <path>
  python3 -c 'import os,sys; st=os.lstat(sys.argv[1]); print(f"{st.st_mtime_ns}:{st.st_ino}:{st.st_mode & 0o777:03o}")' "$1"
}

test_absent_registry_emits_empty_manifest_with_0600() {
  local case_dir="$TMP_ROOT/absent" manifest meta
  mkdir -p "$case_dir"
  secondmate_registry_sync_manifest "$case_dir/data/secondmates.md" "$case_dir/state" \
    || fail "absent registry sync failed: $SECONDMATE_REGISTRY_ERROR"
  manifest="$case_dir/state/homes-manifest.json"
  assert_present "$manifest" "manifest must be created when registry is absent"
  assert_equals '{"schema":"fm-homes-manifest.v1","entries":[],"unparsed_lines":0}' \
    "$(cat "$manifest")" "absent registry manifest contents"
  meta=$(stat_mtime_inode "$manifest")
  assert_equals "600" "${meta##*:}" "manifest permissions must be 0600"
  pass "absent registry materializes empty fm-homes-manifest.v1 with mode 0600"
}

test_mixed_entries_omit_prose_and_count_unparsed_lines() {
  local case_dir="$TMP_ROOT/mixed" reg manifest raw
  mkdir -p "$case_dir/data" "$case_dir/state" "$case_dir/no-jq"
  printf '#!/usr/bin/env bash\nexit 127\n' > "$case_dir/no-jq/jq"
  chmod +x "$case_dir/no-jq/jq"
  reg="$case_dir/data/secondmates.md"
  cat > "$reg" <<'EOF'
# Secondmates

Intro prose line that is not a bullet.
- sm-alpha - Handles alpha (with parens; and semicolons) work (home: /abs/päth/to/alpha; scope: alpha scope (nested; notes); projects: app-a, app-b; added 2026-10-29)
- broken-bullet-without-structured-suffix
- sm-remote - Remote box summary (host: box.tailnet; root: /srv/fm; home: /srv/homes/remote; scope: remote; work; projects: app-r; added 2026-11-01)
- another-malformed - missing suffix fields
EOF
  PATH="$case_dir/no-jq:$PATH" secondmate_registry_sync_manifest "$reg" "$case_dir/state" \
    || fail "mixed registry sync without a working jq failed: $SECONDMATE_REGISTRY_ERROR"
  manifest="$case_dir/state/homes-manifest.json"
  raw=$(cat "$manifest")
  assert_equals \
    '{"schema":"fm-homes-manifest.v1","entries":[{"id":"sm-alpha","home":"/abs/päth/to/alpha","remote":false,"host":null},{"id":"sm-remote","home":"/srv/homes/remote","remote":true,"host":"box.tailnet"}],"unparsed_lines":2}' \
    "$raw" "mixed manifest JSON"
  assert_not_contains "$raw" "Handles alpha" "prose summary leaked into manifest"
  assert_not_contains "$raw" "alpha scope" "prose scope leaked into manifest"
  assert_not_contains "$raw" "app-a" "projects field leaked into manifest"
  pass "mixed local/remote entries encode without jq, keep non-ASCII paths verbatim, omit prose, and count unparsed bullets"
}

test_undecodable_rows_and_inaccessible_registry_never_publish_wrong_homes() {
  local case_dir="$TMP_ROOT/unfaithful" reg manifest before rc=0
  mkdir -p "$case_dir/data" "$case_dir/state"
  reg="$case_dir/data/secondmates.md"
  manifest="$case_dir/state/homes-manifest.json"
  printf -- '- sm-bytes - Bytes (home: /abs/b\377d/home; scope: s; projects: p; added 2026-11-01)\n' > "$reg"
  printf -- '- sm-good - Good (home: /abs/good; scope: s; projects: p; added 2026-11-01)\n' >> "$reg"
  secondmate_registry_sync_manifest "$reg" "$case_dir/state" \
    || fail "sync with a non-UTF-8 home failed: $SECONDMATE_REGISTRY_ERROR"
  assert_equals \
    '{"schema":"fm-homes-manifest.v1","entries":[{"id":"sm-good","home":"/abs/good","remote":false,"host":null}],"unparsed_lines":1}' \
    "$(cat "$manifest")" "a non-UTF-8 home must count as unparsed, never publish a substituted path"

  if [ "$(id -u)" -ne 0 ]; then
    before=$(cksum < "$manifest")
    chmod 000 "$case_dir/data"
    secondmate_registry_sync_manifest "$reg" "$case_dir/state" || rc=$?
    chmod 700 "$case_dir/data"
    [ "$rc" -ne 0 ] || fail "an inaccessible registry parent must refuse the sync"
    assert_equals "$before" "$(cksum < "$manifest")" "an inaccessible registry must preserve the last manifest"
  fi
  pass "non-UTF-8 rows count as unparsed and an inaccessible registry preserves the last manifest"
}

test_idempotent_sync_preserves_mtime_and_refuses_symlinks() {
  local case_dir="$TMP_ROOT/idempotent" reg manifest before after rc=0 sentinel
  mkdir -p "$case_dir/data" "$case_dir/state" "$case_dir/outside"
  reg="$case_dir/data/secondmates.md"
  printf -- '- sm-one - One summary (home: /tmp/sm-one; scope: one; projects: ; added 2026-11-01)\n' > "$reg"
  secondmate_registry_sync_manifest "$reg" "$case_dir/state" || fail "initial sync failed"
  manifest="$case_dir/state/homes-manifest.json"
  touch -t 202001010000 "$manifest"
  before=$(stat_mtime_inode "$manifest")
  secondmate_registry_sync_manifest "$reg" "$case_dir/state" || fail "idempotent sync failed"
  after=$(stat_mtime_inode "$manifest")
  assert_equals "$before" "$after" "byte-identical sync must keep mtime and inode unchanged"

  # Byte-identical manifest with loose permissions (0644) must be tightened to 0600 without rewriting.
  chmod 644 "$manifest"
  secondmate_registry_sync_manifest "$reg" "$case_dir/state" || fail "permission repair sync failed"
  after=$(stat_mtime_inode "$manifest")
  assert_equals "$before" "$after" "0644 no-op sync must restore 0600 while preserving mtime and inode"

  printf -- '- sm-two - Two summary (home: /tmp/sm-two; scope: two; projects: ; added 2026-11-02)\n' >> "$reg"
  secondmate_registry_sync_manifest "$reg" "$case_dir/state" || fail "updated sync failed"
  after=$(stat_mtime_inode "$manifest")
  [ "$before" != "$after" ] || fail "changed registry must replace manifest atomically"
  assert_equals "2" "$(jq -r '.entries | length' "$manifest")" "updated entry count"

  # Refuse symlinked state_dir (with and without trailing slashes).
  ln -s "$case_dir/outside" "$case_dir/state-link"
  rc=0
  secondmate_registry_sync_manifest "$reg" "$case_dir/state-link" || rc=$?
  [ "$rc" -ne 0 ] || fail "symlinked state_dir must be refused"
  rc=0
  secondmate_registry_sync_manifest "$reg" "$case_dir/state-link//" || rc=$?
  [ "$rc" -ne 0 ] || fail "symlinked state_dir with trailing slashes must be refused"
  local spelling
  for spelling in "state-link/." "state-link/./" "state-link//.//"; do
    rc=0
    secondmate_registry_sync_manifest "$reg" "$case_dir/$spelling" || rc=$?
    [ "$rc" -ne 0 ] || fail "symlinked state_dir spelled $spelling must be refused"
  done
  assert_absent "$case_dir/outside/homes-manifest.json" "symlinked state_dir must not write outside"

  # Refuse symlinked target file.
  sentinel="$case_dir/outside/sentinel.json"
  printf 'untouched\n' > "$sentinel"
  rm -f "$manifest"
  ln -s "$sentinel" "$manifest"
  rc=0
  secondmate_registry_sync_manifest "$reg" "$case_dir/state" || rc=$?
  [ "$rc" -ne 0 ] || fail "symlinked homes-manifest.json must be refused"
  assert_equals "untouched" "$(cat "$sentinel")" "symlinked target must remain untouched"

  # Refuse symlinked registry file (with and without trailing slash).
  rm -f "$manifest"
  ln -s "$reg" "$case_dir/data/reg-link.md"
  rc=0
  secondmate_registry_sync_manifest "$case_dir/data/reg-link.md" "$case_dir/state" || rc=$?
  [ "$rc" -ne 0 ] || fail "symlinked registry must be refused"
  rc=0
  secondmate_registry_sync_manifest "$case_dir/data/reg-link.md/" "$case_dir/state" || rc=$?
  [ "$rc" -ne 0 ] || fail "symlinked registry with trailing slash must be refused"
  pass "cmp -s preserves mtime, enforces 0600 on unchanged sync, and refuses symlinks in every spelling"
}

test_home_seed_teardown_remote_rollback_and_bootstrap_sync() {
  local case_dir="$TMP_ROOT/lifecycle" main_home sub_home sub_real fakebin out rc=0 before after
  main_home="$case_dir/main-home"
  sub_home="$case_dir/sm-local"
  mkdir -p "$main_home/data" "$main_home/state" "$main_home/config" "$main_home/projects" "$case_dir/user-home"
  printf 'manual\n' > "$main_home/config/backlog-backend"
  printf 'tmux\n' > "$main_home/config/backend"
  printf '%s\n' "$$" > "$main_home/state/.lock"

  # Seed a local project-less secondmate home -> homes-manifest.json records it.
  out=$(FM_HOME="$main_home" HOME="$case_dir/user-home" FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    FM_SECONDMATE_CHARTER="Maintain internal firstmate tooling." \
    FM_SECONDMATE_SCOPE="firstmate internal tooling" \
    "$ROOT/bin/fm-home-seed.sh" sm-local "$sub_home" --no-projects 2>&1) \
    || fail "fm-home-seed.sh failed: $out"
  sub_real=$(cd "$sub_home" && pwd -P)
  assert_present "$main_home/state/homes-manifest.json" "fm-home-seed.sh did not create homes-manifest.json"
  assert_equals "[{\"id\":\"sm-local\",\"home\":\"$sub_real\",\"remote\":false,\"host\":null}]" \
    "$(jq -c '.entries' "$main_home/state/homes-manifest.json")" \
    "manifest entry after local seed"

  # Failed fm-remote-home-seed.sh preflight rolls back both data/secondmates.md and homes-manifest.json.
  fakebin=$(fm_fakebin "$case_dir")
  cat > "$fakebin/ssh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$fakebin/ssh"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_HOME="$main_home" HOME="$case_dir/user-home" FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" FM_SSH_BIN="$fakebin/ssh" \
    FM_SECONDMATE_CHARTER="Handle remote tasks." \
    FM_SECONDMATE_SCOPE="remote tasks" \
    "$ROOT/bin/fm-remote-home-seed.sh" sm-rem badbox /srv/fm /srv/sm-rem --no-projects 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "remote seed with failing ssh should have failed: $out"
  assert_equals "[{\"id\":\"sm-local\",\"home\":\"$sub_real\",\"remote\":false,\"host\":null}]" \
    "$(jq -c '.entries' "$main_home/state/homes-manifest.json")" \
    "remote seed rollback must restore homes-manifest.json"

  # Remote seed failure on manifest sync must remove a newly scaffolded brief and restore registry.
  mv "$main_home/state/homes-manifest.json" "$case_dir/saved-manifest.json"
  mkdir -p "$main_home/state/homes-manifest.json"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_HOME="$main_home" HOME="$case_dir/user-home" FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" FM_SSH_BIN="$fakebin/ssh" \
    FM_SECONDMATE_CHARTER="Handle failing manifest remote tasks." \
    FM_SECONDMATE_SCOPE="remote manifest failure" \
    "$ROOT/bin/fm-remote-home-seed.sh" sm-rem-manifest badbox /srv/fm /srv/sm-rem-manifest --no-projects 2>&1) || rc=$?
  rmdir "$main_home/state/homes-manifest.json"
  mv "$case_dir/saved-manifest.json" "$main_home/state/homes-manifest.json"
  [ "$rc" -ne 0 ] || fail "remote seed with unpublishable manifest should have failed: $out"
  assert_absent "$main_home/data/sm-rem-manifest/brief.md" "manifest sync failure must remove newly scaffolded brief"
  assert_not_contains "$(cat "$main_home/data/secondmates.md")" "sm-rem-manifest" \
    "manifest sync failure must restore secondmates.md"

  # Retiring sm-local via fm-teardown.sh must fail and retain metadata when registry rewrite fails.
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$main_home/state/sm-local.meta" <<EOF
window=firstmate:fm-sm-local
worktree=$sub_real
project=$sub_real
harness=echo
kind=secondmate
backend=tmux
mode=secondmate
yolo=off
home=$sub_real
projects=
EOF
  cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
for last; do :; done
case "$last" in
  */secondmates.md) exit 1 ;;
esac
exec /bin/mv "$@"
SH
  chmod +x "$fakebin/mv"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_HOME="$main_home" HOME="$case_dir/user-home" \
    FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" \
    FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    "$ROOT/bin/fm-teardown.sh" sm-local 2>&1) || rc=$?
  rm -f "$fakebin/mv"
  [ "$rc" -ne 0 ] || fail "teardown must fail when secondmates.md cannot be rewritten: $out"
  assert_present "$main_home/state/sm-local.meta" "failed registry update must retain sm-local.meta for retry"

  # An unpublishable manifest must fail teardown with the registry route and task record kept for retry.
  mv "$main_home/state/homes-manifest.json" "$case_dir/saved-manifest.json"
  mkdir -p "$main_home/state/homes-manifest.json"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_HOME="$main_home" HOME="$case_dir/user-home" \
    FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" \
    FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    "$ROOT/bin/fm-teardown.sh" sm-local 2>&1) || rc=$?
  rmdir "$main_home/state/homes-manifest.json"
  mv "$case_dir/saved-manifest.json" "$main_home/state/homes-manifest.json"
  [ "$rc" -ne 0 ] || fail "teardown must fail when homes-manifest.json cannot be published: $out"
  assert_contains "$out" "homes manifest sync failed" "manifest publication failure must be reported"
  assert_present "$main_home/state/sm-local.meta" "failed manifest publication must retain sm-local.meta for retry"
  assert_contains "$(cat "$main_home/data/secondmates.md")" "- sm-local " \
    "failed manifest publication must keep the registry route for retry"

  # A registry swapped for a symlink must refuse the retry without being replaced or read through.
  mv "$main_home/data/secondmates.md" "$case_dir/real-registry.md"
  ln -s "$case_dir/real-registry.md" "$main_home/data/secondmates.md"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_HOME="$main_home" HOME="$case_dir/user-home" \
    FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" \
    FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    "$ROOT/bin/fm-teardown.sh" sm-local 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown must refuse a symlinked secondmates.md: $out"
  [ -L "$main_home/data/secondmates.md" ] || fail "teardown replaced the symlinked secondmates.md"
  assert_contains "$(cat "$case_dir/real-registry.md")" "- sm-local " "teardown must not rewrite through a symlinked registry"
  assert_present "$main_home/state/sm-local.meta" "a refused symlinked registry must retain sm-local.meta for retry"
  unlink "$main_home/data/secondmates.md"
  mv "$case_dir/real-registry.md" "$main_home/data/secondmates.md"

  out=$(PATH="$fakebin:$PATH" FM_HOME="$main_home" HOME="$case_dir/user-home" \
    FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" \
    FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    "$ROOT/bin/fm-teardown.sh" sm-local 2>&1) || fail "fm-teardown.sh retry failed: $out"
  assert_equals '[]' "$(jq -c '.entries' "$main_home/state/homes-manifest.json")" \
    "teardown must remove retired secondmate from homes-manifest.json"

  # A registry deleted before teardown must not leave its homes in the manifest.
  printf -- '- sm-gone - Gone (home: %s; scope: gone; projects: ; added 2026-11-05)\n' "$case_dir/sm-gone" \
    > "$main_home/data/secondmates.md"
  secondmate_registry_sync_manifest "$main_home/data/secondmates.md" "$main_home/state" \
    || fail "could not publish the sm-gone manifest: $SECONDMATE_REGISTRY_ERROR"
  assert_equals '["sm-gone"]' "$(jq -c '[.entries[].id]' "$main_home/state/homes-manifest.json")" "sm-gone manifest fixture"
  unlink "$main_home/data/secondmates.md"
  cat > "$main_home/state/sm-gone.meta" <<EOF
window=firstmate:fm-sm-gone
worktree=$case_dir/sm-gone
project=$case_dir/sm-gone
harness=echo
kind=secondmate
backend=tmux
mode=secondmate
yolo=off
home=$case_dir/sm-gone
projects=
EOF
  out=$(PATH="$fakebin:$PATH" FM_HOME="$main_home" HOME="$case_dir/user-home" \
    FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" \
    FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    "$ROOT/bin/fm-teardown.sh" sm-gone 2>&1) || fail "teardown with an absent registry failed: $out"
  assert_equals '[]' "$(jq -c '.entries' "$main_home/state/homes-manifest.json")" \
    "teardown with an absent registry must clear the stale homes-manifest.json"

  # Bootstrap sync: detect-only and held registry lock write nothing; unlocked mutable phase publishes idempotently.
  rm -f "$main_home/state/homes-manifest.json"
  printf -- '- sm-boot - Boot test (home: /tmp/sm-boot; scope: boot; projects: ; added 2026-11-05)\n' \
    > "$main_home/data/secondmates.md"
  FM_HOME="$main_home" HOME="$case_dir/user-home" FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1 || true
  assert_absent "$main_home/state/homes-manifest.json" "detect-only bootstrap must not write homes-manifest.json"

  local reg_lock
  reg_lock=$(secondmate_registry_lock_path "$main_home/state")
  mkdir -p "$reg_lock"
  printf '%s\n' "$$" > "$reg_lock/pid"
  FM_HOME="$main_home" HOME="$case_dir/user-home" FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1 || true
  rm -rf "$reg_lock"
  assert_absent "$main_home/state/homes-manifest.json" "bootstrap must skip manifest publish while registry lock is held"

  FM_HOME="$main_home" HOME="$case_dir/user-home" FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1 || true
  assert_present "$main_home/state/homes-manifest.json" "bootstrap did not materialize homes-manifest.json"
  assert_equals '[{"id":"sm-boot","home":"/tmp/sm-boot","remote":false,"host":null}]' \
    "$(jq -c '.entries' "$main_home/state/homes-manifest.json")" \
    "bootstrap manifest contents"
  touch -t 202001010000 "$main_home/state/homes-manifest.json"
  before=$(stat_mtime_inode "$main_home/state/homes-manifest.json")
  FM_HOME="$main_home" HOME="$case_dir/user-home" FM_STATE_OVERRIDE="$main_home/state" FM_DATA_OVERRIDE="$main_home/data" FM_CONFIG_OVERRIDE="$main_home/config" FM_PROJECTS_OVERRIDE="$main_home/projects" \
    FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1 || true
  after=$(stat_mtime_inode "$main_home/state/homes-manifest.json")
  assert_equals "$before" "$after" "repeat bootstrap must preserve homes-manifest.json mtime"
  pass "fm-home-seed, fm-remote-home-seed rollback, fm-teardown, and fm-bootstrap keep homes-manifest.json synchronized"
}

test_absent_registry_emits_empty_manifest_with_0600
test_mixed_entries_omit_prose_and_count_unparsed_lines
test_undecodable_rows_and_inaccessible_registry_never_publish_wrong_homes
test_idempotent_sync_preserves_mtime_and_refuses_symlinks
test_home_seed_teardown_remote_rollback_and_bootstrap_sync
