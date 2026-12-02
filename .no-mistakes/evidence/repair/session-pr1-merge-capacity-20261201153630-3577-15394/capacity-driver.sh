#!/usr/bin/env bash
# Throwaway driver: runs the real bin/fm-spawn.sh in a disposable home with a fake tmux,
# and prints real exit codes and output.
WT=$1
set -u
. "$WT/tests/lib.sh"
unset TASKS_AXI_BACKEND || :
SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-capacity-drv)
HAVE_TASKS_AXI=0; command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1
. "$WT/tests/fm-project-capacity-helpers.sh"
eval "$(sed -n '/^install_endpoint_tmux() {/,/^}/p' "$WT/tests/fm-project-capacity-live-occupancy.test.sh")"
show() { # <label> <cmd...>
  local label=$1 rc=0 out; shift
  out=$("$@" 2>&1) || rc=$?
  printf '\n### %s\nexit=%s\n%s\n' "$label" "$rc" "$(printf '%s' "$out" | sed "s#$TMP_ROOT#<tmp>#g" | cut -c1-500)"
}
c=$(make_case drv task-a task-b task-paused task-after task-new); home="$c/home"
declare_capacity "$home" "project 2"
echo "config/project-capacity: $(cat "$home/config/project-capacity")"
wa=$(new_worktree "$c" a); wb=$(new_worktree "$c" b); wp=$(new_worktree "$c" p)
show '1 spawn task-paused (place 1 of 2)' spawn_ship "$c" task-paused "$wp"
printf 'paused [at=1999999999]: parked waiting on dependency\n' >> "$home/state/task-paused.status"
echo "(task-paused now writes: paused)"
install_endpoint_tmux "$c"
printf 'fm-task-paused\n' > "$c/tmux-windows"; printf 'codex\n' > "$c/tmux-command"
show '2 spawn task-a (place 2 of 2; paused agent STILL RUNS, so it keeps its place)' spawn_ship "$c" task-a "$wa"
show '3 ADVERSARIAL spawn task-b while paused agent still runs: must defer' spawn_ship "$c" task-b "$wb"
printf 'zsh\n' > "$c/tmux-command"; echo "(paused agent exits; pane is an idle shell)"
show '4 spawn task-b again: the dead paused worker freed its place' spawn_ship "$c" task-b "$wb"
printf 'fm-task-paused\nfm-task-a\nfm-task-b\n' > "$c/tmux-windows"
before=$(call_count "$c")
show '5 relaunch task-paused while task-a and task-b hold both places: must defer 75' run_spawn "$c" "$home" "$wp" task-paused --relaunch --harness codex
echo "tmux kill/respawn calls made during the deferred relaunch: $(tail -n +$((before+1)) "$c/calls.log" | grep -c 'kill\|respawn\|send-keys')"
show '6 relaunch ACTIVE task-a at full capacity: keeps its own place' run_spawn "$c" "$home" "$wa" task-a --relaunch --harness codex
printf 'done [at=1999999999]: finished\n' >> "$home/state/task-b.status"; echo "(task-b now writes: done)"
show '7 relaunch task-paused after task-b is done' run_spawn "$c" "$home" "$wp" task-paused --relaunch --harness codex
echo "task-b.meta still present: $([ -f "$home/state/task-b.meta" ] && echo yes || echo no)"
echo "task-paused.meta relaunch fields: $(grep -E '^(spawn_gen|spawn_status_bytes|relaunched_gen)=' "$home/state/task-paused.meta" | tr '\n' ' ')"
show '8 spawn task-after: task-a and relaunched task-paused hold both places' spawn_ship "$c" task-after "$c/unused2"
rm -f "$home/state/task-b.status"; ln -s /etc/passwd "$home/state/task-b.status"; echo "(ADVERSARIAL: task-b status log replaced by a symlink)"
show '9 spawn task-new with a symlinked status log in the project: must refuse' spawn_ship "$c" task-new "$c/unused3"
