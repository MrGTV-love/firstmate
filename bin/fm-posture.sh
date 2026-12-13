#!/usr/bin/env bash
# fm-posture.sh - inspect and configure home-level and session-scoped Firstmate
# postures (supervisor | repair-slot | direct-dev).
#
# Usage:
#   bin/fm-posture.sh [get|status] [--root <dir>] [--session-id <id>] [--json]
#   bin/fm-posture.sh set <supervisor|repair-slot|direct-dev|default> [--root <dir>]
#   bin/fm-posture.sh session <supervisor|repair-slot|direct-dev|clear|status> [--root <dir>] [--session-id <id>] [--pid <pid>]
#   bin/fm-posture.sh header [--root <dir>] [--session-id <id>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DEFAULT_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd -P)}"

# shellcheck source=bin/fm-posture-lib.sh
. "$SCRIPT_DIR/fm-posture-lib.sh"

usage() {
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  printf 'fm-posture: %s\n' "$*" >&2
  exit 2
}

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  printf '%s' "$s"
}

atomic_write_line() {  # <target-file> <content>
  local target=$1 content=$2 dir tmp
  dir=$(dirname "$target")
  mkdir -p "$dir"
  tmp=$(mktemp "$dir/.posture.XXXXXX")
  printf '%s\n' "$content" > "$tmp"
  mv -f "$tmp" "$target"
}

resolve_anchor_pid_for_session_write() {  # [<explicit-pid>] [<ancestry>]
  local explicit_pid=${1:-} ancestry=${2:-} anchor=''
  _fm_posture_ensure_lock_lib
  if [ -n "$explicit_pid" ]; then
    fm_session_pid_alive "$explicit_pid" || die "target pid is not alive: $explicit_pid"
    printf '%s\n' "$explicit_pid"
    return 0
  fi
  if [ -n "$ancestry" ]; then
    anchor=$(_fm_harness_outermost_pid "$ancestry" 2>/dev/null || true)
  fi
  if [ -z "$anchor" ] && [ -n "${PI_TERMINAL_OWNER_PID:-}" ] && fm_session_pid_alive "$PI_TERMINAL_OWNER_PID"; then
    case $'\n'"$(fm_posture_ancestor_pids "$ancestry")"$'\n' in
      *$'\n'"$PI_TERMINAL_OWNER_PID"$'\n'*) anchor=$PI_TERMINAL_OWNER_PID ;;
    esac
  fi
  if [ -z "$anchor" ] && [ -n "${PPID:-}" ] && fm_session_pid_alive "$PPID"; then
    anchor=$PPID
  fi
  [ -n "$anchor" ] || anchor=$$
  printf '%s\n' "$anchor"
}

canon_root=""
safe_id=""
cmd=${1:-get}
if [ $# -gt 0 ]; then
  shift
fi

case "$cmd" in
  -h|--help|help)
    usage
    exit 0
    ;;
  get|status|header)
    root=$DEFAULT_ROOT
    sid=''
    as_json=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --root) [ $# -ge 2 ] || die "--root requires a directory"; root=$2; shift 2 ;;
        --root=*) root=${1#--root=}; shift ;;
        --session-id) [ $# -ge 2 ] || die "--session-id requires a value"; sid=$2; shift 2 ;;
        --session-id=*) sid=${1#--session-id=}; shift ;;
        --json) as_json=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1" ;;
      esac
    done
    [ -d "$root" ] || die "root directory does not exist: $root"
    home_arg=${FM_HOME:-$root}
    state_arg=${FM_STATE_OVERRIDE:-}
    fm_resolve_posture "$root" "$home_arg" "$state_arg" "$sid"
    if [ "$cmd" = "header" ]; then
      fm_posture_header "$FM_RESOLVED_POSTURE" "$FM_POSTURE_EFFECTIVE_HOME" "$FM_POSTURE_SOURCE"
      exit 0
    fi
    if [ "$as_json" -eq 1 ]; then
      printf '{"posture":"%s","source":"%s","key":"%s","root":"%s","effective_home":"%s"}\n' \
        "$(json_escape "$FM_RESOLVED_POSTURE")" \
        "$(json_escape "$FM_POSTURE_SOURCE")" \
        "$(json_escape "$FM_POSTURE_KEY")" \
        "$(json_escape "$root")" \
        "$(json_escape "$FM_POSTURE_EFFECTIVE_HOME")"
    elif [ "$cmd" = "status" ]; then
      printf 'posture=%s source=%s home=%s key=%s\n' \
        "$FM_RESOLVED_POSTURE" "$FM_POSTURE_SOURCE" "$FM_POSTURE_EFFECTIVE_HOME" "${FM_POSTURE_KEY:-none}"
    else
      printf '%s\n' "$FM_RESOLVED_POSTURE"
    fi
    ;;

  set)
    [ $# -ge 1 ] || die "usage: fm-posture.sh set <supervisor|repair-slot|direct-dev|default> [--root <dir>]"
    mode=$1
    shift
    root=$DEFAULT_ROOT
    while [ $# -gt 0 ]; do
      case "$1" in
        --root) [ $# -ge 2 ] || die "--root requires a directory"; root=$2; shift 2 ;;
        --root=*) root=${1#--root=}; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1" ;;
      esac
    done
    [ -d "$root" ] || die "root directory does not exist: $root"
    fm_posture_canon_dir_to canon_root "$root"
    [ ! -L "$canon_root/config" ] || die "invalid config directory (must not be a symlink): $canon_root/config"
    cfg="$canon_root/config/home-posture"
    if [ -L "$cfg" ] || { [ -e "$cfg" ] && [ ! -f "$cfg" ]; }; then
      die "invalid config path (must be a regular non-symlink file): $cfg"
    fi
    case "$mode" in
      default|unset|clear)
        rm -f "$cfg"
        ;;
      *)
        fm_posture_is_valid_mode "$mode" || die "invalid posture '$mode' (expected supervisor, repair-slot, direct-dev, or default)"
        atomic_write_line "$cfg" "$mode"
        ;;
    esac
    home_arg=${FM_HOME:-$canon_root}
    state_arg=${FM_STATE_OVERRIDE:-}
    fm_resolve_posture "$canon_root" "$home_arg" "$state_arg" ""
    printf 'home_posture=%s effective=%s source=%s root=%s\n' \
      "$mode" "$FM_RESOLVED_POSTURE" "$FM_POSTURE_SOURCE" "$canon_root"
    ;;

  session)
    [ $# -ge 1 ] || die "usage: fm-posture.sh session <supervisor|repair-slot|direct-dev|clear|status> [--root <dir>]"
    sub=$1
    shift
    if [ "$sub" = "set" ]; then
      [ $# -ge 1 ] || die "usage: fm-posture.sh session set <supervisor|repair-slot|direct-dev> [--root <dir>]"
      sub=$1
      shift
    fi
    root=$DEFAULT_ROOT
    explicit_sid=''
    explicit_pid=''
    while [ $# -gt 0 ]; do
      case "$1" in
        --root) [ $# -ge 2 ] || die "--root requires a directory"; root=$2; shift 2 ;;
        --root=*) root=${1#--root=}; shift ;;
        --session-id) [ $# -ge 2 ] || die "--session-id requires a value"; explicit_sid=$2; shift 2 ;;
        --session-id=*) explicit_sid=${1#--session-id=}; shift ;;
        --pid) [ $# -ge 2 ] || die "--pid requires a pid"; explicit_pid=$2; shift 2 ;;
        --pid=*) explicit_pid=${1#--pid=}; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1" ;;
      esac
    done
    [ -d "$root" ] || die "root directory does not exist: $root"
    fm_posture_canon_dir_to canon_root "$root"
    home_arg=${FM_HOME:-$canon_root}
    state_arg=${FM_STATE_OVERRIDE:-}
    fm_posture_effective_paths "$canon_root" "$home_arg" "$state_arg"
    sess_dir="$FM_POSTURE_EFFECTIVE_STATE/posture-sessions"

    _fm_posture_ensure_lock_lib
    ancestry=$(_fm_posture_harness_pids 2>/dev/null || true)
    conv_id=$explicit_sid
    if [ -z "$conv_id" ]; then
      conv_id=$(_fm_posture_trusted_env_session_id "$ancestry" 2>/dev/null || true)
    fi

    case "$sub" in
      status|get)
        fm_resolve_posture "$canon_root" "$home_arg" "$state_arg" "$conv_id"
        printf 'posture=%s source=%s key=%s\n' \
          "$FM_RESOLVED_POSTURE" "$FM_POSTURE_SOURCE" "${FM_POSTURE_KEY:-none}"
        ;;
      clear|unset|default)
        if [ -d "$sess_dir" ]; then
          if [ -n "$conv_id" ] && fm_posture_safe_id_to safe_id "$conv_id"; then
            rm -f "$sess_dir/conv-$safe_id.env"
          fi
          if [ -n "$explicit_pid" ]; then
            rm -f "$sess_dir/pid-$explicit_pid.env"
          else
            clear_pids=$(fm_posture_ancestor_pids "$ancestry")
            while IFS= read -r cpid; do
              [ -n "$cpid" ] || continue
              case "$cpid" in *[!0-9]*) continue ;; esac
              rm -f "$sess_dir/pid-$cpid.env"
            done <<EOF
$clear_pids
EOF
          fi
        fi
        fm_resolve_posture "$canon_root" "$home_arg" "$state_arg" "$conv_id"
        printf 'session_posture=cleared effective=%s source=%s\n' \
          "$FM_RESOLVED_POSTURE" "$FM_POSTURE_SOURCE"
        ;;
      *)
        fm_posture_is_valid_mode "$sub" || die "invalid session posture '$sub' (expected supervisor, repair-slot, direct-dev, clear, or status)"
        mkdir -p "$sess_dir"
        keys_summary=''
        if [ -n "$conv_id" ] && fm_posture_safe_id_to safe_id "$conv_id"; then
          tmp=$(mktemp "$sess_dir/.conv.XXXXXX")
          printf 'posture=%s\nconv_id=%s\n' "$sub" "$safe_id" > "$tmp"
          mv -f "$tmp" "$sess_dir/conv-$safe_id.env"
          keys_summary="conv-$safe_id"
        fi
        anchor_pid=$(resolve_anchor_pid_for_session_write "$explicit_pid" "$ancestry")
        pid_id=$(fm_posture_pid_birth "$anchor_pid" 2>/dev/null || true)
        if [ -n "$pid_id" ]; then
          tmp=$(mktemp "$sess_dir/.pid.XXXXXX")
          printf 'posture=%s\nanchor_pid=%s\npid_identity=%s\n' "$sub" "$anchor_pid" "$pid_id" > "$tmp"
          mv -f "$tmp" "$sess_dir/pid-$anchor_pid.env"
          keys_summary="${keys_summary:+$keys_summary }pid-$anchor_pid"
        fi
        [ -n "$keys_summary" ] || die "could not establish a session or process identity for override"
        printf 'session_posture=%s keys=%s\n' "$sub" "$keys_summary"
        ;;
    esac
    ;;

  *)
    die "unknown subcommand '$cmd' (expected get, status, set, session, or header)"
    ;;
esac
