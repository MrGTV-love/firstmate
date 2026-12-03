#!/usr/bin/env bash
# fm-project-capacity-lib.sh - how many workers a project admits at once on this
# machine, and whether a fresh worker spawn still fits.
#
# A project can depend on a machine-local resource that only a few workers can
# use at the same time: a heavy test suite, a local editor stack, a device.
# Firstmate cannot see which part of a worker's life touches that resource, so
# the captain declares how many workers the project admits on this machine, and
# bin/fm-spawn.sh defers a fresh worker beyond that number instead of launching
# it only to spend full-context turns retrying the resource. A deferred task
# keeps its queued backlog item and is dispatched again when a place frees.
# Without a declaration nothing changes and dispatch stays uncapped
# (AGENTS.md section 7).
#
# This file is the single owner of the declaration format, of what holds a
# place, and of the admission verdict. docs/configuration.md "Project capacity"
# is the operator reference, and bin/fm-spawn.sh owns where the check runs.
#
# Declaration: config/project-capacity in the local root Firstmate home (the home
# bin/fm-wake-lib.sh's fm_firstmate_root_home resolves), so every home on this
# machine reads the same number for the same machine's resources. One line per
# project:
#   <project-name> <capacity>
# <project-name> is the project's registered name, which is the basename of its
# clone directory, and <capacity> is a positive integer of at most six digits.
# The capacity is the last whitespace-separated field, so the name before it may
# contain spaces. Blank lines are ignored. A line is a comment when it is `#`,
# when `#` is followed by whitespace, or when it starts with `#` and its last
# field is not an integer. A project whose name begins with `#` is declared by
# writing that `#` immediately against the rest of the name and ending the line
# with the capacity, for example `#repo 2`. A name that is `#`, or that begins
# with `#` followed by a space, is the same spelling as a comment and cannot be
# declared. Any other shape, a project named twice, or an unreadable file makes
# the whole declaration unreadable, and bin/fm-spawn.sh then refuses every fresh
# ship or scout spawn from this machine's homes rather than guessing which limit
# was meant.
#
# Occupancy: a place is held by every task record, in any local Firstmate home on
# this machine (fm_local_firstmate_state_dirs in bin/fm-wake-lib.sh), that
#   - is not a secondmate, which is a persistent home rather than a worker,
#   - names the same project identity, meaning its project resolves to the same
#     shared project lock path (fm_treehouse_project_lock_path), which is keyed
#     by the project's resolved origin, so workers in any clone of that origin
#     are counted, and
#   - has no recorded PR handoff: the pr= line bin/fm-pr-check.sh records when a
#     worker's PR is ready, after which the worker waits on review or merge and
#     no longer uses local resources. A relaunch keeps pr= for teardown and adds
#     pr_relaunched_gen=, so the relaunched worker holds a place again until
#     bin/fm-pr-check.sh registers its PR anew and drops that marker, and
#   - is not inactive in its status log for the current incarnation: the latest
#     status event (read with the shared status-event reader, so continuation
#     prose and `done corr=<token>:` are understood) written after the record's
#     spawn_status_bytes offset is `done:`, `failed:`, a pre-admission
#     `blocked: slot provisioning|adoption refused before admission`, or a
#     `paused:` whose recorded endpoint is positively dead or missing. A live
#     worker that declares a pause keeps its place. An offset recorded as
#     `unknown` keeps the place. A record without spawn_status_bytes is
#     inactive only when the event carries one well-formed [at=<epoch>], the
#     spawn_gen epoch parses, and the event is strictly newer; anything
#     missing, malformed, repeated, or equal keeps the place. The durable .meta record
#     stays in place, so assigned copies and recovery state are never orphaned.
# A place therefore frees when a PR-based ship records its ready PR, when a
# worker finishes (`done:`/`failed:`), exits while paused, or is refused slot
# provisioning before admission, or when any task is cleaned up and its record
# removed. A relaunch takes the shared project lock whenever the declaration
# caps any project, and classifies the record under it: a record that holds no
# place - or, on the `bin/fm-control.sh <id> relaunch` path that is about to
# stop its running agent, any record whose latest event is `paused:` - is
# counted against capacity before its agent is stopped, and the new incarnation
# claims a place upon publication; an already-counted worker replaces its own
# place. Direct `bin/fm-spawn.sh --relaunch` only re-counts a `paused:` record
# when its recorded endpoint is positively dead or missing (a live endpoint or
# missing `window=` keeps its place).
# The declaration is matched by the spawning clone's directory name, so clones
# of one origin share the cap only when they use that same directory name. A
# clone of that origin under a different directory name finds no declaration
# and is not capped, though its workers still count as holders for a
# same-origin clone that is capped.
# A record whose project directory no longer exists cannot be matched and holds
# no place. Remote homes are never walked, because their workers run on another
# machine.
#
# Race safety: bin/fm-spawn.sh evaluates admission while holding the shared
# project lock and keeps holding it until the new task record is published, so
# two concurrent spawns for one project can never both publish from the same
# count. A spawn on an uncapped project can still publish a holder for a capped
# same-origin clone, so every backend takes that lock whenever the declaration
# caps any project; Orca, which otherwise never takes it, is included. Freeing a
# place needs no lock, because removing a record or adding pr= only ever lowers
# the count.
#
# Requires bin/fm-wake-lib.sh (root home, local homes, project lock path),
# bin/fm-secondmate-registry-lib.sh (which the local-homes walk reads), and
# bin/fm-backend.sh (fm_meta_get, endpoint validation, agent state) to be
# sourced first. No side effects on source.
if ! command -v last_status_line >/dev/null 2>&1; then
  # shellcheck source=bin/fm-status-event-lib.sh
  . "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-status-event-lib.sh"
fi

# Exit status of a spawn deferred because the project is at capacity: the
# sysexits "temporary failure" code, so a caller can tell a deferral that leaves
# the task queued from an ordinary failure.
# shellcheck disable=SC2034 # read by bin/fm-spawn.sh after sourcing.
FM_PROJECT_CAPACITY_DEFER_EXIT=75

# The config directory holding this machine's declaration: the spawning home's
# own <config-dir> when that home is the local root (so an override of it
# applies), otherwise the root home's config/.
fm_project_capacity_config_dir() {  # <spawning-home> <spawning-config-dir>
  local home=$1 config=$2 root home_real
  root=$(fm_firstmate_root_home "$home") || return 1
  home_real=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P) || return 1
  if [ "$root" = "$home_real" ]; then
    printf '%s\n' "$config"
  else
    printf '%s/config\n' "$root"
  fi
}

# Read the declared capacity for one project.
# Sets FM_PROJECT_CAPACITY_FILE to the declaration path, FM_PROJECT_CAPACITY
# to the project's capacity, or to empty when the project declares none, and
# FM_PROJECT_CAPACITY_ANY to 1 when the declaration caps any project at all.
# Returns 1 with FM_PROJECT_CAPACITY_ERROR when the declaration is unreadable.
fm_project_capacity_lookup() {  # <config-dir> <project-name>
  local name=$2 line lineno=0 pname pcap seen='|'
  FM_PROJECT_CAPACITY_FILE="$1/project-capacity"
  FM_PROJECT_CAPACITY=
  FM_PROJECT_CAPACITY_ANY=
  FM_PROJECT_CAPACITY_ERROR=
  if [ ! -e "$FM_PROJECT_CAPACITY_FILE" ] && [ ! -L "$FM_PROJECT_CAPACITY_FILE" ]; then
    return 0
  fi
  if [ ! -f "$FM_PROJECT_CAPACITY_FILE" ] || [ ! -r "$FM_PROJECT_CAPACITY_FILE" ]; then
    FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    # '#' followed by whitespace is always a comment, including one that ends
    # with a number. A line that begins with '#' glued to the rest of a name is
    # a declaration only when its last field is an integer; any other such line
    # stays a comment, so a note does not refuse every spawn.
    case "$line" in
      '' | '#' | '#'[[:space:]]*) continue ;;
      '#'*)
        case "${line##*[[:space:]]}" in
          *[!0-9]*) continue ;;
        esac
        ;;
    esac
    # The capacity is the last field, so the name before it may hold spaces.
    pcap=${line##*[[:space:]]}
    pname=${line%"$pcap"}
    pname=${pname%"${pname##*[![:space:]]}"}
    if [ -z "$pname" ]; then
      FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno is not '<project-name> <capacity>'"
      FM_PROJECT_CAPACITY=
      return 1
    fi
    case "$pcap" in
      '' | *[!0-9]* | 0*)
        FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno gives $pname a capacity that is not a positive integer"
        FM_PROJECT_CAPACITY=
        return 1
        ;;
    esac
    if [ "${#pcap}" -gt 6 ]; then
      FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno gives $pname a capacity longer than six digits"
      FM_PROJECT_CAPACITY=
      return 1
    fi
    case "$seen" in
      *"|$pname|"*)
        FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno names $pname a second time"
        FM_PROJECT_CAPACITY=
        return 1
        ;;
    esac
    seen="$seen$pname|"
    # shellcheck disable=SC2034 # read by sourcing callers.
    [ "$pname" != "$name" ] || FM_PROJECT_CAPACITY=$pcap
  done < "$FM_PROJECT_CAPACITY_FILE"
  # shellcheck disable=SC2034 # read by sourcing callers.
  [ "$seen" = '|' ] || FM_PROJECT_CAPACITY_ANY=1
  return 0
}

# Return 0 when <meta> records a PR handoff that still frees its place: pr= is
# set and no relaunch has reactivated the record since.
fm_project_capacity_record_pr_released() {  # <meta>
  [ -n "$(fm_meta_get "$1" pr)" ] && [ -z "$(fm_meta_get "$1" pr_relaunched_gen)" ]
}

# Return 0 when <meta>'s recorded endpoint is positively dead or missing.
# Every empty, unreadable, unverified, or invalid endpoint returns 1.
fm_project_capacity_record_endpoint_gone() {  # <meta> <id>
  local agent
  [ -n "$(fm_meta_get "$1" window)" ] || return 1
  agent=$(fm_backend_validate_task_endpoint "$1" "$2" 2>/dev/null \
    && fm_backend_agent_state "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET" 2>/dev/null) || return 1
  case "$agent" in
    dead | missing) return 0 ;;
  esac
  return 1
}

# Return 0 when <meta> in <state> holds no active worker place because the
# latest status event of its current incarnation is terminal (`done:`,
# `failed:`), a pre-admission slot refusal, or a `paused:` whose endpoint is
# gone. The read takes at most one tail window (bin/fm-status-cap-lib.sh) of the
# incarnation's bytes, and the legacy stamp is read by the shared [at=] parser,
# so a log too large or a stamp written twice keeps the place. With `relaunch`
# (passed only by bin/fm-control.sh, which stops the live agent before replacing
# it), a `paused:` event triggers a conservative capacity check before the stop.
# Returns 1 when active (no status file, no event for this incarnation, any
# other event, or an incarnation boundary that cannot be proved), and returns 2
# with FM_PROJECT_CAPACITY_ERROR when the status file exists as a symlink or
# cannot be read (fail closed).
fm_project_capacity_record_inactive() {  # <meta> <state> [relaunch]
  local meta=$1 state=$2 id sfile bytes size window start scan last='' spawn_gen spawn_ep at_ep cap_verb
  id=$(basename "$meta" .meta)
  sfile="$state/$id.status"
  if [ ! -e "$sfile" ] && [ ! -L "$sfile" ]; then
    return 1
  fi
  if [ -L "$sfile" ] || [ ! -f "$sfile" ] || [ ! -r "$sfile" ]; then
    FM_PROJECT_CAPACITY_ERROR="task status log $sfile cannot be read"
    return 2
  fi
  bytes=$(fm_meta_get "$meta" spawn_status_bytes)
  if [ -n "$bytes" ]; then
    case "$bytes" in
      *[!0-9]* | 0[0-9]* | ???????????????????*) return 1 ;;
    esac
    _fm_status_file_size "$sfile" size 2>/dev/null || return 1
    size=${size//[[:space:]]/}
    case "$size" in '' | *[!0-9]*) return 1 ;; esac
    [ "$size" -gt "$bytes" ] || return 1
    fm_status_window_bytes window
    start=$bytes
    [ $((size - bytes)) -le "$window" ] || start=$((size - window))
    scan=$(_fm_status_read_span "$sfile" "$start" "$((size - start))" 0 2>/dev/null \
      | { if [ "$start" -gt "$bytes" ]; then tail -n +2; else cat; fi; } \
      | _fm_status_event_candidates | _fm_status_event_scan) || return 1
    last=${scan##*$'\n'}
  else
    last=$(last_status_line "$sfile" 2>/dev/null) || return 1
    spawn_gen=$(fm_meta_get "$meta" spawn_gen)
    case "$spawn_gen" in
      s[0-9]*.*) spawn_ep=${spawn_gen#s}; spawn_ep=${spawn_ep%%.*} ;;
      *) return 1 ;;
    esac
    case "$spawn_ep" in *[!0-9]* | 0[0-9]* | ?????????????*) return 1 ;; esac
    _fm_status_at_epoch "$last" at_ep || return 1
    [ "$at_ep" -gt "$spawn_ep" ] || return 1
  fi
  case "$last" in *:*) ;; *) return 1 ;; esac
  status_line_verb "$last" cap_verb
  case "$cap_verb" in
    done | failed) return 0 ;;
    blocked)
      case "$last" in
        *'slot provisioning refused before admission'* | *'slot adoption refused before admission'*)
          return 0
          ;;
      esac
      ;;
    "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}")
      [ "${3:-}" != relaunch ] || return 0
      fm_project_capacity_record_endpoint_gone "$meta" "$id" && return 0
      ;;
  esac
  return 1
}

# Count the task records holding a place in one project's capacity.
# <project-lock> is fm_treehouse_project_lock_path for the project being
# admitted, and <project-dir> is that project's own directory, which matches
# without recomputing its identity. The local homes come from
# fm_local_firstmate_state_dirs <first-state>. <own-id> is the task being
# admitted; its own record in <first-state> is the one this spawn replaces, so
# it is not counted.
# Sets FM_PROJECT_CAPACITY_OCCUPANTS to the count and
# FM_PROJECT_CAPACITY_OCCUPANT_IDS to a comma-separated list of the holders,
# each outside <first-state> qualified with its home. Returns 1 with
# FM_PROJECT_CAPACITY_ERROR when the local homes cannot be enumerated, or when
# a state directory or task record in them cannot be read, since skipping it
# could undercount the holders.
fm_project_capacity_occupants() {  # <project-lock> <project-dir> <first-state> <own-id>
  local want=$1 own=$2 first=$3 self=$4 state meta kind project lock id label i inact_rc
  local -a cache_dirs cache_locks
  FM_PROJECT_CAPACITY_OCCUPANTS=0
  FM_PROJECT_CAPACITY_OCCUPANT_IDS=
  FM_PROJECT_CAPACITY_ERROR=
  fm_local_firstmate_state_dirs "$first" || {
    FM_PROJECT_CAPACITY_ERROR=$FM_LOCAL_FIRSTMATE_ERROR
    return 1
  }
  cache_dirs=("$own")
  cache_locks=("$want")
  for state in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    if [ -e "$state" ] && { [ ! -d "$state" ] || [ ! -r "$state" ] || [ ! -x "$state" ]; }; then
      FM_PROJECT_CAPACITY_ERROR="local Firstmate state directory $state cannot be read"
      return 1
    fi
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      [ "$meta" != "$first/$self.meta" ] || continue
      [ -r "$meta" ] || {
        # shellcheck disable=SC2034 # read by sourcing callers.
        FM_PROJECT_CAPACITY_ERROR="task record $meta cannot be read"
        return 1
      }
      kind=$(fm_meta_get "$meta" kind)
      [ "$kind" != secondmate ] || continue
      ! fm_project_capacity_record_pr_released "$meta" || continue
      project=$(fm_meta_get "$meta" project)
      [ -n "$project" ] || continue
      lock=
      i=0
      while [ "$i" -lt "${#cache_dirs[@]}" ]; do
        if [ "${cache_dirs[$i]}" = "$project" ]; then
          lock=${cache_locks[$i]}
          break
        fi
        i=$((i + 1))
      done
      if [ "$i" -ge "${#cache_dirs[@]}" ]; then
        lock=$(fm_treehouse_project_lock_path "$project" 2>/dev/null) || lock=
        cache_dirs+=("$project")
        cache_locks+=("$lock")
      fi
      [ -n "$lock" ] && [ "$lock" = "$want" ] || continue
      inact_rc=0
      fm_project_capacity_record_inactive "$meta" "$state" || inact_rc=$?
      [ "$inact_rc" -ne 2 ] || return 1
      [ "$inact_rc" -ne 0 ] || continue
      id=$(basename "$meta" .meta)
      label=$id
      [ "$state" = "$first" ] || label="$id in $(dirname "$state")"
      FM_PROJECT_CAPACITY_OCCUPANTS=$((FM_PROJECT_CAPACITY_OCCUPANTS + 1))
      FM_PROJECT_CAPACITY_OCCUPANT_IDS="${FM_PROJECT_CAPACITY_OCCUPANT_IDS:+$FM_PROJECT_CAPACITY_OCCUPANT_IDS, }$label"
    done
  done
  return 0
}
