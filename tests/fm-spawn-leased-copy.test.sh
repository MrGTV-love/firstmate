#!/usr/bin/env bash
# Behavior tests for H6: acquire copies with `treehouse get --lease` from the
# spawn process instead of an auto-returning pane, and drop auto-returning-pane
# allowances from pane checks.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

unset FM_HOME FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-spawn-leased-copy)
export HISTFILE="$TMP_ROOT/terminal-history"
LAB_HOME_HELPER="$ROOT/bin/fm-lab-home.sh"
REAL_TMUX=$(command -v tmux)
# Short /tmp path keeps Unix domain socket sun_path under macOS's 104-byte cap
# when $TMPDIR resolves under /private/var/folders/... on macOS runners.
LAB_TMUX_DIR=$(mktemp -d /tmp/fm-slc-tmux.XXXXXX)
PIDS_TO_KILL=()
HOMES_TO_TEARDOWN=()

pid_gone() { ! kill -0 "$1" 2>/dev/null; }

cleanup() {
  local rc=$?
  local p h lab_server
  for p in ${PIDS_TO_KILL[@]+"${PIDS_TO_KILL[@]}"}; do
    kill -TERM "$p" 2>/dev/null || true
    kill -KILL "$p" 2>/dev/null || true
  done
  if [ -d "$LAB_TMUX_DIR" ]; then
    lab_server=$(TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" display-message -p '#{pid}' 2>/dev/null) || lab_server=
    TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" kill-server 2>/dev/null || true
    [ -z "$lab_server" ] || fm_test_wait_until --while-alive "$lab_server" -- pid_gone "$lab_server" || rc=1
    rm -rf "$LAB_TMUX_DIR" 2>/dev/null || true
  fi

  for h in ${HOMES_TO_TEARDOWN[@]+"${HOMES_TO_TEARDOWN[@]}"}; do
    "$LAB_HOME_HELPER" teardown "$h" >/dev/null 2>&1 || rc=1
  done
  fm_test_cleanup
  exit "$rc"
}
trap cleanup EXIT

make_fake_tmux() {
  local bin=$1
  cat > "$bin/tmux" <<SH
#!/usr/bin/env bash
TMUX_TMPDIR='$LAB_TMUX_DIR' exec '$REAL_TMUX' "\$@"
SH
  chmod +x "$bin/tmux"
}

make_fake_codex() {
  local bin=$1
  cat > "$bin/codex" <<'SH'
#!/usr/bin/env bash
printf 'codex-stub ready\n'
while :; do /bin/sleep 60; done
SH
  chmod +x "$bin/codex"
}

make_fake_treehouse() {
  local bin=$1 pool=$2 slot=$3 log=$4 returned=$5 base_sha=$6 json_cap=$7
  cat > "$bin/treehouse" <<SH
#!/bin/bash
set -u
POOL='$pool'
SLOT='$slot'
LOG='$log'
RETURNED='$returned'
TH_PIDFILE='\${RETURNED}.pid'
BASE_SHA='$base_sha'
JSON_CAP='$json_cap'
STATE="\$POOL/treehouse-state.json"

write_state() {
  local leased=\$1 holder=\$2
  if [ "\$leased" = true ]; then
    jq -n --arg path "\$SLOT" --arg holder "\$holder" \
      '{worktrees:[{name:"1",path:\$path,branch:"",detached:true,flavor:"git",created_at:"2026-12-07T00:00:00Z",leased:true,lease_id:"lease-1",lease_holder:\$holder,leased_at:"2026-12-07T00:00:01Z"}]}' > "\$STATE"
  else
    jq -n --arg path "\$SLOT" \
      '{worktrees:[{name:"1",path:\$path,branch:"",detached:true,flavor:"git",created_at:"2026-12-07T00:00:00Z",leased:false}]}' > "\$STATE"
  fi
}

case "\${1:-}" in
  pool-dir)
    printf '%s\n' "\$POOL"
    exit 0
    ;;
  status)
    cat "\$STATE"
    exit 0
    ;;
  return)
    shift
    write_state false ""
    exit 0
    ;;
  get)
    shift
    for a in "\$@"; do
      if [ "\$a" = --help ] || [ "\$a" = -h ]; then
        printf 'Usage:\n  treehouse get [flags]\n\nFlags:\n'
        printf '      --lease                 Durably lease a worktree without opening a subshell\n'
        printf '      --lease-holder string   Optional label recorded as the lease holder\n'
        if [ "\$JSON_CAP" = 1 ]; then
          printf '      --json                  Print lease allocation as JSON (requires --lease)\n'
        fi
        exit 0
      fi
    done
    printf 'get %s\n' "\$*" >> "\$LOG"
    lease=0
    want_json=0
    holder=""
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        --lease) lease=1 ;;
        --json)
          if [ "\$JSON_CAP" != 1 ]; then
            printf 'unknown flag: --json\n' >&2
            exit 1
          fi
          want_json=1
          ;;
        --lease-holder) shift; holder=\${1:-} ;;
        --lease-holder=*) holder=\${1#--lease-holder=} ;;
      esac
      shift
    done
    if [ "\$lease" = 1 ]; then
      write_state true "\$holder"
      if [ "\$want_json" = 1 ]; then
        jq -nc --arg path "\$SLOT" --arg holder "\$holder" \
          '{path:\$path,lease_id:"lease-1",lease_holder:\$holder,base_branch:"main"}'
      else
        printf '%s\n' "\$SLOT"
      fi
      exit 0
    fi
    # Interactive process-leased treehouse get: enters the slot in a subshell
    # and auto-returns (resets to base and prunes) when the subshell exits.
    printf '%s\n' "\$\$" > "\$TH_PIDFILE"
    write_state false ""
    reset_on_exit() {
      git -C "\$SLOT" checkout --detach --force "\$BASE_SHA" >/dev/null 2>&1 || true
      git -C "\$SLOT" clean -fd >/dev/null 2>&1 || true
      git -C "\$SLOT" reflog expire --expire=now --all >/dev/null 2>&1 || true
      git -C "\$SLOT" gc --prune=now >/dev/null 2>&1 || true
      write_state false ""
      printf 'returned\n' > "\$RETURNED"
    }
    trap reset_on_exit EXIT HUP TERM
    cd "\$SLOT" || exit 1
    /bin/bash --noprofile --norc -i
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$bin/treehouse"
}

setup_project_and_pool() {
  local dir=$1
  local remote="$dir/origin.git"
  local proj="$dir/proj"
  local pool="$dir/pool"
  local slot="$pool/1/proj"
  mkdir -p "$dir" "$pool/1"
  git init -q --bare -b main "$remote"
  git init -q -b main "$proj"
  git -C "$proj" config user.email "test@example.com"
  git -C "$proj" config user.name "Test"
  printf 'hello\n' > "$proj/README.md"
  git -C "$proj" add README.md
  git -C "$proj" commit -qm "init"
  git -C "$proj" remote add origin "$remote"
  git -C "$proj" push -q -u origin main
  git -C "$proj" remote set-head origin main
  git -C "$proj" worktree add -q --detach "$slot" main
  jq -n --arg path "$slot" '{worktrees:[{name:"1",path:$path,branch:"",detached:true,flavor:"git",created_at:"2026-12-07T00:00:00Z",leased:false}]}' > "$pool/treehouse-state.json"
  printf '%s\t%s\t%s\t%s' "$proj" "$pool" "$slot" "$(git -C "$proj" rev-parse HEAD)"
}

# Case 1: Spawn, commit on a detached HEAD, kill the pane shell.
# On trunk the pane's `treehouse get` exits, returns the slot, and the detached
# commit is unreachable. With H6, `treehouse get --lease --json` runs in the
# spawn process, so killing the pane shell leaves the copy and commit untouched.
test_detached_head_commit_survives_pane_kill() {
  local case_dir="$TMP_ROOT/case-detached"
  local home="$case_dir/home"
  local fakebin="$case_dir/bin"
  local th_log="$case_dir/treehouse.log"
  local returned="$case_dir/slot.returned"
  local info proj pool slot base_sha id out rc wt commit_sha win pane_pid leased
  mkdir -p "$case_dir" "$fakebin"
  "$LAB_HOME_HELPER" create "$home" >/dev/null || fail "cannot create lab home"
  HOMES_TO_TEARDOWN+=("$home")

  info=$(setup_project_and_pool "$case_dir/repo")
  IFS=$'\t' read -r proj pool slot base_sha <<< "$info"
  make_fake_tmux "$fakebin"
  make_fake_codex "$fakebin"
  make_fake_treehouse "$fakebin" "$pool" "$slot" "$th_log" "$returned" "$base_sha" 1

  id="leased-detached-$$"
  fm_test_spawn_brief "$home" "$id" "Verify pane exit does not reset a leased copy."
  # Hold a sentinel tmux window so killing the task window does not tear down the server.
  TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" new-session -d -s firstmate -n sentinel '/bin/sleep 300'

  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$id" "$proj" \
    --backend tmux --harness codex --allow-api-key --mode direct-PR --yolo off 2>&1)
  rc=$?
  expect_code 0 "$rc" "spawn with treehouse get --lease --json failed: $out"

  wt=$(sed -n 's/^worktree=//p' "$home/state/$id.meta" | head -n 1)
  [ -n "$wt" ] && [ -d "$wt" ] || fail "spawn did not record an existing worktree: $wt"

  git -C "$wt" checkout -q --detach HEAD || fail "could not detach HEAD in $wt"
  printf 'detached work\n' > "$wt/detached-work.txt"
  git -C "$wt" add detached-work.txt
  git -C "$wt" commit -qm "detached work" || fail "could not commit on detached HEAD"
  commit_sha=$(git -C "$wt" rev-parse HEAD)

  win=$(sed -n 's/^window=//p' "$home/state/$id.meta" | head -n 1)
  pane_pid=$(TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" display-message -p -t "$win" '#{pane_pid}' 2>/dev/null) || fail "cannot read pane_pid for $win"
  TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" kill-window -t "$win" || fail "cannot kill window $win"
  fm_test_wait_until --while-alive "$pane_pid" -- pid_gone "$pane_pid" || fail "pane shell $pane_pid did not exit"
  if [ -s "${returned}.pid" ]; then
    th_pid=$(cat "${returned}.pid")
    fm_test_wait_until --while-alive "$th_pid" -- pid_gone "$th_pid" || true
  fi

  assert_absent "$returned" "killing the pane shell must not auto-return the slot"
  assert_equals "$commit_sha" "$(git -C "$wt" rev-parse HEAD)" "detached-HEAD commit must remain at HEAD after pane exit"
  [ -f "$wt/detached-work.txt" ] || fail "committed file must remain in the copy after pane exit"
  git -C "$wt" cat-file -e "${commit_sha}^{commit}" 2>/dev/null || fail "detached-HEAD commit $commit_sha became unreachable"
  leased=$(jq -r '.worktrees[0].leased' "$pool/treehouse-state.json")
  assert_equals "true" "$leased" "pool slot must remain durably leased after pane exit"
  assert_contains "$(cat "$th_log")" "--lease" "spawn must invoke treehouse get --lease"
  assert_contains "$(cat "$th_log")" "--json" "spawn must pass --json when treehouse advertises it"
  pass "detached-HEAD commit survives killing the pane shell"
}

# Case 2: Treehouse v2.0.1 shape (--lease without --json) still works.
test_v2_lease_without_json() {
  local case_dir="$TMP_ROOT/case-v2"
  local home="$case_dir/home"
  local fakebin="$case_dir/bin"
  local th_log="$case_dir/treehouse.log"
  local returned="$case_dir/slot.returned"
  local info proj pool slot base_sha id out rc wt
  mkdir -p "$case_dir" "$fakebin"
  "$LAB_HOME_HELPER" create "$home" >/dev/null || fail "cannot create lab home"
  HOMES_TO_TEARDOWN+=("$home")

  info=$(setup_project_and_pool "$case_dir/repo")
  IFS=$'\t' read -r proj pool slot base_sha <<< "$info"
  make_fake_tmux "$fakebin"
  make_fake_codex "$fakebin"
  make_fake_treehouse "$fakebin" "$pool" "$slot" "$th_log" "$returned" "$base_sha" 0

  id="leased-v2-$$"
  fm_test_spawn_brief "$home" "$id" "Verify treehouse get --lease works without --json."

  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$id" "$proj" \
    --backend tmux --harness codex --allow-api-key --mode direct-PR --yolo off 2>&1)
  rc=$?
  expect_code 0 "$rc" "spawn with v2 treehouse get --lease (no --json) failed: $out"

  wt=$(sed -n 's/^worktree=//p' "$home/state/$id.meta" | head -n 1)
  assert_equals "$(cd "$slot" && pwd -P)" "$(cd "$wt" && pwd -P)" "spawn must record the leased slot path"
  assert_contains "$(cat "$th_log")" "--lease" "spawn must invoke treehouse get --lease"
  assert_not_contains "$(cat "$th_log")" "--json" "spawn must not pass --json when treehouse does not advertise it"
  pass "treehouse get --lease works when --json is not supported"
}

# Case 3: fm_mp_pane_agent_gone no longer exempts a `treehouse get` process.
test_pane_agent_gone_rejects_treehouse_get() {
  local case_dir="$TMP_ROOT/case-pane-gone"
  local th_dir="$case_dir/th"
  local meta="$case_dir/t1.meta"
  local pane_pid launcher_pid rc=0
  mkdir -p "$th_dir"
  ln -s "$(command -v bash)" "$th_dir/treehouse"
  cat > "$th_dir/get" <<'SH'
printf '%s\n' "$$" > "$1/launcher.pid"
/bin/sleep 300
SH
  bash -c 'cd "$1" || exit 1; ./treehouse get "$1" & wait' _ "$th_dir" </dev/null >/dev/null 2>&1 &
  pane_pid=$!
  PIDS_TO_KILL+=("$pane_pid")
  fm_test_wait_until --while-alive "$pane_pid" -- test -s "$th_dir/launcher.pid" \
    || fail "fake treehouse get child did not start"
  read -r launcher_pid < "$th_dir/launcher.pid"
  PIDS_TO_KILL+=("$launcher_pid")
  printf 'backend=tmux\nwindow=firstmate:fm-t1\n' > "$meta"

  python3 "$ROOT/bin/fm_workspace_custody.py" pane-agent-gone --meta "$meta" --pane-pid "$pane_pid" 2>/dev/null || rc=$?
  [ "$rc" -ne 0 ] || fail "fm_mp_pane_agent_gone must not allow a treehouse get process in the pane"
  pass "fm_mp_pane_agent_gone rejects a treehouse get process"
}

test_spawn_lease_only_refuses_unset_fm_home_in_dev_checkout_and_linked_wt() {
  local case_dir="$TMP_ROOT/case-lease-implicit-home"
  local fakebin="$case_dir/bin"
  local th_log="$case_dir/treehouse.log"
  local returned="$case_dir/slot.returned"
  local dev_root="$case_dir/dev-checkout"
  local info proj pool slot base_sha id out rc
  mkdir -p "$case_dir" "$fakebin" "$dev_root/bin" "$dev_root/state" "$dev_root/data" "$dev_root/config"
  printf '# agents\n' > "$dev_root/AGENTS.md"
  : > "$dev_root/.fm-dev-checkout"

  info=$(setup_project_and_pool "$case_dir/repo")
  IFS=$'\t' read -r proj pool slot base_sha <<< "$info"
  make_fake_treehouse "$fakebin" "$pool" "$slot" "$th_log" "$returned" "$base_sha" 1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
echo "unexpected tmux call under --lease-only: $*" >&2
exit 99
SH
  chmod +x "$fakebin/tmux"

  id="lease-refuse-$$"
  out=$(cd "$dev_root" && env -u FM_HOME -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_ROOT_OVERRIDE="$dev_root" FM_SPAWN_NO_GUARD=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$id" "$proj" --lease-only --mode local-only --yolo off 2>&1); rc=$?
  expect_code 1 "$rc" "fm-spawn.sh with unset FM_HOME in .fm-dev-checkout must refuse (got: $out)"
  assert_contains "$out" "FM_HOME" "fm-spawn.sh dev-checkout refusal must name FM_HOME"

  git -C "$case_dir/repo/proj" worktree add -q -b linked-fm-wt "$case_dir/linked-fm-wt"
  mkdir -p "$case_dir/linked-fm-wt/bin" "$case_dir/linked-fm-wt/state" "$case_dir/linked-fm-wt/data" "$case_dir/linked-fm-wt/config"
  printf '# agents\n' > "$case_dir/linked-fm-wt/AGENTS.md"
  out=$(cd "$case_dir/linked-fm-wt" && env -u FM_HOME -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_ROOT_OVERRIDE="$case_dir/linked-fm-wt" FM_SPAWN_NO_GUARD=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$id" "$proj" --lease-only --mode local-only --yolo off 2>&1); rc=$?
  expect_code 1 "$rc" "fm-spawn.sh with unset FM_HOME in linked worktree must refuse (got: $out)"
  assert_contains "$out" "FM_HOME" "fm-spawn.sh linked-worktree refusal must name FM_HOME"
  pass "fm-spawn.sh --lease-only refuses unset FM_HOME in .fm-dev-checkout and linked worktrees"
}

test_spawn_lease_only_rollback_on_failed_tasks_axi_start() {
  local case_dir="$TMP_ROOT/case-lease-rollback"
  local home="$case_dir/home"
  local fakebin="$case_dir/bin"
  local th_log="$case_dir/treehouse.log"
  local returned="$case_dir/slot.returned"
  local info proj pool slot base_sha real_tasks_axi id_rb out rc leased
  mkdir -p "$case_dir" "$fakebin"
  info=$(setup_project_and_pool "$case_dir/repo")
  IFS=$'\t' read -r proj pool slot base_sha <<< "$info"
  make_fake_treehouse "$fakebin" "$pool" "$slot" "$th_log" "$returned" "$base_sha" 1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
echo "unexpected tmux call under --lease-only: $*" >&2
exit 99
SH
  chmod +x "$fakebin/tmux"

  "$LAB_HOME_HELPER" create "$home" >/dev/null || fail "cannot create lab home"
  HOMES_TO_TEARDOWN+=("$home")
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"

  real_tasks_axi=$(command -v tasks-axi) || fail "tasks-axi binary not found for rollback case"
  cat > "$case_dir/fail-start-tasks-axi" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    start)
      echo "simulated tasks-axi start failure" >&2
      exit 1
      ;;
  esac
done
exec "$real_tasks_axi" "\$@"
SH
  chmod +x "$case_dir/fail-start-tasks-axi"

  id_rb="lease-rb-$$"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" \
    add "$id_rb" "headless lease-only rollback" --kind ship --repo proj >/dev/null \
    || fail "could not add queued ship row for rollback"

  rc=0
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" \
    FM_SPAWN_NO_GUARD=1 FM_TASKS_AXI_BIN="$case_dir/fail-start-tasks-axi" PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$id_rb" "$proj" \
    --lease-only --mode local-only --yolo off 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-spawn.sh --lease-only must fail when raw tasks-axi start fails"
  assert_absent "$home/state/$id_rb.meta" "failed --lease-only start must roll back state/$id_rb.meta"
  leased=$(jq -r '.worktrees[0].leased' "$pool/treehouse-state.json")
  assert_equals "false" "$leased" "failed --lease-only start must return the leased pool slot"
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" show "$id_rb" --full)
  grep -Eq '^[[:space:]]*state:[[:space:]]*queued$' <<< "$out" \
    || fail "failed --lease-only start must leave backlog row $id_rb queued"
  pass "fm-spawn.sh --lease-only rolls back state/<id>.meta and worktree lease on failed raw tasks-axi start"
}

test_spawn_lease_only_and_windowless_teardown_e2e() {
  local case_dir="$TMP_ROOT/case-lease-e2e"
  local home="$case_dir/home"
  local fakebin="$case_dir/bin"
  local th_log="$case_dir/treehouse.log"
  local returned="$case_dir/slot.returned"
  local info proj pool slot base_sha id out rc wt leased
  mkdir -p "$case_dir" "$fakebin"
  info=$(setup_project_and_pool "$case_dir/repo")
  IFS=$'\t' read -r proj pool slot base_sha <<< "$info"
  make_fake_treehouse "$fakebin" "$pool" "$slot" "$th_log" "$returned" "$base_sha" 1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
echo "unexpected tmux call under --lease-only: $*" >&2
exit 99
SH
  chmod +x "$fakebin/tmux"

  "$LAB_HOME_HELPER" create "$home" >/dev/null || fail "cannot create lab home"
  HOMES_TO_TEARDOWN+=("$home")
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"

  id="lease-e2e-$$"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" \
    add "$id" "headless lease-only e2e" --kind ship --repo proj >/dev/null \
    || fail "could not add queued ship row"

  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" FM_SPAWN_NO_GUARD=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$id" "$proj" \
    --lease-only --mode local-only --yolo off 2>&1); rc=$?
  expect_code 0 "$rc" "fm-spawn.sh --lease-only failed: $out"

  assert_present "$home/state/$id.meta" "lease-only spawn must write state/$id.meta"
  [ ! -L "$home/state/$id.meta" ] || fail "state/$id.meta must be a regular non-symlink file"
  assert_grep 'harness=headless' "$home/state/$id.meta" "meta must record harness=headless"
  assert_grep 'spawn_gen=s' "$home/state/$id.meta" "meta must record spawn_gen=s..."
  assert_no_grep 'window=' "$home/state/$id.meta" "lease-only meta must omit window="

  wt=$(sed -n 's/^worktree=//p' "$home/state/$id.meta" | head -n 1)
  [ -n "$wt" ] && [ -d "$wt" ] || fail "lease-only spawn did not record an existing worktree: $wt"
  [ "$(cd "$wt" && pwd -P)" != "$(cd "$proj" && pwd -P)" ] \
    || fail "lease-only worktree must be distinct from project checkout"
  assert_contains "$(cat "$th_log")" "--lease" "lease-only spawn must invoke treehouse get --lease"

  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" show "$id" --full)
  grep -Eq '^[[:space:]]*state:[[:space:]]*in_flight$' <<< "$out" \
    || fail "lease-only spawn must move backlog row $id to in_flight"

  printf 'landed via lease-only\n' > "$wt/lease-work.txt"
  git -C "$wt" add lease-work.txt
  git -C "$wt" -c user.name=Test -c user.email=test@example.com commit -qm "lease-only work" \
    || fail "could not commit inside leased worktree"
  if ! git -C "$proj" fetch -q "$wt" HEAD || ! git -C "$proj" merge -q --ff-only FETCH_HEAD; then
    fail "could not fast-forward project main to leased worktree HEAD"
  fi
  git -C "$proj" push -q origin main || fail "could not push landed main to origin"

  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" FM_TEARDOWN_GUARD_DONE=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-teardown.sh" "$id" 2>&1); rc=$?
  expect_code 0 "$rc" "windowless fm-teardown.sh failed: $out"

  assert_absent "$home/state/$id.meta" "windowless teardown must remove state/$id.meta"
  assert_absent "$home/state/$id.backlog-close" "windowless teardown must remove state/$id.backlog-close"
  leased=$(jq -r '.worktrees[0].leased' "$pool/treehouse-state.json")
  assert_equals "false" "$leased" "windowless teardown must return the leased pool slot"
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" show "$id" --full)
  grep -Eq '^[[:space:]]*state:[[:space:]]*done$' <<< "$out" \
    || fail "windowless teardown must close backlog row $id to done"
  pass "spawn --lease-only acquires isolated headless worktree and windowless teardown closes it cleanly"
}

test_spawn_lease_only_concurrent_bootstrap_and_teardown_no_deadlock() {
  local case_dir="$TMP_ROOT/case-lease-concurrent"
  local home="$case_dir/home"
  local fakebin="$case_dir/bin"
  local th_log="$case_dir/treehouse.log"
  local returned="$case_dir/slot.returned"
  local info proj pool slot base_sha id1 id2 wt out rc
  local td_pid bs_pid td_rc=0 bs_rc=0
  mkdir -p "$case_dir" "$fakebin"
  info=$(setup_project_and_pool "$case_dir/repo")
  IFS=$'\t' read -r proj pool slot base_sha <<< "$info"
  make_fake_treehouse "$fakebin" "$pool" "$slot" "$th_log" "$returned" "$base_sha" 1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
echo "unexpected tmux call under --lease-only: $*" >&2
exit 99
SH
  chmod +x "$fakebin/tmux"

  "$LAB_HOME_HELPER" create "$home" >/dev/null || fail "cannot create lab home"
  HOMES_TO_TEARDOWN+=("$home")
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"

  id1="lease-conc-1-$$"
  id2="lease-conc-2-$$"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" \
    add "$id1" "concurrent lease teardown" --kind ship --repo proj >/dev/null \
    || fail "could not add $id1"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" \
    add "$id2" "concurrent pre-start replay" --kind ship --repo proj >/dev/null \
    || fail "could not add $id2"

  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" FM_SPAWN_NO_GUARD=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$id1" "$proj" \
    --lease-only --mode local-only --yolo off 2>&1); rc=$?
  expect_code 0 "$rc" "fm-spawn.sh --lease-only for concurrent test failed: $out"

  wt=$(sed -n 's/^worktree=//p' "$home/state/$id1.meta" | head -n 1)
  printf 'concurrent landed work\n' > "$wt/conc.txt"
  git -C "$wt" add conc.txt
  git -C "$wt" -c user.name=Test -c user.email=test@example.com commit -qm "concurrent work" \
    || fail "could not commit in $wt"
  if ! git -C "$proj" fetch -q "$wt" HEAD || ! git -C "$proj" merge -q --ff-only FETCH_HEAD; then
    fail "could not fast-forward project main"
  fi
  git -C "$proj" push -q origin main || fail "could not push landed main"

  # Stage pre-start valid .meta for id2 so fm-bootstrap.sh acquires control_lock -> meta_lock concurrently.
  mkdir -p "$case_dir/wt2"
  printf 'kind=ship\nharness=headless\nproject=%s\nworktree=%s\nspawn_gen=s1.9.2\n' \
    "$proj" "$case_dir/wt2" > "$home/state/$id2.meta"

  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" FM_TEARDOWN_GUARD_DONE=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-teardown.sh" "$id1" >"$case_dir/td.out" 2>"$case_dir/td.err" &
  td_pid=$!
  PIDS_TO_KILL+=("$td_pid")

  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" \
    FM_BOOTSTRAP_NETWORK=skip FM_BOOTSTRAP_DETECT_ONLY=0 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-bootstrap.sh" >"$case_dir/bs.out" 2>"$case_dir/bs.err" &
  bs_pid=$!
  PIDS_TO_KILL+=("$bs_pid")

  fm_test_wait_until --while-alive "$td_pid" -- pid_gone "$td_pid" \
    || fail "concurrent fm-teardown.sh deadlocked or timed out: $(cat "$case_dir/td.err")"
  fm_test_wait_until --while-alive "$bs_pid" -- pid_gone "$bs_pid" \
    || fail "concurrent fm-bootstrap.sh deadlocked or timed out: $(cat "$case_dir/bs.err")"
  wait "$td_pid" || td_rc=$?
  wait "$bs_pid" || bs_rc=$?
  expect_code 0 "$bs_rc" "concurrent fm-bootstrap.sh failed: $(cat "$case_dir/bs.err")"
  if [ "$td_rc" -ne 0 ]; then
    assert_contains "$(cat "$case_dir/td.err")" "another lifecycle action is already running" \
      "concurrent fm-teardown.sh failed unexpectedly: $(cat "$case_dir/td.err")"
    td_rc=0
    FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" FM_TEARDOWN_GUARD_DONE=1 PATH="$fakebin:$PATH" \
      bash "$ROOT/bin/fm-teardown.sh" "$id1" >"$case_dir/td.out" 2>"$case_dir/td.err" || td_rc=$?
  fi
  expect_code 0 "$td_rc" "concurrent fm-teardown.sh failed: $(cat "$case_dir/td.err")"

  assert_absent "$home/state/$id1.meta" "concurrent teardown must remove state/$id1.meta"
  assert_absent "$home/state/$id1.backlog-close" "concurrent teardown must remove state/$id1.backlog-close"
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" show "$id1" --full)
  grep -Eq '^[[:space:]]*state:[[:space:]]*done$' <<< "$out" \
    || fail "concurrent teardown must finish $id1 in done state"
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" show "$id2" --full)
  grep -Eq '^[[:space:]]*state:[[:space:]]*in_flight$' <<< "$out" \
    || fail "concurrent bootstrap must promote pre-start $id2 to in_flight without deadlock"
  pass "concurrent fm-bootstrap.sh and fm-teardown.sh complete without deadlock"
}

test_detached_head_commit_survives_pane_kill
test_v2_lease_without_json
test_pane_agent_gone_rejects_treehouse_get
test_spawn_lease_only_refuses_unset_fm_home_in_dev_checkout_and_linked_wt
test_spawn_lease_only_rollback_on_failed_tasks_axi_start
test_spawn_lease_only_and_windowless_teardown_e2e
test_spawn_lease_only_concurrent_bootstrap_and_teardown_no_deadlock
echo "PASS: all fm-spawn-leased-copy tests passed"
