#!/usr/bin/env bash
# Behavior tests for bin/fm-mail.sh.
#
# fm-mail.sh is a network mail client, so these tests exercise only the paths
# that need no real IMAP/SMTP connection: the config-validation dry run, the
# read-only `status` surface, and the CLI usage/help plumbing. All of them go
# through the executable public interface of bin/fm-mail.sh and never assert
# internal source bytes.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MAIL="$ROOT/bin/fm-mail.sh"
TMP_ROOT=$(fm_test_tmproot fm-mail)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR"

mail_link_bin() {
  local hb="$1/bin" f
  mkdir -p "$hb" "$1/state"
  for f in fm-wake-lib.sh fm-lock-core-lib.sh fm-slot-lock-lib.sh fm-path-lib.sh fm_supervision_store.py; do
    [ -e "$hb/$f" ] || ln -s "$ROOT/bin/$f" "$hb/$f"
  done
}

mail_fake_py() {
  local fk=$1 body=$2
  cat > "$fk/python3" <<SH
#!/usr/bin/env bash
case "\$*" in
  *fm_supervision_store.py*)
    [ -z "\${FM_MAIL_TEST_FAIL_STORE_OP:-}" ] || case "\$*" in *"\$FM_MAIL_TEST_FAIL_STORE_OP"*) exit 1 ;; esac
    exec "$FM_TEST_REAL_PYTHON3" "\$@" ;;
esac
$body
SH
  chmod +x "$fk/python3"
}

test_missing_secret_fails_cleanly() {
  local out rc
  env -u FM_MAIL_USER -u FM_MAIL_PASS -u FM_IMAP_HOST -u FM_SMTP_HOST \
    FM_HOME="$HOME_DIR" "$MAIL" status >"$TMP_ROOT/out" 2>"$TMP_ROOT/err"
  rc=$?
  expect_code 1 "$rc" "status without configuration must fail"
  out=$(cat "$TMP_ROOT/err")
  assert_contains "$out" "FM_MAIL_USER" "missing-config error names the missing variable"
  assert_contains "$out" "FM_MAIL_*" "missing-config error names the configuration family"
  assert_not_contains "$out" "test-pass" "missing-config error never leaks a secret"
  pass "fm-mail: missing required configuration fails cleanly naming the variable"
}

test_env_overrides_env_file() {
  local env_home out
  env_home="$TMP_ROOT/envfile-home"
  mkdir -p "$env_home"
  cat > "$env_home/.env" <<'EOF'
FM_MAIL_USER=fromfile@example.com
FM_MAIL_PASS=filepass
FM_IMAP_HOST=imap.file.invalid
FM_SMTP_HOST=smtp.file.invalid
EOF
  # No environment: .env supplies the configuration.
  out=$(FM_HOME="$env_home" "$MAIL" status 2>&1)
  assert_contains "$out" "mail account: fromfile@example.com" "status uses .env when environment is unset"
  # A single environment value wins for that key; the other keys still come
  # from .env, matching the Relay/FMX "env wins over .env" contract.
  out=$(FM_MAIL_USER=fromenv@example.com FM_HOME="$env_home" "$MAIL" status 2>&1)
  assert_contains "$out" "mail account: fromenv@example.com" "environment overrides .env for a direct invocation"
  pass "fm-mail: environment values override the .env file"
}

test_status_without_network() {
  local out rc
  out=$(FM_MAIL_USER="test@example.com" FM_MAIL_PASS="test-pass" \
    FM_IMAP_HOST="imap.test.invalid" FM_SMTP_HOST="smtp.test.invalid" \
    FM_HOME="$HOME_DIR" "$MAIL" status 2>&1)
  rc=$?
  expect_code 0 "$rc" "status with configuration must succeed without network"
  assert_contains "$out" "mail account: test@example.com" "status prints the configured account"
  assert_contains "$out" "imap.test.invalid:993" "status prints the configured imap endpoint"
  assert_contains "$out" "smtp.test.invalid:465" "status prints the configured smtp endpoint"
  assert_contains "$out" "cursor:" "status prints the cursor line"
  pass "fm-mail: status succeeds without network and prints configuration"
}

test_help_plumbing() {
  local out rc
  out=$(FM_MAIL_USER="test@example.com" FM_MAIL_PASS="test-pass" \
    FM_IMAP_HOST="imap.test.invalid" FM_SMTP_HOST="smtp.test.invalid" \
    FM_HOME="$HOME_DIR" "$MAIL" --help 2>&1)
  rc=$?
  expect_code 0 "$rc" "--help must exit 0"
  assert_contains "$out" "read" "--help lists the read subcommand"
  assert_contains "$out" "send" "--help lists the send subcommand"
  assert_contains "$out" "poll" "--help lists the poll subcommand"
  assert_contains "$out" "status" "--help lists the status subcommand"
  pass "fm-mail: --help prints usage for every subcommand"
}

test_unknown_subcommand_prints_usage() {
  local out rc
  out=$(FM_MAIL_USER="test@example.com" FM_MAIL_PASS="test-pass" \
    FM_IMAP_HOST="imap.test.invalid" FM_SMTP_HOST="smtp.test.invalid" \
    FM_HOME="$HOME_DIR" "$MAIL" bogus 2>&1)
  rc=$?
  expect_code 1 "$rc" "unknown subcommand must exit 1"
  assert_contains "$out" "read" "unknown subcommand prints usage"
  assert_contains "$out" "status" "unknown subcommand prints usage"
  pass "fm-mail: unknown subcommand prints usage and exits non-zero"
}

test_no_secret_leaked_to_status() {
  local out
  out=$(FM_MAIL_USER="test@example.com" FM_MAIL_PASS="test-pass" \
    FM_IMAP_HOST="imap.test.invalid" FM_SMTP_HOST="smtp.test.invalid" \
    FM_HOME="$HOME_DIR" "$MAIL" status 2>&1)
  assert_not_contains "$out" "test-pass" "status must never print the password"
  pass "fm-mail: status never prints the password"
}

test_send_passes_body() {
  local fakebin body_file stdin_file
  fakebin=$(fm_fakebin "$TMP_ROOT")
  stdin_file="$TMP_ROOT/stdin_capture.txt"

  # Fake python3 that reads stdin (the body pipe) and writes it to a file.
  cat > "$fakebin/python3" <<'SH'
#!/usr/bin/env bash
cat > "${FM_MAIL_TEST_STDIN_FILE:-/dev/null}"
exit 0
SH
  chmod +x "$fakebin/python3"

  body_file="$TMP_ROOT/body.txt"
  printf '%s' "hello world" > "$body_file"
  export FM_MAIL_TEST_STDIN_FILE="$stdin_file"
  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=h FM_SMTP_HOST=h \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" send to@example.com subj "hello world" 2>&1) || rc=$?
  expect_code 0 "$rc" "send with body must succeed"
  local captured
  captured=$(cat "$stdin_file" 2>/dev/null || echo "")
  assert_contains "$captured" "hello world" "send passes body through stdin to python3"
  pass "fm-mail: send passes body not empty through stdin"
}

test_poll_error_propagates() {
  local fakebin
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'echo "fm-mail poll error: connection refused" >&2; exit 1'

  local out rc=0
  out=$(env -u FM_MAIL_USER -u FM_MAIL_PASS -u FM_IMAP_HOST -u FM_SMTP_HOST \
    FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must propagate python3 errors"
  assert_contains "$out" "connection refused" "poll error message is visible"
  pass "fm-mail: poll propagates errors instead of swallowing them"
}

test_poll_dedupes_surfaces_by_uid() {
  local fakebin
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_fake_py "$fakebin" 'printf "uidvalidity\t10001\n42\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'
  mail_link_bin "$HOME_DIR"

  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "poll must succeed when python3 lists mail"
  assert_contains "$out" "woke for 42" "first poll wakes the new uid"
  assert_contains "$(fm_test_wake_lines "$HOME_DIR/state")" "mail from alice@example.com" "wake queue names the sender"
  assert_contains "$(cat "$HOME_DIR/state/.mail-seen" 2>/dev/null)" "42" "cursor records the surfaced uid"

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "second poll must succeed"
  assert_not_contains "$out" "woke for 42" "re-polling the same uid must not re-wake"
  assert_contains "$out" "no new mail" "second poll reports no new mail"
  assert_not_contains "$(cat "$HOME_DIR/state/.mail-seen" 2>/dev/null)" $'\t' \
    "heal must record only the uid, not a tagged journal field, into the cursor"
  pass "fm-mail: poll surfaces each new uid exactly once"
}

test_poll_resurfaces_uid_after_generation_change() {
  local fakebin
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t30003\n77\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'

  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "first-generation poll must succeed"
  assert_contains "$out" "woke for 77" "first generation wakes uid 77"

  mail_fake_py "$fakebin" 'printf "uidvalidity\t40004\n77\t2026-09-06T00:00:00Z\tbob@example.com\tAgain\n"'

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "second-generation poll must succeed"
  assert_contains "$out" "woke for 77" "reused uid wakes again under a new generation"
  pass "fm-mail: generation change prevents a reused uid from being suppressed"
}

test_poll_heals_wake_without_cursor_record() {
  local fakebin
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t60006\n99\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'

  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "first poll must succeed"
  assert_contains "$out" "woke for 99" "first poll wakes uid 99"

  printf 'uidvalidity=60006\n' > "$HOME_DIR/state/.mail-seen"

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "healing poll must succeed"
  assert_not_contains "$out" "woke for 99" "healing poll must not re-wake the queued mail"
  assert_contains "$(cat "$HOME_DIR/state/.mail-seen" 2>/dev/null)" "99" "healing poll restores the cursor record"
  local wakeq
  wakeq=$(fm_test_wake_lines "$HOME_DIR/state" | grep -c "check: mail 99" || true)
  expect_code 1 "$wakeq" "queued wake is still appended exactly once"
  pass "fm-mail: poll heals a wake whose cursor record was interrupted"
}

test_poll_serializes_overlapping_invocations() {
  local fakebin
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'sleep 0.2; printf "uidvalidity\t50005\n88\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'

  local combined woke_count
  FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll >"$TMP_ROOT/poll-a.out" 2>&1 &
  FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll >"$TMP_ROOT/poll-b.out" 2>&1 &
  wait

  combined="$(cat "$TMP_ROOT/poll-a.out" "$TMP_ROOT/poll-b.out")"
  woke_count=$(printf '%s' "$combined" | grep -c "woke for 88" || true)
  expect_code 1 "$woke_count" "overlapping polls surface uid 88 exactly once"
  local wakeq
  wakeq=$(fm_test_wake_lines "$HOME_DIR/state" | grep -c "check: mail 88" || true)
  expect_code 1 "$wakeq" "overlapping polls append exactly one wake for uid 88"
  pass "fm-mail: the poll lock serializes overlapping polls so mail wakes exactly once"
}

test_poll_recovers_journaled_wake_after_ack() {
  local fakebin
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t70007\n55\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'

  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "first poll must succeed"
  assert_contains "$out" "woke for 55" "first poll wakes uid 55"

  printf 'uidvalidity=70007\n' > "$HOME_DIR/state/.mail-seen"
  printf '%s\t%s\n' '70007' '55' > "$HOME_DIR/state/.mail-woken"
  fm_test_store "$HOME_DIR/state" wake remove-key check "mail:70007/55" >/dev/null

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "recovery poll must succeed"
  assert_not_contains "$out" "woke for 55" "recovery must not re-wake the acked mail"
  assert_contains "$(cat "$HOME_DIR/state/.mail-seen" 2>/dev/null)" "55" "journal heal restores the cursor record"
  local wakeq
  wakeq=$(fm_test_wake_lines "$HOME_DIR/state" | grep -c "check: mail 55" || true)
  expect_code 0 "$wakeq" "recovery must not append a second wake for uid 55"
  pass "fm-mail: journal recovers a wake the drain already acknowledged"
}

test_poll_duplicate_wakes_on_interrupted_poll() {
  local fakebin interrupted_home out rc=0 wakeq
  fakebin=$(fm_fakebin "$TMP_ROOT")
  interrupted_home="$TMP_ROOT/interrupted-home"
  mail_link_bin "$interrupted_home"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t80008\n33\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$interrupted_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "first poll must succeed"
  assert_contains "$out" "woke for 33" "first poll wakes uid 33"
  assert_contains "$(cat "$interrupted_home/state/.mail-woken" 2>/dev/null)" "80008" \
    "first poll writes the journal generation"
  assert_contains "$(cat "$interrupted_home/state/.mail-woken" 2>/dev/null)" "33" \
    "first poll writes the journal uid"

  printf 'uidvalidity=80008\n' > "$interrupted_home/state/.mail-seen"
  : > "$interrupted_home/state/.mail-woken"
  wakeq=$(fm_test_wake_lines "$interrupted_home/state" | grep -c "check: mail 33" || true)
  expect_code 1 "$wakeq" "the wake row survived the simulated interruption"

  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$interrupted_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "healing poll must succeed"
  assert_not_contains "$out" "woke for 33" "healing poll must not duplicate the queued mail"
  assert_contains "$(cat "$interrupted_home/state/.mail-seen" 2>/dev/null)" "33" \
    "healing poll records the uid from the queued wake key"
  wakeq=$(fm_test_wake_lines "$interrupted_home/state" | grep -c "check: mail 33" || true)
  expect_code 1 "$wakeq" "the queued wake row stays appended exactly once"
  pass "fm-mail: a poll interrupted before evidence writes does not duplicate on recovery"
}

test_poll_acknowledged_wake_evading_recovery() {
  local fakebin acked_home out rc=0 wakeq
  fakebin=$(fm_fakebin "$TMP_ROOT")
  acked_home="$TMP_ROOT/acked-home"
  mail_link_bin "$acked_home"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n44\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$acked_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "first poll must succeed"
  assert_contains "$out" "woke for 44" "first poll wakes uid 44"

  printf 'uidvalidity=90009\n' > "$acked_home/state/.mail-seen"
  printf '%s\t%s\n' '90009' '44' > "$acked_home/state/.mail-woken"
  fm_test_store "$acked_home/state" wake remove-key check "mail:90009/44" >/dev/null

  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$acked_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "recovery poll must succeed"
  assert_not_contains "$out" "woke for 44" "recovery must not re-wake the acknowledged mail"
  assert_contains "$(cat "$acked_home/state/.mail-seen" 2>/dev/null)" "44" \
    "journal heal records the acknowledged uid in the cursor"
  assert_equals "" "$(cat "$acked_home/state/.mail-woken" 2>/dev/null)" \
    "journal is cleared once every uid is durably recorded"
  wakeq=$(fm_test_wake_lines "$acked_home/state" | grep -c "check: mail 44" || true)
  expect_code 0 "$wakeq" "recovery must not append a second wake for uid 44"
  pass "fm-mail: an acknowledged wake whose cursor record was lost is recovered from the journal"
}

test_poll_legacy_wake_does_not_leak_into_generation() {
  local fakebin
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n42\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'
  printf 'uidvalidity=90009\n' > "$HOME_DIR/state/.mail-seen"
  fm_test_store "$HOME_DIR/state" wake append check "mail:42" "check: mail 42 - legacy" >/dev/null

  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "poll with a queued legacy wake must succeed"
  assert_contains "$out" "woke for 42" "a reused uid must still wake under the current generation"
  pass "fm-mail: a legacy generation-less wake never marks a reused uid surfaced"
}

test_poll_missing_wake_lib_does_not_suppress() {
  local fakebin miss_home miss_bin
  fakebin=$(fm_fakebin "$TMP_ROOT")
  miss_home="$TMP_ROOT/misslib-home"
  miss_bin="$TMP_ROOT/misslib-bin"
  mkdir -p "$miss_home" "$miss_bin"
  cp "$ROOT/bin/fm-mail.sh" "$miss_bin/fm-mail.sh"
  cp "$ROOT/bin/fm-mail.py" "$miss_bin/fm-mail.py"
  chmod +x "$miss_bin/fm-mail.sh"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t10010\n33\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'

  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$miss_home" PATH="$fakebin:$PATH" \
    "$miss_bin/fm-mail.sh" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must stop when the wake library is missing"
  assert_contains "$out" "fm-wake-lib.sh missing" "missing-lib error names the wake library"
  assert_not_contains "$(cat "$miss_home/state/.mail-seen" 2>/dev/null)" "33" "a failed wake must never be committed to the cursor"
  pass "fm-mail: a missing wake library fails the poll instead of suppressing mail"
}

test_poll_rolls_back_wake_without_durable_record() {
  local fakebin roll_home
  fakebin=$(fm_fakebin "$TMP_ROOT")
  roll_home="$TMP_ROOT/rollback-home"
  mail_link_bin "$roll_home"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n66\t2026-09-05T00:00:00Z\nalice@example.com\tHello\n"'

  printf 'uidvalidity=90009\n' > "$roll_home/state/.mail-seen"
  : > "$roll_home/state/.mail-woken"
  chmod 0400 "$roll_home/state/.mail-seen" "$roll_home/state/.mail-woken"
  [ -w "$roll_home/state/.mail-seen" ] && { echo "fixture unexpected: cursor still writable"; return 1; }

  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$roll_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail when no durable record can be written"
  assert_contains "$out" "rolled back" "poll reports the wake was rolled back"
  local wakeq
  wakeq=$(fm_test_wake_lines "$roll_home/state" | grep -c "check: mail 66" || true)
  expect_code 0 "$wakeq" "rolled-back wake must not stay queued without a durable record"

  chmod 0600 "$roll_home/state/.mail-seen" "$roll_home/state/.mail-woken"
  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$roll_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "retry poll must succeed"
  assert_contains "$out" "woke for 66" "retry poll surfaces the mail exactly once"
  wakeq=$(fm_test_wake_lines "$roll_home/state" | grep -c "check: mail 66" || true)
  expect_code 1 "$wakeq" "retry poll appends exactly one wake for uid 66"
  pass "fm-mail: a wake with no durable record is rolled back, not left ackable"
}

test_poll_rollback_failure_never_leaves_unrecorded_ackable_wake() {
  local fakebin roll_home
  fakebin=$(fm_fakebin "$TMP_ROOT")
  roll_home="$TMP_ROOT/rollback-failure-home"
  mail_link_bin "$roll_home"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n88\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'

  printf 'uidvalidity=90009\n' > "$roll_home/state/.mail-seen"
  : > "$roll_home/state/.mail-woken"
  chmod 0400 "$roll_home/state/.mail-seen" "$roll_home/state/.mail-woken"
  [ -w "$roll_home/state/.mail-seen" ] && { echo "fixture unexpected: cursor still writable"; return 1; }

  local out rc=0
  out=$(FM_MAIL_TEST_FAIL_STORE_OP="remove-key" FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$roll_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail when the wake can be neither recorded nor rolled back"
  assert_not_contains "$out" "rolled back (journal and cursor writes failed)" "poll must not report a rollback it did not achieve"
  assert_contains "$out" "could not be rolled back or durably recorded" "poll reports the honest rollback-failure outcome"
  assert_not_contains "$(cat "$roll_home/state/.mail-seen" 2>/dev/null)" "88" "a failed wake must never be committed to the cursor"

  chmod 0600 "$roll_home/state/.mail-seen" "$roll_home/state/.mail-woken"
  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$roll_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "retry poll must succeed after access is restored"
  assert_contains "$out" "no new mail" "retry poll heals the retained wake without re-waking"
  assert_not_contains "$out" "woke for 88" "retry poll must not surface the mail a second time"
  assert_contains "$(cat "$roll_home/state/.mail-seen")" "88" "retry poll records the retained wake's uid in the cursor"
  local wakeq
  wakeq=$(fm_test_wake_lines "$roll_home/state" | grep -c "check: mail 88" || true)
  expect_code 1 "$wakeq" "the retained wake row stays queued for the drain exactly once"
  pass "fm-mail: a rollback failure never releases a wake the drain could acknowledge without a durable record"
}

test_poll_retry_surfaces_under_new_mail_flood() {
  local harness out
  harness="$TMP_ROOT/retry-budget-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_POLL_MAX_WAKES': '4',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'51 52 53 54 55 56 57 58 59 60 61 62 63 64 65 66 67 68 69 70 41'])
        if cmd == 'fetch':
            return ('OK', [(b'', b'Subject: good\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[3])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  # cap=4 reserves retry_budget = max(1, 4//4) = 1. Twenty new uids (51-70)
  # exceed the new window (max(4*4, 4+10) = 16) and would fill the cap alone;
  # the recovering retry uid 41, sliced separately, must still take its slot.
  {
    printf 'uidvalidity=90009\n'
    printf '41\n'
  } > "$HOME_DIR/state/.mail-seen"
  printf '41\n' > "$HOME_DIR/state/.mail-retry"

  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" "$ROOT/bin/fm-mail.py" 2>&1)
  assert_contains "$out" $'41\t\ta@b.c\tgood\tretry' "recovered metadata surfaces despite the new-mail flood"
  pass "fm-mail: the reserved retry budget survives a new-mail flood"
}

test_poll_cap_one_alternates_new_and_retry() {
  local harness out1 out2 rc1=0 rc2=0
  harness="$TMP_ROOT/cap-one-turn-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_TURN': sys.argv[3],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'90 100'])
        if cmd == 'fetch':
            return ('OK', [(b'', b'Subject: good\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  # uid 90 is cursor-recorded and in the retry set (recovered degraded mail);
  # uid 100 is new unseen mail. cap=1 leaves one contended slot, so the poll
  # alternates: the first poll surfaces new mail and the next surfaces the
  # recovered retry metadata, and neither class can starve the other.
  {
    printf 'uidvalidity=90009\n'
    printf '90\n'
  } > "$HOME_DIR/state/.mail-seen"
  printf '90\n' > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-turn"

  out1=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-turn" "$ROOT/bin/fm-mail.py" 2>&1) || rc1=$?
  expect_code 0 "$rc1" "first contended poll must succeed"
  assert_contains "$out1" $'100\t\ta@b.c\tgood\tok' "the first contended slot surfaces new mail"
  assert_not_contains "$out1" $'90\t' "the retry recovery waits its turn"

  out2=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-turn" "$ROOT/bin/fm-mail.py" 2>&1) || rc2=$?
  expect_code 0 "$rc2" "second contended poll must succeed"
  assert_contains "$out2" $'90\t\ta@b.c\tgood\tretry' "the second contended slot surfaces the recovered retry metadata"
  assert_not_contains "$out2" $'100\t' "new mail waits its turn"
  pass "fm-mail: a single contended slot alternates between new mail and retry recovery"
}

test_poll_cap_one_does_not_advance_unexamined_retry_window() {
  local harness out1 out2 pos1 pos2 rc1=0 rc2=0
  harness="$TMP_ROOT/cap-one-retry-pos-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_TURN': sys.argv[3],
    'FM_MAIL_RETRY_POS': sys.argv[4],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'71 72 73 74 75 76 77 78 79 80 81 82 100'])
        if cmd == 'fetch':
            return ('OK', [(b'', b'Subject: good\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[5])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  # 12 retry uids plus one new uid, cap=1. The first contended poll spends the
  # slot on new mail (retry_budget=0) and must leave the retry-scan position
  # unchanged so the next poll still examines retries 71-81 instead of wrapping
  # to 82.
  {
    printf 'uidvalidity=90009\n'
    for u in 71 72 73 74 75 76 77 78 79 80 81 82; do
      printf '%s\n' "$u"
    done
  } > "$HOME_DIR/state/.mail-seen"
  : > "$HOME_DIR/state/.mail-retry"
  for u in 71 72 73 74 75 76 77 78 79 80 81 82; do
    printf '%s\n' "$u" >> "$HOME_DIR/state/.mail-retry"
  done
  : > "$HOME_DIR/state/.mail-turn"
  : > "$HOME_DIR/state/.mail-retry-pos"

  out1=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-turn" "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc1=$?
  expect_code 0 "$rc1" "first contended poll must succeed"
  assert_contains "$out1" $'100\t\ta@b.c\tgood\tok' "the first contended slot surfaces new mail"
  assert_not_contains "$out1" $'71\t' "retry recovery waits its turn"
  pos1=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "" "$pos1" "retry_budget 0 must not advance the retry-scan position"

  out2=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-turn" "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc2=$?
  expect_code 0 "$rc2" "second contended poll must succeed"
  assert_contains "$out2" $'71\t\ta@b.c\tgood\tretry' "the unexamined retry window is scanned from the start"
  assert_not_contains "$out2" $'82\t' "the scan must not wrap over the unexamined window"
  pos2=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "" "$pos2" "position does not advance while a retry row is emitted"
  pass "fm-mail: a zero retry budget leaves the retry-scan position unchanged"
}

test_poll_cap_one_never_suppresses_new_mail() {
  local harness out
  harness="$TMP_ROOT/cap-one-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'61 41'])
        if cmd == 'fetch':
            return ('OK', [(b'', b'Subject: good\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[3])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  # cap=1 with a retry present would compute new_budget=0; the fix guarantees
  # new mail keeps at least one slot, so uid 61 surfaces and the retry waits.
  {
    printf 'uidvalidity=90009\n'
    printf '41\n'
  } > "$HOME_DIR/state/.mail-seen"
  printf '41\n' > "$HOME_DIR/state/.mail-retry"

  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" "$ROOT/bin/fm-mail.py" 2>&1)
  assert_contains "$out" $'61\t\ta@b.c\tgood\tok' "new mail keeps its slot when the cap is one"
  pass "fm-mail: a cap of one never suppresses new mail while retries exist"
}

test_poll_restores_retry_when_recovered_wake_cannot_append() {
  local fakebin out rc=0
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n77\t\tfrom@x\tRe: hi\tretry\n"'
  printf 'uidvalidity=90009\n77\n' > "$HOME_DIR/state/.mail-seen"
  printf '77\n' > "$HOME_DIR/state/.mail-retry"

  out=$(FM_MAIL_TEST_FAIL_STORE_OP="wake append" FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail when the recovered wake cannot be appended"
  assert_contains "$(cat "$HOME_DIR/state/.mail-retry" 2>/dev/null)" "77" "the retry record is restored so the recovered metadata can be re-fetched"
  pass "fm-mail: a recovered wake that cannot append restores the retry instead of stranding the metadata"
}

test_poll_death_between_retry_remove_and_publish_does_not_strand() {
  local fakebin test_home out rc=0 wakeq
  fakebin=$(fm_fakebin "$TMP_ROOT")
  test_home="$TMP_ROOT/retry-survives-failed-publish-home"
  mail_link_bin "$test_home"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n77\t2026-09-05T00:00:00Z\tfrom@x\tRe: hi\tretry\n"'
  printf 'uidvalidity=90009\n77\n' > "$test_home/state/.mail-seen"
  printf '77\n' > "$test_home/state/.mail-retry"

  out=$(FM_MAIL_TEST_FAIL_STORE_OP="wake append" FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$test_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail closed when the recovered wake cannot be published"
  assert_contains "$out" "wake append failed for 77" "poll reports the failed wake append"
  assert_grep "77" "$test_home/state/.mail-retry" "retry entry survives a failed publish"
  assert_not_contains "$(fm_test_wake_lines "$test_home/state")" "check: mail 77" \
    "no wake is queued when publish fails"

  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$test_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "follow-up poll must succeed and recover the metadata"
  assert_contains "$out" "woke for 77" "follow-up poll re-surfaces the recovered uid"
  assert_contains "$(cat "$test_home/state/.mail-seen" 2>/dev/null)" "77" \
    "follow-up poll records the uid in the cursor"
  wakeq=$(fm_test_wake_lines "$test_home/state" | grep -c "check: mail 77" || true)
  expect_code 1 "$wakeq" "exactly one recovery wake is queued"
  pass "fm-mail: a death between retry remove and wake publish cannot strand recovered metadata"
}

test_poll_fails_closed_when_poll_list_fails() {
  local fakebin out rc=0
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  # shellcheck disable=SC2016 # the single-quoted script expands in the fake python3 shell
  mail_fake_py "$fakebin" 'if [ -f "$FM_POLL_FAIL_MARKER" ]; then echo "fm-mail poll error: simulated failure" >&2; exit 1; fi
printf "uidvalidity\t90009\n7\t\tfrom@x\tnew mail\tok\n"'
  printf 'uidvalidity=90009\n' > "$HOME_DIR/state/.mail-seen"
  touch "$HOME_DIR/fail.marker"

  out=$(FM_POLL_FAIL_MARKER="$HOME_DIR/fail.marker" FM_MAIL_USER=test FM_MAIL_PASS=pass \
    FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail when poll_list fails"
  assert_not_contains "$out" "woke for 7" "nothing is woken from a failed poll_list"
  assert_not_contains "$out" "no new mail" "a failed poll is not reported as no new mail"

  rm -f "$HOME_DIR/fail.marker"
  rc=0
  out=$(FM_POLL_FAIL_MARKER="$HOME_DIR/fail.marker" FM_MAIL_USER=test FM_MAIL_PASS=pass \
    FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "a later poll must succeed, proving the mail-seen lock was released"
  assert_contains "$out" "woke for 7" "the later poll wakes the new mail"
  pass "fm-mail: a failed poll_list fails closed, wakes nothing, and releases the lock"
}

test_poll_fails_closed_when_retry_clear_fails() {
  local fakebin out rc=0 test_home wakeq
  fakebin=$(fm_fakebin "$TMP_ROOT")
  test_home="$TMP_ROOT/retry-clear-fail-home"
  mail_link_bin "$test_home"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n77\t\tfrom@x\tRe: hi\tretry\n"'
  printf 'uidvalidity=90009\n77\n' > "$test_home/state/.mail-seen"
  printf '77\n' > "$test_home/state/.mail-retry"
  chmod 0000 "$test_home/state/.mail-retry"

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$test_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail when the retry record cannot be cleared"
  assert_contains "$out" "could not clear retry for recovered 77 after publish" "failure names the post-publish retry cleanup"
  assert_contains "$(fm_test_wake_lines "$test_home/state")" "check: mail 77" "the recovery wake was already published before the cleanup failed"
  wakeq=$(fm_test_wake_lines "$test_home/state" | grep -c "check: mail 77" || true)
  expect_code 1 "$wakeq" "exactly one recovery wake is queued after the failed clear"

  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$test_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "a later poll must still fail closed while the retry record cannot be cleared"
  assert_not_contains "$out" "woke for 77" "a later poll must not re-append a recovery wake"
  wakeq=$(fm_test_wake_lines "$test_home/state" | grep -c "check: mail 77" || true)
  expect_code 1 "$wakeq" "the queued recovery wake is not duplicated while the retry clear keeps failing"

  chmod 0600 "$test_home/state/.mail-retry"
  assert_grep "77" "$test_home/state/.mail-retry" "the retry entry remains for the next poll to clear"
  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$test_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "poll must succeed once the retry record can be cleared"
  assert_not_contains "$out" "woke for 77" "clearing the retry record must not re-wake the uid"
  assert_not_contains "$(cat "$test_home/state/.mail-retry" 2>/dev/null || true)" "77" \
    "the retry entry is cleared without a duplicate wake"
  wakeq=$(fm_test_wake_lines "$test_home/state" | grep -c "check: mail 77" || true)
  expect_code 1 "$wakeq" "exactly one recovery wake remains after a successful retry clear"
  pass "fm-mail: a failed retry clear fails the poll; the published wake stays and the retry entry remains"
}

test_poll_fails_closed_when_stale_retry_clear_fails() {
  local fakebin out rc=0 test_home
  fakebin=$(fm_fakebin "$TMP_ROOT")
  test_home="$TMP_ROOT/stale-retry-clear-fail-home"
  mail_link_bin "$test_home"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n77\t2026-09-05T00:00:00Z\tfrom@x\tHello\tok\n"'
  printf 'uidvalidity=90009\n' > "$test_home/state/.mail-seen"
  printf '77\n' > "$test_home/state/.mail-retry"
  chmod 0000 "$test_home/state/.mail-retry"

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$test_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail when a stale retry cannot be cleared after wake"
  assert_contains "$out" "could not clear retry for recovered 77 after publish" "failure names the post-publish retry cleanup"
  assert_contains "$(fm_test_wake_lines "$test_home/state")" "check: mail 77" "the wake already landed before the cleanup failure"
  chmod 0600 "$test_home/state/.mail-retry"
  assert_grep "77" "$test_home/state/.mail-retry" "the stale retry entry remains for the next poll to clear"
  pass "fm-mail: a failed stale-retry clear fails the poll instead of silently leaving a duplicate-wake entry"
}

test_assert_equals_rejects_mismatch() {
  if ( assert_equals "11" "10" "deliberate mismatch" ) >/dev/null 2>&1; then
    fail "assert_equals must fail when expected and actual differ"
  fi
  assert_equals "11" "11" "matching values must pass"
  pass "tests/lib: assert_equals fails on mismatch so cursor assertions cannot false-pass"
}

test_poll_fails_closed_when_retry_unwritable() {
  local fakebin out rc=0
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n77\t\t(no header)\tunfetchable header - see fm-mail read\tdegraded\n"'
  printf 'uidvalidity=90009\n' > "$HOME_DIR/state/.mail-seen"
  : > "$HOME_DIR/state/.mail-retry"
  chmod 0400 "$HOME_DIR/state/.mail-retry"

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail when the retry record cannot be written"
  assert_not_contains "$out" "woke for 77" "no wake is emitted before the retry record"
  assert_not_contains "$(cat "$HOME_DIR/state/.mail-seen" 2>/dev/null)" "77" "a failed retry write must not cursor-record the uid"
  chmod 0600 "$HOME_DIR/state/.mail-retry"
  pass "fm-mail: a failed retry write fails the poll instead of losing recovery"
}

test_poll_journal_failure_never_cursor_records() {
  local fakebin out rc=0
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n78\t2026-09-06T00:00:00Z\tfrom@x\tHello\tok\n"'
  printf 'uidvalidity=90009\n' > "$HOME_DIR/state/.mail-seen"
  : > "$HOME_DIR/state/.mail-woken"
  chmod 0400 "$HOME_DIR/state/.mail-woken"

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail when the journal cannot be written"
  assert_not_contains "$out" "woke for 78" "no wake is emitted before the journal commits"
  assert_not_contains "$(cat "$HOME_DIR/state/.mail-seen" 2>/dev/null)" "78" \
    "a failed journal write must not cursor-record the uid (no cursor-without-journal suppression)"
  chmod 0600 "$HOME_DIR/state/.mail-woken"
  pass "fm-mail: a journal write failure never cursor-records a suppressed mail"
}

test_poll_resurfaces_degraded_uid_whose_wake_never_recorded() {
  local harness out rc=0
  harness="$TMP_ROOT/retry-not-seen-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_POLL_MAX_WAKES': '2',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'90'])
        if cmd == 'fetch':
            return ('NO', None)
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[3])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  # uid 90 is in the retry set (a prior degraded wake) but NOT in the cursor
  # (that wake failed and was rolled back). It must be re-surfaced as degraded
  # on this poll - a retry uid the cursor does not record must never be
  # silently dropped as a pure retry.
  printf 'uidvalidity=90009\n' > "$HOME_DIR/state/.mail-seen"
  printf '90\n' > "$HOME_DIR/state/.mail-retry"

  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "poll must succeed"
  assert_contains "$out" $'90\t\t(no header)\tunfetchable header - see fm-mail read\tdegraded' "a retry uid the cursor never recorded is re-surfaced degraded"
  pass "fm-mail: a retry uid whose degraded wake never recorded is re-surfaced, not dropped"
}

test_poll_fetch_raise_does_not_abort_the_scan() {
  local harness out rc=0
  harness="$TMP_ROOT/fetch-raise-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_POLL_MAX_WAKES': '2',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'1 2 3'])
        if cmd == 'fetch':
            if args[0] == b'1':
                raise RuntimeError('simulated imap fetch failure')
            return ('OK', [(b'', b'Subject: good\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[2])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  printf 'uidvalidity=90009\n' > "$HOME_DIR/state/.mail-seen"
  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "a raised fetch must not abort the scan"
  assert_contains "$out" $'1\t\t(no header)\tunfetchable header - see fm-mail read\tdegraded' "the raising uid is surfaced degraded"
  assert_contains "$out" $'2\t\ta@b.c\tgood\tok' "the scan advances past the raising uid"
  pass "fm-mail: a raised FETCH surfaces that uid degraded and advances"
}

test_poll_retry_cursor_advances_past_failures() {
  local harness out1 out2 pos1 pos2 rc1=0 rc2=0
  harness="$TMP_ROOT/retry-cursor-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_RETRY_POS': sys.argv[5],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
FAILING = set(sys.argv[3].split(',')) if len(sys.argv) > 3 else set()
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'71 72 73 74 75 76 77 78 79 80 81 82'])
        if cmd == 'fetch':
            if args[0].decode() in FAILING:
                return ('NO', None)
            return ('OK', [(b'', b'Subject: good\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  # All 12 uids are cursor-recorded (degraded wakes) and listed in the retry
  # set; 71..81 keep failing, 82 recovered. window = max(1*4, 1+10) = 11, so a
  # single poll examines a bounded 11-uid window starting at the durable retry
  # position. Position 0 scans 71..81 first, then the stored position advances
  # to 11 so the next poll wraps and reaches 82 - a recovered uid can never be
  # stranded behind the persistent-failure prefix.
  {
    printf 'uidvalidity=90009\n'
    for u in 71 72 73 74 75 76 77 78 79 80 81 82; do
      printf '%s\n' "$u"
    done
  } > "$HOME_DIR/state/.mail-seen"
  : > "$HOME_DIR/state/.mail-retry"
  for u in 71 72 73 74 75 76 77 78 79 80 81 82; do
    printf '%s\n' "$u" >> "$HOME_DIR/state/.mail-retry"
  done
  : > "$HOME_DIR/state/.mail-retry-pos"

  out1=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "71,72,73,74,75,76,77,78,79,80,81" "$ROOT/bin/fm-mail.py" "$HOME_DIR/state/.mail-retry-pos" 2>&1) || rc1=$?
  expect_code 0 "$rc1" "first retry poll must succeed"
  assert_not_contains "$out1" $'82\t' "the recovered uid is not reached while failures hold the window"
  pos1=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "11" "$pos1" "the retry-scan position advances past the scanned window"

  out2=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "71,72,73,74,75,76,77,78,79,80,81" "$ROOT/bin/fm-mail.py" "$HOME_DIR/state/.mail-retry-pos" 2>&1) || rc2=$?
  expect_code 0 "$rc2" "second retry poll must succeed"
  assert_contains "$out2" $'82\t\ta@b.c\tgood\tretry' "the cursor wraps and the recovered uid surfaces on the next poll"
  pos2=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "11" "$pos2" "position does not advance while a recovered row is emitted (bash removes it from the retry set)"

  # Simulate the bash layer removing the recovered uid from the retry set
  # after a successful publish; the next poll scans the remaining uids from
  # the same numeric start, so an unfetchable-only window still advances.
  grep -vx -e '82' "$HOME_DIR/state/.mail-retry" > "$HOME_DIR/state/.mail-retry.tmp" || true
  mv -f -- "$HOME_DIR/state/.mail-retry.tmp" "$HOME_DIR/state/.mail-retry"

  rc2=0
  _out3=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "71,72,73,74,75,76,77,78,79,80,81" "$ROOT/bin/fm-mail.py" "$HOME_DIR/state/.mail-retry-pos" 2>&1) || rc2=$?
  expect_code 0 "$rc2" "third retry poll must succeed"
  pos3=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "0" "$pos3" "the retry-scan position advances only past candidates examined within budget after the recovered uid is removed"
  pass "fm-mail: the retry-scan cursor advances past persistent failures"
}

test_poll_retry_position_does_not_advance_past_unpublished_wake() {
  # The durable retry-scan position must never advance past a uid whose wake
  # did not durably publish. cmd_poll_list cannot observe the bash wake_for
  # result, so it leaves the position unchanged whenever a row is emitted;
  # the bash layer removes recovered uids from the retry set, and the next
  # poll's same numeric start scans the next remaining uid.
  local harness out rc=0 pos
  harness="$TMP_ROOT/retry-pos-unpublished-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_RETRY_POS': sys.argv[3],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'81 82'])
        if cmd == 'fetch':
            # 81 is still failing; 82 has just recovered real metadata.
            if args[0] == b'81':
                return ('NO', None)
            return ('OK', [(b'', b'Subject: recovered\r\nFrom: bob@x.com\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  # Both uids are already cursor-recorded from prior degraded wakes; 81 is
  # still unfetchable, 82 has recovered. cap=1 emits only the recovered row.
  {
    printf 'uidvalidity=90009\n'
    printf '81\n82\n'
  } > "$HOME_DIR/state/.mail-seen"
  printf '81\n82\n' > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-retry-pos"

  # The recovered row is emitted, but the wake has not yet been published.
  # The durable position must advance only up to the first emitted uid (index 1
  # because 81 is still unfetchable), never past it, so a failed publish would
  # re-scan 82 on the next poll instead of dropping it until the cursor wraps.
  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "poll must succeed while emitting the recovered row"
  assert_contains "$out" $'82\t\tbob@x.com\trecovered\tretry' \
    "recovered row is emitted to the bash wake layer"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "1" "$pos" "cursor lands on the first emitted uid, not past it"

  # Simulate a failed wake publish: 82 is still in the retry set, and the next
  # poll must start at 82 again rather than skipping it.
  rc=0
  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "retry poll must re-scan the uid whose wake did not publish"
  assert_contains "$out" $'82\t\tbob@x.com\trecovered\tretry' \
    "recovered uid is re-scanned while its wake is still unpublished"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "1" "$pos" "cursor stays on the unpublished uid"

  # Simulate the bash layer removing the recovered uid after a successful
  # publish; the next poll scans the remaining uid from the same numeric start
  # and advances only when no row is emitted.
  printf '81\n' > "$HOME_DIR/state/.mail-retry"
  rc=0
  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "retry poll must succeed after the recovered uid is removed"
  assert_not_contains "$out" $'82\t' "recovered uid is no longer in the retry set"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "0" "$pos" "position advances only after an emission-free poll"
  pass "fm-mail: retry-scan position does not advance past an unpublished wake"
}

test_poll_retry_budget_advances_by_examined_not_window() {
  # Greptile regression: when the retry window holds more uids than the
  # reserved retry budget, the durable position must advance by the candidates
  # actually examined within budget - never by the full window. Advancing by
  # the full window while emitting only the budgeted prefix revisits the same
  # prefix every poll and strands later recovered uids.
  local harness out pos rc=0
  harness="$TMP_ROOT/retry-budget-cursor-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_RETRY_POS': sys.argv[3],
    # cap=4 -> retry_budget = max(1, 4//4) = 1, so only one retry uid may
    # emit per poll while the window (max(4*4, 4+10) = 16) holds all 12.
    'FM_MAIL_POLL_MAX_WAKES': '4',
})
FAILING = set(sys.argv[5].split(',')) if len(sys.argv) > 5 else set()
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'101 102 103 104 105 106 107 108 109 110 111 112'])
        if cmd == 'fetch':
            # The first three uids are still unfetchable; the rest have
            # recovered. The durable position must advance by the examined
            # prefix (3), never the full window (16), so the recovered uid
            # behind the unfetchable prefix is reached promptly.
            if args[0].decode() in FAILING:
                return ('NO', None)
            return ('OK', [(b'', b'Subject: r\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  # All 12 uids are cursor-recorded and in the retry set; the first three are
  # still unfetchable and the rest have recovered. The durable position must
  # advance by the examined prefix (3), never the full window (16), so the
  # recovered uid behind the unfetchable prefix is reached promptly.
  mkdir -p "$HOME_DIR/state"
  {
    printf 'uidvalidity=90009\n'
    for u in 101 102 103 104 105 106 107 108 109 110 111 112; do
      printf '%s\n' "$u"
    done
  } > "$HOME_DIR/state/.mail-seen"
  printf '101\n102\n103\n104\n105\n106\n107\n108\n109\n110\n111\n112\n' > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-retry-pos"

  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" "101,102,103" 2>&1) || rc=$?
  expect_code 0 "$rc" "first retry poll must succeed"
  assert_contains "$out" $'104\t\ta@b.c\tr\tretry' \
    "the first recovered uid after the unfetchable prefix is emitted within budget"
  assert_not_contains "$out" $'105\t' "only the budgeted retry uid is emitted"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "3" "$pos" \
    "position advances by the examined prefix, never the full window"
  pass "fm-mail: retry budget advances the scan by examined candidates, not the window"
}

test_poll_retry_window_of_unseen_never_stalls_cursor() {
  # Greptile regression: when a retry scan window holds only uids absent from
  # the seen cursor while an eligible retry uid lies beyond that window, the
  # durable position must still advance so the later recovered uid is
  # reachable. A window of unseen uids must never stall the cursor
  # permanently (retry_candidates empty would otherwise keep budget 0 and the
  # position would never move).
  local harness out1 out2 rc1=0 rc2=0 pos
  harness="$TMP_ROOT/retry-stall-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_RETRY_POS': sys.argv[3],
    'FM_MAIL_POLL_MAX_WAKES': '4',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            # Nothing is unseen (all server-seen); only uid 320 is in our
            # cursor and retry-eligible, beyond the first 16-uid window.
            return ('OK', [b''])
        if cmd == 'fetch':
            return ('OK', [(b'', b'Subject: rec\r\nFrom: z@x.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  # Retry set 301..320; cursor records ONLY 320 (the recovered uid). The first
  # scan window (301..316) therefore holds only unseen uids, yet the cursor
  # must advance past it so 320 is reached on a later window.
  mkdir -p "$HOME_DIR/state"
  printf 'uidvalidity=90009\n320\n' > "$HOME_DIR/state/.mail-seen"
  for u in $(seq 301 320); do printf '%s\n' "$u"; done > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-retry-pos"

  out1=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc1=$?
  expect_code 0 "$rc1" "first poll must succeed"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "16" "$pos" "the stale unseen window advances the cursor by the scanned window (cap=4 window=16)"

  out2=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc2=$?
  expect_code 0 "$rc2" "second poll must succeed"
  assert_contains "$out2" $'320\t\tz@x.c\trec\tretry' \
    "the recovered uid beyond the stale window surfaces once the cursor advances"
  pass "fm-mail: a retry window of unseen uids never stalls the cursor"
}

test_poll_retry_unfetchable_window_advances_with_new_mail() {
  # Greptile P1 / no-mistakes retry-pos-not-out-stalls-mixed: when every
  # retry uid in the current window is unfetchable while new mail fills the
  # poll output, the durable position must still advance. Gating persist on
  # an empty `out` re-scans the same failed prefix forever and strands a
  # recovered uid beyond the window.
  local harness out1 out2 pos rc1=0 rc2=0
  harness="$TMP_ROOT/retry-newmail-unfetchable-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_RETRY_POS': sys.argv[3],
    'FM_MAIL_POLL_MAX_WAKES': '4',
})
# First window (cap=4 -> window=16) is 301..316; those stay unfetchable.
# 320 has recovered and sits beyond that window. 400 is sustained new mail.
FAILING = {str(u).encode() for u in range(301, 320)}
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'400'])
        if cmd == 'fetch':
            if args[0] in FAILING:
                return ('NO', None)
            return ('OK', [(b'', b'Subject: rec\r\nFrom: z@x.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  mkdir -p "$HOME_DIR/state"
  {
    printf 'uidvalidity=90009\n'
    for u in $(seq 301 320); do printf '%s\n' "$u"; done
  } > "$HOME_DIR/state/.mail-seen"
  for u in $(seq 301 320); do printf '%s\n' "$u"; done > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-retry-pos"

  out1=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc1=$?
  expect_code 0 "$rc1" "first poll must succeed while new mail fills the output"
  assert_contains "$out1" $'400\t\tz@x.c\trec\tok' \
    "sustained new mail is emitted on the first poll"
  assert_not_contains "$out1" $'320\t' \
    "the recovered retry uid is still beyond the unfetchable window"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "16" "$pos" \
    "unfetchable retry window advances the cursor even while new mail fills out"

  out2=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc2=$?
  expect_code 0 "$rc2" "second poll must succeed"
  assert_contains "$out2" $'320\t\tz@x.c\trec\tretry' \
    "the recovered uid beyond the failed prefix surfaces once the cursor advances"
  pass "fm-mail: an unfetchable retry window still advances while new mail fills out"
}

test_poll_retry_unseen_window_advances_with_new_mail() {
  # Same stall as retry-pos-not-out-stalls-mixed on the all-unseen window
  # branch: a retry window of uids absent from the seen cursor must still
  # advance the durable position when new mail fills `out`, so a later
  # eligible retry uid beyond that window remains reachable.
  local harness out1 out2 pos rc1=0 rc2=0
  harness="$TMP_ROOT/retry-newmail-unseen-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_RETRY_POS': sys.argv[3],
    'FM_MAIL_POLL_MAX_WAKES': '4',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'400'])
        if cmd == 'fetch':
            return ('OK', [(b'', b'Subject: rec\r\nFrom: z@x.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  mkdir -p "$HOME_DIR/state"
  printf 'uidvalidity=90009\n320\n' > "$HOME_DIR/state/.mail-seen"
  for u in $(seq 301 320); do printf '%s\n' "$u"; done > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-retry-pos"

  out1=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc1=$?
  expect_code 0 "$rc1" "first poll must succeed while new mail fills the output"
  assert_contains "$out1" $'400\t\tz@x.c\trec\tok' \
    "sustained new mail is emitted on the first poll"
  assert_not_contains "$out1" $'320\t' \
    "the recovered retry uid is still beyond the unseen window"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "16" "$pos" \
    "unseen retry window advances the cursor even while new mail fills out"

  out2=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc2=$?
  expect_code 0 "$rc2" "second poll must succeed"
  assert_contains "$out2" $'320\t\tz@x.c\trec\tretry' \
    "the recovered uid beyond the unseen window surfaces once the cursor advances"
  pass "fm-mail: an unseen retry window still advances while new mail fills out"
}

test_poll_retry_logout_before_emit_and_position_save() {
  # A standing check can SIGKILL poll_list while IMAP logout is still blocked.
  # Logout must finish before any emit or persist so that kill cannot advance
  # the retry-scan position over rows bash never received.
  local harness out rc=0 pos
  harness="$TMP_ROOT/retry-logout-order-harness.py"
  cat > "$harness" <<'PYEOF'
import os, signal, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_RETRY_POS': sys.argv[3],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'81 82'])
        if cmd == 'fetch':
            if args[0] == b'81':
                return ('NO', None)
            return ('OK', [(b'', b'Subject: recovered\r\nFrom: bob@x.com\r\n\r\n')])
    def logout(self):
        os.kill(os.getpid(), signal.SIGKILL)
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  {
    printf 'uidvalidity=90009\n'
    printf '81\n82\n'
  } > "$HOME_DIR/state/.mail-seen"
  printf '81\n82\n' > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-retry-pos"

  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "poll_list must not exit 0 when logout is killed"
  assert_not_contains "$out" $'82\t' "a killed logout must not emit rows"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "" "$pos" "a killed logout must not advance the retry-scan position"
  pass "fm-mail: hung logout cannot advance the retry-scan position"
}

test_poll_list_logs_out_on_imap_error() {
  # A standing check that fails after IMAP login must still log out so repeated
  # select/search/fetch errors cannot leak sessions until the server times them
  # out.
  local harness out marker rc=0
  harness="$TMP_ROOT/poll-logout-on-error-harness.py"
  marker="$TMP_ROOT/poll-logout-on-error.marker"
  rm -f "$marker"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[2],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            raise RuntimeError('search failed')
        return ('NO', None)
    def logout(self):
        open(sys.argv[1], 'w', encoding='utf-8').write('logged-out\n')
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[3])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  {
    printf 'uidvalidity=90009\n'
  } > "$HOME_DIR/state/.mail-seen"

  out=$(python3 "$harness" "$marker" "$HOME_DIR/state/.mail-seen" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 1 "$rc" "poll_list must fail when IMAP search raises"
  assert_contains "$out" "search failed" "the IMAP error is reported on stderr"
  [ -f "$marker" ] || fail "poll_list must log out after a post-login IMAP error"
  assert_equals "logged-out" "$(cat "$marker")" "logout ran on the error path"
  pass "fm-mail: poll_list logs out when IMAP work fails after login"
}

test_poll_retry_position_not_saved_when_row_emitted() {
  # When a retry row is emitted, cmd_poll_list must not persist the retry-scan
  # position at all: a kill in the position-write window cannot drop a uid
  # whose wake has not yet durably published. Wrapping save_retry_pos so that
  # any call SIGKILLs the process proves the call is skipped when rows are
  # emitted.
  local harness out rc=0 pos
  harness="$TMP_ROOT/retry-no-save-on-emit-harness.py"
  cat > "$harness" <<'PYEOF'
import os, signal, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_RETRY_POS': sys.argv[3],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'81 82'])
        if cmd == 'fetch':
            # The first fetchable retry uid is emitted; the cursor does not
            # advance when a row is emitted, so a save would write the same
            # position. The kill wrapper proves save_retry_pos is still called
            # and flushed stdout survives it.
            return ('OK', [(b'', b'Subject: recovered\r\nFrom: bob@x.com\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
orig = mod.save_retry_pos
def save_then_kill(*a, **k):
    orig(*a, **k)
    os.kill(os.getpid(), signal.SIGKILL)
mod.save_retry_pos = save_then_kill
sys.exit(mod.cmd_poll_list())
PYEOF
  {
    printf 'uidvalidity=90009\n'
    printf '81\n82\n'
  } > "$HOME_DIR/state/.mail-seen"
  printf '81\n82\n' > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-retry-pos"

  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "poll_list must not call save_retry_pos when a row is emitted"
  assert_contains "$out" $'81\t\tbob@x.com\trecovered\tretry' \
    "the recovered row is emitted without persisting the position"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "" "$pos" "position must remain unchanged while a row is emitted"
  pass "fm-mail: retry-scan position is not saved when a row is emitted"
}

test_poll_retry_small_window_rotates_past_unfetchable_prefix() {
  # Greptile regression: when the retry set fits inside the scan window, the
  # durable position must still rotate the scan. A persistently unfetchable
  # leading uid must not monopolize the retry budget and strand later
  # recovered uids.
  local harness out rc=0 pos
  harness="$TMP_ROOT/retry-small-window-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_RETRY_POS': sys.argv[3],
    # cap=4 -> window = max(4*4, 4+10) = 16, which is larger than the retry set.
    'FM_MAIL_POLL_MAX_WAKES': '4',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'101 102 103 104 105'])
        if cmd == 'fetch':
            # 101 is persistently unfetchable; every other uid has recovered.
            if args[0] == b'101':
                return ('NO', None)
            return ('OK', [(b'', b'Subject: ok\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  mkdir -p "$HOME_DIR/state"
  {
    printf 'uidvalidity=90009\n'
    for u in 101 102 103 104 105; do
      printf '%s\n' "$u"
    done
  } > "$HOME_DIR/state/.mail-seen"
  printf '101\n102\n103\n104\n105\n' > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-retry-pos"

  # With the unfixed small-window branch, every poll would start at 101 and
  # emit 102 repeatedly; with the fix each recovered uid surfaces in turn.
  # The durable cursor advances only up to the first emitted uid, so the first
  # poll moves from 101 to 102 (index 1) and then stays there while recovered
  # uids are removed by the bash layer.
  for expected in 102 103 104 105; do
    local want
    rc=0
    out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
      "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
    expect_code 0 "$rc" "poll for $expected must succeed"
    want=$(printf '%s\t\ta@b.c\tok\tretry' "$expected")
    assert_contains "$out" "$want" "recovered uid $expected surfaces after the unfetchable prefix"
    assert_not_contains "$out" $'101\t' "unfetchable uid 101 is not emitted as retry"
    pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
    assert_equals "1" "$pos" "cursor advances only up to the first emitted retry uid"
    # Simulate the bash layer removing the just-recovered uid from the retry set.
    grep -vx -e "$expected" "$HOME_DIR/state/.mail-retry" > "$HOME_DIR/state/.mail-retry.tmp" || true
    mv -f -- "$HOME_DIR/state/.mail-retry.tmp" "$HOME_DIR/state/.mail-retry"
  done

  # Only the unfetchable uid remains; an emission-free poll advances the
  # cursor so the scan does not stall.
  rc=0
  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "poll with only the unfetchable uid must succeed"
  assert_not_contains "$out" $'101\t' "unfetchable uid still is not emitted"
  pos=$(cat "$HOME_DIR/state/.mail-retry-pos" 2>/dev/null || printf '')
  assert_equals "0" "$pos" "emission-free poll advances the position past the small window"

  # A non-zero starting position must rotate the small scan too: starting at
  # position 4 puts uid 105 first in the rotated order.
  printf '101\n102\n103\n104\n105\n' > "$HOME_DIR/state/.mail-retry"
  printf '4\n' > "$HOME_DIR/state/.mail-retry-pos"
  rc=0
  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "wrap poll must succeed"
  assert_contains "$out" $'105\t\ta@b.c\tok\tretry' \
    "a non-zero starting position wraps within the small retry set"

  pass "fm-mail: small retry window rotates past an unfetchable prefix"
}

test_poll_cap_one_turn_not_saved_before_emit() {
  # At cap==1 with both new and retry candidates, the alternating turn must be
  # persisted only after the rows are emitted and flushed. A kill in the
  # logout/emit window must not advance the turn, so the next poll still gets
  # the new-mail turn it was owed.
  local harness out rc=0 turn
  harness="$TMP_ROOT/cap-one-turn-kill-harness.py"
  cat > "$harness" <<'PYEOF'
import os, signal, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_TURN': sys.argv[3],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'90 100'])
        if cmd == 'fetch':
            return ('OK', [(b'', b'Subject: good\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        # Kill the process between the fetch decision and the emit/flush,
        # before the turn can be persisted.
        os.kill(os.getpid(), signal.SIGKILL)
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[4])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  {
    printf 'uidvalidity=90009\n'
    printf '90\n'
  } > "$HOME_DIR/state/.mail-seen"
  printf '90\n' > "$HOME_DIR/state/.mail-retry"
  : > "$HOME_DIR/state/.mail-turn"

  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-turn" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "poll_list must not exit 0 when logout is killed before emit"
  assert_not_contains "$out" $'100\t' "a killed logout must not emit rows"
  assert_not_contains "$out" $'90\t' "a killed logout must not emit rows"
  turn=$(cat "$HOME_DIR/state/.mail-turn" 2>/dev/null || printf '')
  assert_equals "" "$turn" "the alternating turn must not advance when emit is killed"
  pass "fm-mail: cap-one turn is not saved before emit/flush"
}

test_poll_cap_one_turn_not_saved_when_retry_pos_write_fails() {
  # At cap=1 on the retry turn, 81 is unfetchable and 82 is recovered, so the
  # durable retry-scan position must advance. If that write fails closed, the
  # poll must not spend the retry turn: the next successful poll still emits 82
  # instead of handing the slot to new mail.
  local harness out1 out2 turn rc1=0 rc2=0
  harness="$TMP_ROOT/cap-one-turn-pos-fail-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_RETRY': sys.argv[2],
    'FM_MAIL_TURN': sys.argv[3],
    'FM_MAIL_RETRY_POS': sys.argv[4],
    'FM_MAIL_POLL_MAX_WAKES': '1',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'81 82 100'])
        if cmd == 'fetch':
            if args[0] == b'81':
                return ('NO', None)
            return ('OK', [(b'', b'Subject: good\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[5])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  {
    printf 'uidvalidity=90009\n'
    printf '81\n82\n'
  } > "$HOME_DIR/state/.mail-seen"
  printf '81\n82\n' > "$HOME_DIR/state/.mail-retry"
  printf '1\n' > "$HOME_DIR/state/.mail-turn"
  rm -f "$HOME_DIR/state/.mail-retry-pos"
  mkdir -p "$HOME_DIR/state/.mail-retry-pos"

  out1=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-turn" "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc1=$?
  [ "$rc1" -ne 0 ] || fail "poll_list must fail closed when retry-pos cannot be written"
  turn=$(cat "$HOME_DIR/state/.mail-turn" 2>/dev/null || printf '')
  assert_equals "1" "$turn" "a failed retry-pos write must not spend the retry turn"

  rmdir "$HOME_DIR/state/.mail-retry-pos"
  : > "$HOME_DIR/state/.mail-retry-pos"
  out2=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$HOME_DIR/state/.mail-retry" \
    "$HOME_DIR/state/.mail-turn" "$HOME_DIR/state/.mail-retry-pos" "$ROOT/bin/fm-mail.py" 2>&1) || rc2=$?
  expect_code 0 "$rc2" "the next poll after a fail-closed position write must succeed"
  assert_contains "$out2" $'82\t\ta@b.c\tgood\tretry' "the unspent retry turn still surfaces recovered uid 82"
  assert_not_contains "$out2" $'100\t' "new mail must not take the unspent retry turn"
  pass "fm-mail: a failed retry-pos write does not spend the cap-one retry turn"
}

test_poll_skips_unfetchable_uid_but_keeps_progress() {
  local harness out rc=0
  harness="$TMP_ROOT/poll-window-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
    'FM_MAIL_CURSOR': sys.argv[1],
    'FM_MAIL_POLL_MAX_WAKES': '2',
})
class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'1 2 3'])
        if cmd == 'fetch':
            if args[0] == b'1':
                return ('NO', None)  # persistently unfetchable message
            return ('OK', [(b'', b'Subject: good\r\nFrom: a@b.c\r\n\r\n')])
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[2])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_poll_list())
PYEOF
  printf 'uidvalidity=90009\n' > "$HOME_DIR/state/.mail-seen"
  out=$(python3 "$harness" "$HOME_DIR/state/.mail-seen" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "window poll must succeed"
  assert_contains "$out" "uidvalidity	90009" "poll emits the generation guard"
  assert_contains "$out" $'1\t\t(no header)\tunfetchable header - see fm-mail read\tdegraded' \
    "the unfetchable uid is still surfaced degraded, not missed"
  assert_contains "$out" $'2\t\ta@b.c\tgood\tok' \
    "a later uid surfaces as ok despite the earlier failure"
  pass "fm-mail: an unfetchable uid is surfaced degraded and cannot starve later mail"
}

test_poll_retries_transient_fetch_and_surfaces_real_metadata() {
  local fakebin real_py harness retry_home control out rc=0 wakeq
  fakebin=$(fm_fakebin "$TMP_ROOT")
  retry_home="$TMP_ROOT/retry-home"
  mail_link_bin "$retry_home"
  real_py="$FM_TEST_REAL_PYTHON3"
  harness="$TMP_ROOT/retry-poll-harness.py"
  control="$TMP_ROOT/retry-fetch-count"
  printf '0' > "$control"

  cat > "$harness" <<'PYEOF'
import imaplib, importlib.util, os, sys

class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'41'])
        if cmd == 'fetch':
            n = int(open(os.environ['FM_MAIL_TEST_FETCH_COUNT']).read() or '0')
            if n < 3:
                return ('NO', None)
            return ('OK', [(b'', b'Subject: Hello captain\r\nFrom: alice@example.com\r\nDate: 5 Sep 2026 00:00:00 +0000\r\n\r\n')])
        return ('NO', None)
    def logout(self):
        pass

imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
if len(sys.argv) > 2 and sys.argv[2] == 'poll_list':
    path = os.environ['FM_MAIL_TEST_FETCH_COUNT']
    n = int(open(path).read() or '0')
    open(path, 'w').write(str(n + 1))
    sys.exit(mod.cmd_poll_list())
sys.exit(1)
PYEOF
  mail_fake_py "$fakebin" 'exec "'"$real_py"'" "'"$harness"'" "$@"'
  printf 'uidvalidity=90009\n' > "$retry_home/state/.mail-seen"

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$retry_home" PATH="$fakebin:$PATH" \
    FM_MAIL_TEST_FETCH_COUNT="$control" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "first poll of a failing fetch must succeed"
  assert_contains "$out" "woke for 41" "failed fetch still wakes once, never missed"
  assert_contains "$(fm_test_wake_lines "$retry_home/state")" "(no header)" \
    "first wake uses the degraded sender placeholder"
  assert_contains "$(fm_test_wake_lines "$retry_home/state")" "unfetchable header" \
    "first wake uses the degraded subject placeholder"
  assert_contains "$(cat "$retry_home/state/.mail-retry" 2>/dev/null)" "41" \
    "the uid is recorded for retry after the degraded wake"
  assert_contains "$(cat "$retry_home/state/.mail-seen")" "41" \
    "the degraded surfacing is still cursor-recorded"

  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$retry_home" PATH="$fakebin:$PATH" \
    FM_MAIL_TEST_FETCH_COUNT="$control" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "still-failing retry poll must succeed"
  assert_not_contains "$out" "woke for 41" "a still-unfetchable retry uid must not re-wake"
  assert_contains "$out" "no new mail" "a still-unfetchable retry poll reports no new mail"
  assert_contains "$(cat "$retry_home/state/.mail-retry" 2>/dev/null)" "41" \
    "the uid stays in the retry set while the fetch keeps failing"
  wakeq=$(fm_test_wake_lines "$retry_home/state" | grep -c "check: mail" || true)
  expect_code 1 "$wakeq" "still-failing retry must not append a second wake"

  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$retry_home" PATH="$fakebin:$PATH" \
    FM_MAIL_TEST_FETCH_COUNT="$control" \
    "$MAIL" poll 2>&1) || rc=$?
  if [ "$rc" != 0 ]; then
    printf 'poll output on failure:\n%s\n' "$out" >&2
    fail "recovered fetch poll must succeed: expected exit 0, got $rc"
  fi
  assert_contains "$out" "woke for 41" "recovered fetch wakes with the real metadata"
  assert_contains "$(fm_test_wake_lines "$retry_home/state")" "alice@example.com" \
    "recovered wake names the real sender"
  assert_contains "$(fm_test_wake_lines "$retry_home/state")" "Hello captain" \
    "recovered wake names the real subject"
  assert_not_contains "$(cat "$retry_home/state/.mail-retry" 2>/dev/null || true)" "41" \
    "the uid leaves the retry set after a successful fetch"
  wakeq=$(fm_test_wake_lines "$retry_home/state" | grep -c "check: mail" || true)
  expect_code 2 "$wakeq" "degraded then recovered metadata are two wakes"
  pass "fm-mail: a transient fetch failure recovers real metadata on a later poll"
}

test_poll_keeps_journal_when_heal_cannot_record() {
  local fakebin out rc=0
  fakebin=$(fm_fakebin "$TMP_ROOT")
  mail_link_bin "$HOME_DIR"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n"'
  printf 'uidvalidity=90009\n' > "$HOME_DIR/state/.mail-seen"
  printf '%s\t%s\n' '90009' '55' > "$HOME_DIR/state/.mail-woken"
  chmod 0400 "$HOME_DIR/state/.mail-seen"

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$HOME_DIR" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "poll must fail when the heal cannot record a uid"
  assert_contains "$out" "heal could not record a uid" "poll reports the unrecordable heal"
  assert_contains "$(cat "$HOME_DIR/state/.mail-woken" 2>/dev/null)" "55" "journal evidence survives an unrecordable heal"
  chmod 0600 "$HOME_DIR/state/.mail-seen"
  pass "fm-mail: the journal survives when the heal cannot commit a uid"
}

test_poll_heal_failure_does_not_rewake_unseen_mail() {
  local fakebin heal_home out rc=0
  fakebin=$(fm_fakebin "$TMP_ROOT")
  heal_home="$TMP_ROOT/heal-fail-home"
  mail_link_bin "$heal_home"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n55\t2026-09-05T00:00:00Z\talice@example.com\tHello\n"'
  printf 'uidvalidity=90009\n' > "$heal_home/state/.mail-seen"
  printf '%s\t%s\n' '90009' '55' > "$heal_home/state/.mail-woken"
  chmod 0400 "$heal_home/state/.mail-seen"

  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$heal_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 1 "$rc" "heal failure with unseen mail must fail the poll"
  assert_not_contains "$out" "woke for 55" "heal failure must not re-wake a journaled uid"
  assert_contains "$(cat "$heal_home/state/.mail-woken" 2>/dev/null)" "55" "journal evidence is kept"
  local wakeq
  wakeq=$(fm_test_wake_lines "$heal_home/state" | grep -c "check: mail 55" || true)
  expect_code 0 "$wakeq" "heal failure must not append a second wake"
  chmod 0600 "$heal_home/state/.mail-seen"
  pass "fm-mail: heal failure with unseen mail fails the poll instead of re-waking"
}

test_body_preview_falls_back_from_empty_plain() {
  local harness out
  harness="$TMP_ROOT/body-preview-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({'FM_MAIL_USER':'t','FM_MAIL_PASS':'p','FM_IMAP_HOST':'h','FM_IMAP_PORT':'993','FM_SMTP_HOST':'s','FM_SMTP_PORT':'465'})
import email, importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
msg = email.message_from_string(
    "Content-Type: multipart/alternative; boundary=b\r\n\r\n"
    "--b\r\nContent-Type: text/plain\r\n\r\n\r\n"
    "--b\r\nContent-Type: text/html\r\n\r\n<p>Hello</p>\r\n"
    "--b--\r\n")
print(mod.body_preview(msg))
PYEOF
  out=$(python3 "$harness" "$ROOT/bin/fm-mail.py")
  assert_contains "$out" "Hello" "empty plain-text alternative falls back to the html preview"
  pass "fm-mail: an empty plain-text alternative falls back to the html preview"
}

test_body_preview_tolerates_none_payload() {
  local harness out rc=0
  harness="$TMP_ROOT/none-payload-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({'FM_MAIL_USER':'t','FM_MAIL_PASS':'p','FM_IMAP_HOST':'h','FM_IMAP_PORT':'993','FM_SMTP_HOST':'s','FM_SMTP_PORT':'465'})
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

class NonePart:
    def walk(self):
        yield self
    def get_content_type(self):
        return 'text/plain'
    def get_payload(self, decode=True):
        return None

print(repr(mod.body_preview(NonePart())))
PYEOF
  out=$(python3 "$harness" "$ROOT/bin/fm-mail.py") || rc=$?
  expect_code 0 "$rc" "None payload must not crash body_preview"
  assert_contains "$out" "''" "None payload yields an empty preview"
  pass "fm-mail: body_preview does not crash on a None payload"
}

test_read_surfaces_unfetchable_uid() {
  local harness out rc=0
  harness="$TMP_ROOT/read-unfetchable-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
})
class FakeConn:
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'7 8'])
        if cmd == 'fetch':
            if args[0] == b'7':
                return ('NO', None)
            return ('OK', [(b'', b'From: a@b.c\r\nSubject: ok\r\n\r\nplain body\r\n')])
        return ('NO', None)
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_read())
PYEOF
  out=$(python3 "$harness" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "read must succeed when one uid is unfetchable"
  assert_contains "$out" "Uid: 7" "unfetchable uid is still named"
  assert_contains "$out" "unfetchable body" "unfetchable uid is reported degraded"
  assert_contains "$out" "Body: (body unavailable)" "degraded fetch row always prints a Body line"
  assert_contains "$out" "Subj: ok" "a later fetchable uid is still shown"
  pass "fm-mail: read does not silently hide an unfetchable uid"
}

test_read_tolerates_none_payload() {
  local harness out rc=0
  harness="$TMP_ROOT/read-none-payload-harness.py"
  cat > "$harness" <<'PYEOF'
import os, sys
os.environ.update({
    'FM_MAIL_USER': 't', 'FM_MAIL_PASS': 'p',
    'FM_IMAP_HOST': 'imap.test', 'FM_IMAP_PORT': '993',
    'FM_SMTP_HOST': 'smtp.test', 'FM_SMTP_PORT': '465',
})
class FakeConn:
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'9'])
        if cmd == 'fetch':
            # imaplib may return a tuple whose payload bytes are None.
            return ('OK', [(b'', None)])
        return ('NO', None)
    def logout(self):
        pass
import imaplib
imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
import importlib.util
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.exit(mod.cmd_read())
PYEOF
  out=$(python3 "$harness" "$ROOT/bin/fm-mail.py" 2>&1) || rc=$?
  expect_code 0 "$rc" "read must succeed when the fetch payload is None"
  assert_contains "$out" "Uid: 9" "None-payload uid is still named"
  assert_contains "$out" "Body: (body unavailable)" "None-payload degraded row prints a Body line"
  pass "fm-mail: read tolerates a None payload without crashing"
}

test_invalid_port_fails_cleanly() {
  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=h FM_SMTP_HOST=h \
    FM_IMAP_PORT=abc FM_HOME="$HOME_DIR" "$MAIL" status 2>&1) || rc=$?
  expect_code 1 "$rc" "a non-numeric IMAP port must fail"
  assert_contains "$out" "FM_IMAP_PORT" "invalid IMAP port names the variable"
  assert_not_contains "$out" "ValueError" "invalid port must not leak a python traceback"
  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=h FM_SMTP_HOST=h \
    FM_SMTP_PORT=abc FM_HOME="$HOME_DIR" "$MAIL" status 2>&1) || rc=$?
  expect_code 1 "$rc" "a non-numeric SMTP port must fail"
  assert_contains "$out" "FM_SMTP_PORT" "invalid SMTP port names the variable"
  pass "fm-mail: a non-numeric port fails cleanly in bash"
}

test_poll_caps_wakes_per_run() {
  local fakebin cap_home
  fakebin=$(fm_fakebin "$TMP_ROOT")
  cap_home="$TMP_ROOT/cap-wakes-home"
  mail_link_bin "$cap_home"
  mail_fake_py "$fakebin" 'printf "uidvalidity\t90009\n71\t2026-09-05T00:00:00Z\talice@example.com\tA\n72\t2026-09-05T00:00:00Z\talice@example.com\tB\n73\t2026-09-05T00:00:00Z\talice@example.com\tC\n"'
  printf 'uidvalidity=90009\n' > "$cap_home/state/.mail-seen"

  local out rc=0 wakeq
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$cap_home" PATH="$fakebin:$PATH" FM_MAIL_POLL_MAX_WAKES=2 \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "capped poll must succeed"
  assert_contains "$out" "woke for 71" "first message wakes within the cap"
  assert_contains "$out" "woke for 72" "second message wakes within the cap"
  assert_not_contains "$out" "woke for 73" "third message must not wake in a capped poll"
  assert_contains "$out" "per-poll wake cap" "poll reports the cap"
  wakeq=$(fm_test_wake_lines "$cap_home/state" | grep -c "check: mail" || true)
  expect_code 2 "$wakeq" "the durable wake queue holds exactly the capped wakes"

  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$cap_home" PATH="$fakebin:$PATH" FM_MAIL_POLL_MAX_WAKES=2 \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "follow-up poll must succeed"
  assert_contains "$out" "woke for 73" "deferred message wakes on the next poll"
  pass "fm-mail: per-poll wake cap bounds the durable queue without missing mail"
}

test_poll_sanitizes_header_fields() {
  local fakebin san_home real_py harness
  fakebin=$(fm_fakebin "$TMP_ROOT")
  san_home="$TMP_ROOT/san-home"
  mail_link_bin "$san_home"
  real_py="$FM_TEST_REAL_PYTHON3"
  harness="$TMP_ROOT/sanitize-poll-harness.py"

  cat > "$harness" <<'PYEOF'
import imaplib, importlib.util, sys

class FakeConn:
    untagged_responses = {'UIDVALIDITY': [b'90009']}
    def __init__(self, *a, **k):
        pass
    def login(self, *a):
        pass
    def select(self, *a):
        return ('OK', [])
    def uid(self, cmd, *args):
        if cmd == 'search':
            return ('OK', [b'60 61'])
        if cmd == 'fetch':
            if args[0] == b'60':
                return ('OK', [(b'', b'Subject: Tab\there\r\nFrom: alice@example.com\r\nDate: 5 Sep 2026 00:00:00 +0000\r\n\r\n')])
            raw = b'Subject: =?utf-8?b?TGluZQo5OQlmYWtl?=\r\nFrom: alice@example.com\r\nDate: 5 Sep 2026 00:00:00 +0000\r\n\r\n'
            return ('OK', [(b'', raw)])
        return ('NO', None)
    def logout(self):
        pass

imaplib.IMAP4_SSL = lambda *a, **k: FakeConn()
spec = importlib.util.spec_from_file_location('fm_mail', sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
if len(sys.argv) > 2 and sys.argv[2] == 'poll_list':
    sys.exit(mod.cmd_poll_list())
sys.exit(1)
PYEOF
  mail_fake_py "$fakebin" 'exec "'"$real_py"'" "'"$harness"'" "$@"'
  printf 'uidvalidity=90009\n' > "$san_home/state/.mail-seen"

  local out rc=0 wakeq
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$san_home" PATH="$fakebin:$PATH" \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "sanitizing poll must succeed"
  assert_contains "$out" "woke for 60" "tab-bearing subject still wakes once"
  assert_contains "$out" "woke for 61" "newline-bearing subject still wakes once"
  assert_not_contains "$out" "woke for 99" "a newline in Subject must not inject a forged uid"
  assert_not_contains "$out" "woke for fake" "a tab in Subject must not inject a forged uid"
  wakeq=$(fm_test_wake_lines "$san_home/state" | grep -c "check: mail" || true)
  expect_code 2 "$wakeq" "exactly the two real uids wake"
  assert_contains "$(fm_test_wake_lines "$san_home/state")" "mail:90009/60" "wake key is the real uid 60"
  assert_contains "$(fm_test_wake_lines "$san_home/state")" "mail:90009/61" "wake key is the real uid 61"
  pass "fm-mail: poll sanitizes tabs and newlines in header fields"
}

test_poll_bounded_fetch_progresses_large_backlog() {
  local fakebin b_home
  fakebin=$(fm_fakebin "$TMP_ROOT")
  b_home="$TMP_ROOT/bounded-home"
  mail_link_bin "$b_home"
  # shellcheck disable=SC2016 # the single-quoted script expands in the fake python3 shell
  mail_fake_py "$fakebin" 'cursor="$FM_MAIL_CURSOR"; cap="${FM_MAIL_POLL_MAX_WAKES:-20}"; seen=""
[ -f "$cursor" ] && seen="$(grep -v "^uidvalidity=" "$cursor" 2>/dev/null || true)"
printf "uidvalidity\t90009\n"; count=0
for u in 91 92 93 94 95; do
  printf "%s\n" "$seen" | grep -Fqx "$u" && continue
  [ "$count" -ge "$cap" ] && break
  printf "%s\t2026-09-05T00:00:00Z\talice@example.com\tM\n" "$u"
  count=$((count + 1))
done'
  printf 'uidvalidity=90009\n' > "$b_home/state/.mail-seen"

  local out rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$b_home" PATH="$fakebin:$PATH" FM_MAIL_POLL_MAX_WAKES=2 \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "first bounded poll must succeed"
  assert_contains "$out" "woke for 91" "first batch surfaces 91"
  assert_contains "$out" "woke for 92" "first batch surfaces 92"

  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$b_home" PATH="$fakebin:$PATH" FM_MAIL_POLL_MAX_WAKES=2 \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "second bounded poll must succeed"
  assert_contains "$out" "woke for 93" "second batch surfaces 93"
  assert_contains "$out" "woke for 94" "second batch surfaces 94"

  rc=0
  out=$(FM_MAIL_USER=test FM_MAIL_PASS=pass FM_IMAP_HOST=imap.test FM_SMTP_HOST=smtp.test \
    FM_HOME="$b_home" PATH="$fakebin:$PATH" FM_MAIL_POLL_MAX_WAKES=2 \
    "$MAIL" poll 2>&1) || rc=$?
  expect_code 0 "$rc" "third bounded poll must succeed"
  assert_contains "$out" "woke for 95" "tail batch surfaces 95"
  assert_not_contains "$out" "woke for 91" "already-surfaced mail never re-wakes"
  pass "fm-mail: bounded fetch makes progress through a large backlog without re-surfacing mail"
}

test_missing_secret_fails_cleanly
test_env_overrides_env_file
test_status_without_network
test_help_plumbing
test_unknown_subcommand_prints_usage
test_no_secret_leaked_to_status
test_send_passes_body
test_poll_error_propagates
test_poll_dedupes_surfaces_by_uid
test_poll_resurfaces_uid_after_generation_change
test_poll_heals_wake_without_cursor_record
test_poll_duplicate_wakes_on_interrupted_poll
test_poll_serializes_overlapping_invocations
test_poll_recovers_journaled_wake_after_ack
test_poll_acknowledged_wake_evading_recovery
test_poll_legacy_wake_does_not_leak_into_generation
test_poll_missing_wake_lib_does_not_suppress
test_poll_rolls_back_wake_without_durable_record
test_poll_rollback_failure_never_leaves_unrecorded_ackable_wake
test_poll_caps_wakes_per_run
test_poll_sanitizes_header_fields
test_poll_bounded_fetch_progresses_large_backlog
test_poll_skips_unfetchable_uid_but_keeps_progress
test_poll_retries_transient_fetch_and_surfaces_real_metadata
test_poll_retry_cursor_advances_past_failures
test_poll_retry_position_does_not_advance_past_unpublished_wake
test_poll_retry_budget_advances_by_examined_not_window
test_poll_retry_window_of_unseen_never_stalls_cursor
test_poll_retry_unfetchable_window_advances_with_new_mail
test_poll_retry_unseen_window_advances_with_new_mail
test_poll_retry_logout_before_emit_and_position_save
test_poll_list_logs_out_on_imap_error
test_poll_retry_position_not_saved_when_row_emitted
test_poll_retry_small_window_rotates_past_unfetchable_prefix
test_poll_cap_one_turn_not_saved_before_emit
test_poll_cap_one_turn_not_saved_when_retry_pos_write_fails
test_poll_retry_surfaces_under_new_mail_flood
test_poll_resurfaces_degraded_uid_whose_wake_never_recorded
test_poll_cap_one_never_suppresses_new_mail
test_poll_cap_one_alternates_new_and_retry
test_poll_cap_one_does_not_advance_unexamined_retry_window
test_poll_fails_closed_when_retry_unwritable
test_poll_journal_failure_never_cursor_records
test_poll_fails_closed_when_retry_clear_fails
test_poll_fails_closed_when_stale_retry_clear_fails
test_assert_equals_rejects_mismatch
test_poll_fails_closed_when_poll_list_fails
test_poll_restores_retry_when_recovered_wake_cannot_append
test_poll_death_between_retry_remove_and_publish_does_not_strand
test_poll_fetch_raise_does_not_abort_the_scan
test_poll_keeps_journal_when_heal_cannot_record
test_poll_heal_failure_does_not_rewake_unseen_mail
test_body_preview_falls_back_from_empty_plain
test_body_preview_tolerates_none_payload
test_read_tolerates_none_payload
test_read_surfaces_unfetchable_uid
test_invalid_port_fails_cleanly
