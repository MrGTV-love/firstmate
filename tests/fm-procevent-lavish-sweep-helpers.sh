#!/usr/bin/env bash
# Shared definitions and fixture setup for the independently runnable
# finished-board sweep suites: tests/fm-procevent-lavish-sweep.test.sh and
# tests/fm-procevent-lavish-sweep-keys.test.sh. They drive
# `bin/fm-procevent-lavish.sh sweep` through the real process-event runner in an
# isolated home, and file their captain calls through bin/fm-captain-hold.sh.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-procevent-lavish-sweep)
NM_HOME="$TMP_ROOT/no-mistakes"
fm_test_empty_pipeline_db "$NM_HOME"
export NM_HOME
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  git init -q -b main "$home/projects/sample" || fail "could not initialize sample project fixture"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  fm_fake_ship_review_history "$fakebin"
  # Cleanup removes a task's own Docker objects, so without a stand-in it would
  # reach this host's real Docker daemon.
  fm_fake_docker "$fakebin"
  printf '%s\n' "$home"
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
}

# The Lavish review adapter, run against this suite's isolated home. The
# machine-wide process-event claim root is redirected into the fixture so arming
# a review here can never contend with a real one on this machine.
run_lavish() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent-lavish.sh" "$@"
}

# The generic process-event runner, run against this suite's isolated home and
# its own claim root, so a review armed here can never contend with a real one.
run_procevent() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent.sh" "$@"
}

tasks_in() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  (cd "$home" && tasks-axi "$@")
}

# A secondmate home must declare the owner of every hold it files, because its
# parent channel carries both the captain's calls and the parent's own. These
# suites file captain-owned calls, so a `hold` run inside a mate home
# declares that owner here unless the caller passes one itself.
run_captain() {  # <home> <command args...>
  local home=$1 arg owner_given=0 boundary_given=0
  shift
  # These fixtures already posit an owner-rule decision; boundary
  # refusal tests bypass this convenience wrapper and exercise raw CLI inputs.
  if [ "${1-}" = hold ]; then
    for arg in "$@"; do [ "$arg" != --boundary ] || boundary_given=1; done
    [ "$boundary_given" = 1 ] || set -- "$@" --boundary owner-rule-change --if-no 'Keep the existing owner rule'
  fi
  if [ "${1-}" = hold ] && [ -e "$home/.fm-secondmate-home" ]; then
    for arg in "$@"; do [ "$arg" != --owner ] || owner_given=1; done
    [ "$owner_given" = 1 ] || set -- "$@" --owner captain
  fi
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" "$@"
}

# Wait for <path> to appear, or for <pid> to exit. The wait is on that event, never
# on a poll count: how long cleanup takes to reach a barrier depends on host load.
test_pid_exited() {  # <pid>
  local stat
  kill -0 "$1" 2>/dev/null || return 0
  stat=$(ps -p "$1" -o stat= 2>/dev/null || true)
  case "$stat" in ''|Z*) return 0 ;; esac
  return 1
}

wait_for_test_file() {  # <path> <pid>
  # The 120 s ceiling only bounds a hang; it is the fake treehouse barrier's own 120 s hold.
  local path=$1 pid=$2 deadline=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ -e "$path" ] && return 0
    if test_pid_exited "$pid"; then
      [ -e "$path" ]
      return
    fi
    sleep 0.01
  done
  return 1
}

# A tasks-axi stub that knows ONLY the row ids it is given. The real
# beads-capable tasks-axi resolves a bare legacy id onto its prefixed row
# itself, answering before any migration lookup runs; against this stub the
# migrated-hold resolution order is what has to answer.
write_known_rows_stub() {  # <fakebin> <row-id...>
  local fb=$1 known
  shift
  known=$(printf '%s|' "$@")
  cat > "$fb/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) printf '%s\n' '0.2.6' ;;
  update)
    [ "${2:-}" = --help ] || exit 1
    printf '%s\n' '--archive-body'
    ;;
  mv)
    [ "${2:-}" = --help ] || exit 1
    printf '%s\n' 'usage: tasks-axi mv [<id>...]'
    ;;
  hold)
    [ "${2:-}" = --help ] || exit 1
    printf '%s\n' '  --kind captain'
    ;;
  show)
    case "${2:-}" in
      @KNOWN@) ;;
      *) printf 'error: no task %s in this backlog\ncode: NOT_FOUND\n' "${2:-}" >&2; exit 1 ;;
    esac
    printf '%s\n' 'task:'
    printf '  id: %s\n' "$2"
    printf '%s\n' '  state: queued' '  held: yes' '  blocked: no' \
      '  hold_kind: captain' '  body: ""'
    ;;
  *) exit 1 ;;
esac
SH
  sed -i.bak "s%@KNOWN@%${known%|}%" "$fb/tasks-axi"
  rm -f "$fb/tasks-axi.bak"
  chmod +x "$fb/tasks-axi"
}

# A Lavish listener lives as long as its Lavish session, and a captain answers a
# board with choice forms that never end the session, so every board ever armed
# kept its resident processes until someone retired it by hand: 25 were live on
# a host at load 102, most of them for boards eight days idle. The sweep retires
# a listener only when its board is provably finished, and keeps everything that
# could still carry a captain answer. Each scenario below is a board the sweep
# must keep or retire for a different reason; the live-listener case proves the
# retirement actually stops the resident poll, not just the registration.
sweep_session() {  # <store-dir> <artifact> <status> <queued-prompts> <updated-at|->
  mkdir -p "$1"
  perl -MJSON::PP -MCwd=realpath -MDigest::SHA=sha256_hex -e '
    my ($dir, $art, $status, $queued, $updated) = @ARGV;
    my $path = "$dir/state.json";
    my $doc = { sessions => {} };
    if (-f $path) { open my $in, "<", $path or die $!; local $/; $doc = decode_json(<$in>); }
    my $real = realpath($art) // die "missing artifact";
    my $key = substr(sha256_hex($real), 0, 16);
    my $session = {
      key => $key, file => $real, url => "http://127.0.0.1:14387/session/$key",
      status => $status, pending_prompts => $queued + 0,
    };
    $session->{updated_at} = $updated unless $updated eq "-";
    $doc->{sessions}{$key} = $session;
    open my $out, ">", $path or die $!;
    print $out encode_json($doc);
  ' "$@"
}

sweep_board() {  # <home> <name> <age: old|new> <card-key...>: write one board, print its path
  local home=$1 name=$2 age=$3 file key
  shift 3
  mkdir -p "$home/boards"
  file="$home/boards/$name.html"
  {
    printf '<h1>%s</h1>\n' "$name"
    for key in "$@"; do
      printf '<form data-lavish-question="%s"><button>go</button></form>\n' "$key"
    done
  } > "$file"
  [ "$age" != old ] || touch -t 200001010000 "$file"
  printf '%s\n' "$file"
}

sweep_register() {  # <home> <artifact>: register its listener without starting it, print the source id
  local home=$1 artifact=$2 sid
  sid=$(run_lavish "$home" source-id "$artifact") || fail "could not derive a source id"
  run_procevent "$home" register lavish "$sid" -- \
    "$ROOT/bin/fm-procevent-lavish.sh" poll "$artifact" >/dev/null \
    || fail "could not register the board listener"
  printf '%s\n' "$sid"
}

# Runs this suite's `tests` array, or only the named cases, then proves cleanup
# left no process-event runner or watchdog behind.
sweep_run_tests() {  # [case-name...]
  # shellcheck disable=SC2154 # Each suite assigns its tests array before calling this.
  fm_test_run_cases "${tests[@]}" -- "$@"

  # Run the ordinary home-scoped cleanup before checking actual process state.
  # The watchdog may be asleep until its next owner check after a runner exits.
  fm_test_cleanup
  perl -MTime::HiRes=time,sleep -e '
    my ($root) = @ARGV;
    my $deadline = time + 10;
    while (1) {
      open my $ps, "-|", "ps", "axeww", "-o", "pid=", "-o", "command=" or die "ps: $!";
      my @leaked = grep {
        index($_, "$root/") >= 0 &&
        m{/fm-procevent[.]sh\s+(?:_start|_owner-watchdog)\s}
      } <$ps>;
      close $ps or die "cannot inspect process-event cleanup";
      exit 0 unless @leaked;
      die "runner or watchdog survived sweep cleanup:\n", @leaked if time >= $deadline;
      sleep 0.1;
    }
  ' "$TMP_ROOT" || fail "the sweep suite leaked a runner or watchdog"
  pass "the sweep suite leaves no runner or watchdog processes"
}
