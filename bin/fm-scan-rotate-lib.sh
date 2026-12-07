#!/usr/bin/env bash
# fm-scan-rotate-lib.sh - functions only: resumable rotation for bounded scans.
# A scan that spends a budget before it reaches every task records the last task
# it served in a cursor file; the next scan starts after that id, so one stuck
# task never starves the tasks behind it. Used by the idle reap, the janitor
# sweep and the away-mode return brief.

# Set FM_SCAN_ROTATED to <id...> in sorted order, starting at the first id
# after the one <cursor-file> names (which need not still exist), so a scan
# resumes where the last one stopped even when that task has been removed.
fm_scan_rotate() {  # <cursor-file> <id...>
  local cursor=$1 last='' id a real seen=0
  local -a head=() tail=()
  shift
  if [ -f "$cursor" ] && [ ! -L "$cursor" ]; then
    { IFS= read -r last < "$cursor"; } 2>/dev/null || last=
  fi
  FM_SCAN_ROTATED=()
  [ "$#" -gt 0 ] || return 0
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    real=0
    for a in "$@"; do
      [ "$a" != "$id" ] || real=1
    done
    if [ "$seen" = 1 ]; then
      [ "$real" = 0 ] || tail+=("$id")
    else
      [ "$real" = 0 ] || head+=("$id")
      [ "$id" != "$last" ] || seen=1
    fi
  done <<EOF
$(printf '%s\n' "$@" ${last:+"$last"} | LC_ALL=C sort -u)
EOF
  # shellcheck disable=SC2034 # read by sourcing callers
FM_SCAN_ROTATED=(${tail[@]+"${tail[@]}"} ${head[@]+"${head[@]}"})
}

fm_scan_cursor_write() {  # <cursor-file> <id>
  mkdir -p "${1%/*}" 2>/dev/null || return 0
  { printf '%s\n' "$2" > "$1.$$" && mv -f -- "$1.$$" "$1"; } 2>/dev/null || true
}
