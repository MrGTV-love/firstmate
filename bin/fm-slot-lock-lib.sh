#!/usr/bin/env bash
# shellcheck shell=bash
# fm-slot-lock-lib.sh - Treehouse slot ownership, project lock paths,
# teardown-return-pending markers, and local Firstmate home enumeration.
#
# Depends only on bin/fm-lock-core-lib.sh, bin/fm-secondmate-parent-lib.sh,
# and bin/fm-secondmate-registry-lib.sh so spawn/teardown/slot callers never
# load the wake-queue or status subsystems.

if [ "${_FM_SLOT_LOCK_LOADED:-0}" = 1 ]; then
  return 0
fi
_FM_SLOT_LOCK_LOADED=1

_FM_SLOT_LOCK_DIR=${BASH_SOURCE[0]%/*}
[ "$_FM_SLOT_LOCK_DIR" != "${BASH_SOURCE[0]}" ] || _FM_SLOT_LOCK_DIR=.
_FM_SLOT_LOCK_DIR=$(cd -- "${_FM_SLOT_LOCK_DIR:-/}" 2>/dev/null && pwd -P)
_FM_SLOT_LOCK_ROOT=$(cd -- "$_FM_SLOT_LOCK_DIR/.." 2>/dev/null && pwd -P)

command -v fm_lock_try_acquire >/dev/null 2>&1 || {
  # shellcheck source=bin/fm-lock-core-lib.sh
  . "$_FM_SLOT_LOCK_DIR/fm-lock-core-lib.sh"
}
command -v fm_firstmate_root_home >/dev/null 2>&1 || {
  # shellcheck source=bin/fm-secondmate-parent-lib.sh
  . "$_FM_SLOT_LOCK_DIR/fm-secondmate-parent-lib.sh"
}

: "${FM_LOCAL_FIRSTMATE_ERROR:=}"
: "${FM_TREEHOUSE_SLOT_OWNER:=absent}"
: "${FM_TREEHOUSE_SLOT_OWNER_ID:=}"
: "${FM_TREEHOUSE_SLOT_OWNER_HOME:=}"
FM_LOCAL_FIRSTMATE_STATES=()
FM_LOCAL_FIRSTMATE_SKIPPED=()

_fm_slot_effective_home() {
  printf '%s' "${FM_HOME:-${FM_ROOT_OVERRIDE:-${FM_ROOT:-$_FM_SLOT_LOCK_ROOT}}}"
}

fm_local_firstmate_unproved() {  # <tolerant|''> <what>
  if [ "$1" = tolerant ]; then
    FM_LOCAL_FIRSTMATE_SKIPPED+=("$2")
    return 0
  fi
  # shellcheck disable=SC2034 # Read by sourcing callers after fm_local_firstmate_state_dirs returns.
  FM_LOCAL_FIRSTMATE_ERROR=$2
  return 1
}

fm_local_firstmate_state_dirs() {  # <first-state> [tolerant]
  local first=$1 tolerant=${2:-} root home reg line child known existing i=0
  local -a homes=()
  FM_LOCAL_FIRSTMATE_STATES=("$first")
  FM_LOCAL_FIRSTMATE_ERROR=
  FM_LOCAL_FIRSTMATE_SKIPPED=()
  command -v secondmate_registry_parse_line >/dev/null 2>&1 || {
    # shellcheck source=bin/fm-secondmate-registry-lib.sh
    . "$_FM_SLOT_LOCK_DIR/fm-secondmate-registry-lib.sh"
  }
  root=$(fm_firstmate_root_home "$(_fm_slot_effective_home)") || {
    fm_local_firstmate_unproved "$tolerant" "cannot resolve the root Firstmate home"
    return
  }
  homes=("$root")
  while [ "$i" -lt "${#homes[@]}" ]; do
    home=${homes[$i]}
    i=$((i + 1))
    known=0
    for existing in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
      if [ "$existing" = "$home/state" ] || [ "$existing" -ef "$home/state" ]; then
        known=1
      fi
    done
    [ "$known" = 1 ] || FM_LOCAL_FIRSTMATE_STATES+=("$home/state")
    reg="$home/data/secondmates.md"
    [ ! -e "$reg" ] && [ ! -L "$reg" ] && continue
    [ -f "$reg" ] && [ ! -L "$reg" ] || {
      fm_local_firstmate_unproved "$tolerant" "local Firstmate registry is unsafe at $reg" || return 1
      continue
    }
    if ! cat "$reg" >/dev/null 2>&1; then
      fm_local_firstmate_unproved "$tolerant" "local Firstmate registry cannot be read at $reg" || return 1
      continue
    fi
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "- "*)
          secondmate_registry_parse_line "$line" || {
            fm_local_firstmate_unproved "$tolerant" "malformed local Firstmate registry entry in $reg" || return 1
            continue
          }
          [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
          child=$([ -d "$SECONDMATE_REGISTRY_HOME" ] &&
            CDPATH='' cd -- "$SECONDMATE_REGISTRY_HOME" 2>/dev/null && pwd -P) || {
            fm_local_firstmate_unproved "$tolerant" "registered local Firstmate home is unavailable: $SECONDMATE_REGISTRY_HOME" || return 1
            continue
          }
          known=0
          for existing in "${homes[@]}"; do
            [ "$existing" != "$child" ] || known=1
          done
          [ "$known" = 1 ] || homes+=("$child")
          ;;
      esac
    done < "$reg" || {
      fm_local_firstmate_unproved "$tolerant" "local Firstmate registry cannot be read at $reg" || return 1
    }
  done
}

fm_treehouse_project_lock_path() {  # <project-dir>
  local project=$1 root origin identity hash top
  [ -d "$project" ] || return 1
  root=$(fm_firstmate_root_home "$(_fm_slot_effective_home)") || return 1
  origin=$(git -C "$project" remote get-url origin 2>/dev/null || true)
  if [ -n "$origin" ]; then
    case "$origin" in
      /*) [ ! -d "$origin" ] || origin=$(CDPATH='' cd -- "$origin" 2>/dev/null && pwd -P) || return 1 ;;
      *://*|*:* ) ;;
      *) [ ! -d "$project/$origin" ] || origin=$(CDPATH='' cd -- "$project/$origin" 2>/dev/null && pwd -P) || return 1 ;;
    esac
    identity=$origin
  else
    top=$(git -C "$project" rev-parse --show-toplevel 2>/dev/null) || return 1
    top=$(CDPATH='' cd -- "$top" 2>/dev/null && pwd -P) || return 1
    identity=$top
  fi
  # Hash outside the repo so CWD/object-format differences cannot rename the shared lock.
  hash=$(printf '%s' "$identity" | ( cd / && git hash-object --stdin ) 2>/dev/null) || return 1
  [ -d "$root/state" ] || return 1
  printf '%s/.treehouse-project-%s.lock\n' "$root/state" "$hash"
}

fm_treehouse_pool_slot() {  # <project-dir> <worktree>
  local project=$1 worktree=$2 slot pool state project_common slot_common
  [ -d "$project" ] && [ -d "$worktree" ] || return 1
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  pool=$(dirname "$(dirname "$slot")")
  state="$pool/treehouse-state.json"
  [ -f "$state" ] && [ ! -L "$state" ] || return 1
  project_common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  slot_common=$(git -C "$slot" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  project_common=$(CDPATH='' cd -- "$project_common" 2>/dev/null && pwd -P) || return 1
  slot_common=$(CDPATH='' cd -- "$slot_common" 2>/dev/null && pwd -P) || return 1
  [ "$project_common" = "$slot_common" ]
}

fm_treehouse_slot_owner_marker() {  # <worktree>
  local worktree=$1 slot
  if [ ! -e "$worktree" ] && [ ! -L "$worktree" ]; then
    slot=$(CDPATH='' cd -- "$(dirname "$worktree")" 2>/dev/null && pwd -P) || return 1
    printf '%s/.fm-slot-owner\n' "$slot"
    return 0
  fi
  slot=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || return 1
  printf '%s/.fm-slot-owner\n' "$(dirname "$slot")"
}

fm_treehouse_slot_owner_claim() {  # <worktree> <task-id> <home> [private-dir]
  local worktree=$1 id=$2 home=$3 private=${4:-} marker tmp
  [ -n "$id" ] || return 1
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 1
  if { [ -e "$marker" ] || [ -L "$marker" ]; } \
     && { [ ! -f "$marker" ] || [ -L "$marker" ]; }; then
    return 1
  fi
  if [ -n "$private" ]; then
    tmp="$private/slot-owner-claim"
  else
    tmp="$marker.tmp.${BASHPID:-$$}"
  fi
  rm -f "$tmp" || return 1
  {
    printf 'task=%s\n' "$id"
    printf 'home=%s\n' "$home"
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$marker" 2>/dev/null || { rm -f "$tmp"; return 1; }
}

fm_treehouse_slot_owner_state() {  # <worktree> <task-id>
  local worktree=$1 id=$2 marker line owner_id='' owner_home=''
  FM_TREEHOUSE_SLOT_OWNER=unsafe
  FM_TREEHOUSE_SLOT_OWNER_ID=
  FM_TREEHOUSE_SLOT_OWNER_HOME=
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  if [ ! -e "$marker" ] && [ ! -L "$marker" ]; then
    FM_TREEHOUSE_SLOT_OWNER=absent
    return 0
  fi
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      task=*) owner_id=${line#task=} ;;
      home=*) owner_home=${line#home=} ;;
    esac
  done < "$marker" || return 0
  [ -n "$owner_id" ] || return 0
  # shellcheck disable=SC2034 # Output globals read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_ID=$owner_id
  # shellcheck disable=SC2034 # Output globals read by the sourcing caller.
  FM_TREEHOUSE_SLOT_OWNER_HOME=$owner_home
  if [ "$owner_id" = "$id" ]; then
    FM_TREEHOUSE_SLOT_OWNER=mine
  else
    FM_TREEHOUSE_SLOT_OWNER=other
  fi
}

fm_treehouse_slot_claim_home_is_this_home() {
  local owner_home this_home
  [ -n "$FM_TREEHOUSE_SLOT_OWNER_HOME" ] || return 1
  owner_home=$(cd "$FM_TREEHOUSE_SLOT_OWNER_HOME" 2>/dev/null && pwd -P) || return 1
  this_home=$(cd "$(_fm_slot_effective_home)" 2>/dev/null && pwd -P) || return 1
  [ "$owner_home" = "$this_home" ]
}

fm_teardown_return_pending_gen() {  # <file>
  local line value=
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in spawn_gen=*) value=${line#spawn_gen=} ;; esac
  done < "$1" || return 1
  printf '%s' "$value"
}

fm_teardown_return_pending() {  # <state-dir> <id>
  local marker="$1/$2.teardown-return-pending" meta="$1/$2.meta" marked current
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  [ ! -L "$marker" ] || return 0
  [ -f "$marker" ] || return 1
  marked=$(fm_teardown_return_pending_gen "$marker") || return 1
  current=$(fm_teardown_return_pending_gen "$meta") || return 1
  [ "$marked" = "$current" ]
}

fm_treehouse_slot_owner_release() {  # <worktree> <task-id>
  local worktree=$1 id=$2 marker
  fm_treehouse_slot_owner_state "$worktree" "$id"
  [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || return 0
  marker=$(fm_treehouse_slot_owner_marker "$worktree") || return 0
  rm -f "$marker" 2>/dev/null || true
}
