#!/usr/bin/env bash
# Shared home-level and session-level posture resolution for Firstmate checkouts
# (supervisor | repair-slot | direct-dev | inert). Sourced with no side effects.
# shellcheck disable=SC2034 # Populated for callers sourcing fm-posture-lib.sh.
_FM_POSTURE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! declare -F fm_primary_scope_matches >/dev/null 2>&1; then
  # shellcheck source=bin/fm-primary-scope-lib.sh
  . "$_FM_POSTURE_LIB_DIR/fm-primary-scope-lib.sh"
fi
FM_RESOLVED_POSTURE="" FM_POSTURE_SOURCE="" FM_POSTURE_KEY=""
FM_POSTURE_EFFECTIVE_HOME="" FM_POSTURE_EFFECTIVE_STATE=""
FM_HARNESS_IS_CLAUDE="${FM_HARNESS_IS_CLAUDE:-0}" FM_POSTURE_CONFIG_VALUE=""

fm_posture_is_valid_mode() {  # <value>
  case "${1:-}" in
    supervisor|repair-slot|direct-dev) return 0 ;;
    *) return 1 ;;
  esac
}

fm_posture_canon_dir_to() {  # <out-var> <dir>
  local target=${2:-} resolved
  if [ -n "$target" ] && [ -d "$target" ]; then
    resolved=$(cd -P -- "$target" 2>/dev/null && pwd -P) || resolved=$target
  else
    resolved=$target
  fi
  printf -v "$1" '%s' "$resolved"
}

# Injective filename encoding over [A-Za-z0-9._:-] ('_' -> '__', ':' -> '_c')
# so distinct conversation IDs such as 'a:b' and 'a_b' never collide.
fm_posture_safe_id_to() {  # <out-var> <raw-id>
  local raw=${2:-} safe
  [ -n "$raw" ] || return 1
  [ "${#raw}" -le 128 ] || return 1
  case "$raw" in
    *[!A-Za-z0-9._:-]*) return 1 ;;
  esac
  safe=${raw//_/__}
  safe=${safe//:/_c}
  printf -v "$1" '%s' "$safe"
}

# Return 0 only when <path> provably does not exist: its nearest existing ancestor
# is a searchable directory. A path hidden by an unsearchable directory is not absent.
_fm_posture_path_proven_absent() {  # <path>
  local p=$1 parent
  [ ! -e "$p" ] && [ ! -L "$p" ] || return 1
  case "$p" in */*) parent=${p%/*} ;; *) parent=. ;; esac
  [ -n "$parent" ] || parent=/
  [ "$parent" != "$p" ] || return 1
  if [ -d "$parent" ]; then
    [ -x "$parent" ]
    return
  fi
  _fm_posture_path_proven_absent "$parent"
}

# Descriptor-bound no-follow regular-file reader (CV-07).
# Returns 0 and assigns content to <out-var> when <file> is a regular non-symlink
# file opened with O_NOFOLLOW + fstat S_ISREG, 1 when <file> provably does not
# exist, and 2 when it is a symlink, non-regular, unreadable, behind an
# unsearchable directory, or no reader gives a verdict.
# Supervisor hooks run this on every tool call, so Perl reads first: it starts in
# a few milliseconds, while a version-manager python3 shim can take 300 ms.
# A reader proves its verdict with a leading "FMREAD OK" or "FMREAD NO" line and
# its exit status is never read as a verdict, so an interpreter that fails to
# start (a broken shim) is skipped instead of being taken for an absent file.
# Both readers decode UTF-8 with replacement before the shell sees the text, so a
# stray byte that a UTF-8 locale counts as whitespace (0xA0) cannot be trimmed
# away to leave a valid token.
_fm_posture_read_regular_nofollow_to() {  # <out-var> <file>
  local _fmp_out=$1 _fmp_file=$2 _fmp_buf='' _fmp_reader
  printf -v "$_fmp_out" '%s' ""
  if _fm_posture_path_proven_absent "$_fmp_file"; then
    return 1
  fi
  for _fmp_reader in perl python3; do
    command -v "$_fmp_reader" >/dev/null 2>&1 || continue
    case "$_fmp_reader" in
      perl) _fmp_buf=$(perl -MFcntl=:DEFAULT,:mode -e '
binmode STDOUT;
sysopen(my $f, $ARGV[0], O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or do { print "FMREAD NO\n"; exit 0 };
my @st = stat($f);
unless (@st && S_ISREG($st[2])) { print "FMREAD NO\n"; exit 0 }
binmode $f;
my $buf = "";
defined sysread($f, $buf, 65536) or do { print "FMREAD NO\n"; exit 0 };
require Encode;
print "FMREAD OK\n", Encode::encode("UTF-8", Encode::decode("UTF-8", $buf, Encode::FB_DEFAULT()));
' -- "$_fmp_file" 2>/dev/null) || continue ;;
      python3) _fmp_buf=$(python3 -c '
import os, stat, sys
flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
try:
    fd = os.open(sys.argv[1], flags)
except OSError:
    sys.stdout.write("FMREAD NO\n"); sys.exit(0)
try:
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        sys.stdout.write("FMREAD NO\n"); sys.exit(0)
    data = os.read(fd, 65536).decode("utf-8", "replace")
finally:
    os.close(fd)
sys.stdout.write("FMREAD OK\n" + data)
' "$_fmp_file" 2>/dev/null) || continue ;;
    esac
    case "$_fmp_buf" in
      "FMREAD OK") return 0 ;;
      "FMREAD OK"$'\n'*) printf -v "$_fmp_out" '%s' "${_fmp_buf#"FMREAD OK"$'\n'}"; return 0 ;;
      "FMREAD NO"|"FMREAD NO"$'\n'*) return 2 ;;
    esac
  done
  # Fail closed when no descriptor-bound O_NOFOLLOW | O_NONBLOCK reader gave a verdict.
  return 2
}

# Returns 0 when a valid mode was read into FM_POSTURE_CONFIG_VALUE, 1 when the
# config file is absent or blank/comment-only, and 2 when the path exists as a
# symlink, non-regular/unreadable file, or contains an invalid mode token.
fm_posture_read_config_file() {  # <file>
  local file=$1 content='' rc=0 line token found=''
  FM_POSTURE_CONFIG_VALUE=
  _fm_posture_read_regular_nofollow_to content "$file" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    token=${line#"${line%%[![:space:]]*}"}
    token=${token%"${token##*[![:space:]]}"}
    [ -n "$token" ] || continue
    if [ -n "$found" ] || ! fm_posture_is_valid_mode "$token"; then
      FM_POSTURE_CONFIG_VALUE=
      return 2
    fi
    found=$token
  done <<EOF
$content
EOF
  if [ -n "$found" ]; then
    FM_POSTURE_CONFIG_VALUE=$found
    return 0
  fi
  return 1
}

# Resolve the effective home and state directory for <root> [<home>] [<state>],
# preventing a leaked FM_HOME pointing at a separate git checkout from hijacking
# a checkout that carries its own config/home-posture or an unmarked linked worktree.
fm_posture_effective_paths() {  # <root> [<home>] [<state>]
  local root=$1 home=${2:-$1} state=${3:-}
  local canon_root canon_home ignore_foreign=0
  fm_posture_canon_dir_to canon_root "$root"
  fm_posture_canon_dir_to canon_home "$home"
  [ -n "$state" ] || state="$canon_home/state"

  if [ -n "$canon_home" ] && [ "$canon_home" != "$canon_root" ]; then
    if fm_root_has_git_marker "$canon_home"; then
      if [ -e "$canon_root/config/home-posture" ] || [ -L "$canon_root/config/home-posture" ]; then
        ignore_foreign=1
      elif fm_root_is_dev_checkout "$canon_root"; then
        ignore_foreign=1
      elif ! fm_root_is_secondmate_home "$canon_root" && fm_root_is_linked_worktree "$canon_root"; then
        ignore_foreign=1
      fi
    fi
  fi

  if [ "$ignore_foreign" -eq 1 ]; then
    FM_POSTURE_EFFECTIVE_HOME=$canon_root
    FM_POSTURE_EFFECTIVE_STATE="$canon_root/state"
  else
    FM_POSTURE_EFFECTIVE_HOME=${canon_home:-$canon_root}
    FM_POSTURE_EFFECTIVE_STATE=$state
  fi
}

_fm_posture_ensure_lock_lib() {
  if ! declare -F fm_harness_ancestry_pids >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$_FM_POSTURE_LIB_DIR/fm-session-lock-lib.sh"
  fi
}

# Immutable kernel birth timestamp for <pid> (immune to setproctitle / args changes).
fm_posture_pid_birth() {  # <pid>
  local pid=${1:-} raw status
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  raw=$(TZ=UTC LC_ALL=C ps -o lstart= -p "$pid" 2>/dev/null)
  status=$?
  if [ "$status" -eq 126 ] && [ -f "$_FM_POSTURE_LIB_DIR/fm-proc-info.py" ]; then
    raw=$(python3 "$_FM_POSTURE_LIB_DIR/fm-proc-info.py" lstart "$pid" 2>/dev/null || true)
    status=$?
  fi
  [ "$status" -eq 0 ] || return 1
  raw=${raw//$'\t'/ }
  raw=${raw//$'\r'/ }
  raw=${raw//$'\n'/ }
  raw=${raw#"${raw%%[![:space:]]*}"}
  raw=${raw%"${raw##*[![:space:]]}"}
  while [ "$raw" != "${raw//  / }" ]; do
    raw=${raw//  / }
  done
  [ -n "$raw" ] || return 1
  printf '%s\n' "$raw"
}

_fm_posture_is_interp() {  # <argv0> <comm>
  local _b
  for _b in "$1" "$2"; do
    [ -n "$_b" ] || continue
    _b=${_b##*/}
    _b=${_b#-}
    _b=$(printf '%s' "$_b" | tr '[:upper:]' '[:lower:]')
    case "$_b" in
      node|nodejs|bun|python|python3|python3.*) return 0 ;;
    esac
  done
  return 1
}

_fm_posture_classify_harness_path_to() {  # <out-var> <path>
  local _pout=$1 _raw=$2 _lp _base _h _found=''
  printf -v "$_pout" '%s' ""
  [ -n "$_raw" ] || return 1
  _lp=$(printf '%s' "$_raw" | tr '[:upper:]' '[:lower:]')
  case "/$_lp/" in
    */@oh-my-pi/pi-coding-agent/*) _found=omp ;;
    */@earendil-works/pi-coding-agent/*|*/pi-coding-agent/*) _found=pi ;;
    */@deepseek-ai/dsh/*) _found=dsh ;;
    */cursor-agent/*) _found=cursor ;;
  esac
  if [ -z "$_found" ]; then
    _base=${_lp##*/}
    _base=${_base#-}
    for _h in claude codex opencode grok kimi pi-signed pi omp dsh dsh-tui agy antigravity cursor cursor-agent; do
      if [ "$_base" = "$_h" ]; then _found=$_h; break; fi
    done
  fi
  if [ -z "$_found" ]; then
    for _h in claude codex opencode grok kimi pi-signed pi omp dsh dsh-tui agy antigravity cursor cursor-agent; do
      case "/$_lp/" in
        */"$_h"/*) _found=$_h; break ;;
      esac
    done
  fi
  case "$_found" in
    pi-signed) _found=pi ;;
    dsh-tui) _found=dsh ;;
    antigravity) _found=agy ;;
    cursor-agent) _found=cursor ;;
  esac
  [ -n "$_found" ] || return 1
  printf -v "$_pout" '%s' "$_found"
}

# Reconstruct space-containing file paths from whitespace-split ps words ($1..$#).
# Sets _FM_SPAN_TOK and _FM_SPAN_NEXT (1-based next index).
_fm_posture_consume_ps_span() {  # <start-idx> <word1> ...
  local _start=$1
  shift
  local _n=$# _max=$((_start + 15)) _end _k _cand='' _tmp_fam='' _w_end=''
  [ "$_max" -gt "$_n" ] && _max=$_n
  _end=$_max
  while [ "$_end" -ge "$_start" ]; do
    _cand=${!_start}
    _k=$((_start + 1))
    while [ "$_k" -le "$_end" ]; do
      _cand="$_cand ${!_k}"
      _k=$((_k + 1))
    done
    if [ -f "$_cand" ]; then
      _FM_SPAN_TOK=$_cand
      _FM_SPAN_NEXT=$((_end + 1))
      return 0
    fi
    _end=$((_end - 1))
  done
  _end=$_start
  while [ "$_end" -le "$_max" ]; do
    _w_end=${!_end}
    if [ "$_end" -gt "$_start" ]; then
      case "$_w_end" in -*) break ;; esac
    fi
    _cand=${!_start}
    _k=$((_start + 1))
    while [ "$_k" -le "$_end" ]; do
      _cand="$_cand ${!_k}"
      _k=$((_k + 1))
    done
    if _fm_posture_classify_harness_path_to _tmp_fam "$_cand"; then
      _FM_SPAN_TOK=$_cand
      _FM_SPAN_NEXT=$((_end + 1))
      return 0
    fi
    case "$_w_end" in
      *.js|*.mjs|*.cjs|*.ts|*.mts|*.cts|*.py|*.JS|*.MJS|*.CJS|*.TS|*.PY) break ;;
    esac
    _end=$((_end + 1))
  done
  _FM_SPAN_TOK=${!_start}
  _FM_SPAN_NEXT=$((_start + 1))
}

_fm_posture_extract_ps_tokens() {  # <comm> <word1> ...
  local _ecomm=$1
  shift
  _FM_PS_ARGV0=''
  _FM_PS_ARG1=''
  _FM_PS_SCRIPT=''
  [ "$#" -ge 1 ] || return 0
  if case "$1" in */*|.*) true ;; *) false ;; esac; then
    _fm_posture_consume_ps_span 1 "$@"
    _FM_PS_ARGV0=$_FM_SPAN_TOK
    local _idx=$_FM_SPAN_NEXT
  else
    _FM_PS_ARGV0=$1
    local _idx=2
  fi
  [ "$_idx" -le "$#" ] && _FM_PS_ARG1=${!_idx}
  _fm_posture_is_interp "$_FM_PS_ARGV0" "$_ecomm" || return 0
  local _end_opts=0 _tok='' _eq_val='' _end _k _cand
  while [ "$_idx" -le "$#" ]; do
    _tok=${!_idx}
    if [ "$_end_opts" -eq 0 ]; then
      case "$_tok" in
        --) _end_opts=1; _idx=$((_idx + 1)); continue ;;
        -e|--eval|-p|--print|-c) return 0 ;;
        -r|--require|--import|--loader|--experimental-loader|-C|--conditions|--env-file|--env-file-if-exists|--watch-path|--title|--redirect-warnings|--diagnostic-dir|--heapsnapshot-signal|--icu-data-dir|--openssl-config|--tls-cipher-list|--cpu-prof-dir|--cpu-prof-name|--cpu-prof-interval|--heap-prof-dir|--heap-prof-name|--heap-prof-interval|--config|--cwd)
          _idx=$((_idx + 1))
          [ "$_idx" -le "$#" ] || return 0
          _fm_posture_consume_ps_span "$_idx" "$@"
          _idx=$_FM_SPAN_NEXT
          continue ;;
        --*=*)
          _eq_val=${_tok#*=}
          if case "$_eq_val" in */*|.*) [ ! -f "$_eq_val" ] ;; *) false ;; esac; then
            _end=$((_idx + 15))
            [ "$_end" -gt "$#" ] && _end=$#
            while [ "$_end" -gt "$_idx" ]; do
              _cand=$_eq_val
              _k=$((_idx + 1))
              while [ "$_k" -le "$_end" ]; do _cand="$_cand ${!_k}"; _k=$((_k + 1)); done
              if [ -f "$_cand" ]; then _idx=$((_end + 1)); continue 2; fi
              _end=$((_end - 1))
            done
          fi
          _idx=$((_idx + 1))
          continue ;;
        -*) _idx=$((_idx + 1)); continue ;;
      esac
    fi
    _fm_posture_consume_ps_span "$_idx" "$@"
    _FM_PS_SCRIPT=$_FM_SPAN_TOK
    return 0
  done
}

# Classify <comm> + <args> [+ <pid>] into normalized harness family ("" when
# non-harness, "__worker__" for omp daemon workers), preserving paths with
# spaces via /proc/<pid>/cmdline when readable and file-span reconstruction on ps.
_fm_posture_proc_harness_to() {  # <out-var> <comm> <args> [<pid>]
  local _out=$1 _comm=$2 _args=$3 _pid=${4:-} _proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  local _argv0='' _arg1='' _script='' _name='' _got_proc=0 _clean='' _noglob=0
  printf -v "$_out" '%s' ""
  if [ -n "$_pid" ] && [ -r "$_proc_root/$_pid/cmdline" ]; then
    local _idx=0 _tok='' _is_interp=0 _want_val=0 _end_opts=0
    while IFS= read -r -d '' _tok || [ -n "$_tok" ]; do
      _got_proc=1
      if [ "$_idx" -eq 0 ]; then
        _argv0=$_tok
        _fm_posture_is_interp "$_argv0" "$_comm" && _is_interp=1
        _idx=1
        continue
      fi
      [ "$_idx" -eq 1 ] && _arg1=$_tok
      _idx=$((_idx + 1))
      [ "$_is_interp" -eq 1 ] || continue
      if [ "$_want_val" -eq 1 ]; then _want_val=0; continue; fi
      if [ "$_end_opts" -eq 0 ]; then
        case "$_tok" in
          --) _end_opts=1; continue ;;
          -e|--eval|-p|--print|-c) break ;;
          -r|--require|--import|--loader|--experimental-loader|-C|--conditions|--env-file|--env-file-if-exists|--watch-path|--title|--redirect-warnings|--diagnostic-dir|--heapsnapshot-signal|--icu-data-dir|--openssl-config|--tls-cipher-list|--cpu-prof-dir|--cpu-prof-name|--cpu-prof-interval|--heap-prof-dir|--heap-prof-name|--heap-prof-interval|--config|--cwd)
            _want_val=1; continue ;;
          -*) continue ;;
        esac
      fi
      _script=$_tok
      break
    done < "$_proc_root/$_pid/cmdline"
  fi
  if [ "$_got_proc" -eq 0 ]; then
    _clean=${_args//$'\t'/ }
    _clean=${_clean//$'\r'/ }
    _clean=${_clean//$'\n'/ }
    case "$-" in *f*) _noglob=1 ;; *) set -f ;; esac
    # shellcheck disable=SC2086
    _fm_posture_extract_ps_tokens "$_comm" $_clean
    [ "$_noglob" -eq 1 ] || set +f
    _argv0=$_FM_PS_ARGV0
    _arg1=$_FM_PS_ARG1
    _script=$_FM_PS_SCRIPT
  fi
  if [ -n "$_arg1" ]; then
    case "$_arg1" in
      __omp_worker_*) printf -v "$_out" '%s' "__worker__"; return 0 ;;
    esac
  fi
  if fm_omp_daemon_worker "$_args"; then
    printf -v "$_out" '%s' "__worker__"
    return 0
  fi
  if [ -n "$_script" ]; then
    _fm_posture_classify_harness_path_to _name "$_script" || true
  fi
  if [ -z "$_name" ] && ! _fm_posture_is_interp "$_argv0" "$_comm"; then
    _fm_posture_classify_harness_path_to _name "$_argv0" || _fm_posture_classify_harness_path_to _name "$_comm" || true
  fi
  if [ -z "$_name" ] && fm_harness_process_matches "$_comm" "$_args"; then
    if [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ]; then
      _name=claude
    else
      _fm_posture_classify_harness_path_to _name "$_comm" || _fm_posture_classify_harness_path_to _name "$_argv0" || true
    fi
  fi
  printf -v "$_out" '%s' "$_name"
}

# Walk up to 16 hops to collect this session's contiguous same-harness ancestry,
# stopping immediately at any different harness binary or package entrypoint so
# nested independent harnesses never inherit or clear a parent's override.
_fm_posture_harness_pids() {
  _fm_posture_ensure_lock_lib
  local pid=$$ comm args fam='' first_fam='' printed=0
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    comm=$(fm_session_lock_proc comm "$pid") || break
    args=$(fm_session_lock_proc args "$pid")
    _fm_posture_proc_harness_to fam "$comm" "$args" "$pid"
    [ "$fam" = "__worker__" ] && break
    if [ -n "$fam" ]; then
      if [ -z "$first_fam" ]; then
        first_fam=$fam
      elif [ "$fam" != "$first_fam" ]; then
        break
      fi
      printf '%s\n' "$pid"
      printed=1
    elif [ -n "$first_fam" ]; then
      break
    fi
    pid=$(fm_session_lock_proc ppid "$pid" | tr -d ' ')
    case "$pid" in ''|*[!0-9]*) break ;; esac
    [ "$pid" -ge 1 ] || break
  done
  [ "$printed" -eq 1 ]
}

# Collect verified ancestor PIDs within the current session boundary:
# climbs from $$ up to the outermost PID of this session's contiguous harness
# chain ($1) and stops there so a nested independent harness never inherits or
# clears an enclosing parent harness's override.
fm_posture_ancestor_pids() {  # [<harness-ancestry>]
  local ancestry=${1:-} out="$$" walk_pid="${PPID:-}" hops=0 next_ppid boundary='' p
  while IFS= read -r p; do
    [ -n "$p" ] && boundary=$p
  done <<EOF
$ancestry
EOF
  if [ "$boundary" = "$$" ]; then
    printf '%s\n' "$$"
    return 0
  fi
  while [ -n "$walk_pid" ] && [ "$hops" -lt 16 ]; do
    case "$walk_pid" in ''|*[!0-9]*|0|1) break ;; esac
    out="$out"$'\n'"$walk_pid"
    if [ -n "$boundary" ] && [ "$walk_pid" = "$boundary" ]; then
      break
    fi
    next_ppid=$(LC_ALL=C ps -o ppid= -p "$walk_pid" 2>/dev/null || true)
    next_ppid=${next_ppid//[[:space:]]/}
    [ -n "$next_ppid" ] && [ "$next_ppid" != "$walk_pid" ] || break
    walk_pid=$next_ppid
    hops=$((hops + 1))
  done
  if [ -n "$ancestry" ]; then
    out="$out"$'\n'"$ancestry"
  fi
  printf '%s\n' "$out"
}

_fm_posture_read_env_record() {  # <file>
  local file=$1 content='' rc=0 key val
  _FM_REC_POSTURE=
  _FM_REC_PID=
  _FM_REC_IDENTITY=
  _fm_posture_read_regular_nofollow_to content "$file" || rc=$?
  [ "$rc" -eq 0 ] || return 1
  while IFS='=' read -r key val || [ -n "$key" ]; do
    case "$key" in
      posture) _FM_REC_POSTURE=$val ;;
      anchor_pid) _FM_REC_PID=$val ;;
      pid_identity) _FM_REC_IDENTITY=$val ;;
    esac
  done <<EOF
$content
EOF
  fm_posture_is_valid_mode "$_FM_REC_POSTURE"
}

_fm_posture_trusted_env_session_id() {  # <ancestry-pids>
  local ancestry=${1:-} sid owner_pid scoped_pids inner_pid comm args fam=''
  _fm_posture_ensure_lock_lib
  if sid=$(fm_session_lock_trusted_session_id "$ancestry" 2>/dev/null) && [ -n "$sid" ]; then
    printf '%s\n' "$sid"
    return 0
  fi
  if [ -n "${PI_SESSION_ID:-}" ]; then
    owner_pid=${PI_TERMINAL_OWNER_PID:-}
    if [ -n "$owner_pid" ]; then
      if [ -n "$ancestry" ]; then
        inner_pid=${ancestry%%$'\n'*}
        comm=$(fm_session_lock_proc comm "$inner_pid" 2>/dev/null || true)
        args=$(fm_session_lock_proc args "$inner_pid" 2>/dev/null || true)
        _fm_posture_proc_harness_to fam "$comm" "$args"
        case "$fam" in
          ''|pi|omp) ;;
          *) return 1 ;;
        esac
      fi
      scoped_pids=$(fm_posture_ancestor_pids "$ancestry")
      case $'\n'"$scoped_pids"$'\n' in
        *$'\n'"$owner_pid"$'\n'*)
          printf '%s\n' "$PI_SESSION_ID"
          return 0
          ;;
      esac
    fi
  fi
  return 1
}

_fm_posture_match_session_override() {  # <sessions-dir> [<payload-session-id>]
  local sess_dir=$1 payload_sid=${2:-} safe_id rec_file
  local ancestry='' trusted_sid='' cpid live_id
  [ -d "$sess_dir" ] && [ ! -L "$sess_dir" ] || return 1

  # Sweep symlinked, malformed, dead, or birth-mismatched pid-*.env records (including non-ancestor PIDs) on every read,
  # and unlink symlinked conv-*.env entries.
  local has_pid_rec=0 has_conv_rec=0 entry entry_base entry_pid entry_birth
  for entry in "$sess_dir"/conv-*.env; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    if [ -L "$entry" ]; then
      rm -f "$entry" 2>/dev/null || true
      continue
    fi
    has_conv_rec=1
  done
  for entry in "$sess_dir"/pid-*.env; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    entry_base=${entry##*/pid-}
    entry_pid=${entry_base%.env}
    case "$entry_pid" in
      ''|*[!0-9]*|0|1)
        rm -f "$entry" 2>/dev/null || true
        continue
        ;;
    esac
    if ! _fm_posture_read_env_record "$entry" || [ -z "$_FM_REC_IDENTITY" ]; then
      rm -f "$entry" 2>/dev/null || true
      continue
    fi
    if ! kill -0 "$entry_pid" 2>/dev/null; then
      _fm_posture_ensure_lock_lib
      if ! fm_session_pid_alive "$entry_pid"; then
        rm -f "$entry" 2>/dev/null || true
        continue
      fi
    fi
    entry_birth=$(fm_posture_pid_birth "$entry_pid" 2>/dev/null || true)
    if [ -z "$entry_birth" ] || [ "$entry_birth" != "$_FM_REC_IDENTITY" ]; then
      rm -f "$entry" 2>/dev/null || true
      continue
    fi
    has_pid_rec=1
  done

  # 1. Direct hook payload session_id (0 forks).
  if [ -n "$payload_sid" ] && fm_posture_safe_id_to safe_id "$payload_sid"; then
    rec_file="$sess_dir/conv-$safe_id.env"
    if _fm_posture_read_env_record "$rec_file"; then
      FM_RESOLVED_POSTURE="$_FM_REC_POSTURE"
      # shellcheck disable=SC2034
      FM_POSTURE_SOURCE="session-override"
      # shellcheck disable=SC2034
      FM_POSTURE_KEY="conv-$safe_id"
      return 0
    fi
  fi

  [ "$has_pid_rec" -eq 1 ] || [ "$has_conv_rec" -eq 1 ] || return 1

  _fm_posture_ensure_lock_lib
  ancestry=$(_fm_posture_harness_pids 2>/dev/null || true)

  # 2. Trusted conversation ID from active harness environment.
  if [ "$has_conv_rec" -eq 1 ]; then
    trusted_sid=$(_fm_posture_trusted_env_session_id "$ancestry" 2>/dev/null || true)
    if [ -n "$trusted_sid" ] && fm_posture_safe_id_to safe_id "$trusted_sid"; then
      rec_file="$sess_dir/conv-$safe_id.env"
      if _fm_posture_read_env_record "$rec_file"; then
        FM_RESOLVED_POSTURE="$_FM_REC_POSTURE"
        # shellcheck disable=SC2034
        FM_POSTURE_SOURCE="session-override"
        # shellcheck disable=SC2034
        FM_POSTURE_KEY="conv-$safe_id"
        return 0
      fi
    fi
  fi

  # 3. Match live PID + UTC lstart strictly across verified process ancestry (up to 16 hops).
  [ "$has_pid_rec" -eq 1 ] || return 1

  local candidates
  candidates=$(fm_posture_ancestor_pids "$ancestry")

  local seen=" "
  while IFS= read -r cpid; do
    [ -n "$cpid" ] || continue
    case "$cpid" in *[!0-9]*) continue ;; esac
    case "$seen" in *" $cpid "*) continue ;; esac
    seen="$seen$cpid "
    rec_file="$sess_dir/pid-$cpid.env"
    [ -e "$rec_file" ] || [ -L "$rec_file" ] || continue
    if [ -L "$rec_file" ] || ! _fm_posture_read_env_record "$rec_file"; then
      rm -f "$rec_file" 2>/dev/null || true
      continue
    fi
    if ! fm_session_pid_alive "$cpid"; then
      rm -f "$rec_file" 2>/dev/null || true
      continue
    fi
    live_id=$(fm_posture_pid_birth "$cpid" 2>/dev/null || true)
    if [ -z "$live_id" ] || [ "$live_id" != "$_FM_REC_IDENTITY" ]; then
      rm -f "$rec_file" 2>/dev/null || true
      continue
    fi
    FM_RESOLVED_POSTURE="$_FM_REC_POSTURE"
    # shellcheck disable=SC2034
    FM_POSTURE_SOURCE="session-override"
    # shellcheck disable=SC2034
    FM_POSTURE_KEY="pid-$cpid"
    return 0
  done <<EOF
$candidates
EOF

  return 1
}

# Extract the first "session_id" or "conversation_id" string value from a JSON
# hook payload using pure Bash parameter expansion (works even with empty PATH).
fm_posture_payload_session_id_to() {  # <out-var> <payload>
  local payload=${2:-} extracted='' rest key
  for key in '"session_id"' '"conversation_id"'; do
    case "$payload" in
      *"$key"*)
        rest=${payload#*"$key"}
        rest=${rest#"${rest%%[![:space:]]*}"}
        case "$rest" in
          :*)
            rest=${rest#:}
            rest=${rest#"${rest%%[![:space:]]*}"}
            case "$rest" in
              \"*)
                rest=${rest#\"}
                extracted=${rest%%\"*}
                break
                ;;
            esac
            ;;
        esac
        ;;
    esac
  done
  printf -v "$1" '%s' "$extracted"
}

# Resolve posture for <root> [<home>] [<state>] [<payload-session-id>].
# Populates FM_RESOLVED_POSTURE, FM_POSTURE_SOURCE, FM_POSTURE_KEY,
# FM_POSTURE_EFFECTIVE_HOME, and FM_POSTURE_EFFECTIVE_STATE.
fm_resolve_posture() {  # <root> [<home>] [<state>] [<payload-session-id>]
  local root=$1 home=${2:-$1} state=${3:-} payload_sid=${4:-} canon_root cfg_rc=0
  FM_RESOLVED_POSTURE="inert" FM_POSTURE_SOURCE="default" FM_POSTURE_KEY=""
  if [ -n "${FM_TASK_ID:-}" ]; then
    FM_RESOLVED_POSTURE="inert" FM_POSTURE_SOURCE="task-worker"
    fm_posture_effective_paths "$root" "$home" "$state"
    return 0
  fi
  fm_posture_canon_dir_to canon_root "$root"
  fm_posture_effective_paths "$canon_root" "$home" "$state"
  _fm_posture_match_session_override "$FM_POSTURE_EFFECTIVE_STATE/posture-sessions" "$payload_sid" && return 0
  if [ -n "${FM_POSTURE:-}" ]; then
    if fm_posture_is_valid_mode "$FM_POSTURE" || [ "$FM_POSTURE" = "inert" ]; then
      FM_RESOLVED_POSTURE="$FM_POSTURE" FM_POSTURE_SOURCE="env"
    else
      FM_RESOLVED_POSTURE="inert" FM_POSTURE_SOURCE="invalid-env"
    fi
    return 0
  fi
  if [ "${FM_SUPERVISOR:-}" = 1 ]; then
    FM_RESOLVED_POSTURE="supervisor" FM_POSTURE_SOURCE="env"; return 0
  fi
  if [ "${FM_NON_SUPERVISOR:-}" = 1 ] || [ -n "${CLAUDE_BG_SESSION_CREDENTIAL:-}" ]; then
    FM_RESOLVED_POSTURE="inert" FM_POSTURE_SOURCE="env"; return 0
  fi
  fm_posture_read_config_file "$canon_root/config/home-posture" || cfg_rc=$?
  if [ "$cfg_rc" -eq 0 ]; then
    FM_RESOLVED_POSTURE="$FM_POSTURE_CONFIG_VALUE" FM_POSTURE_SOURCE="root-config"; return 0
  elif [ "$cfg_rc" -eq 2 ]; then
    FM_RESOLVED_POSTURE="inert" FM_POSTURE_SOURCE="invalid-config"; return 0
  fi
  if [ "$FM_POSTURE_EFFECTIVE_HOME" != "$canon_root" ]; then
    cfg_rc=0
    fm_posture_read_config_file "$FM_POSTURE_EFFECTIVE_HOME/config/home-posture" || cfg_rc=$?
    if [ "$cfg_rc" -eq 0 ]; then
      FM_RESOLVED_POSTURE="$FM_POSTURE_CONFIG_VALUE" FM_POSTURE_SOURCE="home-config"; return 0
    elif [ "$cfg_rc" -eq 2 ]; then
      FM_RESOLVED_POSTURE="inert" FM_POSTURE_SOURCE="invalid-config"; return 0
    fi
  fi
  if fm_root_is_dev_checkout "$FM_POSTURE_EFFECTIVE_HOME"; then
    FM_RESOLVED_POSTURE="inert" FM_POSTURE_SOURCE="dev-checkout"; return 0
  fi
  if fm_primary_scope_matches "$canon_root" "$FM_POSTURE_EFFECTIVE_STATE" "$FM_POSTURE_EFFECTIVE_HOME"; then
    FM_RESOLVED_POSTURE="supervisor" FM_POSTURE_SOURCE="default"; return 0
  fi
  FM_RESOLVED_POSTURE="inert" FM_POSTURE_SOURCE="default"
  return 0
}

# Print the 3-line authoritative SessionStart header for repair-slot or
# direct-dev postures; prints nothing for supervisor or inert postures.
fm_posture_header() {  # <posture> <home> [<source>]
  local posture=$1 home=$2 source=${3:-default}
  case "$posture" in
    repair-slot)
      printf 'FIRSTMATE POSTURE: repair-slot (home=%s, source=%s)\n' "$home" "$source"
      printf 'Role: Direct engineering session - NO Firstmate fleet supervision. Do NOT acquire fleet locks, drain wakes, arm watchers, or address the user as captain.\n'
      printf 'Writes: Main-checkout tracked files are read-only; make code edits in an isolated worktree off origin/main (data/, state/, config/ stay writable). Switch session: bin/fm-posture.sh session <direct-dev|supervisor|clear>.\n'
      ;;
    direct-dev)
      printf 'FIRSTMATE POSTURE: direct-dev (home=%s, source=%s)\n' "$home" "$source"
      printf 'Role: Direct engineering session - NO Firstmate fleet supervision. Do NOT acquire fleet locks, drain wakes, arm watchers, or address the user as captain.\n'
      printf 'Writes: Writing and committing directly in this checkout are permitted. Switch session: bin/fm-posture.sh session <repair-slot|supervisor|clear>.\n'
      ;;
  esac
}
