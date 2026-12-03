#!/usr/bin/env bash
# Compatibility predicate adapters for bin/fm-slot-provision-lib.sh and
# bin/fm-teardown-nested-lib.sh backed by bin/fm_copy_custody.py.
# Compatible with stock macOS Bash 3.2 (no associative arrays or mapfile).

# shellcheck disable=SC2034 # Globals consumed by slot-provision and teardown-nested libraries.
_FM_TASK_COPY_COMPAT_DIR=${BASH_SOURCE[0]%/*}
[ "$_FM_TASK_COPY_COMPAT_DIR" != "${BASH_SOURCE[0]}" ] || _FM_TASK_COPY_COMPAT_DIR=.
FM_TASK_COPY_COMPAT_CUSTODY="$_FM_TASK_COPY_COMPAT_DIR/fm_copy_custody.py"

FM_TASK_COPY_REASON=${FM_TASK_COPY_REASON:-}
FM_TASK_COPY_HEAD=${FM_TASK_COPY_HEAD:-}
FM_TASK_COPY_ANCHOR=${FM_TASK_COPY_ANCHOR:-}
FM_TASK_COPY_DIRTY=${FM_TASK_COPY_DIRTY:-}
FM_TASK_COPY_STABLE=${FM_TASK_COPY_STABLE:-}
FM_TASK_COPY_OTHER_ID=${FM_TASK_COPY_OTHER_ID:-}
FM_TASK_COPY_OTHER_FIELD=${FM_TASK_COPY_OTHER_FIELD:-}
FM_TASK_COPY_NESTED=${FM_TASK_COPY_NESTED:-}
FM_TASK_COPY_UNREADABLE_PATH=${FM_TASK_COPY_UNREADABLE_PATH:-}
FM_TASK_COPY_SCAN_LIMIT_SECS=${FM_TASK_COPY_SCAN_LIMIT_SECS:-0}
FM_TASK_COPY_RELEASED_PRIOR_RETIRING=${FM_TASK_COPY_RELEASED_PRIOR_RETIRING:-}
FM_TREEHOUSE_SLOT_OWNER=${FM_TREEHOUSE_SLOT_OWNER:-}
FM_TREEHOUSE_SLOT_OWNER_ID=${FM_TREEHOUSE_SLOT_OWNER_ID:-}
FM_TREEHOUSE_SLOT_OWNER_HOME=${FM_TREEHOUSE_SLOT_OWNER_HOME:-}
FM_TASK_COPY_SLOT_LEASE_SAME_HOME=${FM_TASK_COPY_SLOT_LEASE_SAME_HOME:-0}

declare -F fm_task_copy_canonical_dir >/dev/null 2>&1 || fm_task_copy_canonical_dir() {  # <path>
  local target=$1
  [ -n "$target" ] && [ -d "$target" ] || return 1
  ( cd "$target" && pwd -P )
}

declare -F fm_task_copy_paths_overlap >/dev/null 2>&1 || fm_task_copy_paths_overlap() {  # <canonical-a> <canonical-b>
  local a=$1 b=$2
  [ -n "$a" ] && [ -n "$b" ] || return 1
  [ "$a" = "$b" ] && return 0
  case "$a" in "$b"/*) return 0 ;; esac
  case "$b" in "$a"/*) return 0 ;; esac
  [ "$a" = / ] || [ "$b" = / ]
}

declare -F fm_task_copy_default_branch >/dev/null 2>&1 || fm_task_copy_default_branch() {  # <project>
  python3 -I "$FM_TASK_COPY_COMPAT_CUSTODY" default-branch --repo "$1"
}

declare -F fm_task_copy_isolated >/dev/null 2>&1 || fm_task_copy_isolated() {  # <copy> <project>
  local out
  FM_TASK_COPY_REASON=
  if out=$(python3 -I "$FM_TASK_COPY_COMPAT_CUSTODY" isolated-check --project "$2" --worktree "$1" 2>&1); then
    return 0
  fi
  FM_TASK_COPY_REASON=${out:-worktree is not isolated from project}
  return 1
}

declare -F fm_treehouse_pool_slot >/dev/null 2>&1 || fm_treehouse_pool_slot() {  # <project> <path>
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 1
  python3 -I "$FM_TASK_COPY_COMPAT_CUSTODY" pool-slot-check --project "$1" --worktree "$2" >/dev/null 2>&1
}

declare -F fm_task_copy_enclosing_pool_slot >/dev/null 2>&1 || fm_task_copy_enclosing_pool_slot() {  # <project> <canonical-path>
  local project=$1 dir=${2%/*}
  while [ -n "$dir" ]; do
    if [ -f "${dir%/*/*}/treehouse-state.json" ] \
      && python3 -I "$FM_TASK_COPY_COMPAT_CUSTODY" pool-slot-check --project "$project" --worktree "$dir" >/dev/null 2>&1; then
      printf '%s\n' "$dir"
      return 0
    fi
    case "$dir" in
      */*) dir=${dir%/*} ;;
      *) dir= ;;
    esac
  done
  return 1
}

declare -F fm_task_copy_launcher_state >/dev/null 2>&1 || fm_task_copy_launcher_state() {  # <pid>
  python3 -I "$FM_TASK_COPY_COMPAT_CUSTODY" launcher-state --pid "$1"
}

declare -F fm_task_copy_other_record >/dev/null 2>&1 || fm_task_copy_other_record() {  # <record-meta> <record-state> <path> [<skip-meta>...]
  local record_meta=$1 record_state=$2 path=$3 out rc=0 skip
  local -a args=(other-record --state-dir "$record_state" --copy "$path" --record-meta "$record_meta")
  shift 3
  FM_TASK_COPY_OTHER_ID=
  FM_TASK_COPY_OTHER_FIELD=
  [ -z "${FM_HOME:-}" ] || args+=(--home "$FM_HOME")
  [ "${FM_TASK_COPY_SCAN_LIMIT_SECS:-0}" = 0 ] || args+=(--scan-limit "$FM_TASK_COPY_SCAN_LIMIT_SECS")
  [ -z "${FM_TASK_COPY_RELEASED_PRIOR_RETIRING:-}" ] || args+=(--released-prior-retiring "$FM_TASK_COPY_RELEASED_PRIOR_RETIRING")
  for skip in "$@"; do
    args+=(--skip "$skip")
  done
  out=$(python3 -I "$FM_TASK_COPY_COMPAT_CUSTODY" "${args[@]}") || rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
    FM_TASK_COPY_OTHER_ID=${out%%$'\t'*}
    FM_TASK_COPY_OTHER_FIELD=${out#*$'\t'}
  fi
  return "$rc"
}

declare -F fm_task_copy_read_registered_nested >/dev/null 2>&1 || fm_task_copy_read_registered_nested() {  # <canonical-clone>
  local out rc=0
  FM_TASK_COPY_NESTED=
  FM_TASK_COPY_UNREADABLE_PATH=
  out=$(python3 -I "$FM_TASK_COPY_COMPAT_CUSTODY" list-nested --clone "$1" --report-unreadable) || rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$out" in
      UNREADABLE:*.)
        FM_TASK_COPY_UNREADABLE_PATH=${out#UNREADABLE:}
        FM_TASK_COPY_UNREADABLE_PATH=${FM_TASK_COPY_UNREADABLE_PATH%.}
        ;;
    esac
    return 1
  fi
  FM_TASK_COPY_NESTED=$out
  return 0
}

declare -F fm_task_copy_unreadable_list_text >/dev/null 2>&1 || fm_task_copy_unreadable_list_text() {  # <subject>
  local subject=$1
  if [ -n "${FM_TASK_COPY_UNREADABLE_PATH:-}" ]; then
    printf '%s worktree registration %s cannot be read' "$subject" "$FM_TASK_COPY_UNREADABLE_PATH"
  else
    printf '%s worktree registrations cannot be read' "$subject"
  fi
}

declare -F fm_task_copy_preserve >/dev/null 2>&1 || fm_task_copy_preserve() {  # <project> <task> <copy> <write> [<nested-copy>...]
  local project=$1 task=$2 copy=$3 write=$4 top status ref short current line path exempt nested
  local -a nested_list=()
  shift 4
  FM_TASK_COPY_HEAD=
  FM_TASK_COPY_ANCHOR=
  FM_TASK_COPY_DIRTY=
  FM_TASK_COPY_STABLE=
  FM_TASK_COPY_REASON=
  for nested in "$@"; do
    nested_list+=("$nested")
  done
  top=$(git -C "$copy" rev-parse --show-toplevel 2>/dev/null) \
    && top=$(fm_task_copy_canonical_dir "$top") && [ "$top" = "$copy" ] || {
    FM_TASK_COPY_STABLE='copy-worktree-root'
    FM_TASK_COPY_REASON="is not a Git worktree root, so its contents cannot be proved preserved"
    return 1
  }
  status=$(git -C "$copy" status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null) || {
    FM_TASK_COPY_REASON="cannot be inspected for uncommitted changes"
    return 1
  }
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      '?? '*)
        path=${line#'?? '}
        case "$path" in .claude|.claude/*) continue ;; esac
        exempt=0
        for nested in "${nested_list[@]+"${nested_list[@]}"}"; do
          case "$copy/$path" in
            "$nested"|"$nested"/*) exempt=1; break ;;
          esac
        done
        [ "$exempt" -eq 0 ] || continue
        ;;
    esac
    FM_TASK_COPY_DIRTY+="$line"$'\n'
  done <<EOF
$status
EOF
  FM_TASK_COPY_DIRTY=${FM_TASK_COPY_DIRTY%$'\n'}
  if [ -n "$FM_TASK_COPY_DIRTY" ]; then
    FM_TASK_COPY_REASON="has uncommitted or untracked-unignored changes"
    return 1
  fi
  FM_TASK_COPY_HEAD=$(git -C "$copy" rev-parse --verify --quiet 'HEAD^{commit}') || {
    FM_TASK_COPY_STABLE='copy-head-resolved'
    FM_TASK_COPY_REASON="has a HEAD that cannot be resolved"
    return 1
  }
  while IFS= read -r ref; do
    short=${ref#"refs/fm/anchor/$task-"}
    case "$short" in ''|*[!0-9a-f]*) continue ;; esac
    case "$FM_TASK_COPY_HEAD" in
      "$short"*)
        FM_TASK_COPY_ANCHOR=$ref
        return 0
        ;;
    esac
  done < <(git -C "$project" for-each-ref --points-at "$FM_TASK_COPY_HEAD" --format='%(refname)' "refs/fm/anchor/$task-*" 2>/dev/null)
  short=$(git -C "$copy" rev-parse --short=12 "$FM_TASK_COPY_HEAD" 2>/dev/null) || return 1
  ref="refs/fm/anchor/$task-$short"
  current=$(git -C "$project" rev-parse --verify --quiet "$ref^{commit}" 2>/dev/null || true)
  if [ -n "$current" ]; then
    if [ "$current" = "$FM_TASK_COPY_HEAD" ]; then
      FM_TASK_COPY_ANCHOR=$ref
      return 0
    fi
    FM_TASK_COPY_STABLE='copy-anchor-commit'
    FM_TASK_COPY_REASON="preservation anchor $ref already points to $current, not $FM_TASK_COPY_HEAD"
    return 1
  fi
  if [ "$write" = 1 ]; then
    git -C "$project" update-ref "$ref" "$FM_TASK_COPY_HEAD" "" >/dev/null 2>&1 || {
      FM_TASK_COPY_REASON="could not write preservation anchor $ref"
      return 1
    }
    FM_TASK_COPY_ANCHOR=$ref
  fi
  return 0
}

declare -F fm_task_copy_slot_lease_state >/dev/null 2>&1 || fm_task_copy_slot_lease_state() {  # <project> <slot> <task-id>
  local project=$1 slot=$2 task_id=$3 out fields state_val owner_id owner_home same_home
  local -a args=(pool-slot-check --project "$project" --worktree "$slot" --task "$task_id" --json)
  FM_TREEHOUSE_SLOT_OWNER=unsafe
  FM_TREEHOUSE_SLOT_OWNER_ID=
  FM_TREEHOUSE_SLOT_OWNER_HOME=
  FM_TASK_COPY_SLOT_LEASE_SAME_HOME=0
  [ -z "${FM_HOME:-}" ] || args+=(--home "$FM_HOME")
  out=$(python3 -I "$FM_TASK_COPY_COMPAT_CUSTODY" "${args[@]}" 2>/dev/null) || {
    [ -n "$out" ] || return 0
  }
  fields=$(PYTHONDONTWRITEBYTECODE=1 python3 -I - "$task_id" "$out" <<'PY'
import json, sys
tid, raw = sys.argv[1], sys.argv[2]
try:
    d = json.loads(raw)
except ValueError:
    print(":unsafe\n:\n:\n:0")
    sys.exit(0)
st = str(d.get("state") or "")
own = str(d.get("ownership") or "")
ot = d.get("owner_task") or ""
oh = d.get("owner_home") or ""
if st in ("corrupt", "escaped", "relative", "conflicting", "recovered") or (own == "unverified" and not ot):
    cls = "unsafe"
elif not ot:
    cls = "absent"
elif ot == tid:
    cls = "mine"
else:
    cls = "other"
same = "1" if own == "this-home" else "0"
for v in (cls, str(ot), str(oh), same):
    print(":" + v.replace("\r", " ").replace("\n", " "))
PY
  ) || return 0
  {
    IFS= read -r state_val
    IFS= read -r owner_id
    IFS= read -r owner_home
    IFS= read -r same_home
  } <<EOF
$fields
EOF
  FM_TREEHOUSE_SLOT_OWNER=${state_val#:}
  FM_TREEHOUSE_SLOT_OWNER_ID=${owner_id#:}
  FM_TREEHOUSE_SLOT_OWNER_HOME=${owner_home#:}
  FM_TASK_COPY_SLOT_LEASE_SAME_HOME=${same_home#:}
  return 0
}

declare -F fm_task_copy_slot_lease_home_is_this_home >/dev/null 2>&1 || fm_task_copy_slot_lease_home_is_this_home() {
  [ "${FM_TASK_COPY_SLOT_LEASE_SAME_HOME:-0}" = 1 ]
}
