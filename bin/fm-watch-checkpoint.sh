#!/usr/bin/env bash
# Run one bounded foreground watcher checkpoint for harnesses that should not
# rely on background-task completion to wake the model.
# Prefers a Perl-owned process-group bound so inherited ignored signals cannot
# bypass interruption or the watcher's cleanup grace on a different coreutils.
#
# SUPERVISION HOST. A home opted in with config/supervision-host
# (docs/configuration.md "Supervision host" owns the gate;
# config/supervision-host-off opts out, and a Codex home without the file does not run the host) runs
# bin/fm-supervision-host.sh in the watcher's place for the checkpoint's bound,
# as the host's park boundary; the host takes away-posture wakes itself and
# returns only when main is needed (its header owns the output read here).
# While an away record state/.afk-contract exists (never quiet mode's, whose
# captain is present: bin/fm-afk-contract.sh mode), the bound is
# raised to FM_CODEX_WATCH_CHECKPOINT_AWAY (default 3600) when that is longer,
# so a parked main is not woken every few minutes; an engine turn that starts
# before the bound may finish after it. A close that carries a wake or a
# "supervision-host:" line other than the park boundary passes through as a
# wake; the boundary alone is the ordinary quiet checkpoint. On a home that
# does not run the host nothing below changes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SECONDS_ARG=${FM_CODEX_WATCH_CHECKPOINT:-180}

usage() {
  cat <<'EOF'
Usage: fm-watch-checkpoint.sh [--seconds <n>]

Run bin/fm-watch.sh in the foreground for a bounded checkpoint.
On an actionable watcher wake, pass through the watcher output and exit 0.
On a quiet checkpoint, print "checkpoint: no actionable wake within <n>s" and exit 124.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --seconds)
      [ "$#" -gt 1 ] || { echo "error: --seconds requires a value" >&2; exit 2; }
      SECONDS_ARG=$2
      shift 2
      ;;
    --seconds=*)
      SECONDS_ARG=${1#--seconds=}
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$SECONDS_ARG" in
  ''|*[!0-9]*) echo "error: --seconds must be a positive integer" >&2; exit 2 ;;
  0) echo "error: --seconds must be greater than zero" >&2; exit 2 ;;
esac

# A checkpoint is neither an ordinary watcher start nor an Option B handling
# successor. It keeps an announced recovery episode stable while preserving the
# watcher's ordinary recovery of a generation that becomes pending.
export FM_WATCH_FOREGROUND_CHECKPOINT=1

OUT=$(mktemp "${TMPDIR:-/tmp}/fm-watch-checkpoint.out.XXXXXX") || exit 1
ERR=$(mktemp "${TMPDIR:-/tmp}/fm-watch-checkpoint.err.XXXXXX") || {
  rm -f "$OUT"
  exit 1
}
HARD_STOP=$(mktemp "${TMPDIR:-/tmp}/fm-watch-checkpoint.stop.XXXXXX") || {
  rm -f "$OUT" "$ERR"
  exit 1
}
trap 'rm -f "$OUT" "$ERR" "$HARD_STOP" "$HARD_STOP.tmp"' EXIT

# The bound runs in a process group apart from both its caller and the command,
# so a group-kill of the caller cannot also kill the deadline and orphan a
# watcher that holds the watcher lock. An INT, TERM, or HUP sent to the bound,
# unless it inherited that signal as ignored, is forwarded to the command group,
# and losing the calling shell sends the deadline's own signal; either starts
# the deadline's kill-after escalation. Both the bound and the command call
# setpgrp for the command's group, so it exists before any signal can target it;
# bin/fm-timeout-lib.sh owns the same rule. Signal handlers only record what
# arrived, an alarm included; the poll loop makes every phase change and sends
# every signal, each before the waitpid that can reap the command, and once it
# has reaped it only exits, so nothing is sent once the command's pid or group
# could have been reused. Each handler also writes a byte to a self-pipe the
# loop's wait includes, so a signal that arrives just after the loop looked does
# not wait out the poll.
# The deadline and the steps after a stop are timed from the moment the first
# stop signal has been sent, as an alarm set after that send would time them,
# so KILL comes kill-after seconds after it however the loop is scheduled. When
# the deadline passes in the same poll as a stop signal arrives, the deadline
# stops the command and the run reports 124; the signal is still forwarded.
# With <timer> monotonic, those times are fixed points on Time::HiRes's
# CLOCK_MONOTONIC and the loop acts on the clock alone, never sleeping past the
# next step's time; no wall-clock step and no late poll can move one. With
# <timer> alarm, for a Perl without that clock, the deadline and the grace are
# alarms, which no wall-clock step moves either. A stop then cancels the
# deadline alarm and discards any that already arrived, with alarms and stop
# signals held blocked, before it sends the stop and arms the grace, so a
# deadline alarm can never count as the grace running out.
# With <follow-up> 1, a stop that starts with INT also sends the command's leader
# a native TERM one second after the stop began: the watcher's INT trap can be
# lost (watcher_stop_signals in bin/fm-watch.sh), and the leader ignores that
# TERM once its INT was honoured. The follow-up adds no time, so a cleanup it
# starts has only what is left before KILL, however late it is sent. With a
# <hard-stop-file>, the bound therefore writes there its KILL time as a reading
# of the system-wide CLOCK_MONOTONIC that times KILL itself, so no wall-clock
# step can shift one against the other: before it sends the first stop signal, a
# time no later than KILL's, and once it has, KILL's own. The watcher ends each
# cleanup lock wait before it, reading the same clock
# (watcher_cleanup_lock_bound_to in bin/fm-watch.sh). Both need the monotonic
# timer. Only the watcher asks for either; the supervision host's cleanup takes
# TERM as fatal, and the host is stopped by TERM.
run_with_perl_timeout() {  # <monotonic|alarm> <seconds> <signal> <kill-after-seconds> <follow-up:0|1> <hard-stop-file> <command...>
  perl -e '
    use POSIX qw(:sys_wait_h :signal_h);
    use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
    my $owner = shift;
    my $timer = shift;
    my $seconds = shift;
    my $signal = shift;
    my $kill_after = shift;
    my $monotonic = $timer eq "monotonic";
    my $follow_up = shift() && $kill_after > 1 && $monotonic;
    my $hard_stop_file = shift;
    $hard_stop_file = "" unless $monotonic;
    my ($pid, $timed_out, $stopping, $alarmed, $kill_at, $term_at) = (0, 0, 0, 0);
    my @received;
    my $clock;
    if ($monotonic) {
      require Time::HiRes;
      my $id = Time::HiRes::CLOCK_MONOTONIC();
      $clock = sub { Time::HiRes::clock_gettime($id) };
    }
    sub finish {
      exit($timed_out ? 124 : (($? & 127) ? 128 + ($? & 127) : $? >> 8));
    }
    sub publish_hard_stop {
      my $time = shift;
      return unless length $hard_stop_file;
      open my $out, ">", "$hard_stop_file.tmp" or return;
      printf $out "%.6f\n", $time;
      close $out and rename "$hard_stop_file.tmp", $hard_stop_file;
    }
    # The self-pipe: each handler, after recording, writes a byte to it, and the
    # poll waits on its read end, so a signal handled after the loop last looked
    # at what arrived ends the next wait at once instead of after the poll. Perl
    # opens it close-on-exec, so the command does not inherit it.
    pipe(my $wake_read, my $wake_write) or die "pipe failed: $!\n";
    fcntl($_, F_SETFL, fcntl($_, F_GETFL, 0) | O_NONBLOCK) or die "fcntl failed: $!\n" for $wake_read, $wake_write;
    my $wake_set = "";
    vec($wake_set, fileno($wake_read), 1) = 1;
    my $wake = sub { syswrite $wake_write, "x" };
    for my $sig (qw(INT TERM HUP)) {
      $SIG{$sig} = sub { push @received, $sig; $wake->() } unless ($SIG{$sig} // "") eq "IGNORE";
    }
    my $on_alarm = sub { $alarmed = 1; $wake->() };
    $SIG{ALRM} = $on_alarm;
    setpgrp(0, 0);
    my $child = fork;
    die "fork failed\n" unless defined $child;
    if (!$child) {
      $SIG{$_} = "DEFAULT" for qw(INT TERM);
      setpgrp(0, 0);
      # The indirect-object form keeps a one-item command out of the shell: a
      # plain exec of a single element is parsed as a command line, so a home
      # path with spaces would split the watcher path into words.
      exec { $ARGV[0] } @ARGV;
      die "exec failed: $!\n";
    }
    setpgrp($child, $child);
    $pid = $child;
    my $deadline;
    if ($monotonic) { $deadline = $clock->() + $seconds } else { alarm $seconds }
    while (1) {
      my $now = $monotonic ? $clock->() : 0;
      my @stop = splice @received;
      if (!$stopping) {
        if ($monotonic ? $now >= $deadline : $alarmed) {
          $timed_out = 1;
          unshift @stop, $signal;
        } elsif (!@stop && getppid() != $owner) {
          @stop = ($signal);
        }
        if (@stop) {
          $stopping = 1;
          my $first = $stop[0];
          if ($monotonic) {
            publish_hard_stop($now + $kill_after);
            kill $_, -$pid for splice @stop;
            $now = $clock->();
            $kill_at = $now + $kill_after;
            $term_at = $now + 1 if $follow_up && $first eq "INT";
            publish_hard_stop($kill_at);
          } else {
            my $mask = POSIX::SigSet->new;
            sigprocmask(SIG_BLOCK, POSIX::SigSet->new(SIGALRM, SIGINT, SIGTERM, SIGHUP), $mask);
            alarm 0;
            $SIG{ALRM} = "IGNORE";
            $SIG{ALRM} = $on_alarm;
            $alarmed = 0;
            kill $_, -$pid for splice @stop;
            alarm $kill_after;
            sigprocmask(SIG_SETMASK, $mask);
          }
        }
      }
      kill $_, -$pid for @stop;
      if ($stopping && ($monotonic ? $now >= $kill_at : $alarmed)) {
        kill "KILL", -$pid;
        waitpid $pid, 0;
        finish();
      }
      if (defined $term_at && $now >= $term_at) {
        undef $term_at;
        kill "TERM", $pid;
      }
      finish() if waitpid($pid, WNOHANG) == $pid;
      my $wait = 0.05;
      if ($monotonic) {
        my $due = defined $kill_at ? (defined $term_at ? $term_at : $kill_at) : $deadline;
        $wait = $due - $now if $due - $now < $wait;
        $wait = 0 if $wait < 0;
      }
      my $ready = $wake_set;
      select $ready, undef, undef, $wait;
      1 while sysread $wake_read, my $drained, 64;
    }
  ' "${BASHPID:-$$}" "$@"
}

run_bounded() {  # <seconds> <signal> <kill-after-seconds> <follow-up:0|1> <hard-stop-file> <command...>
  local seconds=$1 signal=$2 kill_after=$3 follow_up=$4 hard_stop=$5 cleanup_lock_bound tool pin
  shift 5
  cleanup_lock_bound=${FM_WATCHER_CLEANUP_LOCK_BOUND:-2}
  case "$cleanup_lock_bound" in
    ''|*[!0-9]*) cleanup_lock_bound=2 ;;
    *) cleanup_lock_bound=$((10#$cleanup_lock_bound)) ;;
  esac
  [ "$cleanup_lock_bound" -gt 0 ] || cleanup_lock_bound=2
  [ "$cleanup_lock_bound" -le "$kill_after" ] || kill_after=$cleanup_lock_bound
  # The checkpoint relies on INT reaching Bash and allowing EXIT cleanup before
  # KILL. The Perl bound owns those dispositions and reports 124 when it had to
  # escalate, which the platform timeout does not: GNU timeout reports 137 when
  # it KILLs a child that outlived its stop signal, and that is a normal quiet
  # checkpoint here. Perl therefore leads whenever it can load POSIX: with a
  # Time::HiRes monotonic clock the bound times its steps on that clock, and
  # without one with alarms, with no follow-up TERM and no published hard stop. The plain timeout tools remain the fallback when Perl cannot load
  # POSIX, and the last branch preserves the Perl diagnostic if neither timeout
  # tool is available.
  if perl -MPOSIX=:sys_wait_h -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC \
    -e 'clock_gettime(CLOCK_MONOTONIC)' >/dev/null 2>&1; then
    FM_WATCHER_HARD_STOP_FILE=$hard_stop run_with_perl_timeout monotonic "$seconds" "$signal" "$kill_after" "$follow_up" "$hard_stop" "$@"
    return
  fi
  if perl -MPOSIX=:sys_wait_h -e 'exit 0' >/dev/null 2>&1; then
    run_with_perl_timeout alarm "$seconds" "$signal" "$kill_after" 0 '' "$@"
    return
  fi
  if command -v timeout >/dev/null 2>&1; then
    tool='timeout'
  elif command -v gtimeout >/dev/null 2>&1; then
    tool='gtimeout'
  else
    run_with_perl_timeout alarm "$seconds" "$signal" "$kill_after" 0 '' "$@"
    return
  fi
  # The fallback bounds only by deadline and kill-after and does not track the
  # calling shell or publish a hard stop. It stops with TERM where the Perl bound stops with INT, so no
  # follow-up is needed: the watcher's native TERM runs its EXIT cleanup
  # (watcher_stop_signals in bin/fm-watch.sh). An INT stop is not usable here
  # anyway: uutils timeout 0.10.0, the Ubuntu 26.04 default, KILLs its command at
  # the deadline when it stops with INT and has a kill-after (measured
  # 2026-12-05). A tool sends its stop signal to its command and again to its
  # process group, though, and a second TERM that lands once bash has begun
  # handling the first kills it before its cleanup can ignore it. So the tool
  # runs the command under a pin: a shell that catches the stop signal and runs
  # the command as its child in the same group, so only the group's copy reaches
  # the command, while the group KILL still does and the pin exits with the
  # command's status. The trailing exit keeps bash from exec'ing the command in
  # the pin's place.
  [ "$signal" != INT ] || signal=TERM
  # shellcheck disable=SC2016 # the pin's script expands in the pin's shell
  pin='trap : "$1"; shift; "$@"; exit $?'
  "$tool" --signal="$signal" --kill-after="${kill_after}s" "$seconds" "$BASH" -c "$pin" fm-checkpoint-pin "$signal" "$@"
}

positive_or() {  # <value> <default>
  case "$1" in ''|0*|*[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac
}

# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
if fm_supervision_host_enabled "$CONFIG" codex; then
  BOUND=$SECONDS_ARG
  if [ -f "$STATE/.afk-contract" ] \
    && [ "$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" mode 2>/dev/null)" != quiet ]; then
    AWAY_BOUND=$(positive_or "${FM_CODEX_WATCH_CHECKPOINT_AWAY:-}" 3600)
    [ "$AWAY_BOUND" -le "$BOUND" ] 2>/dev/null || BOUND=$AWAY_BOUND
  fi
  # The host's park boundary stays below the 28800-second registration.
  [ "$BOUND" -lt 27000 ] 2>/dev/null || BOUND=27000
  ENGINE_GRACE=$(positive_or "${FM_SUPERVISION_ENGINE_GRACE:-}" 30)
  LIMIT=$(( BOUND + $(positive_or "${FM_SUPERVISION_HOST_TURN_TIMEOUT:-}" 1200) + ENGINE_GRACE ))
  # The host's TERM is a cleanup request, not a kill: it stops its engine turn
  # within ENGINE_GRACE plus ten seconds and each of its two arms within ten
  # more before it releases its wake grant and branch leases, so the KILL grace
  # covers ENGINE_GRACE plus thirty seconds rather than cutting that cleanup
  # short and stranding the records it was releasing.
  set +e
  # The host ends its own park; the outer bound only catches a host that
  # outlived every one of its own bounds.
  FM_SUPERVISION_HOST_PRIMARY=codex FM_SUPERVISION_HOST_PARK_SECONDS=$BOUND FM_SUPERVISION_HOST_PARK_LIMIT=$LIMIT \
    run_bounded $((LIMIT + 120)) TERM $((ENGINE_GRACE + 30)) 0 '' "$SCRIPT_DIR/fm-supervision-host.sh" park >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  if grep -E '^(signal:|stale:|check:|heartbeat($|:)|supervision-host:)' "$OUT" 2>/dev/null \
    | grep -Ev '^supervision-host: cycle boundary' >/dev/null; then
    grep -Ev '^watcher: (started|attached) ' "$OUT"
    [ ! -s "$ERR" ] || cat "$ERR" >&2
    exit 0
  fi
  if grep -E '^supervision-host: cycle boundary' "$OUT" >/dev/null 2>&1; then
    printf 'checkpoint: no actionable wake within %ss\n' "$BOUND"
    exit 124
  fi
  [ ! -s "$OUT" ] || cat "$OUT"
  [ ! -s "$ERR" ] || cat "$ERR" >&2
  if [ "$RC" -eq 124 ]; then
    echo "checkpoint: the supervision host outlived its own bound of ${BOUND}s" >&2
    exit 1
  fi
  [ "$RC" -ne 0 ] || RC=1
  exit "$RC"
fi

set +e
# Interrupt the checkpoint's active check group so the watcher's native EXIT cleanup can release its lock; ordinary watcher shutdown still uses TERM.
run_bounded "$SECONDS_ARG" INT 5 1 "$HARD_STOP" "$SCRIPT_DIR/fm-watch.sh" >"$OUT" 2>"$ERR"
RC=$?
set -e

if grep -E '^(signal:|stale:|check:|heartbeat($|:))' "$OUT" >/dev/null 2>&1; then
  cat "$OUT"
  [ ! -s "$ERR" ] || cat "$ERR" >&2
  exit 0
fi

if grep -E '^watcher: already running' "$OUT" "$ERR" >/dev/null 2>&1; then
  [ ! -s "$OUT" ] || cat "$OUT"
  [ ! -s "$ERR" ] || cat "$ERR" >&2
  echo "checkpoint: watcher is already running outside this foreground checkpoint" >&2
  exit 1
fi

if [ "$RC" -eq 124 ]; then
  printf 'checkpoint: no actionable wake within %ss\n' "$SECONDS_ARG"
  exit 124
fi

[ ! -s "$OUT" ] || cat "$OUT"
[ ! -s "$ERR" ] || cat "$ERR" >&2
exit "$RC"
