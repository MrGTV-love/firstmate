#!/usr/bin/env bash
# shellcheck shell=bash
# fm-lock-core-lib.sh - leaf portable lock, PID-identity, and time helpers.
#
# Sources only bin/fm-path-lib.sh at top level (and lazily loads
# bin/fm-timeout-lib.sh in fm_lock_acquire_wait_bounded), with no wake-queue or
# secondmate-parent dependencies and no source-time state directory creation.
# Callers needing downtime publication on stale .watch.lock reclaim set
# FM_LOCK_BEFORE_STALE_RECLAIM to a callback invoked with <lockdir>.

FM_LOCK_STALE_AFTER="${FM_LOCK_STALE_AFTER:-2}"
: "${FM_LOCK_HELD_PID:=}"
: "${FM_LOCK_OWNER_DIR:=}"
: "${FM_LOCK_RECOVERED_PID:=}"
: "${FM_LOCK_BUSY:=0}"

if [ "${_FM_LOCK_CORE_LOADED:-0}" = 1 ]; then
  return 0
fi
_FM_LOCK_CORE_LOADED=1

_FM_LOCK_CORE_DIR=${BASH_SOURCE[0]%/*}
[ "$_FM_LOCK_CORE_DIR" != "${BASH_SOURCE[0]}" ] || _FM_LOCK_CORE_DIR=.
_FM_LOCK_CORE_DIR=$(cd -- "${_FM_LOCK_CORE_DIR:-/}" 2>/dev/null && pwd -P)
_FM_LOCK_CORE_ROOT=$(cd -- "$_FM_LOCK_CORE_DIR/.." 2>/dev/null && pwd -P)
# Resolved once at source time so tight poll loops avoid repeated uname forks.
_FM_UNAME=${_FM_UNAME:-$(uname 2>/dev/null || echo unknown)}

# shellcheck source=bin/fm-path-lib.sh
. "$_FM_LOCK_CORE_DIR/fm-path-lib.sh"

# Capture the current shell or subshell PID into <out-var> or stdout.
# On Bash 3.2 without BASHPID, exec a child shell so PPID identifies this frame.
fm_current_pid() {  # [output-variable]
  local fm_pid
  fm_pid=${BASHPID:-$(exec sh -c 'printf "%s\n" "$PPID"')} || return 1
  case "$fm_pid" in ''|*[!0-9]*|0) return 1 ;; esac
  if [ "$#" -gt 0 ]; then
    printf -v "$1" '%s' "$fm_pid"
  else
    printf '%s\n' "$fm_pid"
  fi
}

# Store epoch seconds in <out-var> using printf %(...)T on Bash 4.2+ or date on 3.2.
if [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
  fm_epoch_seconds_to() { printf -v "$1" '%(%s)T' -1; }
else
  fm_epoch_seconds_to() { printf -v "$1" '%s' "$(date +%s)"; }
fi

fm_pid_alive() {  # <pid>
  local pid=$1 state proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  # Reject unreaped zombies via /proc stat (final ')') or ps stat; unreadable keeps kill -0.
  if [ -r "$proc_root/$pid/stat" ]; then
    state=''
    { IFS= read -r -d '' state || :; } 2>/dev/null < "$proc_root/$pid/stat" || state=''
    [ -n "$state" ] || { kill -0 "$pid" 2>/dev/null; return; }
    case "$state" in *') '*) ;; *) return 0 ;; esac
    state=${state##*)}
    state=${state# }
    state=${state%% *}
  else
    state=$(ps -o stat= -p "$pid" 2>/dev/null) || return 0
    read -r state <<< "$state"
  fi
  case "$state" in Z*) return 1 ;; esac
  return 0
}

fm_lock_owner_alive() {  # <lockdir> <pid> [identity-file]
  local lockdir=$1 pid=$2 recorded identity
  fm_pid_alive "$pid" || return 1
  [ "${_fm_lock_identity_bound:-pid}" = identity ] || return 0
  recorded=$(cat "${3:-$lockdir/pid-identity}" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  identity=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$identity" ] && [ "$identity" = "$recorded" ]
}

fm_pid_identity() {  # <pid>
  local pid=$1 out proc_root stat_line starttime cmdline_hex identity_key
  local -a stat_fields=()
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ] && [ -r "$proc_root/$pid/cmdline" ]; then
    stat_line=$(cat "$proc_root/$pid/stat" 2>/dev/null) || return 1
    read -r -a stat_fields <<< "${stat_line##*)}"
    [ "${#stat_fields[@]}" -ge 20 ] || return 1
    starttime=${stat_fields[19]}
    case "$starttime" in ''|*[!0-9]*) return 1 ;; esac
    cmdline_hex=$(od -An -v -tx1 "$proc_root/$pid/cmdline" 2>/dev/null | tr -d '[:space:]') || return 1
    [ -n "$cmdline_hex" ] || return 1
    identity_key=proc-starttime
    [ "$_FM_UNAME" != Linux ] || identity_key=linux-starttime
    printf '%s=%s cmdline-hex=%s\n' "$identity_key" "$starttime" "$cmdline_hex"
    return 0
  fi
  out=$(COLUMNS=10000 LC_ALL=C ps -p "$pid" -o lstart= -o command= 2>/dev/null)
  case $? in
    0) ;;
    126) out=$(python3 "$_FM_LOCK_CORE_DIR/fm-proc-info.py" identity "$pid" 2>/dev/null) || return 1 ;;
    *) return 1 ;;
  esac
  [ -n "$out" ] || return 1
  case "$out" in
    *$'\n'*)
      local ps_line ps_trimmed=''
      while IFS= read -r ps_line || [ -n "$ps_line" ]; do
        ps_trimmed="$ps_trimmed${ps_line#"${ps_line%%[![:space:]]*}"}"$'\n'
      done <<< "$out"
      printf '%s' "$ps_trimmed"
      ;;
    *) printf '%s\n' "${out#"${out%%[![:space:]]*}"}" ;;
  esac
}

fm_path_mtime() {  # <path>
  if [ "$_FM_UNAME" = Darwin ]; then
    /usr/bin/stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

fm_path_age() {  # <path>
  local path=$1 m now
  m=$(fm_path_mtime "$path") || { echo 999999; return; }
  fm_epoch_seconds_to now
  echo $(( now - m ))
}

_fm_atomic_replace() {  # <src> <dst>
  mv -f -- "$1" "$2"
}

_fm_lock_monitor_state_to() {  # <out-var>
  local _fm_lms_home
  _fm_lms_home=${FM_HOME:-${FM_ROOT_OVERRIDE:-${FM_ROOT:-$_FM_LOCK_CORE_ROOT}}}
  printf -v "$1" '%s' "${STATE:-${FM_STATE_OVERRIDE:-$_fm_lms_home/state}}"
}

fm_lock_monitor_register() {  # <lock> <owner-directory>
  local state lock receipt
  _fm_lock_monitor_state_to state
  [ -d "$state" ] || return 0
  lock=$(fm_lock_abs_path "$1") || return 1
  receipt=$(mktemp "$state/.lock-monitor.hold.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n%s\n' "$lock" "$2" > "$receipt" \
    || ! printf '%s\n' "$receipt" > "$2/monitor-record"; then
    rm -f "$receipt"
    return 1
  fi
}

fm_lock_clean_known_files() {  # <lockdir-or-owner>
  local lockdir=$1 record='' state=''
  state=${STATE:-${FM_STATE_OVERRIDE:-}}
  set -- "$lockdir/monitor-record" "$lockdir/pid" \
    "$lockdir/fm-home" "$lockdir/pid-identity" "$lockdir"/reaper-*-identity \
    "$lockdir/role" "$lockdir/watcher-path"
  if [ -f "$lockdir/monitor-record" ]; then
    IFS= read -r record 2>/dev/null < "$lockdir/monitor-record" || true
    if [ -z "$state" ]; then
      case "$record" in */.lock-monitor.hold.*) state=${record%/.lock-monitor.hold.*} ;; esac
    fi
    case "$record" in
      "$state"/.lock-monitor.hold.*) set -- "$@" "$record" "$record.alerted" "$record.pending" ;;
    esac
  fi
  rm -f -- "$@" 2>/dev/null || true
}

fm_lock_set_role() {  # <lockdir> <role>
  local lockdir=$1 role=$2 current pid back
  case "$role" in
    autoarm|terminal-check|task-spawn|forced-teardown) : ;;
    *) return 1 ;;
  esac
  fm_current_pid current || return 1
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$pid" = "$current" ] || return 1
  printf '%s\n' "$role" > "$lockdir/role" 2>/dev/null || return 1
  back=$(cat "$lockdir/role" 2>/dev/null || true)
  [ "$back" = "$role" ]
}

fm_lock_role() {  # <lockdir>
  cat "$1/role" 2>/dev/null
}

fm_lock_abs_path() {  # <path>
  local path=$1 dir base
  fm_dirname_to dir "$path"
  fm_basename_to base "$path"
  dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s\n' "$dir" "$base"
}

fm_lock_owner_dir() {  # <lockdir>
  local lock_abs
  lock_abs=$(fm_lock_abs_path "$1") || return 1
  mktemp -d "${lock_abs}.owner.XXXXXX" 2>/dev/null
}

fm_lock_prepare_owner() {  # <ownerdir>
  local ownerdir=$1 mypid back identity
  fm_current_pid mypid || return 1
  if [ "${_fm_lock_identity_bound:-pid}" = identity ]; then
    identity=$(fm_pid_identity "$mypid" 2>/dev/null) || return 1
    [ -n "$identity" ] || return 1
    printf '%s\n' "$identity" > "$ownerdir/pid-identity" 2>/dev/null || return 1
  fi
  printf '%s\n' "$mypid" > "$ownerdir/pid" 2>/dev/null || return 1
  back=$(cat "$ownerdir/pid" 2>/dev/null || true)
  [ "$back" = "$mypid" ]
}

fm_lock_link_owner() {  # <lockdir>
  local lockdir=$1 owner
  owner=$(readlink "$lockdir" 2>/dev/null) || return 1
  [ -n "$owner" ] || return 1
  case "$owner" in
    /*) printf '%s\n' "$owner" ;;
    *) printf '%s/%s\n' "$(dirname "$lockdir")" "$owner" ;;
  esac
}

fm_lock_points_to_owner() {  # <lockdir> <ownerdir>
  local actual
  actual=$(readlink "$1" 2>/dev/null) || return 1
  [ "$actual" = "$2" ]
}

fm_lock_discard_owner() {  # <ownerdir>
  local ownerdir=$1
  [ -n "$ownerdir" ] || return 0
  fm_lock_clean_known_files "$ownerdir"
  rmdir "$ownerdir" 2>/dev/null || true
}

fm_lock_remove_stray_owner_link() {  # <lockdir> <ownerdir>
  local base stray
  base=$(basename "$2")
  stray="$1/$base"
  if [ -L "$stray" ] && [ "$(readlink "$stray" 2>/dev/null || true)" = "$2" ]; then
    rm -f "$stray" 2>/dev/null || true
  fi
}

fm_lock_claim_blocked_by_steal() {  # <lockdir> [allowed-steal-owner]
  local lockdir=$1 allowed_steal_owner=${2:-} steal
  steal="$lockdir.steal"
  [ -e "$steal" ] || [ -L "$steal" ] || return 1
  if [ -n "$allowed_steal_owner" ] && fm_lock_points_to_owner "$steal" "$allowed_steal_owner"; then
    return 1
  fi
  return 0
}

fm_lock_claim() {  # <lockdir> <ownerdir> [allowed-steal-owner]
  local lockdir=$1 ownerdir=$2 allowed_steal_owner=${3:-} mypid back
  fm_current_pid mypid || return 1
  if ! { printf '%s\n' "$mypid" > "$ownerdir/pid"; } 2>/dev/null; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  back=$(cat "$ownerdir/pid" 2>/dev/null || true)
  if [ "$back" != "$mypid" ] || ! fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    [ "$back" != "$mypid" ] || FM_LOCK_BUSY=1
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if fm_lock_claim_blocked_by_steal "$lockdir" "$allowed_steal_owner"; then
    FM_LOCK_BUSY=1
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  return 0
}

fm_lock_try_create() {  # <lockdir> [allowed-steal-owner]
  local lockdir=$1 allowed_steal_owner=${2:-} ownerdir
  FM_LOCK_OWNER_DIR=
  FM_LOCK_BUSY=0
  ownerdir=$(fm_lock_owner_dir "$lockdir") || return 1
  if [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    if [ -d "$lockdir" ] || [ -L "$lockdir" ]; then
      FM_LOCK_BUSY=1
    fi
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ! fm_lock_prepare_owner "$ownerdir"; then
    fm_lock_discard_owner "$ownerdir"
    return 1
  fi
  if ln -s "$ownerdir" "$lockdir" 2>/dev/null && fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
    if fm_lock_claim "$lockdir" "$ownerdir" "$allowed_steal_owner"; then
      FM_LOCK_OWNER_DIR=$ownerdir
      fm_lock_monitor_register "$lockdir" "$ownerdir" \
        || printf 'fm-lock: could not monitor held lock %s\n' "$lockdir" >&2 || true
      return 0
    fi
    if fm_lock_points_to_owner "$lockdir" "$ownerdir"; then
      rm -f "$lockdir" 2>/dev/null || true
    fi
  else
    if [ -d "$lockdir" ] || [ -L "$lockdir" ]; then
      FM_LOCK_BUSY=1
    fi
    fm_lock_remove_stray_owner_link "$lockdir" "$ownerdir"
  fi
  fm_lock_discard_owner "$ownerdir"
  return 1
}

fm_lock_remove_path() {  # <lockdir>
  local lockdir=$1 ownerdir
  if [ -L "$lockdir" ]; then
    ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
    rm -f "$lockdir" 2>/dev/null || return 1
    [ -n "$ownerdir" ] && fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  fm_lock_clean_known_files "$lockdir"
  rmdir "$lockdir" 2>/dev/null
}

fm_lock_mid_acquire_is_fresh() {  # <lockdir> <pid>
  local lockdir=$1 pid=$2 mid_acquire_stale
  [ -d "$lockdir" ] || return 1
  case "$pid" in
    ''|*[!0-9]*)
      mid_acquire_stale=${FM_LOCK_STALE_AFTER:-2}
      [ "$mid_acquire_stale" -lt 2 ] && mid_acquire_stale=2
      [ "$(fm_path_age "$lockdir")" -lt "$mid_acquire_stale" ]
      return
      ;;
  esac
  return 1
}

fm_lock_recheck_stale_owner() {  # <lockdir> <expected-owner> <expected-pid>
  local lockdir=$1 expected_owner=$2 expected_pid=$3 actual_pid
  FM_LOCK_BUSY=0
  if [ -n "$expected_owner" ]; then
    fm_lock_points_to_owner "$lockdir" "$expected_owner" || { FM_LOCK_BUSY=1; return 1; }
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    [ -d "$lockdir" ] && [ ! -L "$lockdir" ] || return 1
  fi
  actual_pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$actual_pid" = "$expected_pid" ] || { FM_LOCK_BUSY=1; return 1; }
  if fm_lock_owner_alive "$lockdir" "$actual_pid" || fm_lock_mid_acquire_is_fresh "$lockdir" "$actual_pid"; then
    FM_LOCK_BUSY=1
    return 1
  fi
  return 0
}

fm_lock_reap_dead_link() {  # <lockdir>
  local lockdir=$1 owner pid token tomb current identity
  FM_LOCK_BUSY=0
  [ -L "$lockdir" ] || return 1
  owner=$(fm_lock_link_owner "$lockdir" 2>/dev/null) || return 1
  fm_current_pid current || return 1
  if [ -d "$owner" ]; then
    pid=$(cat "$owner/pid" 2>/dev/null || true)
    fm_lock_recheck_stale_owner "$lockdir" "$owner" "$pid" || return 1
    token=$owner
  else
    token=
    for tomb in "$owner".reaped.*; do
      [ -d "$tomb" ] || continue
      if [ "${tomb##*.reaped.}" != "$current" ]; then
        if fm_lock_owner_alive "$tomb" "${tomb##*.reaped.}" \
          "$tomb/reaper-${tomb##*.reaped.}-identity"; then
          FM_LOCK_BUSY=1
          return 1
        fi
      fi
      token=$tomb
    done
    [ -n "$token" ] || return 1
  fi
  if [ "${_fm_lock_identity_bound:-pid}" = identity ]; then
    identity=$(fm_pid_identity "$current" 2>/dev/null) || return 1
    [ -n "$identity" ] || return 1
    printf '%s\n' "$identity" > "$token/reaper-$current-identity" 2>/dev/null || return 1
  fi
  tomb="$owner.reaped.$current"
  if [ "$token" != "$tomb" ]; then
    mv -- "$token" "$tomb" 2>/dev/null || return 1
  fi
  if fm_lock_points_to_owner "$lockdir" "$owner"; then
    rm -f "$lockdir" 2>/dev/null || true
  fi
  fm_lock_discard_owner "$tomb"
}

fm_lock_try_acquire_steal_mutex() {  # <steal-lock>
  local lockdir=$1 current initial_busy
  FM_LOCK_OWNER_DIR=
  fm_lock_try_create "$lockdir" && return 0
  initial_busy=$FM_LOCK_BUSY
  fm_current_pid current || return 1
  fm_lock_reap_dead_link "$lockdir.steal" || true
  if [ "$(cat "$lockdir/pid" 2>/dev/null || true)" = "$current" ]; then
    fm_lock_remove_path "$lockdir" || true
  elif [ -e "$lockdir" ] || [ -L "$lockdir" ]; then
    if ! fm_lock_reap_dead_link "$lockdir"; then
      [ "$initial_busy" != 1 ] || FM_LOCK_BUSY=1
      return 1
    fi
  fi
  fm_lock_try_create "$lockdir"
}

fm_lock_try_acquire() {  # <lockdir> [pid|identity]
  local lockdir=$1 pid steal cur rc steal_owner primary_owner current
  local _fm_lock_identity_bound=${2:-pid}
  FM_LOCK_HELD_PID=
  FM_LOCK_OWNER_DIR=
  FM_LOCK_RECOVERED_PID=
  FM_LOCK_BUSY=0

  if fm_lock_try_create "$lockdir"; then
    return 0
  fi
  FM_LOCK_BUSY=0

  fm_current_pid current || return 1
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  if [ -n "$pid" ] && [ "$pid" = "$current" ]; then
    # Reclaim self-held lock abandoned when a signal trap preempted the critical section.
    fm_lock_remove_path "$lockdir" || true
    if fm_lock_try_create "$lockdir"; then
      return 0
    fi
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    return 1
  fi
  if fm_lock_owner_alive "$lockdir" "$pid" || fm_lock_mid_acquire_is_fresh "$lockdir" "$pid"; then
    FM_LOCK_HELD_PID=$pid
    FM_LOCK_BUSY=1
    return 1
  fi

  steal="$lockdir.steal"
  if ! fm_lock_try_acquire_steal_mutex "$steal"; then
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    [ "$(cat "$steal/pid" 2>/dev/null || true)" != "$current" ] || FM_LOCK_HELD_PID=$current
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  steal_owner=${FM_LOCK_OWNER_DIR:-}

  cur=$(cat "$lockdir/pid" 2>/dev/null || true)
  if fm_lock_owner_alive "$lockdir" "$cur" || fm_lock_mid_acquire_is_fresh "$lockdir" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    FM_LOCK_BUSY=1
    return 1
  fi
  if ! fm_lock_points_to_owner "$steal" "$steal_owner"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    FM_LOCK_BUSY=1
    return 1
  fi

  primary_owner=
  [ ! -L "$lockdir" ] || primary_owner=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
  cur=$(cat "$lockdir/pid" 2>/dev/null || true)
  if ! fm_lock_recheck_stale_owner "$lockdir" "$primary_owner" "$cur"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
    return 1
  fi

  if [ -n "${FM_LOCK_BEFORE_STALE_RECLAIM:-}" ] \
    && ! "$FM_LOCK_BEFORE_STALE_RECLAIM" "$lockdir"; then
    fm_lock_release "$steal"
    FM_LOCK_HELD_PID=$cur
    FM_LOCK_OWNER_DIR=
    return 1
  fi
  fm_lock_remove_path "$lockdir" || true
  rc=1
  if fm_lock_try_create "$lockdir" "$steal_owner"; then
    rc=0
    FM_LOCK_RECOVERED_PID=$cur
  fi
  if [ "$rc" -ne 0 ]; then
    FM_LOCK_HELD_PID=$(cat "$lockdir/pid" 2>/dev/null || true)
    FM_LOCK_OWNER_DIR=
  fi
  fm_lock_release "$steal"
  [ "$rc" -eq 0 ] || [ "$(cat "$steal/pid" 2>/dev/null || true)" != "$current" ] \
    || FM_LOCK_HELD_PID=$current
  return "$rc"
}

fm_lock_acquire_wait() {  # <lockdir> [max-seconds]
  local lockdir=$1 parent gone_since='' current='' rc=0
  local started=$SECONDS since='' record='' absolute='' owner state monitor_state reported=$'\n'
  local seen_pid='' seen_ref=''
  local bound=${2:-} deadline=0
  [ -z "$bound" ] || deadline=$((SECONDS + bound))
  parent=${lockdir%/*}
  [ "$parent" != "$lockdir" ] || parent=.
  [ -n "$parent" ] || parent=/
  while ! fm_lock_try_acquire "$lockdir"; do
    if { [ -z "$current" ] && ! fm_current_pid current; } \
      || [ "$FM_LOCK_HELD_PID" = "$current" ]; then
      rc=1; break
    fi
    if [ -n "$bound" ] && [ "$SECONDS" -ge "$deadline" ]; then
      rc=1; break
    fi
    if [ -d "$parent" ]; then
      gone_since=
      if [ -z "$since" ]; then
        fm_epoch_seconds_to since
        absolute=$(fm_lock_abs_path "$lockdir") || absolute=$lockdir
        _fm_lock_monitor_state_to monitor_state
        if [ -d "$monitor_state" ]; then
          record=$(mktemp "$monitor_state/.lock-monitor.wait.XXXXXX" 2>/dev/null) || record=''
          [ -z "$record" ] || printf '%s\n%s\n%s\n' "$current" "$absolute" "$since" > "$record"
        fi
      fi
    elif [ -z "$gone_since" ]; then
      gone_since=$SECONDS
    elif [ -z "$bound" ] && [ $((SECONDS - gone_since)) -ge 5 ]; then
      rc=1; break
    fi
    if [ $((SECONDS - started)) -ge 60 ] \
      && { [ "${FM_LOCK_HELD_PID:-unknown}" != "$seen_pid" ] || [ ! "$lockdir/pid" -ef "$seen_ref" ]; }; then
      seen_pid=${FM_LOCK_HELD_PID:-unknown}
      if owner=$(readlink "$lockdir" 2>/dev/null); then
        case "$owner" in /*) seen_ref=$owner/pid ;; *) seen_ref=$parent/$owner/pid ;; esac
      else
        owner=$lockdir seen_ref=$lockdir/pid
      fi
      owner="$owner:$seen_pid"
      case "$reported" in *$'\n'"$owner"$'\n'*) ;; *)
        state=$(ps -o stat= -p "${FM_LOCK_HELD_PID:-0}" 2>/dev/null) || state=unknown
        read -r state <<< "$state"
        printf 'fm-lock: waiting lock=%s owner=%s state=%s since=%s\n' \
          "$lockdir" "${FM_LOCK_HELD_PID:-unknown}" "${state:-unknown}" "${since:-unknown}" >&2
        reported="$reported$owner"$'\n'
        ;;
      esac
    fi
    [ -z "${FM_LOCK_WAIT_TICK:-}" ] || "$FM_LOCK_WAIT_TICK" "$lockdir" "$started" "$current"
    sleep 0.1
  done
  [ -z "$record" ] || rm -f "$record"
  [ "$rc" -eq 0 ] || return 1
}

fm_lock_acquire_wait_max() {  # <lockdir> <max-seconds>
  fm_lock_acquire_wait "$1" "$2"
}

_fm_lock_acquire_wait_handoff() {  # <lockdir> <caller-pid>
  local lockdir=$1 caller_pid=$2 ownerdir current back release_trap
  case "$caller_pid" in ''|*[!0-9]*) return 1 ;; esac
  fm_pid_alive "$caller_pid" || return 1
  trap - HUP TERM
  printf -v release_trap 'fm_lock_release %q' "$lockdir"
  # shellcheck disable=SC2064 # Expand now so EXIT releases this exact lock path.
  trap "$release_trap" EXIT
  trap 'exit 143' INT
  fm_lock_acquire_wait "$lockdir" || return 1
  if [ -L "$lockdir" ]; then
    ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null) || { fm_lock_release "$lockdir"; return 1; }
  else
    ownerdir=$lockdir
  fi
  fm_current_pid current || { fm_lock_release "$lockdir"; return 1; }
  back=$(cat "$ownerdir/pid" 2>/dev/null || true)
  if [ "$back" != "$current" ] \
    || ! printf '%s\n' "$caller_pid" > "$ownerdir/pid" 2>/dev/null \
    || [ "$(cat "$ownerdir/pid" 2>/dev/null || true)" != "$caller_pid" ]; then
    fm_lock_release "$lockdir"
    return 1
  fi
  trap - EXIT INT
}

fm_lock_acquire_wait_bounded() {  # <lockdir> <positive-seconds>
  local lockdir=$1 seconds=$2 caller_pid rc owner_pid
  case "$seconds" in ''|*[!0-9]*|0) return 2 ;; esac
  command -v fm_run_timed >/dev/null 2>&1 || {
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$_FM_LOCK_CORE_DIR/fm-timeout-lib.sh"
  }
  fm_lock_try_acquire "$lockdir" && return 0

  fm_current_pid caller_pid || return 1
  [ "$FM_LOCK_HELD_PID" != "$caller_pid" ] || return 1
  # shellcheck disable=SC2016 # Positional arguments expand inside the timed child shell.
  if fm_run_timed "$seconds" env \
    "FM_STATE_OVERRIDE=${STATE:-${FM_STATE_OVERRIDE:-}}" \
    "FM_ROOT_OVERRIDE=${FM_ROOT:-${FM_ROOT_OVERRIDE:-$_FM_LOCK_CORE_ROOT}}" \
    "FM_LOCK_STALE_AFTER=$FM_LOCK_STALE_AFTER" \
    bash -c '. "$1"; _fm_lock_acquire_wait_handoff "$2" "$3"' \
      _ "$_FM_LOCK_CORE_DIR/fm-lock-core-lib.sh" "$lockdir" "$caller_pid" \
      </dev/null >/dev/null 2>&1; then
    rc=0
  else
    rc=$?
  fi

  owner_pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$owner_pid" != "$caller_pid" ] || return 0
  [ "$rc" -ne 0 ] || rc=1
  if fm_lock_try_acquire "$lockdir"; then
    return 0
  fi
  if [ "$rc" -eq 124 ]; then
    [ "$FM_LOCK_BUSY" != 1 ] || [ "$FM_LOCK_HELD_PID" = "$caller_pid" ] || return 124
    FM_LOCK_HELD_PID=
    return 1
  fi
  return "$rc"
}

fm_lock_release() {  # <lockdir>
  local lockdir=$1 pid current ownerdir
  fm_current_pid current || return 1
  if [ -L "$lockdir" ]; then
    ownerdir=$(fm_lock_link_owner "$lockdir" 2>/dev/null || true)
    [ -n "$ownerdir" ] || return 0
    pid=$(cat "$ownerdir/pid" 2>/dev/null || true)
    [ "$pid" = "$current" ] || return 0
    fm_lock_points_to_owner "$lockdir" "$ownerdir" || return 0
    rm -f "$lockdir" 2>/dev/null || return 0
    fm_lock_discard_owner "$ownerdir"
    return 0
  fi
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  [ "$pid" = "$current" ] || return 0
  fm_lock_clean_known_files "$lockdir"
  rmdir "$lockdir" 2>/dev/null || true
}

fm_meta_lock_path() {  # <meta>
  local meta=$1 dir base id
  dir=${meta%/*}
  base=${meta##*/}
  [ "$dir" != "$meta" ] || dir=.
  case "$base" in
    *.meta) id=${base%.meta} ;;
    *) return 1 ;;
  esac
  case "$id" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  printf '%s/.meta-%s.lock\n' "$dir" "$id"
}

fm_task_set_lock_path() {  # <state-dir>
  local state=$1
  [ -n "$state" ] || return 1
  case "$state" in *$'\n'*|*$'\r'*|*$'\t'*) return 1 ;; esac
  printf '%s/.task-set.lock\n' "$state"
}
