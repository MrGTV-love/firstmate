#!/usr/bin/env bash
# Shared durable wake queue, SQLite recovery/autoarm state facade, and portable lock helpers.
# Leaf lock/slot mechanics live in bin/fm-lock-core-lib.sh and bin/fm-slot-lock-lib.sh;
# durable hot-path supervision state lives in bin/fm_supervision_store.py ($STATE/supervision.sqlite).
# Process-lifetime locks (state/.watch.lock, state/.supervise-daemon.lock, state/.control-<id>.lock),
# diagnostic lock receipts (state/.lock-monitor.*), state/.last-watcher-beat, and state/.afk* remain on disk.

FM_WAKE_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_WAKE_DEFAULT_ROOT="$(cd "$FM_WAKE_LIB_DIR/.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_WAKE_DEFAULT_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-${STATE:-$FM_HOME/state}}"
FM_WAKE_QUEUE="${FM_WAKE_QUEUE:-$STATE/.wake-queue}"
FM_WAKE_QUEUE_LOCK="${FM_WAKE_QUEUE_LOCK:-$STATE/.wake-queue.lock}"
FM_LOCK_STALE_AFTER="${FM_LOCK_STALE_AFTER:-2}"
FM_SUPERVISION_STORE_PY="${FM_SUPERVISION_STORE_PY:-$FM_WAKE_LIB_DIR/fm_supervision_store.py}"

# shellcheck source=bin/fm-lock-core-lib.sh
. "$FM_WAKE_LIB_DIR/fm-lock-core-lib.sh"
# shellcheck source=bin/fm-slot-lock-lib.sh
. "$FM_WAKE_LIB_DIR/fm-slot-lock-lib.sh"

if [ "${FM_WAKE_REQUIRE_EXISTING_STATE:-0}" = 1 ]; then
  if [ ! -d "$STATE" ]; then
    printf 'fm-wake-lib: state directory is unavailable: %s\n' "$STATE" >&2
    if [ "${BASH_SOURCE[0]}" != "$0" ]; then
      return 1
    fi
    exit 1
  fi
else
  mkdir -p "$STATE"
fi

_fm_wake_resolve_python() {
  local key
  _FM_WAKE_PY_BIN=$(command -v python3 2>/dev/null || true)
  case "$_FM_WAKE_PY_BIN" in
    */.pyenv/shims/python3)
      key="$_FM_WAKE_PY_BIN:${PYENV_VERSION:-}"
      if [ "${_FM_WAKE_PYENV_KEY:-}" = "$key" ] && [ -n "${_FM_WAKE_PYENV_TARGET:-}" ]; then
        _FM_WAKE_PY_BIN=$_FM_WAKE_PYENV_TARGET
      elif command -v pyenv >/dev/null 2>&1; then
        _FM_WAKE_PYENV_TARGET=$(pyenv which python3 2>/dev/null || printf '%s' "$_FM_WAKE_PY_BIN")
        _FM_WAKE_PYENV_KEY=$key
        export _FM_WAKE_PYENV_KEY _FM_WAKE_PYENV_TARGET
        _FM_WAKE_PY_BIN=$_FM_WAKE_PYENV_TARGET
      fi
      ;;
  esac
  [ -n "$_FM_WAKE_PY_BIN" ] || _FM_WAKE_PY_BIN=python3
}

_fm_wake_store() {  # <domain> <action> [args...]
  _fm_wake_resolve_python
  "$_FM_WAKE_PY_BIN" "$FM_SUPERVISION_STORE_PY" "$@"
}

_fm_wake_state_from_path() {  # <marker-or-state-dir-or-empty>
  local p=${1:-} d
  if [ -n "$p" ]; then
    case "${p##*/}" in
      *.lock) ;;
      *)
        if [ -d "$p" ] && [ ! -L "$p" ]; then
          printf '%s' "$p"
          return 0
        fi
        ;;
    esac
  fi
  if [ -n "$p" ] && case "$p" in */*) true ;; *) false ;; esac; then
    d=${p%/*}
    [ -d "$d" ] && { printf '%s' "$d"; return 0; }
  fi
  printf '%s' "$STATE"
}

_fm_wake_before_stale_reclaim() {
  [ "$1" = "$STATE/.watch.lock" ] || return 0
  _fm_wake_store recovery publish --state "${1%/*}" --kind downtime --source watcher >/dev/null 2>&1 || true
}
FM_LOCK_BEFORE_STALE_RECLAIM="${FM_LOCK_BEFORE_STALE_RECLAIM:-_fm_wake_before_stale_reclaim}"

_fm_wake_require_status() {
  command -v status_observed_signature >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-classify-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-classify-lib.sh"
}

_fm_wake_require_timeout() {
  command -v fm_run_timed >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$FM_WAKE_LIB_DIR/fm-timeout-lib.sh"
}

# --- Watcher/extension/away health predicates -------------------------------

fm_poll_derived_grace() {
  local poll=${1:-${FM_POLL:-15}} margin=60 derived
  case "$poll" in ''|*[!0-9]*) poll=15 ;; esac
  derived=$((poll + margin))
  [ "$derived" -ge 300 ] || derived=300
  printf '%s\n' "$derived"
}

FM_WATCH_POLL_PRIMARY=15
FM_WATCH_POLL_SECONDMATE=30
FM_WATCH_POLL_CONFIG_MAX=240
fm_watch_poll_seconds() {
  local home=${1:-$FM_HOME} config=${2:-} value=
  [ -n "$config" ] || config="$home/config"
  if [ -f "$config/watch-poll" ] && [ ! -L "$config/watch-poll" ]; then
    IFS= read -r value < "$config/watch-poll" 2>/dev/null || true
    value=${value//[[:space:]]/}
    case "$value" in
      ''|*[!0-9]*) ;;
      *)
        value=$((10#$value))
        if [ "$value" -ge 1 ] && [ "$value" -le "$FM_WATCH_POLL_CONFIG_MAX" ]; then
          printf '%s\n' "$value"
          return 0
        fi
        ;;
    esac
  fi
  command -v fm_root_is_secondmate_home >/dev/null 2>&1 || {
    # shellcheck source=bin/fm-primary-scope-lib.sh
    . "$FM_WAKE_LIB_DIR/fm-primary-scope-lib.sh"
  }
  if fm_root_is_secondmate_home "$home"; then
    printf '%s\n' "$FM_WATCH_POLL_SECONDMATE"
  else
    printf '%s\n' "$FM_WATCH_POLL_PRIMARY"
  fi
}

fm_watcher_stall_bound() {
  local poll=${1:-${FM_POLL:-15}} grace
  grace=${FM_WATCHER_STALE_GRACE:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace "$poll")}}
  printf '%s\n' "${FM_WATCHER_STALL_BOUND:-$((grace * 3))}"
}

fm_watcher_lock_unheld() {
  local state=$1 lockdir pid
  lockdir="$state/.watch.lock"
  [ ! -e "$lockdir" ] && return 0
  [ ! -e "$lockdir/pid" ] && return 0
  pid=$(cat "$lockdir/pid" 2>/dev/null) || return 1
  [ -z "$pid" ]
}

FM_WATCHER_MATCHED_IDENTITY=
fm_watcher_lock_matches_pid() {
  local state=$1 watch_path=$2 pid=$3 home=${4:-$FM_HOME} lockdir lock_home lock_path lock_identity current_identity
  FM_WATCHER_MATCHED_IDENTITY=
  lockdir="$state/.watch.lock"
  lock_home=$(cat "$lockdir/fm-home" 2>/dev/null || true)
  lock_path=$(cat "$lockdir/watcher-path" 2>/dev/null || true)
  lock_identity=$(cat "$lockdir/pid-identity" 2>/dev/null || true)
  [ "$lock_home" = "$home" ] || return 1
  [ "$lock_path" = "$watch_path" ] || return 1
  [ -n "$lock_identity" ] || return 1
  current_identity=$(fm_pid_identity "$pid") || return 1
  [ "$current_identity" = "$lock_identity" ] || return 1
  FM_WATCHER_MATCHED_IDENTITY=$lock_identity
}

FM_WATCHER_HEALTHY_PID=
FM_WATCHER_HEALTHY_IDENTITY=
fm_watcher_healthy() {
  local state=$1 watch_path=$2 grace=${3:-${FM_GUARD_GRACE:-300}} home=${4:-$FM_HOME} lockdir beat pid identity age
  FM_WATCHER_HEALTHY_PID=
  FM_WATCHER_HEALTHY_IDENTITY=
  lockdir="$state/.watch.lock"
  beat="$state/.last-watcher-beat"
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 1
  fm_watcher_lock_matches_pid "$state" "$watch_path" "$pid" "$home" || return 1
  identity=$FM_WATCHER_MATCHED_IDENTITY
  age=$(fm_path_age "$beat")
  [ "$age" -lt "$grace" ] || return 1
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_PID=$pid
  # shellcheck disable=SC2034 # Read by callers after fm_watcher_healthy returns.
  FM_WATCHER_HEALTHY_IDENTITY=$identity
  return 0
}

fm_supervision_model() {
  local harness
  case "${FM_SUPERVISION_MODEL:-}" in
    autoarm|extension|persistent) printf '%s\n' "$FM_SUPERVISION_MODEL"; return 0 ;;
  esac
  harness=$("$FM_WAKE_LIB_DIR/fm-harness.sh" 2>/dev/null || printf unknown)
  case "$harness" in
    claude|cursor) printf 'autoarm\n' ;;
    pi|pi-signed|omp) printf 'extension\n' ;;
    *) printf 'persistent\n' ;;
  esac
}

fm_pi_extension_version() {
  local file=$1
  [ -f "$file" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print "sha256:" $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print "sha256:" $1}'
  else
    cksum "$file" | awk '{print "cksum:" $1 ":" $2}'
  fi
}

fm_pi_extension_loaded() {
  local marker=$1 expected_version=$2 lock=$3 required_phase=${4:-} marker_version marker_pid lock_pid owner
  [ -f "$marker" ] && [ -f "$lock" ] && [ -n "$expected_version" ] || return 1
  marker_version=$(sed -n '1p' "$marker")
  marker_pid=$(sed -n '2p' "$marker")
  lock_pid=$(sed -n '1p' "$lock")
  [ -n "$marker_pid" ] || return 1
  [ "$marker_version" = "$expected_version" ] && [ "$marker_pid" = "$lock_pid" ] || return 1
  [ -z "$required_phase" ] && return 0
  owner=$(sed -n '3p' "$marker")
  case "$owner" in
    generation=*\ phase="$required_phase")
      owner=${owner#generation=}
      owner=${owner%% *}
      case "$owner" in ''|0|*[!0-9]*) return 1 ;; esac
      return 0
      ;;
    *) return 1 ;;
  esac
}

fm_pi_extension_owns_supervision() {
  fm_extension_pair_owns_supervision "$1" "$2/.pi/extensions" \
    "fm-primary-pi-watch.ts:.pi-watch-extension-loaded:active" \
    "fm-primary-turnend-guard.ts:.pi-turnend-extension-loaded"
}

fm_omp_extension_owns_supervision() {
  fm_extension_pair_owns_supervision "$1" "$2/.omp/extensions" \
    "fm-primary-omp-watch.ts:.omp-watch-extension-loaded" \
    "fm-primary-turnend-guard.ts:.omp-turnend-extension-loaded"
}

fm_extension_owns_supervision() {
  fm_pi_extension_owns_supervision "$1" "$2" || fm_omp_extension_owns_supervision "$1" "$2"
}

fm_extension_pair_owns_supervision() {  # <state> <extension-dir> <source:marker[:phase]>...
  local state=$1 dir=$2 lock session_pid pair source rest marker phase version
  shift 2
  lock="$state/.lock"
  for pair in "$@"; do
    source=${pair%%:*}
    rest=${pair#*:}
    marker=${rest%%:*}
    phase=
    [ "$marker" = "$rest" ] || phase=${rest#*:}
    version=$(fm_pi_extension_version "$dir/$source") || return 1
    fm_pi_extension_loaded "$state/$marker" "$version" "$lock" "$phase" || return 1
  done
  session_pid=$(sed -n '1p' "$lock" 2>/dev/null)
  fm_pid_alive "$session_pid"
}

fm_afk_daemon_owns_supervision() {
  local state=$1 lockdir pid recorded current
  [ -e "$state/.afk" ] || return 1
  lockdir="$state/.supervise-daemon.lock"
  pid=$(cat "$lockdir/pid" 2>/dev/null) || return 1
  fm_pid_alive "$pid" || return 1
  recorded=$(cat "$lockdir/pid-identity" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  [ "$current" = "$recorded" ]
}

fm_afk_mode() {
  local state=$1 mode
  mode=$(head -n 1 "$state/.afk" 2>/dev/null) || { printf '%s\n' away; return 0; }
  case "$mode" in
    quiet) printf '%s\n' quiet ;;
    *) printf '%s\n' away ;;
  esac
}

# shellcheck disable=SC2034 # Read by callers after the function returns.
FM_WATCHER_VERDICT_OK=false
# shellcheck disable=SC2034 # Read by callers after the function returns.
FM_WATCHER_VERDICT_REASON=stale-beacon
fm_watcher_supervision_verdict() {
  local state=$1 watch=$2 grace=${3:-${FM_GUARD_GRACE:-300}} home=${4:-$FM_HOME}
  local root=${5:-$FM_ROOT}
  local beat age fresh=false model
  FM_WATCHER_VERDICT_OK=false
  FM_WATCHER_VERDICT_REASON=stale-beacon
  beat="$state/.last-watcher-beat"
  age=$(fm_path_age "$beat")
  case "$age" in
    ''|*[!0-9]*) ;;
    *) [ "$age" -lt "$grace" ] && fresh=true ;;
  esac
  model=$(fm_supervision_model)
  if [ "$model" = autoarm ]; then
    if [ "$fresh" = true ] || fm_autoarm_midturn_healthy "$state" "$grace"; then
      FM_WATCHER_VERDICT_OK=true
    fi
    return 0
  fi
  if fm_watcher_healthy "$state" "$watch" "$grace" "$home"; then
    # shellcheck disable=SC2034 # Read by callers after the function returns.
    FM_WATCHER_VERDICT_OK=true
  elif [ "$fresh" = true ]; then
    if [ "$model" = extension ] && fm_watcher_lock_unheld "$state" \
      && fm_extension_owns_supervision "$state" "$root"; then
      # shellcheck disable=SC2034 # Read by callers after the function returns.
      FM_WATCHER_VERDICT_OK=true
    else
      # shellcheck disable=SC2034 # Read by callers after the function returns.
      FM_WATCHER_VERDICT_REASON=no-watcher
    fi
  fi
  return 0
}

# --- Recovery Episode Facade (SQLite recovery_episode) ----------------------

FM_RECOVERY_MARKER_TOKEN=
FM_RECOVERY_MARKER_ACTION='none'
FM_RECOVERY_MARKER_WRITTEN_TOKEN=
# shellcheck disable=SC2034 # Compatibility globals preserved for wake callers.
FM_WAKE_APPEND_RECOVERY_PREVIOUS_TOKEN=
# shellcheck disable=SC2034 # Compatibility globals preserved for wake callers.
FM_WAKE_APPEND_RECOVERY_PUBLISHED_TOKEN=
FM_RECOVERY_HANDOVER_TOKEN=
FM_RECOVERY_HANDOVER_SEQ=

fm_recovery_marker_read() {  # [<marker-path>]
  local st tok
  st=$(_fm_wake_state_from_path "${1:-}")
  FM_RECOVERY_MARKER_TOKEN=
  tok=$(_fm_wake_store recovery snapshot --readonly --state "$st" 2>/dev/null) || return 1
  [ -n "$tok" ] || return 1
  FM_RECOVERY_MARKER_TOKEN=$tok
}

fm_recovery_marker_snapshot() {  # [<marker-path>]
  local st tok
  st=$(_fm_wake_state_from_path "${1:-}")
  FM_RECOVERY_MARKER_TOKEN=
  tok=$(_fm_wake_store recovery snapshot --readonly --state "$st" 2>/dev/null) || return 1
  FM_RECOVERY_MARKER_TOKEN=$tok
}

_fm_recovery_marker_ack() {  # <marker-path> <generation>
  local st
  [ -n "${2:-}" ] || return 2
  st=$(_fm_wake_state_from_path "${1:-}")
  _fm_wake_store recovery ack --state "$st" --generation "$2" >/dev/null 2>&1
}

fm_recovery_marker_handover_snapshot() {  # [<marker-path>]
  local st out line
  st=$(_fm_wake_state_from_path "${1:-}")
  # shellcheck disable=SC2034 # Exported globals read by callers after snapshot returns.
  FM_RECOVERY_HANDOVER_TOKEN=
  # shellcheck disable=SC2034 # Exported globals read by callers after snapshot returns.
  FM_RECOVERY_HANDOVER_SEQ=
  out=$(_fm_wake_store recovery handover-snapshot --state "$st" 2>/dev/null) || return 1
  while IFS= read -r line; do
    # shellcheck disable=SC2034 # Exported globals read by callers after snapshot returns.
    case "$line" in
      token=*) FM_RECOVERY_HANDOVER_TOKEN=${line#token=} ;;
      seq=*)   FM_RECOVERY_HANDOVER_SEQ=${line#seq=} ;;
    esac
  done <<EOF
$out
EOF
}

fm_recovery_transition() {  # <marker> <action> [target] [value] [bound]
  local marker=${1:-} action=$2 target=${3:-} value=${4:-} bound=${5:-} st out line rc=0
  local -a store_timeout=()
  st=$(_fm_wake_state_from_path "$marker")
  if [ -n "$bound" ]; then
    case "$bound" in
      ''|*[!0-9]*) bound=2 ;;
      *) bound=$((10#$bound)) ;;
    esac
    [ "$bound" -gt 0 ] || bound=2
    store_timeout=(--timeout "$((bound * 1000))")
  fi
  case "$action" in
    handover-restore)
      _fm_wake_store recovery handover-restore --state "$st" --token "$target" --seq "${value:-0}" 2>/dev/null
      ;;
    publish)
      # shellcheck disable=SC2034 # Exported token read by callers.
      FM_RECOVERY_MARKER_WRITTEN_TOKEN=$(_fm_wake_store recovery publish --state "$st" --kind "${target:-downtime}" --source watcher 2>/dev/null) || return 1
      ;;
    acknowledge)
      [ -n "$target" ] || return 2
      _fm_wake_store recovery ack --state "$st" --generation "$target" >/dev/null 2>&1
      ;;
    arm-check)
      # shellcheck disable=SC2034 # Exported globals read by callers.
      FM_RECOVERY_MARKER_ACTION='none'
      FM_RECOVERY_MARKER_TOKEN=''
      out=$(_fm_wake_store recovery arm-check --state "$st" 2>/dev/null) || return 1
      while IFS= read -r line; do
        # shellcheck disable=SC2034 # Exported global read by callers.
        case "$line" in
          action=*) FM_RECOVERY_MARKER_ACTION=${line#action=} ;;
          token=*)  FM_RECOVERY_MARKER_TOKEN=${line#token=} ;;
        esac
      done <<EOF
$out
EOF
      ;;
    reopen-announced)
      _fm_wake_store recovery reopen-announced --state "$st" >/dev/null 2>&1
      ;;
    release-lock)
      [ -n "$target" ] || return 1
      FM_RECOVERY_MARKER_WRITTEN_TOKEN=$(_fm_wake_store recovery publish --state "$st" --kind "${value:-downtime}" --source watcher ${store_timeout[@]+"${store_timeout[@]}"} 2>/dev/null) || return 1
      fm_lock_release "$target"
      ;;
    release-lock-existing)
      [ -n "$target" ] || return 1
      if [ "${#store_timeout[@]}" -gt 0 ]; then
        out=$(_fm_wake_store recovery snapshot --readonly --state "$st" "${store_timeout[@]}" 2>/dev/null) || return 1
        [ -n "$out" ] || return 1
        FM_RECOVERY_MARKER_TOKEN=$out
      else
        fm_recovery_marker_read "$marker" || return 1
      fi
      fm_lock_release "$target"
      ;;
    clear-stale-lock)
      [ -n "$target" ] || return 1
      # shellcheck disable=SC2034 # Exported token read by callers.
      FM_RECOVERY_MARKER_WRITTEN_TOKEN=$(_fm_wake_store recovery publish --state "$st" --kind "${value:-downtime}" --source watcher ${store_timeout[@]+"${store_timeout[@]}"} 2>/dev/null) || return 1
      fm_lock_remove_path "$target"
      ;;
    *) return 2 ;;
  esac
  rc=$?
  return "$rc"
}

fm_recovery_marker_publish() {
  fm_recovery_transition "$1" publish "${2:-downtime}"
}

fm_recovery_marker_ack() {
  fm_recovery_transition "$1" acknowledge "${2:-}"
}

fm_recovery_marker_begin_handling() {
  local st tok rc=0
  st=$(_fm_wake_state_from_path "${1:-}")
  tok=$(_fm_wake_store recovery begin-handling --state "$st" --expected-gen "${2:-}" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  # shellcheck disable=SC2034 # Exported token read by callers.
  FM_RECOVERY_MARKER_TOKEN=$tok
}

fm_recovery_marker_arm_check() {
  fm_recovery_transition "$1" arm-check
}

fm_recovery_marker_reopen_announced() {
  fm_recovery_transition "$1" reopen-announced
}

fm_recovery_marker_handover_restore() {
  fm_recovery_transition "$1" handover-restore "$2" "$3"
}

# --- Lock monitor (diagnostic filesystem receipts) -------------------------

_fm_lock_monitor_queue() {  # <key> <reason>
  _fm_wake_store wake append --state "$STATE" --no-wait check "$1" "$2" >/dev/null 2>&1
}

fm_lock_monitor_delivered() {
  local pending
  [ "$1" -eq 0 ] || return 1
  while IFS= read -r pending; do
    [ -n "$pending" ] || continue
    [ ! -f "$pending" ] || mv -f "$pending" "${pending%.pending}.alerted" || return 1
  done <<< "${FM_LOCK_MONITOR_PENDING:-}"
}

_fm_lock_monitor_adopt() {  # <lock>
  local lock=$1 owner record referenced='' indexed_lock indexed_owner
  [ -f "$lock/pid" ] || return 0
  IFS= read -r referenced 2>/dev/null < "$lock/monitor-record" || true
  case "$referenced" in
    "$STATE"/.lock-monitor.hold.*) [ ! -f "$referenced" ] || return 0 ;;
  esac
  lock=$(fm_lock_abs_path "$lock") || return 0
  if [ -L "$lock" ]; then
    owner=$(fm_lock_link_owner "$lock") || return 0
  elif [ -d "$lock" ]; then
    owner=$lock
  else
    return 0
  fi
  for record in "$STATE"/.lock-monitor.hold.*; do
    [ -f "$record" ] || continue
    case "$record" in *.alerted|*.pending) continue ;; esac
    { IFS= read -r indexed_lock; IFS= read -r indexed_owner; } < "$record" || continue
    [ "$indexed_lock" != "$lock" ] || [ "$indexed_owner" != "$owner" ] || return 0
  done
  record=$(mktemp "$STATE/.lock-monitor.hold.XXXXXX") || return 1
  printf '%s\n%s\n' "$lock" "$owner" > "$record"
}

fm_lock_monitor_check() {
  local settle=${1:-} record lock owner pid mtime now age state parent parent_command reason key old identity
  local waiter waiter_pid waiter_lock waiters first='' limit=300
  local episodes=$'\n' episodes_loaded=0 marker state_abs='' dead_pid
  local candidates="$STATE/.lock-monitor/dead-owner-candidates" seen=$'\n' observed=$'\n'
  # shellcheck disable=SC2034 # Read by the watcher after this check returns.
  FM_LOCK_MONITOR_UNQUEUED=0
  FM_LOCK_MONITOR_PENDING=''
  [ -d "$STATE/.lock-monitor" ] || mkdir "$STATE/.lock-monitor" || return 1
  if [ -f "$candidates" ]; then
    while IFS= read -r key; do
      [ -z "$key" ] || seen="$seen$key"$'\n'
    done < "$candidates"
    rm -f "$candidates"
  fi
  while IFS= read -r -d '' lock; do
    _fm_lock_monitor_adopt "$lock" || return 1
  done < <(find "$STATE" -name '*.owner.*' -prune -o \
    \( -name '*.lock' -o -name '*.lock.steal' -o -name '*-lock' \) -print0 2>/dev/null)
  set --
  for waiter in "$STATE"/.lock-monitor.wait.*; do
    [ -f "$waiter" ] || continue
    { IFS= read -r waiter_pid; IFS= read -r lock; } < "$waiter" || continue
    case "$waiter_pid" in ''|*[!0-9]*|0) continue ;; esac
    if ! kill -0 "$waiter_pid" 2>/dev/null; then
      set -- "$@" "$waiter"
      continue
    fi
    _fm_lock_monitor_adopt "$lock" || return 1
  done
  [ "$#" -eq 0 ] || rm -f -- "$@" 2>/dev/null || true
  fm_epoch_seconds_to now
  for record in "$STATE"/.lock-monitor.hold.*; do
    [ -f "$record" ] || continue
    case "$record" in *.alerted|*.pending) continue ;; esac
    { IFS= read -r lock; IFS= read -r owner; } < "$record" || continue
    if [ ! -f "$owner/pid" ]; then
      rm -f "$record" "$record.alerted" "$record.pending"
      continue
    fi
    if [ "$_FM_UNAME" = Darwin ]; then
      identity=$(/usr/bin/stat -f '%m:%d:%i' "$owner/pid" 2>/dev/null) || continue
    else
      identity=$(stat -c '%Y:%d:%i' "$owner/pid" 2>/dev/null) || continue
    fi
    IFS=: read -r mtime identity <<< "$identity"
    case "$mtime" in ''|*[!0-9]*) continue ;; esac
    age=$((now - mtime))
    dead_pid=''
    case "${lock##*/}" in
      .fleet-ledger.lock|.watcher-down.lock|.wake-queue.lock)
        [ "$age" -ge "$limit" ] || continue
        ;;
      *)
        IFS= read -r dead_pid 2>/dev/null < "$owner/pid" || [ -n "$dead_pid" ] || continue
        case "$dead_pid" in ''|*[!0-9]*) continue ;; esac
        ! fm_pid_alive "$dead_pid" || continue
        ;;
    esac
    if [ "$owner" != "$lock" ] && ! fm_lock_points_to_owner "$lock" "$owner"; then
      rm -f "$record" "$record.alerted" "$record.pending"
      continue
    fi
    pid=''
    IFS= read -r pid 2>/dev/null < "$owner/pid" || [ -n "$pid" ] || continue
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    [ -z "$dead_pid" ] || [ "$pid" = "$dead_pid" ] || continue
    [ "$pid" != "$$" ] || continue
    [ -n "$state_abs" ] || state_abs=$(cd "$STATE" && pwd -P) || state_abs=$STATE
    case "$lock" in "$state_abs/.watch.lock"|"$state_abs/.supervise-daemon.lock") continue ;; esac
    key="$owner:$pid:$mtime:$identity"
    if [ "$episodes_loaded" -eq 0 ]; then
      for marker in "$STATE"/.lock-monitor.hold.*.alerted; do
        [ -f "$marker" ] || continue
        old=''
        IFS= read -r old < "$marker" || true
        [ -z "$old" ] || episodes="$episodes$old"$'\n'
      done
      episodes_loaded=1
    fi
    case "$episodes" in *$'\n'"$key"$'\n'*) continue ;; esac
    episodes="$episodes$key"$'\n'
    waiters=0
    for waiter in "$STATE"/.lock-monitor.wait.*; do
      [ -f "$waiter" ] || continue
      { IFS= read -r waiter_pid; IFS= read -r waiter_lock; } < "$waiter" || continue
      if ! fm_pid_alive "$waiter_pid"; then
        rm -f "$waiter"
      elif [ "$waiter_lock" = "$lock" ]; then
        waiters=$((waiters + 1))
      fi
    done
    if [ -n "$dead_pid" ]; then
      [ "$waiters" -gt 0 ] || continue
      observed="$observed$key"$'\n'
      case "$seen" in *$'\n'"$key"$'\n'*) ;; *) continue ;; esac
    fi
    state=$(ps -o stat= -p "$pid" 2>/dev/null) || state=unknown
    read -r state <<< "$state"
    case "$state" in ''|unknown) fm_pid_alive "$pid" || state=dead ;; esac
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null) || parent=unknown
    read -r parent <<< "$parent"
    parent_command=$(ps -o comm= -p "${parent:-0}" 2>/dev/null) || parent_command=unknown
    reason="check: long-held lock: lock=$lock owner=$pid state=${state:-unknown} parent=${parent:-unknown} parent_command=${parent_command:-unknown} age=${age}s waiters=$waiters"
    if [ -n "$dead_pid" ]; then
      pid=''
      IFS= read -r pid 2>/dev/null < "$owner/pid" || [ -n "$pid" ] || continue
      [ "$pid" = "$dead_pid" ] || continue
      [ "$owner" = "$lock" ] || fm_lock_points_to_owner "$lock" "$owner" || continue
      reason="$reason trigger=dead-owner"
    fi
    if [ -n "$settle" ] && ! "$settle"; then
      FM_LOCK_MONITOR_REASON=
      return 0
    fi
    if ! _fm_lock_monitor_queue "long-held-lock-$key" "$reason"; then
      reason="$reason queue=unavailable receipt=$record.alerted"
      printf '%s\n%s\n' "$key" "$reason" > "$record.pending" || return 1
      # shellcheck disable=SC2034 # The watcher bypasses queue-dependent pre-output work.
      FM_LOCK_MONITOR_UNQUEUED=1
      FM_LOCK_MONITOR_PENDING="${FM_LOCK_MONITOR_PENDING}${record}.pending"$'\n'
      [ -z "$first" ] || first="$first; $reason"
    else
      printf '%s\n%s\n' "$key" "$reason" > "$record.alerted" || return 1
      rm -f "$record.pending"
    fi
    [ -n "$first" ] || first=$reason
  done
  if [ "$observed" != $'\n' ]; then
    printf '%s' "$observed" > "$candidates.tmp.$$" && mv -f "$candidates.tmp.$$" "$candidates" || return 1
  fi
  # shellcheck disable=SC2034 # The watcher delivers this already-queued reason.
  FM_LOCK_MONITOR_REASON=$first
}

# --- Failure reset & Claude Stop autoarm generation claims ------------------

fm_failure_episode_reset() {
  local state=$1 mode=${2:-acquire} lock current pid acquired=0
  lock="$state/.turnend-claude-blocks.lock"
  if [ "$mode" = held ]; then
    fm_current_pid current || return 1
    pid=$(cat "$lock/pid" 2>/dev/null || true)
    [ "$pid" = "$current" ] || return 1
  elif [ "$mode" = acquire ]; then
    fm_lock_try_acquire "$lock" || return 1
    acquired=1
  else
    return 1
  fi
  _fm_wake_store timers autoarm --state "$state" reset-owned || {
    [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
    return 1
  }
  [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
}

fm_autoarm_ledger_read() {  # <state-dir>
  local state=$1 line
  # shellcheck disable=SC2034 # Exported ledger fields read by callers.
  FM_AUTOARM_GEN=''
  # shellcheck disable=SC2034 # Exported ledger fields read by callers.
  FM_AUTOARM_OWNER=''
  # shellcheck disable=SC2034 # Exported ledger fields read by callers.
  FM_AUTOARM_OUTCOME=''
  # shellcheck disable=SC2034 # Exported ledger fields read by callers.
  FM_AUTOARM_SESSION=''
  # shellcheck disable=SC2034 # Exported ledger fields read by callers.
  FM_AUTOARM_RECOVERY=''
  # shellcheck disable=SC2034 # Exported ledger fields read by callers.
  FM_AUTOARM_IDENTITY=''
  line=$(_fm_wake_store timers autoarm --readonly --state "$state" --usv ledger-read 2>/dev/null) || return 1
  # shellcheck disable=SC2034 # Exported ledger fields read by callers.
  IFS=$'\037' read -r FM_AUTOARM_GEN FM_AUTOARM_OWNER FM_AUTOARM_OUTCOME FM_AUTOARM_SESSION FM_AUTOARM_RECOVERY FM_AUTOARM_IDENTITY <<EOF
$line
EOF
  case "$FM_AUTOARM_GEN" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

fm_autoarm_claim_open() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}}
  case "$grace" in ''|*[!0-9]*|0) grace=300 ;; esac
  _fm_wake_store timers autoarm --readonly --state "$state" --grace "$grace" claim-open 2>/dev/null
}

fm_autoarm_midturn_healthy() {  # <state-dir>
  local state=$1 lock_pid
  lock_pid=$(sed -n '1p' "$state/.lock" 2>/dev/null || true)
  [ -n "$lock_pid" ] || return 1
  _fm_wake_store timers autoarm --readonly --state "$state" --lock-pid "$lock_pid" midturn-healthy 2>/dev/null
}

fm_autoarm_claim_next() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} pid=${BASHPID:-$$} lock="$1/.claude-autoarm.lock"
  local line st='' gen='' prev='' rc=0
  case "$grace" in ''|*[!0-9]*|0) grace=300 ;; esac
  FM_AUTOARM_MY_GEN=
  # shellcheck disable=SC2034 # Read by the Stop hook after claim publication.
  FM_AUTOARM_PREVIOUS_REFUSED_RECOVERY=
  fm_lock_try_acquire "$lock" || return 1
  line=$(_fm_wake_store timers autoarm --state "$state" --pid "$pid" --grace "$grace" --usv claim-next 2>/dev/null) || rc=$?
  fm_lock_release "$lock"
  [ "$rc" -eq 0 ] || return "$rc"
  IFS=$'\037' read -r st gen prev <<EOF
$line
EOF
  # shellcheck disable=SC2034 # Read by callers after the claim succeeds.
  FM_AUTOARM_MY_GEN=$gen
  # shellcheck disable=SC2034 # Read by the Stop hook after claim publication.
  FM_AUTOARM_PREVIOUS_REFUSED_RECOVERY=$prev
  return 0
}

_fm_autoarm_marker_key() {
  case "${1##*/}" in
    .claude-autoarm-failure-notified) printf 'claude_autoarm_failure_notified' ;;
    .claude-autoarm-failure-alarmed)  printf 'claude_autoarm_failure_alarmed' ;;
    *) printf '%s' "${1##*/}" ;;
  esac
}

fm_autoarm_write_owned() {  # <state-dir> <gen> <outcome> [marker-file] [session-pid] [recovery-generation]
  local state=$1 gen=$2 outcome=$3 marker=${4:-} session=${5:-} recovery=${6:-} pid=${BASHPID:-$$}
  local lock="$1/.claude-autoarm.lock" mkey='' rc=0
  [ -z "$marker" ] || mkey=$(_fm_autoarm_marker_key "$marker")
  fm_lock_try_acquire "$lock" || return 1
  _fm_wake_store timers autoarm --state "$state" --gen "$gen" --pid "$pid" \
    --outcome "$outcome" --marker-key "$mkey" --session-pid "$session" --recovery-gen "$recovery" \
    write-owned 2>/dev/null || rc=$?
  fm_lock_release "$lock"
  return "$rc"
}

fm_autoarm_still_owner() {  # <state-dir> <gen>
  _fm_wake_store timers autoarm --readonly --state "$1" --gen "$2" --pid "${BASHPID:-$$}" still-owner 2>/dev/null
}

fm_autoarm_reset_owned() {  # <state-dir> <gen>
  local state=$1 gen=$2 olock="$1/.claude-autoarm.lock" block="$1/.turnend-claude-blocks.lock" rc=0
  fm_lock_try_acquire "$olock" || return 1
  if ! fm_lock_try_acquire "$block"; then
    fm_lock_release "$olock"
    return 1
  fi
  _fm_wake_store timers autoarm --state "$state" --gen "$gen" --pid "${BASHPID:-$$}" reset-owned 2>/dev/null || rc=$?
  fm_lock_release "$block"
  fm_lock_release "$olock"
  return "$rc"
}

# LEGACY shims kept only for draining pre-upgrade role-carrying .claude-autoarm.lock files.
fm_autoarm_claim_abandoned() {  # <state-dir> [grace]
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} lock="$1/.claude-autoarm.lock" role pid recorded current epoch_age
  case "$grace" in ''|*[!0-9]*|0) grace=300 ;; esac
  [ -e "$lock" ] || [ -L "$lock" ] || return 1
  role=$(fm_lock_role "$lock")
  [ "$role" = autoarm ] || return 1
  pid=$(cat "$lock/pid" 2>/dev/null || true)
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  recorded=$(cat "$lock/pid-identity" 2>/dev/null || true)
  if [ -n "$recorded" ] && current=$(fm_pid_identity "$pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" != "$recorded" ]; then
    return 0
  fi
  fm_autoarm_ledger_read "$state" || return 1
  [ "$FM_AUTOARM_OWNER" = "$pid" ] || return 1
  case "$FM_AUTOARM_OUTCOME" in
    '') return 1 ;;
    arming)
      epoch_age=$(_fm_wake_store timers kv-age --readonly --state "$state" claude_autoarm_epoch 2>/dev/null || echo 999999)
      [ "$epoch_age" -ge "$grace" ] || return 1
      [ "$(fm_path_age "$state/.last-watcher-beat")" -ge "$grace" ] || return 1
      return 0
      ;;
  esac
  return 0
}

fm_autoarm_release_abandoned() {  # <state-dir> [grace]
  local state=$1 lock="$1/.claude-autoarm.lock" steal lock_pid recorded current i
  steal="$lock.steal"
  fm_autoarm_claim_abandoned "$state" "${2:-300}" || return 1
  fm_lock_try_acquire_steal_mutex "$steal" || return 1
  if ! fm_autoarm_claim_abandoned "$state" "${2:-300}"; then
    fm_lock_release "$steal"
    return 1
  fi
  lock_pid=$(cat "$lock/pid" 2>/dev/null || true)
  recorded=$(cat "$lock/pid-identity" 2>/dev/null || true)
  if [ -n "$recorded" ] && fm_pid_alive "$lock_pid" \
    && current=$(fm_pid_identity "$lock_pid" 2>/dev/null) \
    && [ -n "$current" ] && [ "$current" = "$recorded" ]; then
    if ! kill -TERM "$lock_pid" 2>/dev/null; then
      fm_lock_release "$steal"
      return 1
    fi
    i=0
    while [ "$i" -lt 20 ] && fm_pid_alive "$lock_pid"; do sleep 0.05; i=$((i + 1)); done
  fi
  fm_lock_remove_path "$lock" || true
  fm_lock_release "$steal"
  [ ! -e "$lock" ] && [ ! -L "$lock" ]
}

# --- Durable wake queue, per-actor counts, and secondmate stall receipts ---

fm_wake_clean_field() {
  LC_ALL=C tr '\t\r\n' '   '
}

FM_WAKE_PENDING_KIND=
FM_WAKE_PENDING_KEY=
FM_WAKE_PENDING_PAYLOAD=
fm_wake_append() {
  local kind=$1 key=${2-} payload=${3-}
  FM_WAKE_PENDING_KIND=$kind FM_WAKE_PENDING_KEY=$key FM_WAKE_PENDING_PAYLOAD=$payload
  _fm_wake_store wake append --state "$STATE" "$kind" "$key" "$payload" >/dev/null
  local rc=$?
  FM_WAKE_PENDING_KIND=
  return "$rc"
}

fm_wake_pending_settle() {
  [ -n "$FM_WAKE_PENDING_KIND" ] || return 0
  _fm_wake_store wake append --state "$STATE" --no-wait \
    "$FM_WAKE_PENDING_KIND" "$FM_WAKE_PENDING_KEY" "$FM_WAKE_PENDING_PAYLOAD" >/dev/null 2>&1 || return 1
  FM_WAKE_PENDING_KIND=
}

fm_wake_append_locked() {
  _fm_wake_store wake append --state "$STATE" "$1" "${2-}" "${3-}" >/dev/null
}

fm_wake_queued_keys() {
  _fm_wake_store wake queued-keys --readonly --state "$STATE" "$1"
}

fm_wake_queued_keys_locked() {
  fm_wake_queued_keys "$1"
}

fm_wake_secondmate_progress_marker_write() { :; }
fm_wake_secondmate_ring_marker_write() { :; }
fm_wake_secondmate_stall_marker_write() { :; }
fm_wake_secondmate_stall_receipt_write() { :; }

fm_wake_commit_secondmate_stall_receipts_through() {  # <cutoff> [<rows-file>]
  return 0
}

fm_wake_queue_prune_task() {  # <state> <task-id> [target]
  _fm_wake_store wake prune-task --state "$1" "$2" "${3:-}" 2>/dev/null
}

fm_wake_print_deduped() {
  local file=$1
  awk -F '\t' '
    NF >= 5 {
      dedupe = $3 SUBSEP $4
      if ($3 == "heartbeat") dedupe = "heartbeat"
      if (!(dedupe in seen)) { order[++count] = dedupe; seen[dedupe] = 1 }
      line[dedupe] = $0
    }
    END { for (i = 1; i <= count; i++) print line[order[i]] }
  ' "$file"
}

fm_wake_actor_pending_count() {  # <actor>
  _fm_wake_store drain pending-count --readonly --state "$STATE" --actor "${1:-main}" 2>/dev/null || echo 1
}

fm_wake_main_presentation_hold() {
  _fm_wake_store drain hold-set --state "$STATE" >/dev/null
}

fm_wake_main_presentation_release() {  # <seen>
  [ -n "${1:-}" ] || return 0
  _fm_wake_store drain hold-release --state "$STATE" "$1" >/dev/null
}

fm_wake_main_unpresented() {
  _fm_wake_store drain main-unpresented --readonly --state "$STATE" 2>/dev/null
}

fm_wake_main_rows() {
  local out rc=0
  out=$(_fm_wake_store drain main-rows --readonly --state "$STATE" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  [ -z "$out" ] || printf '%s\n' "$out"
}

fm_wake_rows_queued() {  # <seq>...
  _fm_wake_store wake rows-queued --readonly --state "$STATE" "$@" 2>/dev/null
}

# --- Signal announcement & status bookkeeping ------------------------------

fm_wake_signal_sig() {
  case "$1" in
    *.status)
      _fm_wake_require_status || return 1
      status_observed_signature "$1"
      ;;
    *)
      if [ "$_FM_UNAME" = Darwin ]; then /usr/bin/stat -f '%z:%Fm' "$1" 2>/dev/null; else stat -c '%s:%Y' "$1" 2>/dev/null; fi
      ;;
  esac
}

fm_wake_signal_sig_to() {  # <out-var> <file>
  local _fm_ws_sig
  case "$2" in
    *.status)
      _fm_wake_require_status || return 1
      status_observed_signature_to "$1" "$2"
      ;;
    *)
      if [ "$_FM_UNAME" = Darwin ]; then
        _fm_ws_sig=$(/usr/bin/stat -f '%z:%Fm' "$2" 2>/dev/null) || return 1
      else
        _fm_ws_sig=$(stat -c '%s:%Y' "$2" 2>/dev/null) || return 1
      fi
      printf -v "$1" '%s' "$_fm_ws_sig"
      ;;
  esac
}

fm_wake_signal_seen_path_to() {  # <out-var> <state> <file>
  local _fm_ws_task
  fm_basename_to _fm_ws_task "$3"
  printf -v "$1" '%s/.seen-%s' "$2" "${_fm_ws_task//./_}"
}

fm_wake_signal_seen_path() {
  local _fm_ws_path
  fm_wake_signal_seen_path_to _fm_ws_path "$1" "$2"
  printf '%s' "$_fm_ws_path"
}

fm_wake_signal_seen_size() {  # <state> <file>
  case "$2" in
    *.status) _fm_wake_store status seen-info --readonly --state "$1" --offset-only "$2" 2>/dev/null || printf '0' ;;
    *) printf '0' ;;
  esac
}

fm_wake_signal_reported_current() {  # <state> <file> [current-signature]
  if [ -n "${3:-}" ]; then
    _fm_wake_store status seen-check --readonly --reported-only --state "$1" --sig "$3" "$2" 2>/dev/null
  else
    _fm_wake_store status seen-check --readonly --reported-only --state "$1" "$2" 2>/dev/null
  fi
}

fm_wake_signal_seen_current() {  # <state> <file> [current-signature]
  if [ -n "${3:-}" ]; then
    _fm_wake_store status seen-check --readonly --state "$1" --sig "$3" "$2" 2>/dev/null
  else
    _fm_wake_store status seen-check --readonly --state "$1" "$2" 2>/dev/null
  fi
}

fm_wake_status_reported_commit() {  # <state> <status-file> <reported-signature>
  _fm_wake_store status commit-signal --state "$1" "$2" "$3" 2>/dev/null
}

fm_wake_status_seen_commit() {  # <state> <status-file> <captured-end> <captured-identity>
  _fm_wake_store status commit-signal --state "$1" --endpoint "$3" --ident "$4" "$2" "" 2>/dev/null
}

fm_wake_status_mark_current() {  # <state> <status-file>
  _fm_wake_store status mark-current --state "$1" "$2" 2>/dev/null
}

fm_wake_status_append_self_announced() {  # <state> <status-file> <line>...
  local state=$1 file=$2
  shift 2
  _fm_wake_store status append-self-announced --state "$state" "$file" "$@"
}

FM_WAKE_STATUS_KEY=
FM_WAKE_STATUS_HISTORICAL=false
fm_wake_status_key_map() {  # <queue-key>
  local key=$1 id
  FM_WAKE_STATUS_KEY=
  FM_WAKE_STATUS_HISTORICAL=false
  case "$key" in
    *.status)     id=${key%.status} ;;
    *.turn-ended) id=${key%.turn-ended}; FM_WAKE_STATUS_HISTORICAL=true ;;
    *) return 1 ;;
  esac
  case "$id" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ "${#id}" -le 64 ] || return 1
  FM_WAKE_STATUS_KEY="$id.status"
}

fm_wake_annotation_manifest() {  # <deduped-raw-rows>
  local rows=$1 _epoch _seq kind key _payload
  while IFS=$'\t' read -r _epoch _seq kind key _payload; do
    [ "$kind" = signal ] || continue
    fm_wake_status_key_map "$key" || continue
    if [ "$FM_WAKE_STATUS_HISTORICAL" = true ]; then
      printf '%s\thistorical\n' "$FM_WAKE_STATUS_KEY"
    else
      printf '%s\tdirect\n' "$FM_WAKE_STATUS_KEY"
    fi
  done <<EOF
$rows
EOF
}

FM_WAKE_EVENT_LINE=
FM_WAKE_UNREAD_LINES=
fm_wake_status_cursor_offset() {  # <validated-status-path>
  local offset
  _fm_wake_require_status || return 1
  offset=$(status_presentation_cursor_offset "$1" 2>/dev/null) || return 1
  case "$offset" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$offset"
}

fm_wake_unread_events() {  # <validated-status-path> <unused-tail-byte-cap> <min-offset> [<end-offset>]
  local path=$1 min_offset=$3 end_offset=${4:-} size chunk
  local LC_ALL=C
  _fm_wake_require_status || return 1
  FM_WAKE_EVENT_LINE=
  FM_WAKE_UNREAD_LINES=
  case "$min_offset" in ''|*[!0-9]*) min_offset=0 ;; esac
  min_offset=$((10#$min_offset))
  if [ -n "$end_offset" ]; then
    size=$end_offset
  else
    _fm_status_file_size "$path" size || return 1
    size=${size//[[:space:]]/}
  fi
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  size=$((10#$size))
  [ "$min_offset" -lt "$size" ] || return 1
  chunk=$(_fm_status_read_span "$path" "$min_offset" "$((size - min_offset))") || return 1
  [ -n "$chunk" ] || return 1
  FM_WAKE_UNREAD_LINES=$(printf '%s' "$chunk" | LC_ALL=C awk -v start="$min_offset" -v min="$min_offset" '
    BEGIN { pos = start + 0 }
    { line_start = pos; pos += length($0) + 1; if ($0 ~ /[^[:space:]]/ && line_start >= min) print $0 }
  ') || return 1
  [ -n "$FM_WAKE_UNREAD_LINES" ] || return 1
  FM_WAKE_EVENT_LINE=$(printf '%s\n' "$FM_WAKE_UNREAD_LINES" | tail -1 | LC_ALL=C tr '\t\r' '  ')
}

fm_wake_latest_event() {
  fm_wake_unread_events "$1" "$2" 0
}

fm_wake_print_annotations() {  # <deduped-raw-rows> [<presentation-snapshot>]
  local rows=$1 snapshot=${2:-} manifest status_key mode path prefix line task endpoint
  local snapshot_task snapshot_endpoint _snapshot_ident offset last_event event_line
  _fm_wake_require_status || return 1
  manifest=$(fm_wake_annotation_manifest "$rows" | awk -F '\t' '
    {
      key = $1
      if (!(key in seen)) { order[++count] = key; seen[key] = 1; mode[key] = $2 }
      else if ($2 == "direct") { mode[key] = "direct" }
    }
    END { for (i = 1; i <= count; i++) print order[i] "\t" mode[order[i]] }
  ') || return 0
  case "${FM_WAKE_ENRICH_TEST_DELAY:-0}" in
    0|''|*[!0-9]*) ;;
    *) sleep "$FM_WAKE_ENRICH_TEST_DELAY" ;;
  esac
  while IFS=$'\t' read -r status_key mode; do
    [ -n "$status_key" ] || continue
    path="$STATE/$status_key"
    if [ "$mode" = historical ] && fm_wake_signal_reported_current "$STATE" "$path"; then
      continue
    fi
    offset=$(fm_wake_status_cursor_offset "$path") || return 1
    endpoint=
    if [ -n "$snapshot" ]; then
      task=${status_key%.status}
      while IFS=$'\t' read -r snapshot_task snapshot_endpoint _snapshot_ident; do
        if [ "$snapshot_task" = "$task" ]; then endpoint=$snapshot_endpoint; break; fi
      done <<EOF
$snapshot
EOF
      [ -n "$endpoint" ] || continue
    fi
    if [ -n "$endpoint" ] && [ "$offset" -ge "$endpoint" ]; then continue; fi
    fm_wake_unread_events "$path" 0 "$offset" "$endpoint" || continue
    last_event=$FM_WAKE_EVENT_LINE
    while IFS= read -r event_line || [ -n "$event_line" ]; do
      [ -n "$event_line" ] || continue
      event_line=${event_line//$'\t'/ }
      event_line=${event_line//$'\r'/ }
      prefix="wake annotation: latest wake-EVENT observed at drain, not current state"
      [ "$event_line" = "$last_event" ] || prefix="wake annotation: unread wake-EVENT since last drain, not current state"
      [ "$mode" != historical ] || prefix="$prefix; historical / not necessarily the triggering event"
      line="$prefix: $status_key: $event_line"
      printf '%s\n' "$line" || return 1
    done <<EOF
$FM_WAKE_UNREAD_LINES
EOF
  done <<EOF
$manifest
EOF
  return 0
}
