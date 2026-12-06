# shellcheck shell=bash
# Shared fixtures for tests/fm-afk-return.test.sh and
# tests/fm-afk-return-phase.test.sh: a runner copy of bin/ with stand-ins for
# the away stop and the wake drain, and the return and posture-record entry
# points run against its home.
: "${ROOT:?}"

install_runner() {  # <case-dir>
  local dir=$1
  mkdir -p "$dir/bin" "$dir/home/state" "$dir/home/data" "$dir/home/config"
  cp "$ROOT/bin/fm-afk-return.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-lock-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-path-lib.sh" "$ROOT/bin/fm-secondmate-parent-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-classify-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-status-record-lib.sh" "$ROOT/bin/fm-status-cap-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-status-decision-lib.sh" "$ROOT/bin/fm-status-event-lib.sh" \
    "$ROOT/bin/fm-status-wake-lib.sh" "$ROOT/bin/fm-status-io-lib.sh" "$ROOT/bin/fm-file-identity-lib.sh" "$ROOT/bin/fm-utc-lib.sh" "$dir/bin/"
  # fm-timeout-lib.sh: the shared hard bound fm-classify-lib.sh sources for the
  # wedge detector's bounded worktree write probe.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/"
  # The return brief's durable sources: the posture-record owner, the outcome
  # store owner, and the backlog reader with its tasks-axi probe.
  cp "$ROOT/bin/fm-afk-contract.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-branch-outcome.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-tasks-axi-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-hold-reason-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-backlog-transition-lib.sh" "$dir/bin/"
  # The merge-notification marker reader behind the brief's landed section.
  cp "$ROOT/bin/fm-pr-lib.sh" "$dir/bin/"
  # The phase owner behind the failed section, with every library it reaches.
  # Copied from the full tree minus the supervision-host engine, whose absence
  # this runner relies on, and never over a file copied or stubbed here.
  # Not `cp -n`: BSD cp exits 1 when it skips a file, which stops a set -e caller.
  local src
  for src in "$ROOT/bin"/*; do
    [ -e "$dir/bin/${src##*/}" ] || cp -R "$src" "$dir/bin/"
  done
  rm -f "$dir/bin/fm-supervision-engine-lib.sh"
  fm_test_tasks_toml "$dir/home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/home/data/backlog.md"
  # The fake stop mirrors the real one's ordering: the away flag goes, then the
  # posture record is archived through its owner.
  cat > "$dir/bin/fm-afk-launch.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = stop ] || exit 2
printf 'stop\n' >> "$FM_HOME/stop.log"
rm -f "$FM_HOME/state/.afk"
if [ -e "$FM_HOME/state/.fail-terminal-stop-once" ]; then
  rm -f "$FM_HOME/state/.fail-terminal-stop-once"
  exit 1
fi
rm -f "$FM_HOME/state/.afk-daemon-terminal"
"$(dirname "$0")/fm-afk-contract.sh" archive >/dev/null
SH
  cat > "$dir/bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
file="$FM_HOME/state/.fake-drain"
if [ "${1:-}" = --ack-through ]; then
  [ "${3:-}" = --recovery-generation ] && [ "${4:-}" = fixture-generation ] || exit 2
  printf '%s\n' "$2" >> "$FM_HOME/state/.fake-drain-acks"
  : > "$file"
  exit 0
fi
if [ -s "$file" ]; then
  cat "$file"
  sequence=$(awk -F '\t' '$2 ~ /^[0-9]+$/ && $2 > max { max=$2 } END { print max + 0 }' "$file")
  printf 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-through %s --recovery-generation fixture-generation\n' "$sequence" >&2
fi
SH
  chmod +x "$dir/bin/"*.sh
}

run_return() {  # <case-dir> <mode>
  local dir=$1 mode=$2
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-afk-return.sh" "$mode" 2>&1
}

contract_in() {  # <case-dir> <args...>
  local dir=$1
  shift
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-afk-contract.sh" "$@"
}
