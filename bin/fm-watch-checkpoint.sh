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
trap 'rm -f "$OUT" "$ERR"' EXIT

# The bound runs in a process group apart from both its caller and the command,
# so a group-kill of the caller cannot also kill the deadline and orphan a
# watcher that holds the watcher lock. An INT, TERM, or HUP sent to the bound,
# unless it inherited that signal as ignored, is forwarded to the command group,
# and losing the calling shell sends the deadline's own signal; either starts
# the deadline's kill-after escalation. Both the bound and the command call
# setpgrp for the command's group, so it exists before any signal can target it;
# bin/fm-timeout-lib.sh owns the same rule. Signal handlers only record what
# arrived: the poll loop sends every signal before it reaps, so nothing is sent
# once the command could have been reaped and its pid or group reused.
# With <follow-up> 1, a stop that starts with INT also sends the command's leader
# a native TERM one second later: the watcher's INT trap can be lost
# (watcher_stop_signals in bin/fm-watch.sh), and the leader ignores that TERM
# once its INT was honoured. The follow-up adds no time: KILL still comes
# kill-after seconds after the stop began, as it does without one, which leaves
# a cleanup the TERM starts kill-after minus one seconds. Only the watcher asks
# for it; the supervision host's cleanup takes TERM as fatal, and the host is
# stopped by TERM.
run_with_perl_timeout() {  # <seconds> <signal> <kill-after-seconds> <follow-up:0|1> <command...>
  perl -e '
    use POSIX qw(:sys_wait_h);
    my $owner = shift;
    my $seconds = shift;
    my $signal = shift;
    my $kill_after = shift;
    my $follow_up = shift() && $kill_after > 1;
    my ($pid, $stopping, $timed_out, $alarmed, $term_due) = (0, 0, 0, 0, 0);
    my @received;
    sub finish {
      exit($timed_out ? 124 : (($? & 127) ? 128 + ($? & 127) : $? >> 8));
    }
    sub stop {
      my $sig = shift;
      kill $sig, -$pid;
      return if $stopping++;
      $term_due = $follow_up && $sig eq "INT";
      alarm($term_due ? 1 : $kill_after);
    }
    for my $sig (qw(INT TERM HUP)) {
      $SIG{$sig} = sub { push @received, $sig } unless ($SIG{$sig} // "") eq "IGNORE";
    }
    $SIG{ALRM} = sub { $alarmed = 1 };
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
    alarm $seconds;
    while (1) {
      stop(shift @received) while @received;
      if ($alarmed) {
        $alarmed = 0;
        if (!$stopping) {
          $timed_out = 1;
          stop($signal);
        } elsif ($term_due) {
          $term_due = 0;
          kill "TERM", $pid;
          alarm($kill_after - 1);
        } else {
          kill "KILL", -$pid;
          waitpid $pid, 0;
          finish();
        }
      }
      stop($signal) if !$stopping && getppid() != $owner;
      if (waitpid($pid, WNOHANG) == $pid) {
        alarm 0;
        finish();
      }
      select undef, undef, undef, 0.05;
    }
  ' "${BASHPID:-$$}" "$@"
}

run_bounded() {  # <seconds> <signal> <kill-after-seconds> <follow-up:0|1> <command...>
  local seconds=$1 signal=$2 kill_after=$3 follow_up=$4 cleanup_lock_bound tool pin
  shift 4
  cleanup_lock_bound=${FM_WATCHER_CLEANUP_LOCK_BOUND:-2}
  case "$cleanup_lock_bound" in
    ''|*[!0-9]*) cleanup_lock_bound=2 ;;
    *) cleanup_lock_bound=$((10#$cleanup_lock_bound)) ;;
  esac
  [ "$cleanup_lock_bound" -gt 0 ] || cleanup_lock_bound=2
  [ "$cleanup_lock_bound" -gt "$kill_after" ] || cleanup_lock_bound=$kill_after
  kill_after=$cleanup_lock_bound
  # The checkpoint relies on INT reaching Bash and allowing EXIT cleanup before
  # KILL. The Perl bound owns those dispositions and reports 124 when it had to
  # escalate, which the platform timeout does not: GNU timeout reports 137 when
  # it KILLs a child that outlived its stop signal, and that is a normal quiet
  # checkpoint here. Perl therefore leads, the plain timeout tools remain the
  # fallback when Perl cannot load its required POSIX module, and the last
  # branch preserves the Perl diagnostic if neither timeout tool is available.
  if perl -MPOSIX=:sys_wait_h -e 'exit 0' >/dev/null 2>&1; then
    run_with_perl_timeout "$seconds" "$signal" "$kill_after" "$follow_up" "$@"
    return
  fi
  if command -v timeout >/dev/null 2>&1; then
    tool=timeout
  elif command -v gtimeout >/dev/null 2>&1; then
    tool=gtimeout
  else
    run_with_perl_timeout "$seconds" "$signal" "$kill_after" "$follow_up" "$@"
    return
  fi
  # The fallback bounds only by deadline and kill-after and does not track the
  # calling shell. It stops with TERM where the Perl bound stops with INT, so no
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
    run_bounded $((LIMIT + 120)) TERM $((ENGINE_GRACE + 30)) 0 "$SCRIPT_DIR/fm-supervision-host.sh" park >"$OUT" 2>"$ERR"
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
run_bounded "$SECONDS_ARG" INT 5 1 "$SCRIPT_DIR/fm-watch.sh" >"$OUT" 2>"$ERR"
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
