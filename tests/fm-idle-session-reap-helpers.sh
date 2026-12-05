# shellcheck shell=bash
# Shared fixtures for tests/fm-idle-session-reap.test.sh and
# tests/fm-idle-session-reap-phase.test.sh: fixture homes and task records, a
# recording stand-in for bin/fm-teardown.sh, and readers for the scan output.
: "${ROOT:?}" "${TMP_ROOT:?}"

REAP="$ROOT/bin/fm-idle-session-reap.sh"
NOW=$(date +%s)
OLD=$((NOW - 7200))

STUB="$TMP_ROOT/teardown-stub.sh"
STUB_LOG="$TMP_ROOT/teardown-calls.log"
STUB_MODE_FILE="$TMP_ROOT/teardown-mode"
export STUB_LOG STUB_MODE_FILE
export ROOT
cat > "$STUB" <<'SH'
#!/usr/bin/env bash
# Stand-in for bin/fm-teardown.sh: records how it was called, then behaves as
# the mode file says. A completed teardown removes the task's state records.
mode=$(cat "$STUB_MODE_FILE" 2>/dev/null || echo ok)
printf '%s|argc=%s|args=%s|home=%s\n' "$$" "$#" "$*" "${FM_HOME:-}" >> "$STUB_LOG"
case "$mode" in
  ok) rm -f "$FM_STATE_OVERRIDE/$1".*; exit 0 ;;
  refuse) echo "REFUSED: task $1 has work that has not landed" >&2; exit 1 ;;
  lease) echo "error: lease held" >&2; exit 6 ;;
  nm-unknown) echo "unknown: the no-mistakes run record did not answer; retry teardown" >&2; exit 75 ;;
  hang) exec sleep 30 ;;
  slow) for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "teardown step $i"; sleep 1; done; rm -f "$FM_STATE_OVERRIDE/$1".*; exit 0 ;;
  real) exec "$ROOT/bin/fm-teardown.sh" "$@" ;;
  steer-race)
    if [ "$1" = a-first ]; then
      mkdir -p "$FM_STATE_OVERRIDE/b-next.inbox"
      printf 'new instruction\n' > "$FM_STATE_OVERRIDE/b-next.inbox/007.msg"
      rm -f "$FM_STATE_OVERRIDE/$1".*
    else
      exec "$ROOT/bin/fm-teardown.sh" "$@"
    fi
    ;;
esac
SH
chmod +x "$STUB"
export FM_IDLE_REAP_TEARDOWN_BIN="$STUB"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '%s\n' "$home"
}

# mk_task <home> <id> <kind> <busy> <status-line>... [-- <extra meta line>...]
mk_task() {
  local home=$1 id=$2 kind=$3 busy=$4 line
  shift 4
  fm_write_meta "$home/state/$id.meta" "window=w:$id" "kind=$kind" "harness=claude" "backend=herdr"
  : > "$home/state/$id.status"
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    printf '%s\n' "$1" >> "$home/state/$id.status"
    shift
  done
  [ "${1:-}" != -- ] || shift
  for line in "$@"; do printf '%s\n' "$line" >> "$home/state/$id.meta"; done
  printf 'g1.1.1\n' > "$home/state/$id.busy-gen"
  case "$busy" in
    none) rm -f "$home/state/$id.busy-state" "$home/state/$id.busy-gen" ;;
    *) printf 'v1 gen=g1.1.1 seq=1 state=%s source=claude-hook event=Stop ts=%s\n' "$busy" "$NOW" > "$home/state/$id.busy-state" ;;
  esac
}

merge_marker() {  # <home> <id> <owner/repo> <number>
  printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\n%s\n%s\n' "$3" "$4" > "$1/state/$2.pr-poll-merge-notified"
  chmod 0600 "$1/state/$2.pr-poll-merge-notified"
  fm_touch_epoch "$OLD" "$1/state/$2.pr-poll-merge-notified"
}

scout_report() {  # <home> <id>
  mkdir -p "$1/data/$2"
  printf '# report\nfindings\n' > "$1/data/$2/report.md"
  fm_touch_epoch "$OLD" "$1/data/$2/report.md"
}

run_reap() {  # <home> <scan|reap>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" "$@"
}

row_class() {  # <scan-output> <id>
  local out=$1 id=$2 line
  while IFS= read -r line; do
    case "$line" in *$'\t'"$id"$'\t'*) printf '%s' "${line%%$'\t'*}"; return 0 ;; esac
  done <<EOF
$out
EOF
}

row_detail() {  # <scan-output> <id>
  local out=$1 id=$2 line
  while IFS= read -r line; do
    case "$line" in *$'\t'"$id"$'\t'*) printf '%s' "${line##*$'\t'}"; return 0 ;; esac
  done <<EOF
$out
EOF
}

expect_class() {  # <scan-output> <id> <class> <label>
  local got
  got=$(row_class "$1" "$2")
  [ "$got" = "$3" ] || fail "$4: expected class $3 for $2, got '${got:-none}' in:"$'\n'"$1"
}

calls() {
  if [ -f "$STUB_LOG" ]; then
    wc -l < "$STUB_LOG" | tr -d ' '
  else
    printf 0
  fi
}

# The task ids the stand-in teardown was asked about, one per line.
calls_ids() {
  [ -f "$STUB_LOG" ] || return 0
  sed -n 's/.*|args=\([^|]*\)|home=.*/\1/p' "$STUB_LOG"
}

calls_at_least() { [ "$(calls)" -ge "$1" ]; }
