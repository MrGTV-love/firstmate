#!/usr/bin/env bash
# Throwaway driver: real bin/fm-spawn.sh, disposable home, fake tmux. Shows a failed: worker frees its place.
WT=$1
set -u
. "$WT/tests/lib.sh"
unset TASKS_AXI_BACKEND || :
SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-capacity-drv)
HAVE_TASKS_AXI=0; command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1
. "$WT/tests/fm-project-capacity-helpers.sh"
show() { local label=$1 rc=0 out; shift; out=$("$@" 2>&1) || rc=$?
  printf '\n### %s\nexit=%s\n%s\n' "$label" "$rc" "$(printf '%s' "$out" | grep -v '^warning\|^skill\|^confinement' | sed "s#$TMP_ROOT#<tmp>#g" | cut -c1-500)"; }
c=$(make_case drvf task-a task-b task-c); home="$c/home"
declare_capacity "$home" "project 1"
echo "config/project-capacity: $(cat "$home/config/project-capacity")"
wa=$(new_worktree "$c" a); wb=$(new_worktree "$c" b)
show '1 spawn task-a (place 1 of 1)' spawn_ship "$c" task-a "$wa"
show '2 spawn task-b while task-a works: must defer' spawn_ship "$c" task-b "$wb"
printf 'failed: no stamp here\n' >> "$home/state/task-a.status"; echo "(task-a now writes: failed)"
show '3 spawn task-b after task-a failed' spawn_ship "$c" task-b "$wb"
echo "task-a.meta still present: $([ -f "$home/state/task-a.meta" ] && echo yes || echo no)"
show '4 spawn task-c: task-b holds the one place' spawn_ship "$c" task-c "$c/unused"
