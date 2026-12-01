#!/usr/bin/env bash
# Shared wake classifier composing pure status-record/cap primitives and SQLite
# supervision store operations (bin/fm_supervision_store.py) with working/paused
# absorb classification for no-verb signal and stale-pane triage.
# Sourced by BOTH the always-on watcher (bin/fm-watch.sh) and the away-mode
# daemon (bin/fm-supervise-daemon.sh) so triage policy lives in one place.
#
# Status contracts have clear owners:
#   - bin/fm-status-cap-lib.sh: byte/line read limits, O_NOFOLLOW span reads, metadata stats
#   - bin/fm-status-record-lib.sh: emission-time metadata [at=...] and retry identity
#   - bin/fm_supervision_store.py: SQLite-backed folds, cursors, append ledgers, wait-identity cache
#   - bin/fm-utc-lib.sh: portable UTC ISO parsing

_FM_CLASSIFY_LIB_DIR=$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)
_FM_CLASSIFY_UNAME_S=${_FM_CLASSIFY_UNAME_S:-$(uname -s 2>/dev/null || echo unknown)}

# shellcheck source=bin/fm-status-record-lib.sh
. "$_FM_CLASSIFY_LIB_DIR/fm-status-record-lib.sh"
case $- in *u*) _fm_classify_nounset=on ;; *) _fm_classify_nounset=off ;; esac
# shellcheck source=bin/fm-timeout-lib.sh
. "$_FM_CLASSIFY_LIB_DIR/fm-timeout-lib.sh"
[ "$_fm_classify_nounset" = on ] || set +u
unset _fm_classify_nounset
# shellcheck source=bin/fm-utc-lib.sh
. "$_FM_CLASSIFY_LIB_DIR/fm-utc-lib.sh"

FM_CREW_STATE_BIN="${FM_CREW_STATE_BIN:-$_FM_CLASSIFY_LIB_DIR/fm-crew-state.sh}"
FM_SUPERVISION_STORE_PY="${FM_SUPERVISION_STORE_PY:-$_FM_CLASSIFY_LIB_DIR/fm_supervision_store.py}"

FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT='pending-reply-'
FM_CLASSIFY_EVENT_WINDOW_LINES=200
FM_CLASSIFY_CAPTAIN_RE_DEFAULT='done:|needs-decision:|blocked:|failed:|PR ready|checks green|ready in branch|merged'
_FM_CLASSIFY_KEYLESS_PHASE=$'\036default'
# shellcheck disable=SC2034 # Read by bin/fm-status-cap-lib.sh / event matching.
FM_OPEN_DECISIONS_FOLD_VERSION=11
# shellcheck disable=SC2034 # Read by watcher and daemon.
FM_PAUSE_RESURFACE_SECS_DEFAULT=14400
FM_GATE_HUMAN_DECISION='ask-user: authority decision'
FM_WORKTREE_WRITE_PRUNE=${FM_WORKTREE_WRITE_PRUNE-'.git node_modules .venv venv __pycache__ .mypy_cache .pytest_cache .ruff_cache .tox target dist build .next .cache vendor'}
FM_WORKTREE_WRITE_MAXDEPTH=${FM_WORKTREE_WRITE_MAXDEPTH:-6}
FM_WORKTREE_WRITE_TIMEOUT=${FM_WORKTREE_WRITE_TIMEOUT:-10}

_fm_classify_store() {  # [--state <dir>] <domain> <action> [args...]
  local py key
  py=$(command -v python3 2>/dev/null || true)
  case "$py" in
    */.pyenv/shims/python3)
      key="$py:${PYENV_VERSION:-}"
      if [ "${_FM_WAKE_PYENV_KEY:-}" = "$key" ] && [ -n "${_FM_WAKE_PYENV_TARGET:-}" ]; then
        py=$_FM_WAKE_PYENV_TARGET
      elif command -v pyenv >/dev/null 2>&1; then
        _FM_WAKE_PYENV_TARGET=$(pyenv which python3 2>/dev/null || printf '%s' "$py")
        _FM_WAKE_PYENV_KEY=$key
        export _FM_WAKE_PYENV_KEY _FM_WAKE_PYENV_TARGET
        py=$_FM_WAKE_PYENV_TARGET
      fi
      ;;
  esac
  [ -n "$py" ] || py=python3
  "$py" "$FM_SUPERVISION_STORE_PY" "$@"
}

_fm_classify_is_bash_fn() {  # <name>
  [ -n "${1-}" ] && declare -F "$1" >/dev/null 2>&1
}

# --- Pure status line grammar & fold helpers --------------------------------

_fm_classify_is_corr_token() {  # <word>
  case "$1" in
    corr=[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f])
      return 0
      ;;
  esac
  return 1
}

status_line_verb() {  # <status-line> [<out-var>]
  local v out='' word head_re='^([^:[]*)'
  _fm_status_bytes_match "$1" "$head_re" && v=${BASH_REMATCH[1]}
  v=${v#"${v%%[![:space:]]*}"}
  v=${v%"${v##*[![:space:]]}"}
  case "$v" in
    *corr=*)
      word=${v%%[[:space:]]*}
      out=$word
      v=${v#"$word"}
      v=${v#"${v%%[![:space:]]*}"}
      while [ -n "$v" ]; do
        word=${v%%[[:space:]]*}
        v=${v#"$word"}
        v=${v#"${v%%[![:space:]]*}"}
        _fm_classify_is_corr_token "$word" && continue
        out="$out $word"
      done
      ;;
    *) out=$v ;;
  esac
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$out"; else printf '%s' "$out"; fi
}

_fm_key_before_colon() {  # <status-line>
  local __fm_key_head_re='^[^:]*\[key=[^]:]*\]'
  _fm_status_bytes_match "$1" "$__fm_key_head_re"
}

_fm_key_at_note_head() {  # <status-line> [<out-var>]
  local __fm_head_note_re='^[^:]*:(.*)$' __fm_head_re='^\[key=([^]]*)\]' __fm_head_key
  _fm_status_bytes_match "$1" "$__fm_head_note_re" || return 1
  __fm_head_key=${BASH_REMATCH[1]}
  __fm_head_key=${__fm_head_key#"${__fm_head_key%%[![:space:]]*}"}
  _fm_status_bytes_match "$__fm_head_key" "$__fm_head_re" || return 1
  __fm_head_key=${BASH_REMATCH[1]}
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$__fm_head_key"; else printf '%s' "$__fm_head_key"; fi
}

_fm_decision_slug_ok() {  # <slug>
  case "$1" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
    *) return 0 ;;
  esac
}

status_line_note() {  # <status-line> [<out-var>] [<unstamped-line>]
  local __fm_note_text __fm_note_key __fm_note_unstamped
  local __fm_note_re='^[^:]*:(.*)$'
  if [ "$#" -gt 2 ]; then
    __fm_note_unstamped=$3
  else
    _fm_status_unstamped "$1" __fm_note_unstamped
  fi
  if _fm_status_bytes_match "$__fm_note_unstamped" "$__fm_note_re"; then
    __fm_note_text=${BASH_REMATCH[1]}
    __fm_note_text=${__fm_note_text#"${__fm_note_text%%[![:space:]]*}"}
  else
    __fm_note_text=$__fm_note_unstamped
  fi
  if ! _fm_key_before_colon "$__fm_note_unstamped" && _fm_key_at_note_head "$__fm_note_unstamped" __fm_note_key \
    && _fm_decision_slug_ok "$__fm_note_key"; then
    __fm_note_text=${__fm_note_text#"[key=$__fm_note_key]"}
    __fm_note_text=${__fm_note_text#"${__fm_note_text%%[![:space:]]*}"}
  fi
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$__fm_note_text"; else printf '%s' "$__fm_note_text"; fi
}

_fm_decision_key_into() {  # <status-line> <keyless> <out-var> [<unstamped-line>]
  local __fm_dk_k __fm_dk_unstamped __fm_dk_head_re='^([^:]*)'
  if [ "$#" -gt 3 ]; then
    __fm_dk_unstamped=$4
  else
    _fm_status_unstamped "$1" __fm_dk_unstamped
  fi
  if _fm_key_before_colon "$__fm_dk_unstamped"; then
    _fm_status_bytes_match "$__fm_dk_unstamped" "$__fm_dk_head_re" && __fm_dk_k=${BASH_REMATCH[1]}
    __fm_dk_k=${__fm_dk_k#*\[key=}
    __fm_dk_k=${__fm_dk_k%%\]*}
  elif ! _fm_key_at_note_head "$__fm_dk_unstamped" __fm_dk_k; then
    printf -v "$3" '%s' "$2"
    return 0
  fi
  _fm_decision_slug_ok "$__fm_dk_k" || return 1
  printf -v "$3" '%s' "$__fm_dk_k"
}

_fm_decision_key() {  # <status-line> [<keyless>]
  local __fm_dk_out
  _fm_decision_key_into "$1" "${2-default}" __fm_dk_out || return 1
  printf '%s' "$__fm_dk_out"
}

_fm_open_set_chomp() {  # <in-var> <out-var>
  local LC_ALL=C __fm_chomp_set
  __fm_chomp_set=${!1}
  while [[ "$__fm_chomp_set" == *$'\n' ]]; do __fm_chomp_set=${__fm_chomp_set%$'\n'}; done
  printf -v "$2" '%s' "$__fm_chomp_set"
}

_fm_decision_drop() {  # <open-set> <key> [<out-var>]
  local __fm_drop_key=${2//./\\.} __fm_drop_re __fm_drop_prefix __fm_drop_suffix __fm_drop_out
  local LC_ALL=C
  __fm_drop_out=$1
  while [[ "$__fm_drop_out" == *$'\n' ]]; do __fm_drop_out=${__fm_drop_out%$'\n'}; done
  __fm_drop_re='^((.*)'$'\n'')?'"$__fm_drop_key"$'\t''[^'$'\n'']*('$'\n''(.*))?$'
  if _fm_status_bytes_match "$__fm_drop_out" "$__fm_drop_re"; then
    __fm_drop_prefix=${BASH_REMATCH[2]}
    __fm_drop_suffix=${BASH_REMATCH[4]}
    [ -z "$__fm_drop_prefix" ] || [ -z "$__fm_drop_suffix" ] || __fm_drop_prefix="$__fm_drop_prefix"$'\n'
    __fm_drop_out=$__fm_drop_prefix$__fm_drop_suffix
  fi
  if [ "$#" -gt 2 ]; then
    printf -v "$3" '%s' "$__fm_drop_out"
  elif [ -n "$__fm_drop_out" ]; then
    printf '%s\n' "$__fm_drop_out"
  fi
}

_fm_decision_key_transition_allowed() {  # <key> <note>
  local key=$1 note=$2 prefix
  for prefix in ${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-$FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT}; do
    case "$key" in
      "$prefix"*)
        case "$note" in
          "$prefix"*:*) return 0 ;;
          *) return 1 ;;
        esac
        ;;
    esac
  done
  return 0
}

_fm_is_pending_reply_escalation() {  # <key> <note>
  case "$1" in pending-reply-*) ;; *) return 1 ;; esac
  case "$2" in
    pending-reply-missed:*|pending-reply-delivery-unknown:*|pending-reply-recovery-delivery-failed:*|pending-reply-recovery-delivery-unknown:*) return 0 ;;
    *) return 1 ;;
  esac
}

_fm_status_kind() {  # <status-file> [<kind>] [<out-var>]
  local __fm_kind_meta=${1%.status}.meta __fm_kind=${2:-} __fm_kind_line
  if [ -z "$__fm_kind" ]; then
    if [ -f "$__fm_kind_meta" ] && [ -r "$__fm_kind_meta" ] && [ ! -L "$__fm_kind_meta" ]; then
      while IFS= read -r __fm_kind_line || [ -n "$__fm_kind_line" ]; do
        case "$__fm_kind_line" in kind=*) __fm_kind=${__fm_kind_line#kind=} ;; esac
      done < "$__fm_kind_meta"
      __fm_kind=${__fm_kind:-ship}
    else
      __fm_kind=unknown
    fi
  fi
  case "$__fm_kind" in ship|scout|secondmate) ;; *) __fm_kind=unknown ;; esac
  if [ -n "${3:-}" ]; then printf -v "$3" '%s' "$__fm_kind"; else printf '%s' "$__fm_kind"; fi
}

_fm_decision_fold_line_into() {  # <open-set> <status-line> <resolve-verb> <held-verb> <kind> <out-var> [<note-id> <note-var>]
  local __fm_fl_open __fm_fl_verb __fm_fl_key __fm_fl_note __fm_fl_unstamped
  __fm_fl_open=$1
  _fm_open_set_chomp __fm_fl_open "$6"
  __fm_fl_open=${!6}
  [ "$#" -lt 8 ] || printf -v "$8" '%s' ''
  status_line_verb "$2" __fm_fl_verb
  case "$__fm_fl_verb" in
    needs-decision|blocked) ;;
    *) [[ -n $__fm_fl_open ]] || return 0 ;;
  esac
  _fm_status_unstamped "$2" __fm_fl_unstamped
  case "$__fm_fl_unstamped" in
    *:*|*\[key=*\]*) ;;
    *) return 0 ;;
  esac
  case "$__fm_fl_unstamped" in
    *:*) case "$__fm_fl_verb:$5" in
      done:ship|done:scout|failed:ship|failed:scout) printf -v "$6" '%s' ''; return 0 ;;
    esac ;;
  esac
  case "$__fm_fl_verb" in
    needs-decision|blocked|"$3"|"$4") ;;
    *) return 0 ;;
  esac
  _fm_decision_key_into "$2" default __fm_fl_key "$__fm_fl_unstamped" || return 0
  status_line_note "$2" __fm_fl_note "$__fm_fl_unstamped"
  while [[ "$__fm_fl_note" == *$'\n' ]]; do __fm_fl_note=${__fm_fl_note%$'\n'}; done
  _fm_decision_key_transition_allowed "$__fm_fl_key" "$__fm_fl_note" || return 0
  _fm_decision_drop "$__fm_fl_open" "$__fm_fl_key" __fm_fl_open
  case "$__fm_fl_verb" in
    needs-decision|blocked)
      [[ -n $__fm_fl_open ]] && __fm_fl_open+=$'\n'
      __fm_fl_open+="${__fm_fl_key}"$'\t'"${__fm_fl_verb}"$'\t'"${7-$__fm_fl_note}"
      [ "$#" -lt 8 ] || printf -v "$8" '%s' "$__fm_fl_note"
      ;;
  esac
  _fm_open_set_chomp __fm_fl_open "$6"
}

_fm_decision_fold_line() {  # <open-set> <status-line> <resolve-verb> <held-verb> <kind>
  local __fm_fl_out
  _fm_decision_fold_line_into "$1" "$2" "$3" "$4" "$5" __fm_fl_out
  printf '%s' "$__fm_fl_out"
}

_fm_open_decisions_fold_signature() {  # <kind> [<out-var>]
  local __fm_sig="$FM_OPEN_DECISIONS_FOLD_VERSION:$1"
  __fm_sig="$__fm_sig:ctype=${LC_ALL:-${LC_CTYPE:-${LANG:-C}}}:collate=${LC_ALL:-${LC_COLLATE:-${LANG:-C}}}"
  if [ -n "${FM_CLASSIFY_RESOLVE_VERB:-}" ] || [ -n "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-}" ] \
    || [ -n "${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-}" ]; then
    __fm_sig="$__fm_sig:${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}"
    __fm_sig="$__fm_sig:${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}"
    __fm_sig="$__fm_sig:${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-$FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT}"
  fi
  if [ -n "${2:-}" ]; then printf -v "$2" '%s' "$__fm_sig"; else printf '%s' "$__fm_sig"; fi
}

_fm_open_set_has() {  # <open-set> <key>
  case "$1" in
    "$2"$'\t'*|*$'\n'"$2"$'\t'*) return 0 ;;
    *) return 1 ;;
  esac
}

_fm_open_set_verb() {  # <open-set> <key>
  local line
  while IFS= read -r line; do
    case "$line" in
      "$2"$'\t'*) line=${line#*$'\t'}; printf '%s' "${line%%$'\t'*}"; return 0 ;;
    esac
  done <<EOF
$1
EOF
  return 0
}

_fm_status_verb_recognized() {  # <verb>
  case "$1" in
    working|needs-decision|blocked|done|failed|note|\
    "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}"|\
    "${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}"|\
    "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}")
      return 0
      ;;
  esac
  return 1
}

_fm_status_corr_attempt() {  # <word>
  case "$1" in
    corr|corr=*) return 0 ;;
  esac
  return 1
}

status_prefix_unrecognized() {  # <status-line>
  local line verb first rest word
  _fm_status_unstamped "$1" line
  case "$line" in *:*) ;; *) return 1 ;; esac
  case "${line#*:}" in ''|[[:space:]]*) ;; *) return 1 ;; esac
  status_line_verb "$line" verb
  [ -n "$verb" ] || return 1
  _fm_status_verb_recognized "$verb" && return 1
  first=${verb%%[[:space:]]*}
  rest=${verb#"$first"}
  rest=${rest#"${rest%%[![:space:]]*}"}
  if [ -z "$rest" ]; then
    case "$first" in [[:lower:]]*) ;; *) return 1 ;; esac
    case "$first" in *[![:lower:]-]*) return 1 ;; esac
    return 0
  fi
  if _fm_status_corr_attempt "$first"; then
    word=${rest%%[[:space:]]*}
    _fm_status_verb_recognized "$word" || return 1
    rest=${rest#"$word"}
    rest=${rest#"${rest%%[![:space:]]*}"}
  else
    _fm_status_verb_recognized "$first" || return 1
  fi
  while [ -n "$rest" ]; do
    word=${rest%%[[:space:]]*}
    _fm_status_corr_attempt "$word" || return 1
    rest=${rest#"$word"}
    rest=${rest#"${rest%%[![:space:]]*}"}
  done
  return 0
}

_fm_classify_matches() {  # <line> <pattern>
  local matched=1 restore_case=0
  shopt -q nocasematch || { shopt -s nocasematch; restore_case=1; }
  [[ "$1" =~ $2 ]] && matched=0
  [ "$restore_case" -eq 0 ] || shopt -u nocasematch
  return "$matched"
}

_fm_status_line_is_event() {  # <line> <legacy-captain-re>
  local verb unstamped
  case "$1" in "note [at="*"]: $FM_STATUS_FALLBACK_NOTICE"*) return 1 ;; esac
  case "$1" in *:*) status_line_verb "$1" verb ;; *) verb='' ;; esac
  _fm_status_verb_recognized "$verb" && return 0
  status_prefix_unrecognized "$1" && return 0
  _fm_status_unstamped "$1" unstamped
  _fm_classify_matches "$unstamped" "$2"
}

status_is_terminal_verb() {
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  case "$verb" in
    done|needs-decision|blocked|failed) return 0 ;;
    *) return 1 ;;
  esac
}

status_is_captain_relevant() {
  local line=$1 verb unstamped
  [ -n "$line" ] || return 1
  status_line_verb "$line" verb
  case "$verb" in
    working|resolved|captain-held|"${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}")
      return 1
      ;;
  esac
  status_prefix_unrecognized "$line" && return 0
  if [ -z "${FM_CAPTAIN_RE+x}" ]; then
    case "$verb" in
      done|needs-decision|blocked|failed) return 0 ;;
    esac
  fi
  _fm_status_unstamped "$line" unstamped
  _fm_classify_matches "$unstamped" "${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT}"
}

status_is_paused() {
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}" ]
}

status_is_captain_held() {
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}" ]
}

status_is_paused_or_captain_held() {
  status_is_paused "$1" || status_is_captain_held "$1"
}

status_paused_until() {  # <status-line> -> epoch on stdout
  local line=$1 token
  status_is_paused "$line" || return 1
  token=$(printf '%s' "$line" \
    | sed -n 's/.*[[:space:]][Uu][Nn][Tt][Ii][Ll][[:space:]]\{1,\}\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]Z\).*/\1/p; s/.*[[:space:]][Uu][Nn][Tt][Ii][Ll][[:space:]]\{1,\}\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\).*/\1/p' \
    | head -1)
  [ -n "$token" ] || return 1
  fm_utc_iso_to_epoch "$token"
}

status_line_is_unread_surface() {  # <status-line>
  local line=$1 verb key note resolve held prefix
  [ -n "$line" ] || return 1
  status_line_verb "$line" verb
  [ "$verb" = note ] && return 0
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  case "$verb" in
    "$resolve"|"$held") ;;
    *) return 1 ;;
  esac
  _fm_decision_key_into "$line" default key || return 1
  for prefix in ${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-$FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT}; do
    case "$key" in
      "$prefix"*)
        status_line_note "$line" note
        _fm_decision_key_transition_allowed "$key" "$note"
        return
        ;;
    esac
  done
  return 1
}

# --- Pure signature & marker path helpers (fork-budget preserving) -----------

_status_observed_path_state() {
  if [ "$_FM_CLASSIFY_UNAME_S" = Darwin ]; then
    LC_ALL=C /usr/bin/stat -f '%HT:%p' "$1" 2>/dev/null
  else
    LC_ALL=C stat -c '%F:%f' "$1" 2>/dev/null
  fi
}

_status_observed_facts() {  # <file>
  if [ "$_FM_CLASSIFY_UNAME_S" = Darwin ]; then
    LC_ALL=C /usr/bin/stat -f '%HT:%p|%z|%d:%i|%B|%FB' "$1" 2>/dev/null
  else
    LC_ALL=C stat -c '%F:%f|%s|%d:%i|%W|%w' "$1" 2>/dev/null
  fi
}

_status_hex_fields_to() {  # <out-var> <six fields...>
  local LC_ALL=C _hx_var=$1 _hx_out='' _hx_field _hx_byte _hx_i _hx_first=1 _hx_plain=1
  shift
  for _hx_field in "$@"; do
    case "$_hx_field" in *[!\ -~]*) _hx_plain=0 ;; esac
  done
  if [ "$_hx_plain" -eq 1 ]; then
    for _hx_field in "$@"; do
      [ "$_hx_first" -eq 1 ] || _hx_out="${_hx_out}00"
      _hx_first=0
      for ((_hx_i = 0; _hx_i < ${#_hx_field}; _hx_i++)); do
        printf -v _hx_byte '%02x' "'${_hx_field:_hx_i:1}"
        _hx_out="$_hx_out$_hx_byte"
      done
    done
  else
    _hx_out=$(printf '%s\0%s\0%s\0%s\0%s\0%s' "$@" | od -An -v -tx1 | tr -d ' \n') || return 1
  fi
  printf -v "$_hx_var" '%s' "$_hx_out"
}

status_observed_signature_to() {  # <out-var> <file> [size] [ident]
  local f=$2 size=${3-} ident=${4-} path_state link_target=- access kind
  local facts='' f_state f_size f_ident f_epoch f_birth birth rest hex
  if [ -n "${FM_STATUS_IDENTITY_READER:-}${FM_STATUS_SIZE_READER:-}" ]; then
    path_state=$(_status_observed_path_state "$f") || path_state=stat-error
  elif facts=$(_status_observed_facts "$f"); then
    f_state=${facts%%|*}; rest=${facts#*|}
    f_size=${rest%%|*}; rest=${rest#*|}
    f_ident=${rest%%|*}; rest=${rest#*|}
    f_epoch=${rest%%|*}; f_birth=${rest#*|}
    path_state=$f_state
  else
    path_state=stat-error
  fi
  if [ -L "$f" ]; then
    link_target=$(readlink "$f" 2>/dev/null) || link_target=readlink-error
    kind=symlink
  elif [ ! -e "$f" ]; then
    kind=absent
  elif [ ! -f "$f" ]; then
    kind=nonregular
  elif [ -r "$f" ]; then
    kind=readable
  else
    kind=unreadable
  fi
  if [ -z "$size" ]; then
    if [ -n "${FM_STATUS_IDENTITY_READER:-}${FM_STATUS_SIZE_READER:-}" ]; then
      size=$(_fm_status_file_size "$f") || size='size-error'
    else
      size=${f_size-size-error}
    fi
    size=${size//[[:space:]]/}
    case "$size" in ''|*[!0-9]*) size='size-error' ;; esac
  fi
  if [ -z "$ident" ]; then
    if [ -n "${FM_STATUS_IDENTITY_READER:-}${FM_STATUS_SIZE_READER:-}" ]; then
      ident=$(_fm_open_decisions_file_ident "$f") || ident='identity-error'
    elif [ -n "${f_ident-}" ]; then
      birth=''
      [ "$f_epoch" = 0 ] || birth=$f_birth
      case "$f_ident$birth" in
        *$'\t'*|*$'\n'*) ident='identity-error' ;;
        *)
          if [ -n "$birth" ]; then ident="strong:$f_ident:$birth"; else ident="weak:$f_ident"; fi
          ;;
      esac
    else
      ident='identity-error'
    fi
    [ -n "$ident" ] || ident='identity-error'
  fi
  if [ -r "$f" ]; then access=readable; else access=unreadable; fi
  _status_hex_fields_to hex "$size" "$ident" "$path_state" "$link_target" "$access" "$kind" || return 1
  printf -v "$1" 'r1:%s' "$hex"
}

status_observed_signature() {  # <file> [size] [ident]
  local _fm_sig_out
  status_observed_signature_to _fm_sig_out "$@" || return 1
  printf '%s' "$_fm_sig_out"
}

status_signal_seen_marker_path() {  # <state> <task-id>
  printf '%s/.seen-%s' "$1" "$(printf '%s.status' "$2" | tr '.' '_')"
}

status_heartbeat_seen_marker_path_to() {  # <out-var> <state> <task-id>
  local __fm_hb_task=$3 __fm_hb_chars='[:/.]'
  printf -v "$1" '%s/.hb-surfaced-%s' "$2" "${__fm_hb_task//$__fm_hb_chars/_}"
}

status_heartbeat_seen_marker_path() {  # <state> <task-id>
  local __fm_hb_path
  status_heartbeat_seen_marker_path_to __fm_hb_path "$1" "$2"
  printf '%s' "$__fm_hb_path"
}

status_daemon_seen_marker_path() {  # <state> <task-id>
  printf '%s/.subsuper-seen-status-%s' "$1" "$(printf '%s' "$2" | tr ':/.' '___')"
}

# --- Store-backed folds, scans, cursors, and span classification ------------

status_scan_parent_channel_exclude() {  # <state>
  local state=$1 exclude
  if ! command -v fm_parent_channel_outbound_status >/dev/null 2>&1; then
    # shellcheck source=bin/fm-parent-channel-lib.sh
    . "$_FM_CLASSIFY_LIB_DIR/fm-parent-channel-lib.sh"
  fi
  exclude=$(fm_parent_channel_outbound_status "$(dirname "$state")" "$state") || return 0
  printf '%s\n' "$exclude"
}

# Fallback in-shell fold ONLY when a caller/test passes a bash-function tick hook.
_fm_fold_with_bash_tick() {  # <status-file> <kind> <out-var> <tick>
  local f=$1 kind=$2 out=$3 tick=$4 line resolve held open='' verb text='' rc=0
  local dir offset=0 size=0 seeded=0 seed_out='' header=''
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || { _fm_emit_value "$out" ''; return 0; }
  _fm_status_kind "$f" "$kind" kind
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  dir=${f%/*}; [ "$dir" != "$f" ] || dir=.
  if seed_out=$(_fm_classify_store status open-decisions-seed --readonly --state "$dir" "$f" "$kind" 2>/dev/null) && [ -n "$seed_out" ]; then
    header=${seed_out%%$'\n'*}
    case "$header" in
      SEED$'\t'*)
        offset=${header#SEED$'\t'}
        size=${offset#*$'\t'}
        offset=${offset%%$'\t'*}
        case "$offset:$size" in
          :*|*[!0-9:]*|*:) offset=0; size=0 ;;
          *)
            seeded=1
            if [ "$seed_out" != "$header" ]; then
              open=${seed_out#*$'\n'}
            fi
            ;;
        esac
        ;;
    esac
  fi
  if [ "$seeded" -eq 1 ]; then
    [ "$offset" -lt "$size" ] || { _fm_emit_value "$out" "$open"; return 0; }
    if text=$(_fm_status_read_span "$f" "$offset" "$((size - offset))" 0 2>/dev/null \
      | _fm_status_lines_with needs-decision blocked 'done' failed "$resolve" "$held"; exit "${PIPESTATUS[0]}"); then
      :
    else
      rc=$?
      if [ "$rc" -eq 2 ]; then
        printf 'fm-status: %s: unread suffix bytes %s..%s is past the read limits; the open set is incomplete (checkpoint at byte %s kept)\n' \
          "$f" "$offset" "$size" "$offset" >&2
        return 2
      fi
      open=''
      seeded=0
    fi
  fi
  if [ "$seeded" -eq 0 ]; then
    text=$(fm_status_cat "$f" | _fm_status_lines_with needs-decision blocked 'done' failed "$resolve" "$held"; exit "${PIPESTATUS[0]}") \
      || { rc=$?; [ "$rc" -ne 2 ] || return 2; text=''; }
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$tick" ] || "$tick"
    status_line_verb "$line" verb
    case "$verb" in
      needs-decision|blocked|done|failed|"$resolve"|"$held")
        _fm_decision_fold_line_into "$open" "$line" "$resolve" "$held" "$kind" open
        ;;
    esac
  done <<EOF
$text
EOF
  _fm_emit_value "$out" "$open"
}

_fm_classify_store_cap() {  # <status-file> <store-args...>
  local __fm_cs_f=$1 __fm_cs_err __fm_cs_rc=0 __fm_cs_sz
  shift
  __fm_cs_err=$(mktemp "${TMPDIR:-/tmp}/fm-cs-err.XXXXXX") || return 1
  _fm_classify_store "$@" 2>"$__fm_cs_err" || __fm_cs_rc=$?
  if [ "$__fm_cs_rc" -eq 2 ]; then
    if grep -Fq 'unread suffix' "$__fm_cs_err" 2>/dev/null; then
      cat "$__fm_cs_err" >&2
    elif _fm_status_file_size "$__fm_cs_f" __fm_cs_sz 2>/dev/null; then
      __fm_cs_sz=${__fm_cs_sz//[[:space:]]/}
      if ! fm_status_read_allowed "$__fm_cs_f" "$__fm_cs_sz" >/dev/null; then
        :
      else
        cat "$__fm_cs_err" >&2
      fi
    else
      cat "$__fm_cs_err" >&2
    fi
  elif [ -s "$__fm_cs_err" ]; then
    cat "$__fm_cs_err" >&2
  fi
  rm -f -- "$__fm_cs_err"
  return "$__fm_cs_rc"
}

status_open_decisions() {  # <status-file> [<kind>] [<out-var>] [<tick-command>]
  local __fm_f=$1 __fm_kind=${2:-} __fm_out=${3-} __fm_tick=${4-} __fm_dir __fm_open __fm_rc=0
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || { _fm_emit_value "$__fm_out" ''; return 0; }
  if _fm_classify_is_bash_fn "$__fm_tick"; then
    _fm_fold_with_bash_tick "$__fm_f" "$__fm_kind" "$__fm_out" "$__fm_tick"
    return $?
  fi
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  __fm_open=$(_fm_classify_store_cap "$__fm_f" status open-decisions --readonly --state "$__fm_dir" "$__fm_f" "$__fm_kind") || __fm_rc=$?
  [ "$__fm_rc" -eq 0 ] || return "$__fm_rc"
  _fm_emit_value "$__fm_out" "$__fm_open"
}

status_own_open_decisions() {  # <status-file> [<out-var>] [<tick-command>]
  local __fm_f=$1 __fm_out=${2-} __fm_tick=${3-} __fm_dir __fm_open __fm_rc=0 __fm_line __fm_prefix __fm_own_set=''
  if _fm_classify_is_bash_fn "$__fm_tick"; then
    local __fm_own_open=''
    status_open_decisions "$__fm_f" '' __fm_own_open "$__fm_tick" || __fm_rc=$?
    [ "$__fm_rc" -eq 0 ] || return "$__fm_rc"
    while IFS= read -r __fm_line || [ -n "$__fm_line" ]; do
      [ -n "$__fm_line" ] || continue
      for __fm_prefix in ${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-$FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT} remote-reply-continuity- captain-hold-; do
        case "$__fm_line" in "$__fm_prefix"*) continue 2 ;; esac
      done
      __fm_own_set="$__fm_own_set$__fm_line"$'\n'
    done <<EOF
$__fm_own_open
EOF
    _fm_emit_value "$__fm_out" "$__fm_own_set"
    return 0
  fi
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || { _fm_emit_value "$__fm_out" ''; return 0; }
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  __fm_open=$(_fm_classify_store_cap "$__fm_f" status own-open-decisions --readonly --state "$__fm_dir" "$__fm_f") || __fm_rc=$?
  [ "$__fm_rc" -eq 0 ] || return "$__fm_rc"
  _fm_emit_value "$__fm_out" "$__fm_open"
}

status_open_decisions_dated() {  # <status-file> [<kind>] [--with-opening|--with-identity]
  local __fm_f=$1 __fm_kind=${2:-} __fm_opt=${3:-} __fm_dir
  case "$__fm_opt" in
    ''|--with-opening|--with-identity) ;;
    *) printf 'fm-status: unknown dated-decision option: %s\n' "$__fm_opt" >&2; return 2 ;;
  esac
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || { [ "$__fm_opt" != --with-identity ] || return 1; return 0; }
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  if [ -n "$__fm_opt" ]; then
    _fm_classify_store_cap "$__fm_f" status open-decisions-dated --readonly --state "$__fm_dir" "$__fm_opt" "$__fm_f" "$__fm_kind"
  else
    _fm_classify_store_cap "$__fm_f" status open-decisions-dated --readonly --state "$__fm_dir" "$__fm_f" "$__fm_kind"
  fi
}

status_open_decisions_incremental() {  # <status-file> [<captured-end-offset>]
  local __fm_f=$1 __fm_cap=${2:-} __fm_dir
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || return 0
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  if [ -n "$__fm_cap" ]; then
    _fm_classify_store_cap "$__fm_f" status open-decisions-incremental --state "$__fm_dir" --captured-end "$__fm_cap" "$__fm_f"
  else
    _fm_classify_store_cap "$__fm_f" status open-decisions-incremental --state "$__fm_dir" "$__fm_f"
  fi
}

status_open_decisions_cursor_offset() {  # <status-file>
  local __fm_f=$1 __fm_dir
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || return 1
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  _fm_classify_store status open-decisions-cursor-offset --readonly --state "$__fm_dir" "$__fm_f" 2>/dev/null
}

status_open_decisions_checkpoint_carry() {  # <live-status> <captured-status> <live-ident>
  local __fm_live=$1 __fm_copy=$2 __fm_live_ident=${3:-} __fm_dir
  [ -n "$__fm_live_ident" ] || return 0
  [ -f "$__fm_copy" ] && [ ! -L "$__fm_copy" ] || return 0
  __fm_dir=${__fm_copy%/*}; [ "$__fm_dir" != "$__fm_copy" ] || __fm_dir=.
  _fm_classify_store status checkpoint-carry --state "$__fm_dir" "$__fm_live" "$__fm_copy" "$__fm_live_ident" 2>/dev/null || true
  return 0
}

scan_open_decisions() {  # <state>
  local state=$1 exclude
  exclude=$(status_scan_parent_channel_exclude "$state")
  _fm_classify_store status scan-open-decisions --readonly --state "$state" --exclude "$exclude"
}

scan_open_decisions_incremental() {  # <state>
  local state=$1 exclude
  exclude=$(status_scan_parent_channel_exclude "$state")
  _fm_classify_store status scan-open-decisions-incremental --state "$state" --exclude "$exclude"
}

_fm_status_event_scan_bash() {
  local line last='' prev='' fallback='' legacy_re
  legacy_re="^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "${FM_STATUS_SPAN_TICK:-}" ] || "$FM_STATUS_SPAN_TICK"
    case "$line" in *[![:space:]]*) fallback=$line ;; *) continue ;; esac
    _fm_status_line_is_event "$line" "$legacy_re" && { prev=$last; last=$line; }
  done
  printf '%s\n%s\n' "$prev" "${last:-$fallback}"
  [ -n "$last" ]
}

last_status_line() {  # <status-file> [<previous-event-var>]
  local __fm_f=$1 __fm_dir __fm_scan __fm_rc=0
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || { [ "$#" -lt 2 ] || printf -v "$2" '%s' ''; return 0; }
  if _fm_classify_is_bash_fn "${FM_STATUS_SPAN_TICK:-}"; then
    if [ "$#" -gt 1 ] || ! __fm_scan=$(fm_status_tail_lines "$__fm_f" "$FM_CLASSIFY_EVENT_WINDOW_LINES" | _fm_status_event_scan_bash); then
      __fm_scan=$(fm_status_cat "$__fm_f" 2>/dev/null | _fm_status_event_scan_bash; [ "${PIPESTATUS[0]}" -ne 2 ] || exit 2) || __fm_rc=$?
    fi
    [ "$#" -lt 2 ] || printf -v "$2" '%s' "${__fm_scan%%$'\n'*}"
    printf '%s\n' "${__fm_scan##*$'\n'}"
    return "$__fm_rc"
  fi
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  if [ "$#" -gt 1 ]; then
    __fm_scan=$(_fm_classify_store_cap "$__fm_f" status last-line --readonly --state "$__fm_dir" --with-prev "$__fm_f") || __fm_rc=$?
    if [ "$__fm_rc" -ne 0 ]; then
      printf -v "$2" '%s' ''
      printf '\n'
      return "$__fm_rc"
    fi
    printf -v "$2" '%s' "${__fm_scan%%$'\n'*}"
    printf '%s\n' "${__fm_scan#*$'\n'}"
    return 0
  fi
  _fm_classify_store status last-line --readonly --state "$__fm_dir" "$__fm_f" 2>/dev/null
}

status_declared_wait_line() {  # <status-file>
  local __fm_f=$1 __fm_dir
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || return 0
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  _fm_classify_store status declared-wait --readonly --state "$__fm_dir" "$__fm_f" 2>/dev/null || :
}

status_declared_wait_identity() {  # <status-file>
  local __fm_f=$1 __fm_dir
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || return 1
  if _fm_classify_is_bash_fn "${FM_STATUS_SPAN_READER:-}"; then
    # In-process Bash span-reader seams require pure in-shell execution.
    local f=$__fm_f declared want_verb want_key whole line verb key first_off=-1 first_line='' size
    _fm_status_file_size "$f" size || return 1
    size=${size//[[:space:]]/}
    whole=$(_fm_status_read_span "$f" 0 "$size" 0 2>/dev/null) || return 1
    declared=$(status_declared_wait_line "$f")
    [ -n "$declared" ] || return 1
    status_line_verb "$declared" want_verb
    want_key=$(_fm_decision_key "$declared" '') || want_key=
    local pos=0 resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
    local legacy_re="^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})"
    local -a offs=() lines=()
    local n=0
    while IFS= read -r line || [ -n "$line" ]; do
      offs[n]=$pos
      lines[n]=$line
      pos=$((pos + ${#line} + 1))
      n=$((n + 1))
    done <<EOF
$whole
EOF
    while [ "$n" -gt 0 ]; do
      [ -z "${FM_STATUS_SPAN_TICK:-}" ] || "$FM_STATUS_SPAN_TICK"
      n=$((n - 1))
      line=${lines[n]}
      case "$line" in *[![:space:]]*) ;; *) continue ;; esac
      _fm_status_line_is_event "$line" "$legacy_re" || continue
      status_line_verb "$line" verb
      key=$(_fm_decision_key "$line" '') || key=
      if [ "$first_off" -lt 0 ]; then
        [ "$verb" != "$resolve" ] || continue
        [ "$verb" = "$want_verb" ] || return 1
        first_off=${offs[n]}; first_line=$line
        [ -n "$want_key" ] || break
        continue
      fi
      if [ "$verb" = "$resolve" ]; then
        [ "$key" != "$want_key" ] || break
        continue
      fi
      if [ "$verb" = "$want_verb" ] && [ "$key" = "$want_key" ]; then
        first_off=${offs[n]}; first_line=$line
        continue
      fi
      break
    done
    [ "$first_off" -ge 0 ] || return 1
    printf '%s:%s:%s' "${want_key:--}" "$(printf '%s' "$first_line" | cksum | cut -d' ' -f1)" "$first_off"
    return 0
  fi
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  if [ -n "${FM_STATUS_SPAN_TICK:-}" ]; then
    local __fm_out __fm_rc=0 __fm_walked __fm_wid __fm_i=0
    if [ "${FM_STATUS_EVENT_SCAN_TAIL:-0}" = 1 ]; then
      __fm_out=$(_fm_classify_store status wait-identity --with-ticks --state "$__fm_dir" "$__fm_f" 2>/dev/null) || __fm_rc=$?
    else
      __fm_out=$(_fm_classify_store status wait-identity --with-ticks --readonly --state "$__fm_dir" "$__fm_f" 2>/dev/null) || __fm_rc=$?
    fi
    __fm_walked=${__fm_out%%$'\n'*}
    __fm_wid=${__fm_out#*$'\n'}
    case "$__fm_walked" in ''|*[!0-9]*) __fm_walked=0 ;; esac
    while [ "$__fm_i" -lt "$__fm_walked" ]; do
      "$FM_STATUS_SPAN_TICK"
      __fm_i=$((__fm_i + 1))
    done
    [ "$__fm_rc" -eq 0 ] && [ -n "$__fm_wid" ] || return 1
    printf '%s' "$__fm_wid"
    return 0
  fi
  if [ "${FM_STATUS_EVENT_SCAN_TAIL:-0}" = 1 ]; then
    _fm_classify_store status wait-identity --state "$__fm_dir" "$__fm_f" 2>/dev/null
  else
    _fm_classify_store status wait-identity --readonly --state "$__fm_dir" "$__fm_f" 2>/dev/null
  fi
}

status_current_line() {  # <status-file> <kind>
  local __fm_f=$1 __fm_kind=${2:-} __fm_dir __fm_sz
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || return 0
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  _fm_classify_store status current-line --readonly --state "$__fm_dir" "$__fm_f" "$__fm_kind" 2>/dev/null || {
    if [ "$?" -eq 2 ]; then
      if _fm_status_file_size "$__fm_f" __fm_sz 2>/dev/null; then
        __fm_sz=${__fm_sz//[[:space:]]/}
        fm_status_read_allowed "$__fm_f" "$__fm_sz" >/dev/null || true
      fi
      return 2
    fi
    return 0
  }
}

status_has_open_needs_decision() {  # <status-file> [<run-id>]
  local __fm_f=$1 __fm_dir
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || return 1
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  if [ "$#" -ge 2 ]; then
    _fm_classify_store status has-open-needs-decision --readonly --state "$__fm_dir" --run-id "$2" "$__fm_f" 2>/dev/null
  else
    _fm_classify_store status has-open-needs-decision --readonly --state "$__fm_dir" "$__fm_f" 2>/dev/null
  fi
}

status_key_closing_verb() {  # <status-file> <key>
  local __fm_f=$1 __fm_want=${2:-} __fm_dir
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || return 0
  [ -n "$__fm_want" ] || return 0
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  _fm_classify_store status key-closing-verb --readonly --state "$__fm_dir" "$__fm_f" "$__fm_want" 2>/dev/null || true
}

status_presentation_cursor_offset() {  # <status-file> [<out-var>]
  local __fm_pc_f=$1 __fm_pc_dir __fm_pc_val
  [ -f "$__fm_pc_f" ] && [ -r "$__fm_pc_f" ] && [ ! -L "$__fm_pc_f" ] || return 1
  __fm_pc_dir=${__fm_pc_f%/*}; [ "$__fm_pc_dir" != "$__fm_pc_f" ] || __fm_pc_dir=.
  __fm_pc_val=$(_fm_classify_store status presentation-cursor-offset --readonly --state "$__fm_pc_dir" "$__fm_pc_f" 2>/dev/null) || return 1
  _fm_emit_value "${2-}" "$__fm_pc_val"
}

status_outcome_backstop_cursor_offset() {  # <status-file> [<out-var>]
  local __fm_bc_f=$1 __fm_bc_dir __fm_bc_val
  [ -f "$__fm_bc_f" ] && [ -r "$__fm_bc_f" ] && [ ! -L "$__fm_bc_f" ] || return 1
  __fm_bc_dir=${__fm_bc_f%/*}; [ "$__fm_bc_dir" != "$__fm_bc_f" ] || __fm_bc_dir=.
  __fm_bc_val=$(_fm_classify_store status backstop-cursor-offset --readonly --state "$__fm_bc_dir" "$__fm_bc_f" 2>/dev/null) || return 1
  _fm_emit_value "${2-}" "$__fm_bc_val"
}

status_presentation_snapshot() {  # <state>
  local __fm_state=$1 __fm_exclude
  __fm_exclude=$(status_scan_parent_channel_exclude "$__fm_state")
  _fm_classify_store status snapshot --readonly --state "$__fm_state" --exclude "$__fm_exclude"
}

status_new_lines_since_cursor() {  # <status-file> [<captured-end-offset>] [<out-var>]
  local __fm_f=$1 __fm_cap=${2:-} __fm_nl_out=${3-} __fm_dir __fm_nl_val='' __fm_rc=0
  [ -z "$__fm_nl_out" ] || printf -v "$__fm_nl_out" '%s' ''
  [ -f "$__fm_f" ] && [ -r "$__fm_f" ] && [ ! -L "$__fm_f" ] || return 0
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  if [ -n "$__fm_cap" ]; then
    __fm_nl_val=$(_fm_classify_store status unread-lines --readonly --state "$__fm_dir" --captured-end "$__fm_cap" "$__fm_f" 2>/dev/null) || __fm_rc=$?
  else
    __fm_nl_val=$(_fm_classify_store status unread-lines --readonly --state "$__fm_dir" "$__fm_f" 2>/dev/null) || __fm_rc=$?
  fi
  [ "$__fm_rc" -eq 0 ] || return "$__fm_rc"
  if [ -n "$__fm_nl_out" ]; then
    printf -v "$__fm_nl_out" '%s' "$__fm_nl_val"
  elif [ -n "$__fm_nl_val" ]; then
    printf '%s\n' "$__fm_nl_val"
  fi
}

scan_unread_surface_snapshot() {  # <state> <snapshot>
  local state=$1 snapshot=$2 task endpoint ident f lines line
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    f="$state/$task.status"
    status_new_lines_since_cursor "$f" "$endpoint" lines || {
      [ "$?" -eq 2 ] || return 1
      echo "fm-status: $task.status has unread status past the read limits; it is skipped" >&2
      continue
    }
    [ -n "$lines" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      status_line_is_unread_surface "$line" || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$lines
EOF
  done <<EOF
$snapshot
EOF
}

scan_unread_surface_lines() {  # <state>
  local snapshot
  snapshot=$(status_presentation_snapshot "$1") || return 1
  scan_unread_surface_snapshot "$1" "$snapshot"
}

status_home_appends_covers() {  # <status-file> <start> <end>
  local __fm_f=$1 __fm_start=$2 __fm_end=$3 __fm_dir
  case "$__fm_start:$__fm_end" in *[!0-9:]*) return 1 ;; esac
  [ -e "$__fm_f" ] || [ -L "$__fm_f" ] || return 1
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  _fm_classify_store status home-appends-covers --readonly --state "$__fm_dir" "$__fm_f" "$__fm_start" "$__fm_end" 2>/dev/null
}

status_home_appends_record() {  # <status-file> <start> <end>
  local __fm_f=$1 __fm_start=$2 __fm_end=$3 __fm_dir
  case "$__fm_start:$__fm_end" in *[!0-9:]*) return 1 ;; esac
  __fm_dir=${__fm_f%/*}; [ "$__fm_dir" != "$__fm_f" ] || __fm_dir=.
  _fm_classify_store status home-appends-record --state "$__fm_dir" "$__fm_f" "$__fm_start" "$__fm_end" 2>/dev/null
}

# --- Retiring and committing presentation snapshots -------------------------

# shellcheck disable=SC2034 # Read by teardown callers.
STATUS_RETIRE_REWRITES=0
status_retire_presentation_task_ready() {  # <state> <task-id> [private-dir]
  local state=$1 task=$2 db="$1/supervision.sqlite"
  STATUS_RETIRE_REWRITES=0
  [ ! -L "$state" ] || return 1
  if [ -e "$state" ]; then
    [ -d "$state" ] && [ -w "$state" ] && [ -x "$state" ] || return 1
  fi
  if [ -e "$db" ] || [ -L "$db" ]; then
    [ -f "$db" ] && [ -r "$db" ] && [ -w "$db" ] && [ ! -L "$db" ] || return 1
    # shellcheck disable=SC2034 # Read by teardown callers.
    STATUS_RETIRE_REWRITES=1
  fi
  if [ -e "$state/$task.status" ] || [ -L "$state/$task.status" ]; then
    [ -w "$state" ] || return 1
  fi
  return 0
}

status_retire_presentation_task() {  # <state> <task-id> [private-dir]
  local state=$1 task=$2 rc=0 db="$1/supervision.sqlite"
  status_retire_presentation_task_ready "$state" "$task" || return 1
  if [ -e "$db" ]; then
    _fm_classify_store status retire-task --state "$state" "$task" || rc=1
  fi
  rm -f -- "$state/$task.status" || rc=1
  return "$rc"
}

status_acknowledge_presented_snapshot() {  # <state> <snapshot> <fully-presented-task-ids> <ack-out-var> <unread-out-var>
  local state=$1 snapshot=$2 fully_presented=$3 task endpoint ident f offset lines line safe
  local __fm_ack_rows='' __fm_ack_unread='' _FM_STATUS_STAT_BATCH=''
  _fm_status_stat_batch_into "$state" _FM_STATUS_STAT_BATCH
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    safe=false
    case "
$fully_presented
" in *$'\n'"$task"$'\n'*) safe=true ;; esac
    f="$state/$task.status"
    status_presentation_cursor_offset "$f" offset || return 1
    status_new_lines_since_cursor "$f" "$endpoint" lines || {
      [ "$?" -eq 2 ] || return 1
      echo "fm-status: $task.status has unread status past the read limits; its presentation cursor stays at byte $offset and the drain cannot show it" >&2
      __fm_ack_rows+="$task"$'\t'"$offset"$'\t'"$ident"$'\n'
      continue
    }
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "$line" ] || continue
      if status_line_is_unread_surface "$line"; then
        safe=true
        __fm_ack_unread+="$task"$'\t'"$line"$'\n'
      fi
    done <<EOF
$lines
EOF
    if [ "$safe" = false ]; then endpoint=$offset; fi
    __fm_ack_rows+="$task"$'\t'"$endpoint"$'\t'"$ident"$'\n'
  done <<EOF
$snapshot
EOF
  printf -v "$4" '%s' "$__fm_ack_rows"
  printf -v "$5" '%s' "$__fm_ack_unread"
}

status_commit_presentation_snapshot() {  # <state> <snapshot>
  local state=$1 snapshot=$2
  FM_SNAP_IN=$snapshot FM_BACKSTOPS_IN=${STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED:-} python3 -c '
import json, os, sys
rows = []
for ln in os.environ.get("FM_SNAP_IN", "").splitlines():
    if not ln.strip():
        continue
    p = ln.split("\t")
    if len(p) >= 3 and p[1].isdigit():
        rows.append([p[0], int(p[1]), p[2]])
backstops = {}
for ln in os.environ.get("FM_BACKSTOPS_IN", "").splitlines():
    if not ln.strip():
        continue
    p = ln.split("\t")
    if len(p) >= 2 and p[1].isdigit():
        backstops[p[0]] = int(p[1])
print(json.dumps({"rows": rows, "backstops": backstops}))
' | _fm_classify_store status commit-snapshot --state "$state"
}

scan_open_decisions_snapshot() {  # <state> <task-and-endpoint-snapshot>
  local state=$1 snapshot=$2 task endpoint ident f open line
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    f="$state/$task.status"
    open=$(status_open_decisions_incremental "$f" "$endpoint") || {
      [ "$?" -eq 2 ] || return 1
      echo "fm-status: $task.status is past the read limits; its open decisions cannot be shown and it is skipped" >&2
      continue
    }
    [ -n "$open" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$open
EOF
  done <<EOF
$snapshot
EOF
}

# --- Bounded span actionable classifier ------------------------------------

_fm_decision_origin_drop() {  # <origins> <key>
  local origin
  while IFS= read -r origin; do
    case "$origin" in "$2"$'\t'*) ;; *) [ -n "$origin" ] && printf '%s\n' "$origin" ;; esac
  done <<EOF
$1
EOF
}

_fm_status_open_decision_origins() {  # <status-text> <status-file> <kind> <out-var> [<tick-command>]
  local text=$1 f=$2 line open='' after='' key verb note number=0 origins=''
  local resolve held kind tick=${5-}
  kind=$(_fm_status_kind "$f" "${3:-}")
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$tick" ] || "$tick"
    number=$((number + 1))
    _fm_decision_fold_line_into "$open" "$line" "$resolve" "$held" "$kind" after
    [ -n "$after" ] || origins=''
    key=$(_fm_decision_key "$line") || { open=$after; continue; }
    verb=$(status_line_verb "$line")
    note=$(status_line_note "$line")
    case "$verb" in
      needs-decision|blocked)
        if _fm_open_set_has "$after" "$key" \
          && [ "$(_fm_open_set_verb "$after" "$key")" = "$verb" ]; then
          case "$after" in
            "$key"$'\t'"$verb"$'\t'"$note"|*$'\n'"$key"$'\t'"$verb"$'\t'"$note")
              origins=$(_fm_decision_origin_drop "$origins" "$key")
              [ -n "$origins" ] && origins="${origins}"$'\n'
              origins="${origins}${key}"$'\t'"${number}"
              ;;
          esac
        fi
        ;;
      "$resolve"|"$held")
        _fm_open_set_has "$after" "$key" || origins=$(_fm_decision_origin_drop "$origins" "$key")
        ;;
    esac
    open=$after
  done <<STATUS_ORIGIN_SPAN
$text
STATUS_ORIGIN_SPAN
  printf -v "$4" '%s' "$origins"
}

status_span_first_actionable_record() {  # <status-file> <start-offset> [record-var] [needs-decision-var] [tick-command]
  local f=$1 start=${2:-0} output_var=${3-} needs_var=${4-} tick=${5-} size ident cur_ident chunk result
  local line verb key decision_origins='' folded=0 rc=1 failed=0 line_number=0 live_line='' events='' _line _key _fm_span_needs_decision=0
  [ -e "$f" ] || { [ -L "$f" ] && return 2; return 1; }
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 2
  ident=$(_fm_open_decisions_file_ident "$f") || return 2
  size=$(_fm_status_file_size "$f") || return 2
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) return 2 ;; esac
  case "$start" in ''|*[!0-9]*) start=0 ;; esac
  [ "$start" -le "$size" ] || start=0
  if [ "$start" -ge "$size" ]; then
    result="${size}"$'\t'"${ident}"
    if [ -n "$output_var" ]; then
      printf -v "$output_var" '%s' "$result"
      [ -z "$needs_var" ] || printf -v "$needs_var" '%s' 0
    else
      printf '%s' "$result"
    fi
    return 1
  fi
  chunk=$(_fm_status_read_span "$f" "$start" "$((size - start))" 2>/dev/null) || return 2
  cur_ident=$(_fm_open_decisions_file_ident "$f") || return 2
  [ "$cur_ident" = "$ident" ] || return 2
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$tick" ] || "$tick"
    line_number=$((line_number + 1))
    case "$line" in *[![:space:]]*) ;; *) continue ;; esac
    if status_is_captain_held "$line"; then
      _fm_span_needs_decision=1
      continue
    fi
    status_is_captain_relevant "$line" || continue
    verb=$(status_line_verb "$line")
    case "$verb" in
      needs-decision|blocked)
        key=$(_fm_decision_key "$line") || {
          [ -n "$events" ] && events="${events} ; "
          events="${events}${line}"
          [ "$verb" = needs-decision ] && _fm_span_needs_decision=1
          rc=0
          continue
        }
        _fm_decision_key_transition_allowed "$key" "$(status_line_note "$line")" || {
          [ -n "$events" ] && events="${events} ; "
          events="${events}reconciliation-required: ${line}"
          [ "$verb" = needs-decision ] && _fm_span_needs_decision=1
          rc=0
          continue
        }
        if [ "$folded" -eq 0 ]; then
          _fm_status_open_decision_origins "$chunk" "$f" "$(_fm_status_kind "$f")" decision_origins "$tick" || { failed=1; break; }
          folded=1
        fi
        live_line=$(while IFS=$'\t' read -r _key _line; do
          [ "$_key" = "$key" ] && { printf '%s' "$_line"; break; }
        done <<EOF
$decision_origins
EOF
)
        [ -n "$live_line" ] && [ "$line_number" -eq "$live_line" ] || continue
        [ -n "$events" ] && events="${events} ; "
        events="${events}${line}"
        if [ "$verb" = needs-decision ] || { [ "$verb" = blocked ] &&
          _fm_is_pending_reply_escalation "$key" "$(status_line_note "$line")"; }; then
          _fm_span_needs_decision=1
        fi
        rc=0
        ;;
      *)
        [ -n "$events" ] && events="${events} ; "
        events="${events}${line}"
        rc=0
        ;;
    esac
  done <<STATUS_SPAN_CHUNK
$chunk
STATUS_SPAN_CHUNK
  [ "$failed" -eq 0 ] || return 2
  if [ "$rc" -eq 0 ]; then result="${size}"$'\t'"${ident}"$'\t'"${events}"; else result="${size}"$'\t'"${ident}"; fi
  if [ -n "$output_var" ]; then
    printf -v "$output_var" '%s' "$result"
    [ -z "$needs_var" ] || printf -v "$needs_var" '%s' "$_fm_span_needs_decision"
  else
    printf '%s' "$result"
  fi
  return "$rc"
}

status_span_first_actionable() {  # <status-file> <start-offset>
  local record rc rest
  record=$(status_span_first_actionable_record "$1" "${2:-0}")
  rc=$?
  if [ "$rc" -eq 0 ]; then
    rest=${record#*$'\t'}
    printf '%s' "${rest#*$'\t'}"
  fi
  return "$rc"
}

status_span_has_actionable() {  # <status-file> <start-offset>
  status_span_first_actionable_record "$1" "${2:-0}" > /dev/null
}

# --- Open activities, window mapping, and crew-absorb predicates ------------

_fm_activity_publish_keys() {  # <open-set>
  local line key rest
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    key=${line%%$'\t'*}
    rest=${line#*$'\t'}
    [ "$key" = "$_FM_CLASSIFY_KEYLESS_PHASE" ] && key=default
    printf '%s\t%s\n' "$key" "$rest"
  done <<EOF
$1
EOF
}

_fm_status_open_activities_stream() {
  local line verb key note resolve held open='' pause
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  pause=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *[![:space:]]*) ;;
      *) continue ;;
    esac
    verb=$(status_line_verb "$line")
    key=$(_fm_decision_key "$line" "$_FM_CLASSIFY_KEYLESS_PHASE") || continue
    case "$verb" in
      working|"$pause")
        note=$(status_line_note "$line")
        _fm_decision_drop "$open" "$key" open
        [ -n "$open" ] && open="${open}"$'\n'
        open="${open}${key}"$'\t'"${verb}"$'\t'"${note}"$'\n'
        ;;
      done|failed|needs-decision|blocked|"$resolve"|"$held")
        _fm_decision_drop "$open" "$key" open
        [ -n "$open" ] && open="${open}"$'\n'
        ;;
    esac
  done
  _fm_activity_publish_keys "$open"
}

status_open_activities() {  # <status-file-or-dash>
  local f=$1 text rc
  if [ "$f" = - ]; then
    _fm_status_open_activities_stream
    return 0
  fi
  [ -f "$f" ] || return 0
  text=$(fm_status_cat "$f" | _fm_status_lines_with working "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}" \
    'done' failed needs-decision blocked "${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}" \
    "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}"; exit "${PIPESTATUS[0]}") \
    || { rc=$?; [ "$rc" -ne 2 ] || return 2; text=''; }
  _fm_status_open_activities_stream <<EOF
$text
EOF
}

window_to_task() {
  local w=$1 state=${2:-${STATE:-${FM_STATE_OVERRIDE:-}}} meta mw mt t line
  if [ -n "$state" ]; then
    for meta in "$state"/*.meta; do
      [ -e "$meta" ] || continue
      mw=
      mt=
      {
        while IFS= read -r line || [ -n "$line" ]; do
          case "$line" in
            window=*) mw=${line#window=} ;;
            terminal=*) mt=${line#terminal=} ;;
          esac
        done < "$meta"
      } 2>/dev/null
      [ "$mw" = "$w" ] || [ "$mt" = "$w" ] || continue
      t=${meta##*/}
      t=${t%.meta}
      printf '%s' "$t"
      return 0
    done
  fi
  t="${w##*:}"; t="${t#fm-}"; printf '%s' "$t"
}

crew_absorb_class() {  # <id>
  local id=$1 line state src
  [ -n "$id" ] || { printf 'none'; return; }
  line=$("$FM_CREW_STATE_BIN" "$id" 2>/dev/null) || true
  case "$line" in state:*) ;; *) printf 'none'; return ;; esac
  state=${line#state: }; state=${state%% *}
  if [ "$state" = paused ]; then printf 'paused'; return; fi
  if [ "$state" = working ]; then
    src=${line#*source: }; src=${src%% *}
    case "$src" in run-step|pane) printf 'working'; return ;; esac
  fi
  printf 'none'
}

crew_is_provably_working() {  # <id>
  [ "$(crew_absorb_class "$1")" = working ]
}

crew_is_paused() {  # <id>
  [ "$(crew_absorb_class "$1")" = paused ]
}

crew_gate_awaits_human_decision() {  # <id>
  local id=$1 line state src rest part human='' run=''
  [ -n "$id" ] || return 1
  line=$("$FM_CREW_STATE_BIN" "$id" 2>/dev/null) || true
  case "$line" in state:*) ;; *) return 1 ;; esac
  state=${line#state: }; state=${state%% *}
  [ "$state" = parked ] || return 1
  src=${line#*source: }; src=${src%% *}
  [ "$src" = run-step ] || return 1
  rest="$line · "
  while [ -n "$rest" ]; do
    part=${rest%% · *}
    rest=${rest#* · }
    [ "$part" = "$FM_GATE_HUMAN_DECISION" ] && human=1
    case "$part" in "run: "?*) run=${part#run: } ;; esac
  done
  [ -n "$human" ] && [ -n "$run" ] || return 1
  case "$run" in *[[:space:]]*) return 1 ;; esac
  printf '%s\n' "$run"
}

crew_worktree_written_since() {  # <id> <state> <anchor-file-or-epoch>
  local id=$1 state=$2 anchor=$3 wt kind name hit bound rc=0 tmp_anchor=''
  local -a names=() prune=()
  [ -n "$id" ] || return 1
  case "$anchor" in
    '' ) return 1 ;;
    *[!0-9]* )
      [ -f "$anchor" ] || return 1
      ;;
    *)
      tmp_anchor=$(mktemp "${TMPDIR:-/tmp}/fm-wt-anchor.XXXXXX" 2>/dev/null) || return 1
      if ! perl -e 'utime($ARGV[0], $ARGV[0], $ARGV[1]) or exit 1' "$anchor" "$tmp_anchor" 2>/dev/null; then
        rm -f "$tmp_anchor"
        return 1
      fi
      anchor=$tmp_anchor
      ;;
  esac
  wt=$(grep '^worktree=' "$state/$id.meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    [ -z "$tmp_anchor" ] || rm -f "$tmp_anchor"
    return 1
  fi
  kind=$(grep '^kind=' "$state/$id.meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
  if [ "$kind" = secondmate ] || [ -e "$wt/.fm-secondmate-home" ] || [ -L "$wt/.fm-secondmate-home" ]; then
    [ -z "$tmp_anchor" ] || rm -f "$tmp_anchor"
    return 1
  fi
  read -r -a names <<< "$FM_WORKTREE_WRITE_PRUNE"
  for name in ${names[@]+"${names[@]}"}; do
    [ "${#prune[@]}" -eq 0 ] || prune+=( -o )
    prune+=( -name "$name" )
  done
  bound=$FM_WORKTREE_WRITE_TIMEOUT
  case "$bound" in ''|*[!0-9]*|0) bound=10 ;; esac
  if [ "${#prune[@]}" -gt 0 ]; then
    hit=$(fm_run_progress "$bound" find "$wt" -xdev -maxdepth "$FM_WORKTREE_WRITE_MAXDEPTH" \
      \( "${prune[@]}" \) -prune -o -type f -newer "$anchor" -print -quit 2>/dev/null) || rc=$?
  else
    hit=$(fm_run_progress "$bound" find "$wt" -xdev -maxdepth "$FM_WORKTREE_WRITE_MAXDEPTH" \
      -type f -newer "$anchor" -print -quit 2>/dev/null) || rc=$?
  fi
  [ -z "$tmp_anchor" ] || rm -f "$tmp_anchor"
  [ -z "$hit" ] || return 0
  case "$rc" in 124|127) return 2 ;; esac
  return 1
}

_fm_secondmate_status_new_lines_routine() {  # <status-file> <state>
  local f=$1 state=$2 start=0 size chunk line verb
  if command -v fm_wake_signal_seen_size >/dev/null 2>&1; then
    start=$(fm_wake_signal_seen_size "$state" "$f")
  fi
  case "$start" in ''|*[!0-9]*) start=0 ;; esac
  size=$(_fm_status_file_size "$f") || return 1
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  [ "$start" -le "$size" ] || start=0
  [ "$start" -lt "$size" ] || return 0
  chunk=$(_fm_status_read_span "$f" "$start" "$((size - start))") || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *[![:space:]]*) ;; *) continue ;; esac
    case "$line" in *corr=*) return 1 ;; esac
    status_line_verb "$line" verb
    case "$verb" in
      working|"${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}") ;;
      *) return 1 ;;
    esac
  done <<EOF
$chunk
EOF
  return 0
}

signal_crew_provably_working() {  # <file> ...
  local f base dir task seen=""
  for f in "$@"; do
    base=${f##*/}
    dir=${f%/*}
    [ "$dir" != "$f" ] || dir=.
    case "$base" in
      *.status)     task=${base%.status} ;;
      *.turn-ended) task=${base%.turn-ended} ;;
      *)            continue ;;
    esac
    [ -n "$task" ] || continue
    case "$base" in
      *.status)
        if [ "$(grep '^kind=' "$dir/$task.meta" 2>/dev/null | tail -1 | cut -d= -f2-)" = secondmate ]; then
          _fm_secondmate_status_new_lines_routine "$f" "$dir" || return 1
        fi
        ;;
    esac
    case " $seen " in *" $task "*) continue ;; esac
    seen="$seen $task"
    crew_is_provably_working "$task" || return 1
  done
  [ -n "$seen" ] || return 1
  return 0
}

stale_is_terminal() {  # <window> <state>
  local win=$1 state=$2 last
  last=$(last_status_line "$state/$(window_to_task "$win" "$state").status")
  [ -n "$last" ] && status_is_captain_relevant "$last"
}
