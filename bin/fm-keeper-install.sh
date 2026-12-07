#!/usr/bin/env bash
# fm-keeper-install.sh - install, converge, inspect, or remove the OS job that
# runs bin/fm-keeper.sh for one Firstmate home: a launchd user agent or a
# systemd user timer. docs/watchdog.md owns the operator contract.
#
# Usage: fm-keeper-install.sh install [--interval <seconds>] [--backend launchd|systemd] [--print]
#        fm-keeper-install.sh ensure [--check] [--backend launchd|systemd]
#        fm-keeper-install.sh uninstall [--backend launchd|systemd]
#        fm-keeper-install.sh status [--backend launchd|systemd]
#        fm-keeper-install.sh snapshot|restore <dir> [--backend launchd|systemd]
#
# Every home runs the keeper by default: bin/fm-bootstrap.sh calls ensure at
# session start. ensure prints "off" and changes nothing when the first line of
# config/keeper is "off", the opt-out. It prints "current" when the job is
# installed, loaded, identical to what install renders at the installed
# interval, so a changed PATH, TMUX_TMPDIR, directory override, or code path
# reinstalls it, and no legacy agent of this home remains; otherwise it runs
# install. ensure --check changes nothing and prints off, current, stale (a job
# exists but is unloaded or differs, or a legacy agent remains), or missing.
# install renders the job for FM_HOME (default this checkout; a relative path
# resolves against the caller's directory) to run the keeper beside this
# script, and loads it, replacing an earlier one. It also unloads and deletes
# this home's legacy com.firstmate.watchdog and com.firstmate.landing-loop
# agents, which the keeper replaces; when the landing agent exists and
# config/landing-loop does not, it writes "on" there before retiring the agent
# so landing continues.
# --print renders and changes nothing; for systemd it prints each unit after
# a "# <path>" line.
# FM_HOME is normalized (a trailing slash or "/." names the same home), so one
# home has one job, and legacy agents are matched by their configured home.
# The job bakes FM_HOME, FM_KEEPER_INTERVAL_SECS, the caller's PATH, the
# caller's TMUX and TMUX_TMPDIR, FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE, NM_HOME (a relative one resolves against each task
# worktree, as the collector does), FM_KEEPER_STEP_SECS, and FM_SUPERVISION_MODEL
# when set, and each of FM_STATE_OVERRIDE,
# FM_CONFIG_OVERRIDE, FM_DATA_OVERRIDE, and FM_PROJECTS_OVERRIDE that names a
# directory other than its default under FM_HOME (a relative one resolves like
# FM_HOME): the scheduler starts jobs with a minimal environment, and the tmux
# probe finds a server outside the default socket directory only through
# TMUX_TMPDIR.
# GH_TOKEN and GITHUB_TOKEN are never written into a job file: a scheduled tick
# reads GitHub through gh's own credential store or keyring.
# An install from a disposable no-mistakes validation checkout is refused (the
# job would point at code about to be deleted) unless FM_HOME is a marked lab
# home; --print is always allowed.
# Neither backend reaps what a tick leaves running (launchd AbandonProcessGroup,
# systemd KillMode=process), so a session config/watchdog-resume relaunches
# outlives the tick; fm_run_timed still bounds each step.
# The interval defaults to 120 seconds (FM_KEEPER_INTERVAL_SECS), minimum 30.
# The backend defaults to launchd on macOS and systemd elsewhere.
#   launchd: label com.firstmate.keeper.<decimal cksum of FM_HOME>, rendered
#     from docs/examples/fm-keeper.plist into ~/Library/LaunchAgents and
#     bootstrapped into gui/<uid>.
#   systemd: firstmate-keeper-<cksum>.service and .timer in
#     ${XDG_CONFIG_HOME:-~/.config}/systemd/user. A user timer runs only while
#     the user manager runs; loginctl enable-linger keeps it after logout.
# uninstall unloads and deletes the job without touching state.
# status prints "<name> backend=<backend> job=present|absent loaded=yes|no".
#
# Test seams, honored only when FM_TEST_SEAM=1, which then requires both of the
# selected backend's: FM_KEEPER_AGENT_DIR and FM_KEEPER_LAUNCHCTL for launchd,
# FM_KEEPER_UNIT_DIR and FM_KEEPER_SYSTEMCTL for systemd.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CODE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$CODE_ROOT}"
case "$FM_HOME" in /*) ;; *) FM_HOME="$PWD/$FM_HOME" ;; esac
normal_path() { python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"; }
FM_HOME=$(normal_path "$FM_HOME")
STATE="$FM_HOME/state"
CONFIG="$FM_HOME/config"
JOB_ENV=("FM_KEEPER_DETACH_REFRESH=1")
for name in TMUX TMUX_TMPDIR FM_KEEPER_STEP_SECS FM_SUPERVISION_MODEL FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE; do
  [ -z "${!name:-}" ] || JOB_ENV+=("$name=${!name}")
done
if [ -n "${NM_HOME:-}" ]; then
  JOB_ENV+=("NM_HOME=$NM_HOME")
fi
for dir in STATE CONFIG DATA PROJECTS; do
  name="FM_${dir}_OVERRIDE"
  value=${!name:-}
  [ -n "$value" ] || continue
  case "$value" in /*) ;; *) value="$PWD/$value" ;; esac
  case "$dir" in
    STATE) default="$FM_HOME/state"; STATE=$value ;;
    CONFIG) default="$FM_HOME/config"; CONFIG=$value ;;
    DATA) default="$FM_HOME/data" ;;
    PROJECTS) default="$FM_HOME/projects" ;;
  esac
  [ "$value" = "$default" ] || JOB_ENV+=("$name=$value")
done
KEEPER="$SCRIPT_DIR/fm-keeper.sh"
TEMPLATE="$CODE_ROOT/docs/examples/fm-keeper.plist"
DEFAULT_INTERVAL=120

AGENT_DIR="$HOME/Library/LaunchAgents"
LAUNCHCTL=launchctl
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
SYSTEMCTL=systemctl
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  AGENT_DIR=${FM_KEEPER_AGENT_DIR:-}
  LAUNCHCTL=${FM_KEEPER_LAUNCHCTL:-}
  UNIT_DIR=${FM_KEEPER_UNIT_DIR:-}
  SYSTEMCTL=${FM_KEEPER_SYSTEMCTL:-}
fi

usage() { sed -n '2,61p' "$0" | sed 's/^# \{0,1\}//'; }
die() { printf 'error: %s\n' "$1" >&2; exit 1; }

if [ "$(uname)" != Darwin ] && [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$(id -u)" ]; then
  uid=$(id -u)
  XDG_RUNTIME_DIR="/run/user/$uid"
  export XDG_RUNTIME_DIR
  [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || [ ! -S "$XDG_RUNTIME_DIR/bus" ] \
    || export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
fi

SUM=$(printf '%s' "$FM_HOME" | cksum | cut -d' ' -f1)
LABEL="com.firstmate.keeper.$SUM"
PLIST="$AGENT_DIR/$LABEL.plist"
DOMAIN="gui/$(id -u)"
UNIT="firstmate-keeper-$SUM"
SERVICE="$UNIT_DIR/$UNIT.service"
TIMER="$UNIT_DIR/$UNIT.timer"

BACKEND=
INTERVAL=
PRINT_ONLY=0
CHECK_ONLY=0
parse_args() {  # <allowed-flags> <args...>
  local allowed=$1
  shift
  while [ "$#" -gt 0 ]; do
    case " $allowed " in
      *" $1 "*) ;;
      *) usage >&2; exit 2 ;;
    esac
    case "$1" in
      --backend) [ "$#" -gt 1 ] || die "--backend needs a value"; BACKEND=$2; shift 2 ;;
      --interval) [ "$#" -gt 1 ] || die "--interval needs a value"; INTERVAL=$2; shift 2 ;;
      --print) PRINT_ONLY=1; shift ;;
      --check) CHECK_ONLY=1; shift ;;
    esac
  done
  if [ -z "$BACKEND" ]; then
    if [ "$(uname)" = Darwin ]; then BACKEND=launchd; else BACKEND=systemd; fi
  fi
  case "$BACKEND" in launchd|systemd) ;; *) die "unknown backend '$BACKEND' (launchd or systemd)" ;; esac
}

valid_interval() {  # <value>
  case "$1" in ''|*[!0-9]*) die "interval must be whole seconds" ;; esac
  [ "$((10#$1))" -ge 30 ] || die "interval must be at least 30 seconds"
  printf '%s\n' "$((10#$1))"
}

require_seams() {
  [ "${FM_TEST_SEAM:-}" = 1 ] || return 0
  case "$BACKEND" in
    launchd) [ -n "$AGENT_DIR" ] && [ -n "$LAUNCHCTL" ] \
      || die "FM_TEST_SEAM=1 requires FM_KEEPER_AGENT_DIR and FM_KEEPER_LAUNCHCTL" ;;
    systemd) [ -n "$UNIT_DIR" ] && [ -n "$SYSTEMCTL" ] \
      || die "FM_TEST_SEAM=1 requires FM_KEEPER_UNIT_DIR and FM_KEEPER_SYSTEMCTL" ;;
  esac
}

render_launchd() {  # <interval>
  [ -f "$TEMPLATE" ] || die "missing template $TEMPLATE"
  python3 -I - "$TEMPLATE" "$LABEL" "$1" "$KEEPER" "$FM_HOME" "${PATH:-/usr/bin:/bin}" "$STATE" \
    ${JOB_ENV[@]+"${JOB_ENV[@]}"} <<'PY'
import plistlib, sys
from xml.sax.saxutils import escape
template, label, interval, keeper, home, path, state, *extra = sys.argv[1:]
with open(template) as stream:
    text = stream.read()
for token, value in (("@LABEL@", label), ("@INTERVAL@", interval), ("@KEEPER@", keeper),
                     ("@FM_HOME@", home), ("@PATH@", path), ("@STATE@", state)):
    text = text.replace(token, escape(value))
job = plistlib.loads(text.encode())
job["EnvironmentVariables"].update(item.split("=", 1) for item in extra)
sys.stdout.buffer.write(plistlib.dumps(job))
PY
}

# systemd unit quoting: a double-quoted word with C escapes; % is a specifier
# and $ an expansion in ExecStart, so both are doubled.
unit_word() {  # <value>
  local value=$1
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//%/%%}
  printf '"%s"' "$value"
}

render_service() {  # <interval>
  local keeper item
  keeper=$(unit_word "$KEEPER")
  printf '[Unit]\nDescription=Firstmate keeper for %s\n\n[Service]\nType=oneshot\nKillMode=process\nWorkingDirectory=%s\n' "${FM_HOME//%/%%}" "${FM_HOME//%/%%}"
  printf 'Environment=%s\n' "$(unit_word "FM_HOME=$FM_HOME")" "$(unit_word "FM_KEEPER_INTERVAL_SECS=$1")" \
    "$(unit_word "PATH=${PATH:-/usr/bin:/bin}")"
  for item in ${JOB_ENV[@]+"${JOB_ENV[@]}"}; do
    printf 'Environment=%s\n' "$(unit_word "$item")"
  done
  printf 'ExecStart=/bin/bash %s\nStandardOutput=null\n' "${keeper//\$/\$\$}"
}

render_timer() {  # <interval>
  printf '[Unit]\nDescription=Firstmate keeper tick for %s\n\n' "${FM_HOME//%/%%}"
  printf '[Timer]\nOnActiveSec=1s\nOnUnitActiveSec=%ss\nAccuracySec=1s\nUnit=%s.service\n\n' "$1" "$UNIT"
  printf '[Install]\nWantedBy=timers.target\n'
}

job_name() { if [ "$BACKEND" = launchd ]; then printf '%s' "$LABEL"; else printf '%s' "$UNIT"; fi; }
job_present() { if [ "$BACKEND" = launchd ]; then [ -f "$PLIST" ]; else [ -f "$SERVICE" ] && [ -f "$TIMER" ]; fi; }
sd_state() { "$SYSTEMCTL" --user show -p "${2:-ActiveState}" --value "$1" 2>/dev/null; }
sd_busy() {  # <unit>; 0 active or changing, 1 inactive, 2 the manager could not say
  local state
  state=$(sd_state "$1") || return 2
  case "$state" in active|activating|deactivating|reloading) return 0 ;; esac
  return 1
}
loaded() {
  if [ "$BACKEND" = launchd ]; then
    "$LAUNCHCTL" print "$DOMAIN/${1:-$LABEL}" >/dev/null 2>&1
  else
    sd_busy "$UNIT.timer"
  fi
}
converged() {
  local unit
  if [ "$BACKEND" = launchd ]; then loaded; return; fi
  [ -e "$STATE/.keeper-converged" ] || return 1
  [ "$(sd_state "$UNIT.timer")" = active ] || return 1
  [ "$("$SYSTEMCTL" --user is-enabled "$UNIT.timer" 2>/dev/null)" = enabled ] || return 1
  for unit in "$UNIT.service" "$UNIT.timer"; do
    [ "$(sd_state "$unit" NeedDaemonReload)" = no ] || return 1
  done
}

launchd_state() {  # <label>; 0 loaded, 1 confirmed absent, 2 the query failed
  local rc=0
  "$LAUNCHCTL" print "$DOMAIN/$1" >/dev/null 2>&1 || rc=$?
  case "$rc" in 0) return 0 ;; 113) return 1 ;; *) return 2 ;; esac
}

launchd_bootout() {  # <label>; waits until launchd confirms it no longer has it
  local tries=0 rc=0
  launchd_state "$1" || rc=$?
  [ "$rc" -ne 1 ] || return 0
  [ "$rc" -ne 2 ] || return 1
  "$LAUNCHCTL" bootout "$DOMAIN/$1" >/dev/null 2>&1
  while :; do
    rc=0
    launchd_state "$1" || rc=$?
    [ "$rc" -ne 1 ] || return 0
    [ "$rc" -ne 2 ] || return 1
    [ "$tries" -lt 20 ] || return 1
    sleep 0.25
    tries=$((tries + 1))
  done
}

installed_interval() {
  if [ "$BACKEND" = launchd ]; then
    python3 -I -c 'import plistlib, sys; print(int(plistlib.load(open(sys.argv[1], "rb"))["StartInterval"]))' \
      "$PLIST" 2>/dev/null
  else
    sed -n 's/^OnUnitActiveSec=\([0-9][0-9]*\)s$/\1/p' "$TIMER" 2>/dev/null | head -n 1
  fi
}

legacy_present() {  # <kind>
  local label="com.firstmate.$1.$SUM"
  [ "$BACKEND" = launchd ] || return 1
  [ -f "$AGENT_DIR/$label.plist" ] || [ -n "$(legacy_labels "$1")" ] || loaded "$label"
}

plist_env() {  # <plist> <name>
  python3 -I -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["EnvironmentVariables"].get(sys.argv[2], ""))' "$1" "$2" 2>/dev/null
}
plist_home() { plist_env "$1" FM_HOME; }

unit_env() {  # <service> <name>
  python3 -I - "$1" "$2" <<'PY' 2>/dev/null
import shlex, sys
for line in open(sys.argv[1]).read().splitlines():
    if line.startswith("Environment="):
        name, _, value = shlex.split(line[len("Environment="):].replace("%%", "%"))[0].partition("=")
        if name == sys.argv[2]:
            print(value)
PY
}
unit_home() { unit_env "$1" FM_HOME; }

adopt_installed_state() {
  local baked=
  if [ "$BACKEND" = launchd ]; then
    [ -f "$PLIST" ] || return 0
    baked=$(plist_env "$PLIST" FM_STATE_OVERRIDE)
  else
    [ -f "$SERVICE" ] || return 0
    baked=$(unit_env "$SERVICE" FM_STATE_OVERRIDE)
  fi
  STATE=${baked:-$FM_HOME/state}
}

legacy_labels() {  # <kind>; labels of this home's legacy agents, whatever spelling named the home
  local file home
  for file in "$AGENT_DIR"/com.firstmate."$1".*.plist; do
    [ -f "$file" ] || continue
    home=$(plist_home "$file") || continue
    [ "$(normal_path "$home")" = "$FM_HOME" ] || continue
    basename "$file" .plist
  done
}

keeper_twins() {  # other keeper jobs of this home on this backend, keyed by another spelling of it
  local file home name
  if [ "$BACKEND" = launchd ]; then
    for file in "$AGENT_DIR"/com.firstmate.keeper.*.plist; do
      [ -f "$file" ] || continue
      name=$(basename "$file" .plist)
      [ "$name" != "$LABEL" ] || continue
      home=$(plist_home "$file") || continue
      [ "$(normal_path "$home")" = "$FM_HOME" ] && printf '%s\n' "$name"
    done
  else
    for file in "$UNIT_DIR"/firstmate-keeper-*.service; do
      [ -f "$file" ] || continue
      name=$(basename "$file" .service)
      [ "$name" != "$UNIT" ] || continue
      home=$(unit_home "$file") || continue
      [ "$(normal_path "$home")" = "$FM_HOME" ] && printf '%s\n' "$name"
    done
  fi
  return 0
}

retire_keeper_twins() {
  local name
  for name in $(keeper_twins); do
    if [ "$BACKEND" = launchd ]; then
      launchd_bootout "$name" || die "launchctl still has $name loaded"
      rm -f "$AGENT_DIR/$name.plist" || die "cannot remove $AGENT_DIR/$name.plist"
    else
      "$SYSTEMCTL" --user disable --now "$name.timer" >/dev/null 2>&1 || true
      rm -f "$UNIT_DIR/$name.service" "$UNIT_DIR/$name.timer"
      "$SYSTEMCTL" --user daemon-reload >/dev/null 2>&1 || true
    fi
    printf 'removed duplicate %s\n' "$name"
  done
}

retire_legacy_agents() {
  local kind label tmp
  for kind in watchdog landing-loop; do
    legacy_present "$kind" || continue
    if [ "$kind" = landing-loop ] && [ ! -e "$CONFIG/landing-loop" ]; then
      tmp="$CONFIG/landing-loop.tmp.$$"
      { mkdir -p "$CONFIG" && printf 'on\n' > "$tmp" && mv -f "$tmp" "$CONFIG/landing-loop"; } \
        || { rm -f "$tmp"; die "cannot write $CONFIG/landing-loop; the legacy $kind agent is left in place"; }
      printf 'config/landing-loop on: the keeper runs the landing step the legacy agent ran\n'
    fi
    for label in $(legacy_labels "$kind") "com.firstmate.$kind.$SUM"; do
      [ -f "$AGENT_DIR/$label.plist" ] || loaded "$label" || continue
      launchd_bootout "$label" || die "launchctl still has $label loaded"
      rm -f "$AGENT_DIR/$label.plist" || die "cannot remove $AGENT_DIR/$label.plist"
      printf 'removed legacy %s\n' "$label"
    done
  done
}

refuse_disposable_checkout() {
  local nm_worktrees physical
  [ "${FM_GATE_REFUSE_BYPASS:-}" != 1 ] || return 0
  nm_worktrees=$(normal_path "${NM_HOME:-$HOME/.no-mistakes}/worktrees")
  physical=$(cd "$SCRIPT_DIR" && pwd -P)
  case "$SCRIPT_DIR/:$physical/" in
    */.no-mistakes/worktrees/*) ;;
    "$nm_worktrees"/*|*:"$nm_worktrees"/*) ;;
    *) return 0 ;;
  esac
  # shellcheck source=bin/fm-gate-refuse-lib.sh
  . "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
  FM_HOME=$FM_HOME fm_gate_lab_permitted && return 0
  die "refusing to install from a disposable validation checkout: $SCRIPT_DIR"
}

cmd_install() {
  local interval tmp
  interval=$(valid_interval "${INTERVAL:-${FM_KEEPER_INTERVAL_SECS:-$DEFAULT_INTERVAL}}") || exit 1
  if [ "$PRINT_ONLY" -eq 1 ]; then
    if [ "$BACKEND" = launchd ]; then
      render_launchd "$interval" || return 1
    else
      printf '# %s\n' "$SERVICE"
      render_service "$interval" || return 1
      printf '# %s\n' "$TIMER"
      render_timer "$interval" || return 1
    fi
    return 0
  fi
  refuse_disposable_checkout
  require_seams
  [ -x "$KEEPER" ] || die "missing $KEEPER"
  [ -d "$STATE" ] || die "no state directory at $STATE"
  if [ "$BACKEND" = launchd ]; then
    mkdir -p "$AGENT_DIR" || die "cannot create $AGENT_DIR"
    tmp="$PLIST.tmp.$$"
    render_launchd "$interval" > "$tmp" || { rm -f "$tmp"; die "could not render the launchd job"; }
    launchd_bootout "$LABEL" || { rm -f "$tmp"; die "launchctl still has $LABEL loaded"; }
    mv -f "$tmp" "$PLIST" || die "cannot write $PLIST"
    "$LAUNCHCTL" bootstrap "$DOMAIN" "$PLIST" || die "launchctl bootstrap failed for $PLIST"
  else
    mkdir -p "$UNIT_DIR" || die "cannot create $UNIT_DIR"
    rm -f "$STATE/.keeper-converged"
    if ! { render_service "$interval" > "$SERVICE.tmp.$$" && mv -f "$SERVICE.tmp.$$" "$SERVICE"; }; then
      rm -f "$SERVICE.tmp.$$"
      die "cannot write $SERVICE"
    fi
    if ! { render_timer "$interval" > "$TIMER.tmp.$$" && mv -f "$TIMER.tmp.$$" "$TIMER"; }; then
      rm -f "$TIMER.tmp.$$"
      die "cannot write $TIMER"
    fi
    "$SYSTEMCTL" --user daemon-reload || die "systemctl --user daemon-reload failed"
    "$SYSTEMCTL" --user enable --now "$UNIT.timer" || die "systemctl --user enable failed for $UNIT.timer"
    "$SYSTEMCTL" --user restart "$UNIT.timer" || die "systemctl --user restart failed for $UNIT.timer"
    : > "$STATE/.keeper-converged" || die "cannot record $STATE/.keeper-converged"
  fi
  retire_keeper_twins
  retire_legacy_agents
  printf 'installed %s (every %ss) for %s\n' "$(job_name)" "$interval" "$FM_HOME"
}

opted_out() {
  local line
  [ -f "$CONFIG/keeper" ] || return 1
  line=$(grep -v '^[[:space:]]*#' "$CONFIG/keeper" 2>/dev/null | sed '/^[[:space:]]*$/d' | head -n 1 | tr -d '[:space:]')
  [ "$line" = off ]
}

job_current() {
  local interval
  require_seams
  job_present && converged || return 1
  ! legacy_present watchdog && ! legacy_present landing-loop || return 1
  [ -z "$(keeper_twins)" ] || return 1
  interval=$(installed_interval)
  [ -n "$interval" ] || return 1
  if [ "$BACKEND" = launchd ]; then
    render_launchd "$interval" | cmp -s - "$PLIST"
  else
    render_service "$interval" | cmp -s - "$SERVICE" && render_timer "$interval" | cmp -s - "$TIMER"
  fi
}

cmd_ensure() {
  if opted_out; then
    echo off
    return 0
  fi
  if job_current; then
    echo current
    return 0
  fi
  if [ "$CHECK_ONLY" -eq 1 ]; then
    if job_present; then echo stale; else echo missing; fi
    return 0
  fi
  INTERVAL=${INTERVAL:-$(installed_interval)}
  cmd_install
}

drain_tick() {
  local entry
  [ -d "$STATE" ] || return 0
  for entry in ".keeper.flock:1300" ".keeper-refresh.flock:90"; do
    python3 "$SCRIPT_DIR/fm-keeper-lock.py" wait "$STATE/${entry%%:*}" "${entry##*:}" \
      || die "a keeper tick still runs for $FM_HOME"
  done
}

cmd_uninstall() {
  local unit rc
  require_seams
  adopt_installed_state
  if [ "$BACKEND" = launchd ]; then
    launchd_bootout "$LABEL" || die "launchctl could not confirm $LABEL is gone"
    drain_tick
    rm -f "$PLIST" || die "cannot remove $PLIST"
  else
    "$SYSTEMCTL" --user disable --now "$UNIT.timer" >/dev/null 2>&1 || true
    "$SYSTEMCTL" --user stop "$UNIT.service" >/dev/null 2>&1 || true
    for unit in "$UNIT.timer" "$UNIT.service"; do
      rc=0
      sd_busy "$unit" || rc=$?
      case "$rc" in
        0) die "systemd still has $unit active" ;;
        2) die "systemd could not confirm $unit is inactive" ;;
      esac
    done
    drain_tick
    rm -f "$SERVICE" "$TIMER" "$STATE/.keeper-converged" || die "cannot remove the unit files of $UNIT"
    "$SYSTEMCTL" --user daemon-reload >/dev/null 2>&1 || true
  fi
  printf 'removed %s\n' "$(job_name)"
}

cmd_snapshot() {  # <dir>
  local dir=$1 file rc load enabled copied=0 active=0
  require_seams
  adopt_installed_state
  mkdir -p "$dir" || die "cannot create $dir"
  if [ "$BACKEND" = launchd ]; then
    rc=0
    "$LAUNCHCTL" print "$DOMAIN/$LABEL" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) active=1 ;;
      113) ;;
      *) die "cannot establish whether launchd has $LABEL loaded" ;;
    esac
    if [ -f "$PLIST" ]; then
      cp -p "$PLIST" "$dir/" || die "cannot snapshot $PLIST"
      copied=1
    fi
    [ "$active" -eq 0 ] || [ "$copied" -eq 1 ] || die "launchd has $LABEL loaded but $PLIST is missing, so it could not be restored"
    [ "$active" -eq 0 ] || : > "$dir/active"
  else
    load=$(sd_state "$UNIT.timer" LoadState) || die "cannot establish whether systemd has $UNIT.timer loaded"
    [ -n "$load" ] || die "cannot establish whether systemd has $UNIT.timer loaded"
    rc=0
    sd_busy "$UNIT.timer" || rc=$?
    case "$rc" in
      0) active=1 ;;
      1) ;;
      *) die "cannot establish whether systemd has $UNIT.timer active" ;;
    esac
    for file in "$SERVICE" "$TIMER"; do
      [ -f "$file" ] || continue
      cp -p "$file" "$dir/" || die "cannot snapshot $file"
      copied=$((copied + 1))
    done
    if [ "$load" != not-found ]; then
      enabled=$("$SYSTEMCTL" --user is-enabled "$UNIT.timer" 2>/dev/null)
      [ -n "$enabled" ] || die "cannot establish whether systemd has $UNIT.timer enabled"
      [ "$enabled" != enabled ] || : > "$dir/enabled"
    fi
    if [ "$active" -eq 1 ] || [ -e "$dir/enabled" ]; then
      [ "$copied" -eq 2 ] || die "systemd has $UNIT.timer in use but its unit files are incomplete, so it could not be restored"
    fi
    [ "$active" -eq 0 ] || : > "$dir/active"
    [ ! -e "$STATE/.keeper-converged" ] || : > "$dir/converged"
  fi
  [ "$copied" -eq 0 ] || : > "$dir/present"
}

cmd_restore() {  # <dir>
  local dir=$1 file
  require_seams
  [ -e "$dir/present" ] || return 0
  if [ "$BACKEND" = launchd ]; then
    if ! mkdir -p "$AGENT_DIR" || ! cp -p "$dir/$(basename "$PLIST")" "$PLIST"; then
      die "cannot restore $PLIST"
    fi
    if [ -e "$dir/active" ]; then
      "$LAUNCHCTL" bootstrap "$DOMAIN" "$PLIST" || die "launchctl bootstrap failed for $PLIST"
    fi
  else
    mkdir -p "$UNIT_DIR" || die "cannot create $UNIT_DIR"
    for file in "$SERVICE" "$TIMER"; do
      [ ! -f "$dir/$(basename "$file")" ] || cp -p "$dir/$(basename "$file")" "$file" || die "cannot restore $file"
    done
    adopt_installed_state
    "$SYSTEMCTL" --user daemon-reload || die "systemctl --user daemon-reload failed"
    if [ -e "$dir/enabled" ]; then
      "$SYSTEMCTL" --user enable "$UNIT.timer" || die "systemctl --user enable failed for $UNIT.timer"
    fi
    if [ -e "$dir/active" ]; then
      "$SYSTEMCTL" --user start "$UNIT.timer" || die "systemctl --user start failed for $UNIT.timer"
    fi
    [ ! -e "$dir/converged" ] || : > "$STATE/.keeper-converged"
  fi
  printf 'restored %s\n' "$(job_name)"
}

cmd_status() {
  local job=absent state=no
  require_seams
  job_present && job=present
  loaded && state=yes
  printf '%s backend=%s job=%s loaded=%s\n' "$(job_name)" "$BACKEND" "$job" "$state"
}

case "${1:-}" in
  install) shift; parse_args "--interval --backend --print" "$@"; cmd_install ;;
  ensure) shift; parse_args "--check --backend" "$@"; cmd_ensure ;;
  uninstall) shift; parse_args "--backend" "$@"; cmd_uninstall ;;
  status) shift; parse_args "--backend" "$@"; cmd_status ;;
  snapshot) shift; [ "$#" -ge 1 ] || { usage >&2; exit 2; }; dir=$1; shift; parse_args "--backend" "$@"; cmd_snapshot "$dir" ;;
  restore) shift; [ "$#" -ge 1 ] || { usage >&2; exit 2; }; dir=$1; shift; parse_args "--backend" "$@"; cmd_restore "$dir" ;;
  --help|-h) usage ;;
  *) usage >&2; exit 2 ;;
esac
