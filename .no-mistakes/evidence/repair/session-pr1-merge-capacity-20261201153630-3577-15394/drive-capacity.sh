#!/usr/bin/env bash
# Throwaway live driver: runs the real bin/fm-spawn.sh against disposable
# homes. Only tmux and treehouse are stubs. Usage: drive-capacity.sh <worktree>
W=$1
SRC=$(mktemp -d "${TMPDIR:-/tmp}/fm-drive-cap.XXXXXX")
sed -e '/^test_inactive_status_records_free_capacity_without_removing_meta$/,$d' \
    -e "s#\$(dirname \"\${BASH_SOURCE\[0\]}\")#$W/tests#g" \
    "$W/tests/fm-project-capacity-live-occupancy.test.sh" > "$SRC/funcs.sh"
# shellcheck disable=SC1090
. "$SRC/funcs.sh"
say() { printf '%s\n' "$*"; }
try() {  # <label> <cmd...>
  local label=$1 out rc=0; shift
  out=$("$@") || rc=$?
  printf -- '--- %s\n    exit code: %s\n' "$label" "$rc"
  printf '%s\n' "$out" | grep -E 'deferred|spawned|refus|error|not relaunched|relaunch' | sed 's/^/    output: /' | cut -c1-600
}
metas() { printf '    .meta records still present: %s\n' "$(cd "$1/state" && ls *.meta | tr '\n' ' ')"; }

say "== C1: cap 2. One active worker. Inactive: done, failed, paused (agent gone), slot-refused."
c=$(make_case c1 task-fresh task-over); h="$c/home"; declare_capacity "$h" "project 2"
write_live "$h" active-a "$c/project" "spawn_gen=s1700000100.1.1"
printf 'working [at=1700000110]: running suite\n' > "$h/state/active-a.status"
write_live "$h" done-b "$c/project" "spawn_gen=s1700000100.2.2"
printf 'done [at=1700000200]: finished\n' > "$h/state/done-b.status"
write_live "$h" failed-c "$c/project" "spawn_gen=s1700000100.3.3"
printf 'failed [at=1700000200]: suite crashed\n' > "$h/state/failed-c.status"
write_live "$h" paused-d "$c/project" "spawn_gen=s1700000100.4.4"
printf 'paused [at=1700000200]: parked\n' > "$h/state/paused-d.status"
write_live "$h" refused-e "$c/project" "spawn_gen=s1700000100.5.5"
printf 'blocked [at=1700000200]: slot provisioning refused before admission; assigned copy and endpoint retained: /tmp/x\n' > "$h/state/refused-e.status"
try "fresh spawn task-fresh (1 of 2 places held)" spawn_ship "$c" task-fresh
metas "$h"
try "fresh spawn task-over (2 of 2 places held)" spawn_ship "$c" task-over "$c/unused"

say "== C2: cap 1. Each record alone must KEEP its place (fail closed)."
one() {  # <name> <label> <meta-extra...> ; status content on stdin
  local name=$1 label=$2; shift 2
  c=$(make_case "c2-$name" task-fresh); h="$c/home"; declare_capacity "$h" "project 1"
  write_live "$h" "$name" "$c/project" "$@"
  cat > "$h/state/$name.status"
  try "$label" spawn_ship "$c" task-fresh "$c/unused"
}
one working "plain working worker" "spawn_gen=s1700000100.1.1" <<<'working [at=1700000200]: busy'
one samesec "done stamped in the spawn second (legacy, no offset)" "spawn_gen=s1700000100.1.1" <<<'done [at=1700000100]: finished'
one before "failed stamped BEFORE the spawn (old incarnation)" "spawn_gen=s1700000100.1.1" <<<'failed [at=1700000050]: old crash'
one nostamp "done with no [at=] stamp (legacy, no offset)" "spawn_gen=s1700000100.1.1" <<<'done: finished'
one unknownoff "offset recorded as unknown" "spawn_gen=s1700000100.1.1" "spawn_status_bytes=unknown" <<<'done [at=1700000200]: finished'
one pastoff "done line sits before the recorded offset (old incarnation)" "spawn_gen=s1700000100.1.1" "spawn_status_bytes=31" <<<'done [at=1700000200]: finished'
one blockedother "blocked for another reason" "spawn_gen=s1700000100.1.1" <<<'blocked [at=1700000200]: waiting on captain'
c=$(make_case c2-symlink task-fresh); h="$c/home"; declare_capacity "$h" "project 1"
write_live "$h" sym "$c/project" "spawn_gen=s1700000100.1.1"
printf 'done [at=1700000200]: finished\n' > "$c/real-status"; ln -s "$c/real-status" "$h/state/sym.status"
try "status log is a symlink to a done log" spawn_ship "$c" task-fresh "$c/unused"
c=$(make_case c2-unreadable task-fresh); h="$c/home"; declare_capacity "$h" "project 1"
write_live "$h" unr "$c/project" "spawn_gen=s1700000100.1.1"
printf 'done [at=1700000200]: finished\n' > "$h/state/unr.status"; chmod 000 "$h/state/unr.status"
try "status log is unreadable" spawn_ship "$c" task-fresh "$c/unused"
chmod 600 "$h/state/unr.status"

say "== C3: cap 1. paused worker: agent alive keeps the place; agent gone frees it."
c=$(make_case c3 task-fresh); h="$c/home"; declare_capacity "$h" "project 1"; install_endpoint_tmux "$c"
write_live "$h" paused-live "$c/project" "spawn_gen=s1700000100.1.1"
printf 'paused [at=1700000200]: waiting on my own suite\n' > "$h/state/paused-live.status"
printf 'fm-paused-live\n' > "$c/tmux-windows"; printf 'codex\n' > "$c/tmux-command"
try "fresh spawn while paused worker's agent still runs" spawn_ship "$c" task-fresh "$c/unused"
printf 'zsh\n' > "$c/tmux-command"
try "fresh spawn after that agent exits" spawn_ship "$c" task-fresh
metas "$h"

say "== C4: cap 2. Relaunch of a paused worker, real spawn + real relaunch."
c=$(make_case c4 task-a task-b task-paused task-after); h="$c/home"; declare_capacity "$h" "project 2"
wa=$(new_worktree "$c" a); wb=$(new_worktree "$c" b); wp=$(new_worktree "$c" p)
try "spawn task-paused" spawn_ship "$c" task-paused "$wp"
printf 'paused [at=1999999999]: parked\n' >> "$h/state/task-paused.status"
try "spawn task-a" spawn_ship "$c" task-a "$wa"
try "spawn task-b" spawn_ship "$c" task-b "$wb"
install_endpoint_tmux "$c"; printf 'fm-task-paused\nfm-task-a\nfm-task-b\n' > "$c/tmux-windows"
gen_before=$(grep '^spawn_gen=' "$h/state/task-paused.meta" | tail -1)
try "relaunch task-paused while a and b hold both places" run_spawn "$c" "$h" "$wp" task-paused --relaunch --harness codex
say "    task-paused spawn_gen unchanged: $([ "$gen_before" = "$(grep '^spawn_gen=' "$h/state/task-paused.meta" | tail -1)" ] && echo yes || echo NO)"
try "relaunch active task-a at full cap (keeps own place)" run_spawn "$c" "$h" "$wa" task-a --relaunch --harness codex
printf 'paused [at=1999999999]: yielding\n' >> "$h/state/task-b.status"
try "relaunch task-paused after task-b paused and exited" run_spawn "$c" "$h" "$wp" task-paused --relaunch --harness codex
say "    task-paused meta markers: $(grep -E '^(relaunched_gen|spawn_status_bytes|spawn_gen)=' "$h/state/task-paused.meta" | tr '\n' ' ')"
say "    task-b (first launch) has relaunched_gen: $(grep -c '^relaunched_gen=' "$h/state/task-b.meta")"
try "fresh spawn task-after (a + relaunched task-paused hold both)" spawn_ship "$c" task-after "$c/unused2"

say "== C5: cap 1. Relaunched pr= worker holds a place and keeps pr=."
c=$(make_case c5 task-pr task-next task-last); h="$c/home"; declare_capacity "$h" "project 1"
w=$(new_worktree "$c" pr); url=https://github.com/example/repo/pull/5
try "spawn task-pr" spawn_ship "$c" task-pr "$w"
printf 'pr=%s\n' "$url" >> "$h/state/task-pr.meta"
try "spawn task-next (task-pr handed off its PR)" spawn_ship "$c" task-next
install_endpoint_tmux "$c"; printf 'fm-task-pr\nfm-task-next\n' > "$c/tmux-windows"
try "relaunch task-pr while task-next holds the one place" run_spawn "$c" "$h" "$w" task-pr --relaunch --harness codex
printf 'done [at=1999999999]: finished\n' >> "$h/state/task-next.status"
try "relaunch task-pr after task-next is done" run_spawn "$c" "$h" "$w" task-pr --relaunch --harness codex
say "    task-pr meta: $(grep -E '^(pr|pr_relaunched_gen|relaunched_gen)=' "$h/state/task-pr.meta" | tr '\n' ' ')"
try "fresh spawn task-last" spawn_ship "$c" task-last "$c/unused"
rm -rf "$SRC"
