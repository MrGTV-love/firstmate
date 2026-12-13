#!/usr/bin/env bash
# Slice-2 WorkspaceCustody adapter, runtime integration, multi-forge boundary,
# WAL crash/conflict recovery, and single-sensor seeded fault control tests.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-custody-adapter)
TMP_ROOT=$(mkdir -p "$TMP_ROOT" && cd "$TMP_ROOT" && pwd -P)
trap 'chmod -R u+w "$TMP_ROOT" 2>/dev/null || true; rm -rf "$TMP_ROOT"' EXIT
fm_git_identity
unset FM_HOME FM_WORKSPACE_PROVIDER FM_WORKSPACE_CUSTODY_ROOT FM_IDLE_REAP_MERGE_PRUNE

PY_BIN="${FM_TEST_PYTHON:-python3}"

setup_spawn_world() { # <world_dir> [<origin_mode:origin|local>] [<harness>]
  local dir=$1 orig_mode=${2:-origin} harness=${3:-claude}
  local home="$dir/home" up="$dir/upstream.git" proj="$dir/proj" fb="$dir/fakebin"
  fm_test_spawn_home "$home" "$harness"
  printf 'manual\n' >"$home/config/backlog-backend"
  mkdir -p "$fb"
  fm_test_fake_tmux_spawn "$fb"
  fm_test_fake_no_mistakes "$fb"
  fm_test_fake_gh "$fb"
  fm_test_fake_gh_axi "$fb"
  fm_fake_exit0 "$fb" treehouse
  cat >"$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
pf="${0%/*}/pane_path"
if [ "${FM_FAKE_TMUX_FAIL_SEND:-0}" = 1 ] && [ "${1:-}" = send-keys ]; then
  case "$*" in *"export GOTMPDIR"*) exit 1 ;; esac
fi
if [ "${1:-}" = send-keys ]; then
  for a in "$@"; do
    case "$a" in
      "cd -- "*) eval "printf '%s\\n' ${a#"cd -- "}" >"$pf" 2>/dev/null || true ;;
    esac
  done
elif [ "${1:-}" = list-windows ] && [ -f "${0%/*}/windows" ]; then
  cat "${0%/*}/windows"; exit 0
elif [ "${1:-}" = display-message ]; then
  case "$*" in
    *'#{pane_current_command}'*)
      if [ -f "${0%/*}/pane_cmd" ]; then cat "${0%/*}/pane_cmd"; exit 0; fi
      if [ -f "${0%/*}/windows" ]; then printf 'claude\n'; exit 0; fi
      ;;
    *'#{pane_current_path}'*)
      if [ -f "$pf" ]; then cat "$pf"; exit 0; fi
      ;;
  esac
fi
exec "${0%/*}/tmux_base" "$@"
SH
  mv "$fb/tmux" "$fb/tmux.wrap"
  fm_test_fake_tmux_spawn "$fb"
  mv "$fb/tmux" "$fb/tmux_base"
  mv "$fb/tmux.wrap" "$fb/tmux"
  cat >"$fb/claude" <<'SH'
#!/usr/bin/env bash
env >"${0%/*}/env.out"
exit 0
SH
  chmod +x "$fb/tmux" "$fb/tmux_base" "$fb/claude"
  if [ "$orig_mode" = local ]; then
    mkdir -p "$proj"
    fm_git_init_commit "$proj"
  else
    git init --bare --quiet --initial-branch=main "$up"
    git clone --quiet "$up" "$proj"
    (cd "$proj" && printf 'ver = 1\n' >uv.lock && git add . && git commit -q -m init && git push -q origin main)
  fi
}

run_spawn_direct() { # <world_dir> <id> [<spawn-args...>]
  local dir=$1 id=$2 home="$1/home" proj="$1/proj" fb="$1/fakebin" uhome="$1/uhome"
  shift 2
  mkdir -p "$uhome"
  [ -f "$home/data/$id/brief.md" ] || fm_test_spawn_brief "$home" "$id" "custody adapter $id"
  fm_test_register_dod_adoption "$home" "$id" "$proj" implementation >/dev/null \
    || { echo "error: custody fixture adoption for $id did not register" >&2; return 1; }
  FM_ROOT_OVERRIDE="" FM_HOME="$home" HOME="$uhome" CLAUDE_CONFIG_DIR="" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$proj" TMUX="${TMUX:-fake,1,0}" \
    FM_CLAUDE_START_POLL_INTERVAL=0.02 FM_GIT_HOOKS_VERDICT_POLLS=0 \
    FM_DURATION_HOME="$home" PATH="$fb:$PATH" \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" --backend tmux --harness claude --allow-api-key --mode no-mistakes --yolo off "$@" 2>&1
}

run_relaunch_direct() { # <world_dir> <id> [<spawn-args...>]
  local dir=$1 id=$2 home="$1/home" proj="$1/proj" fb="$1/fakebin" uhome="$1/uhome"
  shift 2
  FM_ROOT_OVERRIDE="" FM_HOME="$home" HOME="$uhome" CLAUDE_CONFIG_DIR="" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$proj" TMUX="${TMUX:-fake,1,0}" \
    FM_CLAUDE_START_POLL_INTERVAL=0.02 FM_GIT_HOOKS_VERDICT_POLLS=0 \
    FM_DURATION_HOME="$home" PATH="$fb:$PATH" \
    "$ROOT/bin/fm-spawn.sh" "$id" --relaunch --allow-api-key "$@" 2>&1
}

test_config_and_cli_fail_closed() {
  local cfg_dir="$TMP_ROOT/cfg"
  mkdir -p "$cfg_dir/home/config" "$cfg_dir/home/state" "$cfg_dir/custom-root"
  (
    # shellcheck source=bin/fm-task-copy-lib.sh disable=SC1091
    . "$ROOT/bin/fm-task-copy-lib.sh"
    export FM_HOME="$cfg_dir/home" FM_CONFIG_OVERRIDE="$cfg_dir/home/config"
    fm_task_copy_provider && [ "$FM_TASK_COPY_PROVIDER" = treehouse ] || exit 1
    printf 'custody-cow\n' >"$cfg_dir/home/config/workspace-provider"
    fm_task_copy_provider && [ "$FM_TASK_COPY_PROVIDER" = custody-cow ] || exit 2
    FM_WORKSPACE_PROVIDER=treehouse fm_task_copy_provider && [ "$FM_TASK_COPY_PROVIDER" = treehouse ] || exit 3
    ! FM_WORKSPACE_PROVIDER=bogus fm_task_copy_provider 2>/dev/null || exit 4
    printf 'custody-cow\n' >"$cfg_dir/home/config/real-prov"
    rm -f "$cfg_dir/home/config/workspace-provider"
    ln -sf "$cfg_dir/home/config/real-prov" "$cfg_dir/home/config/workspace-provider"
    ! fm_task_copy_provider 2>/dev/null || exit 5
    rm -f "$cfg_dir/home/config/workspace-provider"
    ln -sf /nonexistent/prov "$cfg_dir/home/config/workspace-provider"
    ! fm_task_copy_provider 2>/dev/null || exit 6
    rm -f "$cfg_dir/home/config/workspace-provider"
    printf 'custody-cow\n' >"$cfg_dir/home/config/workspace-provider"
    chmod 000 "$cfg_dir/home/config/workspace-provider"
    ! fm_task_copy_provider 2>/dev/null || exit 7
    chmod 644 "$cfg_dir/home/config/workspace-provider"
    [ "$(fm_custody_cow_root "$cfg_dir/home/config")" = "$cfg_dir/home/workspace-custody" ] || exit 8
    printf '%s\n' "$cfg_dir/custom-root" >"$cfg_dir/home/config/workspace-custody-root"
    [ "$(fm_custody_cow_root "$cfg_dir/home/config")" = "$cfg_dir/custom-root" ] || exit 9
    export FM_WORKSPACE_CUSTODY_ROOT="$cfg_dir/env-root"
    [ "$(fm_custody_cow_root "$cfg_dir/home/config")" = "$cfg_dir/env-root" ] || exit 10
    ! FM_WORKSPACE_CUSTODY_ROOT="relative/root" fm_custody_cow_root "$cfg_dir/home/config" 2>/dev/null || exit 11
    unset FM_WORKSPACE_CUSTODY_ROOT
    rm -f "$cfg_dir/home/config/workspace-custody-root"
    ln -sf "$cfg_dir/custom-root" "$cfg_dir/home/config/workspace-custody-root"
    ! fm_custody_cow_root "$cfg_dir/home/config" 2>/dev/null || exit 12
  ) || fail "provider/custody-root precedence and fail-closed checks failed (rc=$?)"

  ln -s "$cfg_dir/home/state" "$cfg_dir/home/sym-state"
  for sub in acquire precheck reclaim sweep instant-eligible; do
    ! "$PY_BIN" "$ROOT/bin/fm_workspace_custody.py" "$sub" --root "$cfg_dir/custom-root" --repo-id r1 --state-dir "$cfg_dir/home/sym-state" 2>/dev/null \
      || fail "CLI subcommand $sub admitted symlinked --state-dir"
    ! "$PY_BIN" "$ROOT/bin/fm_workspace_custody.py" "$sub" --root "$cfg_dir/custom-root" --repo-id r1 2>/dev/null \
      || fail "CLI subcommand $sub worked without --state-dir"
  done
  for badf in --allow-drvfs --skip-hold --no-custody --force-reclaim; do
    local rc=0
    "$PY_BIN" "$ROOT/bin/fm_workspace_custody.py" "$badf" /tmp >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || fail "CLI bypass flag $badf expected rc=2 got $rc"
  done
  # Verify optional custody-lib fallback when a minimal fixture omits fm-workspace-custody-lib.sh
  local min_bin="$cfg_dir/min-bin"
  mkdir -p "$min_bin"
  ln -s "$ROOT/bin/fm-task-copy-lib.sh" "$min_bin/fm-task-copy-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-registry-lib.sh" "$min_bin/fm-secondmate-registry-lib.sh"
  ln -s "$ROOT/bin/fm-custody.sh" "$min_bin/fm-custody.sh"
  mkdir -p "$cfg_dir/min-cfg"
  FM_HOME="$cfg_dir/home" FM_CONFIG_OVERRIDE="$cfg_dir/min-cfg" /bin/bash -c '
    . "$1/fm-task-copy-lib.sh"
    fm_task_copy_provider && [ "$FM_TASK_COPY_PROVIDER" = treehouse ] || exit 1
    ! FM_WORKSPACE_PROVIDER=custody-cow fm_task_copy_provider 2>/dev/null || exit 2
    printf "custody-cow\n" >"$FM_CONFIG_OVERRIDE/workspace-provider"
    ! fm_task_copy_provider 2>/dev/null || exit 3
  ' _ "$min_bin" || fail "minimal fixture optional custody-lib fallback failed (rc=$?)"

  pass "provider & custody-root precedence, symlink/unreadable refusal, and fail-closed CLI verified"
}

test_live_spawn_relaunch_abort_and_slots() {
  local w="$TMP_ROOT/spawn1" out rc=0 launch_cmd env_out="$TMP_ROOT/spawn1/fakebin/env.out"
  setup_spawn_world "$w" origin
  printf 'custody-cow\n' >"$w/home/config/workspace-provider"
  export FM_FAKE_LAUNCH_LOG="$w/launch.log" FM_FAKE_PANE_LOG="$w/pane.log"
  out=$(run_spawn_direct "$w" sc-orig) || rc=$?
  expect_code 0 "$rc" "custody-cow origin spawn failed: $out"
  local meta="$w/home/state/sc-orig.meta" wt slot_tmp tok
  wt=$(sed -n 's/^worktree=//p' "$meta")
  slot_tmp=$(sed -n 's/^tasktmp=//p' "$meta")
  tok=$(sed -n 's/^custody_worker_token=//p' "$meta")
  [ "$(sed -n 's/^workspace_provider=//p' "$meta")" = custody-cow ] || fail "missing workspace_provider=custody-cow"
  [ "$slot_tmp" = "$wt/.fm-slot-tmp" ] || fail "unexpected tasktmp=$slot_tmp for $wt"
  [ -n "$tok" ] || fail "missing custody_worker_token"
  "$PY_BIN" - "$w/uhome/.claude.json" "$wt" "$w/proj" <<'PY' || fail "custody-cow claude trust missing"
import json, os, sys
d = json.load(open(sys.argv[1]))["projects"]
assert d[os.path.realpath(sys.argv[2])]["hasTrustDialogAccepted"] is True
assert d[os.path.realpath(sys.argv[3])]["hasTrustDialogAccepted"] is True
PY
  ! ls "$w/home/state"/.*treehouse* >/dev/null 2>&1 || fail "custody-cow spawn took a Treehouse project lock"
  launch_cmd=$(cat "$w/launch.log")
  : >"$env_out"
  env -i HOME="$w/uhome" PATH="$w/fakebin:/usr/bin:/bin" /bin/bash -c "$launch_cmd" >/dev/null 2>&1 \
    || fail "replaying staged launch command failed"
  grep -Eq '^PORT_BASE=[0-9]+' "$env_out" || fail "worker env missing PORT_BASE"
  grep -q '^PGDATABASE=fm_' "$env_out" || fail "worker env missing PGDATABASE"
  grep -Fq "TMPDIR=$wt/.fm-slot-tmp" "$env_out" || fail "worker env missing isolated TMPDIR"
  grep -Fq "TMP=$wt/.fm-slot-tmp" "$env_out" || fail "worker env missing isolated TMP"
  grep -Fq "TEMP=$wt/.fm-slot-tmp" "$env_out" || fail "worker env missing isolated TEMP"
  grep -Fq "FM_CUSTODY_TOKEN=$tok" "$env_out" || fail "worker env missing FM_CUSTODY_TOKEN"
  grep -q '^export FM_TASK_ID=sc-orig$' "$w/pane.log" || fail "pane env missing FM_TASK_ID"

  # --base-branch release + originless local-only spawn
  git -C "$w/proj" checkout -q -b release && echo rel >"$w/proj/rel.txt" && git -C "$w/proj" add . && git -C "$w/proj" commit -q -m rel && git -C "$w/proj" push -q origin release && git -C "$w/proj" checkout -q main
  fm_test_spawn_brief "$w/home" sc-rel "custody adapter sc-rel" && printf 'You are in a disposable git worktree of proj, at a detached HEAD on a clean copy of its base branch.\nBase branch: release\n' >>"$w/home/data/sc-rel/brief.md"
  out=$(run_spawn_direct "$w" sc-rel --base-branch release) || fail "spawn --base-branch release failed: $out"
  [ -f "$(sed -n 's/^worktree=//p' "$w/home/state/sc-rel.meta")/rel.txt" ] || fail "--base-branch release missing file"

  local wl="$TMP_ROOT/spawn-local"
  setup_spawn_world "$wl" local
  printf 'custody-cow\n' >"$wl/home/config/workspace-provider"
  out=$(run_spawn_direct "$wl" sc-local) || fail "originless local-only spawn failed: $out"
  [ "$(sed -n 's/^branch=//p' "$wl/home/state/sc-local.meta")" = fm/sc-local ] || fail "local-only branch wrong"

  # Lock-free parallel spawns + project-capacity limit (exit 75)
  local wc="$TMP_ROOT/spawn-cap"
  setup_spawn_world "$wc" origin
  printf 'custody-cow\n' >"$wc/home/config/workspace-provider"
  out=$(run_spawn_direct "$wc" sc-a) || fail "first capacity spawn failed: $out"
  out=$(run_spawn_direct "$wc" sc-b) || fail "second concurrent lock-free spawn failed: $out"
  printf 'proj 2\n' >"$wc/home/config/project-capacity"
  printf 'fm-sc-a\nfm-sc-b\n' >"$wc/fakebin/windows"
  rc=0; out=$(run_spawn_direct "$wc" sc-c) || rc=$?
  expect_code 75 "$rc" "project-capacity=2 must defer 3rd spawn with 75: $out"
  [ ! -e "$wc/home/state/sc-c.meta" ] || fail "capacity deferral created sc-c.meta"
  for g in "$wc/home/workspace-custody/workspaces/"*"/sc-c--g1"; do
    [ ! -e "$g" ] || fail "capacity deferral leaked custody slot: $g"
  done

  # Unlaunched abort release (clean released; ignored nested clone refused)
  local wa="$TMP_ROOT/spawn-abort"
  setup_spawn_world "$wa" origin
  printf 'custody-cow\n' >"$wa/home/config/workspace-provider"
  rc=0; out=$(FM_FAKE_TMUX_FAIL_SEND=1 run_spawn_direct "$wa" ab-clean) || rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$wa/home/state/ab-clean.meta" ] || fail "abort test expected nonzero without meta"
  local g
  for g in "$wa/home/workspace-custody/workspaces/"*"/ab-clean--g1"; do
    [ ! -e "$g" ] || fail "clean unlaunched abort leaked slot: $g"
  done
  (
    cd "$wa" || exit 1
    # Test abort_release_unlaunched keeps gitignored nested git repo inside slot
    r_json=$("$PY_BIN" "$ROOT/bin/fm_workspace_custody.py" acquire --root "$wa/home/workspace-custody" --repo-id r-nest --state-dir "$wa/home/state" --task-id ab-nest --source-repo "$wa/proj" --no-origin --holder-pid 999999)
    nwt=$("$PY_BIN" -c 'import json,sys;print(json.loads(sys.argv[1])["worktree_path"])' "$r_json")
    non=$("$PY_BIN" -c 'import json,sys;print(json.loads(sys.argv[1])["lease_nonce"])' "$r_json")
    printf 'ignored-sub/\n' >>"$nwt/.gitignore"
    mkdir -p "$nwt/ignored-sub" && fm_git_init_commit "$nwt/ignored-sub"
    ! "$PY_BIN" "$ROOT/bin/fm_workspace_custody.py" abort-release --root "$wa/home/workspace-custody" --repo-id r-nest --state-dir "$wa/home/state" --task-id ab-nest --attempt-gen 1 --lease-nonce "$non" 2>/dev/null || exit 1
    [ -d "$nwt/ignored-sub/.git" ]
  ) || fail "abort-release wiped gitignored nested clone"

  # Toggle provider back to treehouse -> relaunch preserves custody-cow; reclaiming blocks relaunch
  printf 'treehouse\n' >"$w/home/config/workspace-provider"
  printf '%s\n' "$wt" >"$w/fakebin/pane_path"
  printf 'fm-sc-orig\n' >"$w/fakebin/windows"
  printf 'zsh\n' >"$w/fakebin/pane_cmd"
  out=$(run_relaunch_direct "$w" sc-orig) || fail "rollback --relaunch failed: $out"
  [ "$(sed -n 's/^workspace_provider=//p' "$w/home/state/sc-orig.meta")" = custody-cow ] || fail "rollback --relaunch dropped custody-cow"
  local fproj="$TMP_ROOT/foreign-proj"
  mkdir -p "$fproj" && fm_git_init_commit "$fproj"
  (
    # shellcheck source=bin/fm-backend.sh disable=SC1091
    . "$ROOT/bin/fm-backend.sh"
    # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
    . "$ROOT/bin/fm-wake-lib.sh"
    # shellcheck source=bin/fm-task-copy-lib.sh disable=SC1091
    . "$ROOT/bin/fm-task-copy-lib.sh"
    # shellcheck source=bin/fm-slot-provision-lib.sh disable=SC1091
    . "$ROOT/bin/fm-slot-provision-lib.sh"
    export FM_HOME="$w/home" STATE="$w/home/state" FM_WORKSPACE_PROVIDER=custody-cow
    fm_slot_check_copy "$w/proj" "$wt" >/dev/null || exit 1
    ! fm_slot_check_copy "$fproj" "$wt" >/dev/null 2>&1 || exit 2
    printf 'slot_manifest=%s/m.json\n' "$w" >>"$meta"
    local sha; sha=$(git -C "$wt" rev-parse HEAD)
    printf '{"worktree_path":"%s","owner_id":"sc-orig","branch":"fm/sc-orig","base_sha":"%s","owned_paths":["uv.lock"],"lifecycle_state":"worktree_active","repo_root":"%s"}\n' "$wt" "$sha" "$wt" >"$w/m.json"
    printf 'slot_base_sha=%s\nslot_owned_path=uv.lock\n' "$sha" >>"$meta"
    fm_slot_adopt_check "$w/proj" "$wt" sc-orig fm/sc-orig "$meta" "$w/home/state" >/dev/null || exit 3
    ! fm_slot_adopt_check "$fproj" "$wt" sc-orig fm/sc-orig "$meta" "$w/home/state" >/dev/null 2>&1 || exit 4
  ) || fail "fm_slot_check_copy / fm_slot_adopt_check failed bare-cache or foreign check (rc=$?)"

  # Set sc-orig lease to reclaiming -> relaunch must refuse
  "$PY_BIN" - "$w" <<'PY'
import glob, json, pathlib, sys
w = pathlib.Path(sys.argv[1])
lf = next(w.glob("home/workspace-custody/leases/*/sc-orig--g1.json"))
d = json.loads(lf.read_text()); d["state"] = "reclaiming"
lf.write_text(json.dumps(d, indent=2) + "\n")
PY
  rc=0; out=$(run_relaunch_direct "$w" sc-orig) || rc=$?
  [ "$rc" -ne 0 ] || fail "relaunch must refuse state=reclaiming"
  pass "live fm-spawn.sh exports, local-only, capacity, abort release, rollback relaunch, and slot checks verified"
}

test_parallel_scale_and_comprehensive_custody() {
  local work="$TMP_ROOT/core"
  mkdir -p "$work"
  "$PY_BIN" - "$ROOT/bin" "$work" <<'PY' || fail "20-way parallel acquire / WAL / forge / teardown / reap / sweep matrix failed"
import concurrent.futures, json, os, pathlib, shutil, subprocess, sys, time
bin_d, work = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
sys.path.insert(0, str(bin_d))
from fm_workspace_custody import CustodyConfig, WorkspaceCustody, WorkspaceRefusedError
from fm_workspace_custody_cli import check_task_supervision_state, verify_pr_merge_authenticated
from fm_workspace_custody_ops import collect_workspace_snapshot, finish_reclaimed_cleanup

def rgit(cwd, *a):
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}
    return subprocess.run(["git", "-C", str(cwd), *a], capture_output=True, text=True, check=True, env=env).stdout.strip()

def mk_repo(tag, slug=None):
    slug = slug or tag
    up, au = work / f"{tag}.git", work / f"{tag}-au"
    rgit(work, "init", "--bare", "--quiet", "--initial-branch=main", str(up))
    rgit(work, "clone", "--quiet", str(up), str(au))
    (au / "uv.lock").write_text("v=1\n")
    (au / "f.txt").write_text("base\n")
    rgit(au, "add", "."); rgit(au, "commit", "-q", "-m", "init"); rgit(au, "push", "-q", "origin", "main")
    return up, au, f"https://github.com/acme/{slug}.git"

def mk_env(name, up, url, repo_slug, mode="gh", tmux_mode="dead", now=5000):
    hd = work / f"{name}-home"
    sdir, ddir, cdir, shim = hd / "state", hd / "data", hd / "config", hd / "shim"
    for p in (sdir, ddir, cdir, shim): p.mkdir(parents=True, exist_ok=True)
    db = hd / "db.json"; db.write_text("{}")
    (hd / ".tasks.toml").write_text('backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n')
    (ddir / "backlog.md").write_text("# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n")
    (hd / "rel.txt").write_text("released\n")
    (cdir / "workspace-provider").write_text("custody-cow\n")
    (cdir / "backlog-backend").write_text("manual\n")
    (cdir / "workspace-custody-root").write_text(f"{work / 'shared-custody'}\n")
    if tmux_mode == "dead":
        t_scr = "#!/bin/sh\necho 'no server running on /tmp/tmux-1000/default' >&2\nexit 1\n"
    elif tmux_mode == "live":
        t_scr = (
            f"#!/bin/sh\ncase \"$*\" in *list-windows*) sed -n 's/^window=[^:]*://p' {str(sdir)!r}/*.meta 2>/dev/null ;; "
            "*pane_current_command*) echo claude ;; *list-panes*) echo '/dev/ttys000' ;; esac\nexit 0\n"
        )
    else:
        t_scr = "#!/bin/sh\necho 'transient error' >&2\nexit 1\n"
    (shim / "tmux").write_text(t_scr); os.chmod(shim / "tmux", 0o755)
    # Minimal shims for gh, glab, tea + ps override if live tmux needed
    gh_code = (
        f"#!/usr/bin/env {sys.executable}\nimport json, pathlib, sys\n"
        f"db = json.loads(pathlib.Path({str(db)!r}).read_text()); a = sys.argv[1:]\n"
        "if a[:2] == ['api', 'graphql']:\n"
        "    num = next(x.split('=',1)[1] for x in a if x.startswith('num='))\n"
        "    e = db.get(str(num))\n"
        "    if not e: print(json.dumps({'data':{'repository':{'pullRequest':{'state':'OPEN'}}}})); sys.exit(0)\n"
        "    ca = next((x.split('=',1)[1] for x in a if x.startswith('cAfter=')), None)\n"
        "    ta = next((x.split('=',1)[1] for x in a if x.startswith('tAfter=')), None)\n"
        "    commits = e['commits']\n"
        "    if e.get('paged'):\n"
        "        half = len(commits)//2\n"
        "        cs = commits[half:] if ca == 'p2' else commits[:half]\n"
        "        cn = {'hasNextPage': ca != 'p2', 'endCursor': 'p2'}\n"
        "        tl_nodes = [{'__typename':'PullRequestCommit','commit':{'oid':o,'committedDate':e.get('ct','2026-01-01T00:00:00Z')}} for o in cs]\n"
        "        if ta == 'p2': tl_nodes.append({'__typename':'MergedEvent','createdAt':e.get('mt','2026-01-02T00:00:00Z'),'commit':{'oid':e['mc']}})\n"
        "        tn = {'hasNextPage': ta != 'p2', 'endCursor': 'p2'}\n"
        "    else:\n"
        "        cs, cn = commits, {'hasNextPage': False}\n"
        "        tl_nodes = [{'__typename':'PullRequestCommit','commit':{'oid':o,'committedDate':e.get('ct','2026-01-01T00:00:00Z')}} for o in commits] + [{'__typename':'MergedEvent','createdAt':e.get('mt','2026-01-02T00:00:00Z'),'commit':{'oid':e['mc']}}]\n"
        "        tn = {'hasNextPage': False}\n"
        "    print(json.dumps({'data':{'repository':{'pullRequest':{'state':'MERGED','mergedAt':e.get('mt','2026-01-02T00:00:00Z'),'headRefName':e['branch'],'headRefOid':e.get('head_oid',commits[-1]),'isCrossRepository':e.get('cross',False),'headRepository':{'nameWithOwner':e.get('hrepo',e['repo'])},'mergeCommit':{'oid':e['mc']},'commits':{'pageInfo':cn,'nodes':[{'commit':{'oid':o,'committedDate':e.get('ct','2026-01-01T00:00:00Z')}} for o in cs]},'timelineItems':{'pageInfo':tn,'nodes':tl_nodes}}}}})); sys.exit(0)\n"
        "if len(a) >= 2 and a[0] == 'api' and '/pulls/' in a[1]:\n"
        "    e = db.get(a[1].rsplit('/',1)[-1]); print(json.dumps({'merged': bool(e), 'merge_commit_sha': e['mc'] if e else None})); sys.exit(0)\n"
        "sys.exit(1)\n"
    )
    (shim / "gh").write_text(gh_code); os.chmod(shim / "gh", 0o755)
    glab_code = (
        f"#!/usr/bin/env {sys.executable}\nimport json, pathlib, sys\n"
        f"db = json.loads(pathlib.Path({str(db)!r}).read_text()); a = sys.argv[1:]\n"
        "p = next((x for x in a if 'merge_requests/' in x), '')\n"
        "num = p.split('merge_requests/')[1].split('/')[0].split('?')[0]\n"
        "e = db.get(f'gl:{num}', {})\n"
        "if p.endswith('/versions') or '/versions?' in p:\n"
        "    vs = e.get('versions', [])\n"
        "    if e.get('trunc'): print('bad'); sys.exit(1)\n"
        "    if 'page=1' in p and len(vs) > 1: print(json.dumps([vs[0]])); sys.exit(0)\n"
        "    if 'page=2' in p and len(vs) > 1: print(json.dumps(vs[1:])); sys.exit(0)\n"
        "    print(json.dumps([] if 'page=2' in p or 'page=3' in p else vs)); sys.exit(0)\n"
        "if '/versions/' in p:\n"
        "    vid = int(p.rsplit('/',1)[-1])\n"
        "    print(json.dumps({'commits':[{'id':o} for o in e.get('vcommits', {}).get(str(vid), [])]})); sys.exit(0)\n"
        "print(json.dumps(e.get('mr', {}))); sys.exit(0)\n"
    )
    (shim / "glab").write_text(glab_code); os.chmod(shim / "glab", 0o755)
    tea_code = (
        f"#!/usr/bin/env {sys.executable}\nimport json, pathlib, sys\n"
        f"db = json.loads(pathlib.Path({str(db)!r}).read_text()); a = sys.argv[1:]\n"
        "if a[:2] == ['login', 'list']: print(json.dumps([{'name':'fj','url':'https://forgejo.example'}])); sys.exit(0)\n"
        "p = a[-1]; num = p.rsplit('/',1)[-1]; print(json.dumps(db.get(f'fj:{num}', {}))); sys.exit(0)\n"
    )
    (shim / "tea").write_text(tea_code); os.chmod(shim / "tea", 0o755)
    c = WorkspaceCustody(work / "shared-custody", url, repo_id=repo_slug, config=CustodyConfig(state_dir=sdir, now_epoch=now))
    c.ensure_bare_cache()
    rgit(c.bare_dir, "config", f"url.{up}.insteadOf", url)
    return hd, sdir, ddir, cdir, shim, db, c

def mk_dead():
    try: os.kill(9_999_999, 0)
    except ProcessLookupError: return 9_999_999
    except OSError: pass
    p = subprocess.Popen([sys.executable, "-c", "pass"], start_new_session=True); p.wait(); return p.pid

def wmeta(sdir, tid, r, pr="", backend="tmux", done=True, kind="ship", proj="", extra=""):
    c_root = str(pathlib.Path(r.worktree_path).parents[2])
    lines = [
        f"worktree={r.worktree_path}", f"branch={r.branch}", f"window=fm:fm-{tid}",
        f"backend={backend}", f"kind={kind}", "harness=claude",
        "workspace_provider=custody-cow", f"custody_root={c_root}", f"custody_repo_id={r.repo_id}",
        f"custody_gen={r.attempt_gen}", f"custody_worker_token={r.lease_nonce}",
        f"custody_port_base={r.port_base}", f"custody_pg_db={r.pg_database}", f"tasktmp={r.slot_tmpdir}",
    ]
    if pr: lines.append(f"pr={pr}")
    if proj: lines.append(f"project={proj}")
    if extra: lines.append(extra)
    (sdir / f"{tid}.meta").write_text("\n".join(lines) + "\n")
    (sdir / f"{tid}.busy-gen").write_text("g1.1.1\n")
    (sdir / f"{tid}.busy-state").write_text("v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=100\n")
    (sdir / f"{tid}.status").write_text("done [at=100]: ok\n" if done else "working [at=100]: busy\n")

# 1. C4: 20-way parallel acquire (< 2.0s each) + concurrent multi-repo uniqueness
dp = mk_dead()
up_p, au_p, url_p = mk_repo("par20")
up_q, au_q, url_q = mk_repo("parq")
root20 = work / "par20-root"
c20a = WorkspaceCustody(root20, str(up_p), repo_id="par20a")
c20b = WorkspaceCustody(root20, str(up_q), repo_id="par20b")
c20a.ensure_bare_cache(); c20b.ensure_bare_cache()
w_a, w_b = c20a.acquire("warm-a", holder_pid=dp), c20b.acquire("warm-b", holder_pid=dp)
def do_acq(idx):
    t0 = time.perf_counter()
    cust = c20a if idx < 20 else c20b
    rec = cust.acquire(f"p-{idx:02d}", holder_pid=dp)
    return time.perf_counter() - t0, rec
with concurrent.futures.ThreadPoolExecutor(max_workers=24) as pool:
    res20 = list(pool.map(do_acq, range(24)))
durs20, recs20 = [d for d, _ in res20[:20]], [r for _, r in res20] + [w_a, w_b]
assert max(durs20) < 2.0, f"20-way parallel acquire exceeded 2.0s: max={max(durs20):.3f}s"
assert len({r.port_base for r in recs20}) == 26 and len({r.pg_database for r in recs20}) == 26 and len({r.slot_tmpdir for r in recs20}) == 26
print(f"C4_20WAY_MAX_S={max(durs20):.3f}", flush=True)

# 2. C6/C7/C8/C9: Prior-gen gates, detached setsid child, WAL T1-T6, S2==S1 internal-admin nested wt, multi-forge & teardown
up1, au1, url1 = mk_repo("mainrepo")
hd, sdir, ddir, cdir, shim, db, cust = mk_env("cust1", up1, url1, "mainrepo", now=5000)
os.environ["PATH"] = f"{shim}:{os.environ['PATH']}"

# Prior-gen tests (unmerged<1800, detached child, open hold, open decision, inbox, paused, blocked, parent/nested dirty/stash/unlanded)
pg_unm = cust.acquire("pg-unm", holder_pid=dp); pg_unm.created_at = 4000; cust._write_lease(pg_unm)
wmeta(sdir, "pg-unm", pg_unm, proj=str(au1))
cust.acquire("pg-unm", attempt_gen=2, holder_pid=dp)
assert pathlib.Path(pg_unm.worktree_path).is_dir(), "unmerged <1800s prior gen removed!"

det_p = subprocess.Popen([sys.executable, "-c", "import os,sys; os.chdir(sys.argv[1]); sys.stdin.read()", pg_unm.worktree_path], stdin=subprocess.PIPE, start_new_session=True)
try:
    pg_det = cust.acquire("pg-det", holder_pid=dp)
    # Re-target detached child cwd to pg-det
    det_p2 = subprocess.Popen([sys.executable, "-c", "import os,sys; os.chdir(sys.argv[1]); sys.stdin.read()", pg_det.worktree_path], stdin=subprocess.PIPE, start_new_session=True)
    wmeta(sdir, "pg-det", pg_det, pr="https://github.com/acme/mainrepo/pull/10")
    db_d = json.loads(db.read_text()); mc1 = rgit(up1, "rev-parse", "main")
    db_d["10"] = {"branch": pg_det.branch, "repo": "acme/mainrepo", "mc": mc1, "commits": [pg_det.base_sha]}
    db.write_text(json.dumps(db_d))
    try:
        try:
            cust.acquire("pg-det", attempt_gen=2, holder_pid=dp)
            raise AssertionError("prior gen with detached setsid/chdir child must refuse")
        except WorkspaceRefusedError as e:
            assert e.code == "active_lease_conflict"
    finally:
        det_p2.kill(); det_p2.wait()
finally:
    det_p.kill(); det_p.wait()

# Supervision gates (hold, decision, inbox, paused, blocked) + internal-admin nested wt positive & WAL rollback
pg_cases = [
    ("pg-hold", "hold"), ("pg-dec", "decision"), ("pg-inb", "inbox"),
    ("pg-pau", "paused"), ("pg-blk", "blocked"), ("pg-st", "parent-stash"),
    ("pg-ndir", "nested-dirty"), ("pg-nst", "nested-stash"), ("pg-nunl", "nested-unlanded"),
]
for tid, kind_c in pg_cases:
    r1 = cust.acquire(tid, holder_pid=dp)
    wmeta(sdir, tid, r1, pr="https://github.com/acme/mainrepo/pull/10")
    wt_p = pathlib.Path(r1.worktree_path)
    if kind_c == "hold":
        subprocess.run([str(bin_d / "fm-captain-hold.sh"), "hold", tid, "--title", f"Hold {tid}", "--boundary", "owner-rule-change", "--if-no", "Keep", "--reason", "q?"], env=dict(os.environ, FM_HOME=str(hd), FM_STATE_OVERRIDE=str(sdir), FM_DATA_OVERRIDE=str(ddir), TASKS_AXI_BACKEND="markdown"), check=True)
    elif kind_c == "decision":
        (sdir / f"{tid}.status").write_text("needs-decision [at=100]: pick\ndone [at=101]: finished\n")
    elif kind_c == "inbox":
        (sdir / f"{tid}.inbox").mkdir(exist_ok=True); (sdir / f"{tid}.inbox" / "001.msg").write_text("steer\n")
    elif kind_c == "paused":
        (sdir / f"{tid}.status").write_text("paused [at=100 until=9999999999]: wait\ndone [at=101]: done\n")
    elif kind_c == "blocked":
        (sdir / f"{tid}.status").write_text("blocked: stop\n")
    elif kind_c == "parent-stash":
        (wt_p / "f.txt").write_text("stashed\n"); rgit(wt_p, "stash", "push", "-q", "-m", "my-wip")
    elif kind_c.startswith("nested-"):
        nwt = wt_p / "sub-wt"; rgit(cust.bare_dir, "worktree", "add", "--quiet", "-b", f"nest/{tid}", str(nwt), r1.base_sha)
        if kind_c == "nested-dirty": (nwt / "d.txt").write_text("dirty\n")
        elif kind_c == "nested-stash": (nwt / "f.txt").write_text("nst\n"); rgit(nwt, "stash", "push", "-q", "-m", "nest-st")
        else: (nwt / "u.txt").write_text("nu\n"); rgit(nwt, "add", "."); rgit(nwt, "commit", "-q", "-m", "nest unl")
    cust.acquire(tid, attempt_gen=2, holder_pid=dp)
    assert wt_p.is_dir(), f"{tid} ({kind_c}) was wrongly removed during next-gen acquire!"
    if kind_c == "hold":
        subprocess.run([str(bin_d / "fm-captain-hold.sh"), "answer", tid, "--decision-file", str(hd / "rel.txt"), "--release"], env=dict(os.environ, FM_HOME=str(hd), FM_STATE_OVERRIDE=str(sdir), FM_DATA_OVERRIDE=str(ddir), TASKS_AXI_BACKEND="markdown"), check=True)

# Clean merged internal-admin nested worktree + squash hold in refs/fm/custody/
r_nest_ok = cust.acquire("pg-ok", holder_pid=dp)
wt_ok = pathlib.Path(r_nest_ok.worktree_path)
(wt_ok / "ok.txt").write_text("sq\n"); rgit(wt_ok, "add", "."); rgit(wt_ok, "commit", "-q", "-m", "ok sq")
sq_ok = rgit(wt_ok, "rev-parse", "HEAD")
(au1 / "ok.txt").write_text("sq\n"); rgit(au1, "add", "."); rgit(au1, "commit", "-q", "-m", "squash ok"); rgit(au1, "push", "-q", "origin", "main")
mc_sq1 = rgit(up1, "rev-parse", "main")
n_ok = wt_ok / "sub-clean"; rgit(cust.bare_dir, "worktree", "add", "--quiet", "-b", "nest/pg-ok", str(n_ok), r_nest_ok.base_sha)
db_d = json.loads(db.read_text()); db_d["11"] = {"branch": r_nest_ok.branch, "repo": "acme/mainrepo", "mc": mc_sq1, "commits": [sq_ok]}; db.write_text(json.dumps(db_d))
wmeta(sdir, "pg-ok", r_nest_ok, pr="https://github.com/acme/mainrepo/pull/11")
cust.acquire("pg-ok", attempt_gen=2, holder_pid=dp)
assert not wt_ok.exists() and cust.read_lease("pg-ok", 1).state == "reclaimed"
assert rgit(cust.bare_dir, "rev-parse", f"refs/fm/custody/pg-ok/{sq_ok}") == sq_ok

# Read-only S2==S1 path-mapped parity across moved internal-admin nested worktree + WAL T1-T6 crash & conflict
r_wal = cust.acquire("wal-t1", holder_pid=dp); wt_w = pathlib.Path(r_wal.worktree_path)
n_w = wt_w / "sub-wal"; rgit(cust.bare_dir, "worktree", "add", "--quiet", "-b", "nest/wal-t1", str(n_w), r_wal.base_sha)
(n_w / "pinned.txt").write_text("exact-bytes\n")
rgit(n_w, "add", "."); rgit(n_w, "commit", "-q", "-m", "pinned"); rgit(au1, "fetch", str(n_w), "nest/wal-t1"); rgit(au1, "merge", "-q", "--ff-only", "FETCH_HEAD"); rgit(au1, "push", "-q", "origin", "main")
mc_w = rgit(up1, "rev-parse", "main")
_, s1 = collect_workspace_snapshot(wt_w, pathlib.Path(os.path.realpath(str(wt_w))), pathlib.Path(os.path.realpath(str(wt_w))), cust.bare_dir, r_wal.branch)
st_w = wt_w.parent / ".fm-reclaim-stage-wal-t1--g1-fixed"; st_w.mkdir(); sp_w = st_w / "payload"; os.rename(str(wt_w), str(sp_w))
_, s2 = collect_workspace_snapshot(wt_w, pathlib.Path(os.path.realpath(str(wt_w))), pathlib.Path(os.path.realpath(str(sp_w))), cust.bare_dir, r_wal.branch)
assert s1 == s2, f"S2 != S1 across staged move:\n{s1}\n{s2}"
# Rollback move back and verify byte-identical file + T1..T6 + conflict + concurrent sibling stage safety
os.rename(str(sp_w), str(wt_w)); st_w.rmdir()
assert (n_w / "pinned.txt").read_text() == "exact-bytes\n"
# Sibling stage dir must NOT be wiped by concurrent finish_reclaimed_cleanup
sib_stage = cust.workspaces_dir / ".fm-reclaim-stage-other--g1-abc"; (sib_stage / "payload").mkdir(parents=True)
(sib_stage / "manifest.json").write_text("{}")
# WAL reclaiming recovery + both_exist, neither_exist, and stage_dir-without-manifest rows
r_wal.state, r_wal.stage_dir, r_wal.stage_payload = "reclaiming", str(wt_w.parent / ".fm-reclaim-stage-wal-t1--g1-r"), str(wt_w.parent / ".fm-reclaim-stage-wal-t1--g1-r/payload")
pathlib.Path(r_wal.stage_payload).mkdir(parents=True); (pathlib.Path(r_wal.stage_dir) / "manifest.json").write_text("{}")
_, conflict_b = cust._recover_wal_state(r_wal)
assert conflict_b == "protected_recovery_conflict" and sib_stage.is_dir()
shutil.rmtree(r_wal.stage_dir)
r_wal.worktree_path = str(wt_w.parent / "missing-wt--g1")
_, conflict_n = cust._recover_wal_state(r_wal)
assert conflict_n == "protected_recovery_conflict"
r_wal.worktree_path = str(wt_w)
r_wal.state, r_wal.stage_dir, r_wal.stage_payload = "active", str(wt_w.parent / ".fm-reclaim-stage-wal-t1--g1-nom"), ""
pathlib.Path(r_wal.stage_dir).mkdir(parents=True)
_, nom_rc = cust._recover_wal_state(r_wal)
assert nom_rc is None and not pathlib.Path(r_wal.stage_dir).exists() and sib_stage.is_dir()
r_wal.state, r_wal.stage_dir, r_wal.stage_payload = "active", "", ""
cust._write_lease(r_wal)

# Multi-forge tests: GH C_post, 2-page >100 commits, foreign fork 0-commit, GitLab 2-page vs truncated, Forgejo Path A vs B
db_d = json.loads(db.read_text())
db_d["12"] = {"branch": "fm/cpost", "repo": "acme/mainrepo", "mc": mc_w, "commits": [pg_unm.base_sha], "head_oid": "deadbeef"*5}
db_d["13"] = {"branch": "fm/paged", "repo": "acme/mainrepo", "mc": mc_w, "commits": [pg_unm.base_sha]*102, "paged": True}
db_d["14"] = {"branch": "fm/fork0", "repo": "acme/mainrepo", "mc": mc_w, "commits": [pg_unm.base_sha], "cross": True, "hrepo": "evil/mainrepo"}
db_d["gl:5"] = {"versions": [{"id": 1, "created_at": "2026-01-01T00:00:00Z"}, {"id": 2, "created_at": "2026-01-02T00:00:00Z"}], "vcommits": {"2": [pg_unm.base_sha]}, "mr": {"state": "merged", "merged_at": "2026-01-03T00:00:00Z", "source_branch": "fm/gl1", "sha": pg_unm.base_sha, "merge_commit_sha": mc_w, "source_project_id": 7, "target_project_id": 7}}
db_d["fj:9"] = {"merged": True, "merged_at": "2026-01-02T00:00:00Z", "merge_commit_sha": mc_w, "head": {"ref": "fm/fj1", "repo": {"full_name": "acme/fjrepo"}}}
db.write_text(json.dumps(db_d))
r_cp = cust.acquire("cpost", holder_pid=dp); wmeta(sdir, "cpost", r_cp, pr="https://github.com/acme/mainrepo/pull/12")
assert not verify_pr_merge_authenticated(sdir, "cpost", cust.bare_dir, r_cp, {"pr": "https://github.com/acme/mainrepo/pull/12"})["authenticated"]
r_pg = cust.acquire("paged", holder_pid=dp); wmeta(sdir, "paged", r_pg, pr="https://github.com/acme/mainrepo/pull/13")
assert verify_pr_merge_authenticated(sdir, "paged", cust.bare_dir, r_pg, {"pr": "https://github.com/acme/mainrepo/pull/13"})["authenticated"]
r_fk = cust.acquire("fork0", holder_pid=dp); wmeta(sdir, "fork0", r_fk, pr="https://github.com/acme/mainrepo/pull/14")
assert verify_pr_merge_authenticated(sdir, "fork0", cust.bare_dir, r_fk, {"pr": "https://github.com/acme/mainrepo/pull/14"})["reason"] == "foreign_fork_pr"

# GitLab & Forgejo origin checks
gl_url = "https://gitlab.example.com/acme/glrepo.git"
gl_h, gl_s, _, _, _, gl_db, gl_c = mk_env("gl", up1, gl_url, "glrepo")
gl_db.write_text(json.dumps(db_d))
r_gl = gl_c.acquire("gl1", holder_pid=dp); wmeta(gl_s, "gl1", r_gl, pr="https://gitlab.example.com/acme/glrepo/-/merge_requests/5")
assert verify_pr_merge_authenticated(gl_s, "gl1", gl_c.bare_dir, r_gl, {"pr": "https://gitlab.example.com/acme/glrepo/-/merge_requests/5"})["authenticated"]
db_d["gl:5"]["trunc"] = True; gl_db.write_text(json.dumps(db_d))
gl_tr = verify_pr_merge_authenticated(gl_s, "gl1", gl_c.bare_dir, r_gl, {"pr": "https://gitlab.example.com/acme/glrepo/-/merge_requests/5"})
assert gl_tr["authenticated"] and not gl_tr["immutable_boundary_verified"]

fj_url = "https://forgejo.example/acme/fjrepo.git"
fj_h, fj_s, _, _, _, fj_db, fj_c = mk_env("fj", up1, fj_url, "fjrepo")
fj_db.write_text(json.dumps(db_d))
r_fj = fj_c.acquire("fj1", holder_pid=dp); wmeta(fj_s, "fj1", r_fj, pr="https://forgejo.example/acme/fjrepo/pulls/9")
fj_f = verify_pr_merge_authenticated(fj_s, "fj1", fj_c.bare_dir, r_fj, {"pr": "https://forgejo.example/acme/fjrepo/pulls/9"})
assert fj_f["authenticated"] and not fj_f["immutable_boundary_verified"]
assert fj_c.check_instant_eligible("fj1", fj_s)["eligible"] # Path A ancestor base_sha
(pathlib.Path(r_fj.worktree_path) / "sq.txt").write_text("sq\n"); rgit(r_fj.worktree_path, "add", "."); rgit(r_fj.worktree_path, "commit", "-q", "-m", "fj sq")
assert fj_c.check_instant_eligible("fj1", fj_s)["reason"] == "forgejo_merge_boundary_unavailable"

# Teardown, idle-reap (0 and 1), and copy-sweep across rollback (treehouse)
td_url = url1
th_h, th_s, th_d, th_cdir, th_shim, th_db, th_c = mk_env("routes", up1, td_url, "mainrepo", now=5000)
mc_r = rgit(up1, "rev-parse", "main")
th_db.write_text(json.dumps({"20": {"branch": "fm/td-ok", "repo": "acme/mainrepo", "mc": mc_r, "commits": [pg_unm.base_sha]}, "21": {"branch": "fm/reap-ok", "repo": "acme/mainrepo", "mc": mc_r, "commits": [pg_unm.base_sha]}}))
# Sibling stash must NOT block clean teardown; matching stash & dirty MUST block; 0o444 hardlink seed survives without chmod
r_td = th_c.acquire("td-ok", holder_pid=dp); wmeta(th_s, "td-ok", r_td, pr="https://github.com/acme/mainrepo/pull/20", proj=str(au1))
seed_ro = work / "seed-ro-hardlink.py"; seed_ro.write_text("# ro\n"); os.chmod(seed_ro, 0o444)
ro_sub = pathlib.Path(r_td.worktree_path) / ".venv/lib"; ro_sub.mkdir(parents=True, exist_ok=True); os.link(seed_ro, ro_sub / "ro.py")
r_sib = th_c.acquire("td-sib", holder_pid=dp); (pathlib.Path(r_sib.worktree_path) / "f.txt").write_text("sib\n"); rgit(r_sib.worktree_path, "stash", "push", "-q", "-m", "sib")
(th_cdir / "workspace-provider").write_text("treehouse\n") # Toggle rollback!
env_rt = dict(os.environ, GIT_TERMINAL_PROMPT="0", FM_ROOT_OVERRIDE="", FM_HOME=str(th_h), FM_STATE_OVERRIDE=str(th_s), FM_DATA_OVERRIDE=str(th_d), FM_CONFIG_OVERRIDE=str(th_cdir), FM_COPY_SWEEP_TREEHOUSE_ROOT=str(work / "no-treehouse"), FM_DURATION_HOME=str(th_h), PATH=f"{th_shim}:{os.environ['PATH']}")
td_res = subprocess.run(["/bin/bash", str(bin_d / "fm-teardown.sh"), "td-ok"], env=env_rt, capture_output=True, text=True)
assert td_res.returncode == 0, f"td-ok rc={td_res.returncode} out={td_res.stdout!r} err={td_res.stderr!r}"
assert not pathlib.Path(r_td.worktree_path).exists() and (os.lstat(seed_ro).st_mode & 0o777) == 0o444

# Read-only bare refs fail closed during squash custody hold without removing worktree
r_ro = th_c.acquire("td-ro", holder_pid=dp)
(pathlib.Path(r_ro.worktree_path) / "ro.txt").write_text("ro\n"); rgit(r_ro.worktree_path, "add", "."); rgit(r_ro.worktree_path, "commit", "-q", "-m", "ro")
ro_sq = rgit(r_ro.worktree_path, "rev-parse", "HEAD")
(au1 / "ro.txt").write_text("ro\n"); rgit(au1, "add", "."); rgit(au1, "commit", "-q", "-m", "squash ro"); rgit(au1, "push", "-q", "origin", "main")
mc_ro = rgit(up1, "rev-parse", "main")
wmeta(th_s, "td-ro", r_ro, pr="https://github.com/acme/mainrepo/pull/20", proj=str(au1))
th_db.write_text(json.dumps({"20": {"branch": r_ro.branch, "repo": "acme/mainrepo", "mc": mc_ro, "commits": [ro_sq]}, "21": {"branch": "fm/reap-ok", "repo": "acme/mainrepo", "mc": mc_ro, "commits": [pg_unm.base_sha]}}))
ro_refs = th_c.bare_dir / "refs"; ro_heads = ro_refs / "heads"; ro_refs.mkdir(parents=True, exist_ok=True); (ro_refs / "fm").mkdir(parents=True, exist_ok=True)
os.chmod(ro_refs / "fm", 0o555); os.chmod(ro_refs, 0o555)
try:
    if os.geteuid() != 0:
        _r593 = subprocess.run(["/bin/bash", str(bin_d / "fm-teardown.sh"), "td-ro"], env=env_rt, capture_output=True, text=True)
        assert _r593.returncode != 0, f"td-ro must fail read-only refs: out={_r593.stdout!r} err={_r593.stderr!r}"
        assert pathlib.Path(r_ro.worktree_path).is_dir()
finally:
    os.chmod(ro_refs, 0o755); os.chmod(ro_refs / "fm", 0o755)
_r597 = subprocess.run(["/bin/bash", str(bin_d / "fm-teardown.sh"), "td-ro"], env=env_rt, capture_output=True, text=True)
assert _r597.returncode == 0 and not pathlib.Path(r_ro.worktree_path).exists(), f"td-ro retry rc={_r597.returncode} out={_r597.stdout!r} err={_r597.stderr!r}"

# Forced drop-file requirement + verified quarantine bundle + --no-tags external custody ref
r_frc = th_c.acquire("td-frc", holder_pid=dp); wt_f = pathlib.Path(r_frc.worktree_path)
(wt_f / "un.txt").write_text("un\n"); rgit(wt_f, "add", "."); rgit(wt_f, "commit", "-q", "-m", "unl"); unl_f = rgit(wt_f, "rev-parse", "HEAD")
ext_c = wt_f / "ext-clone"; ext_c.mkdir(); rgit(ext_c, "init", "-q", "-b", "main"); (ext_c / "e.txt").write_text("ext\n"); rgit(ext_c, "add", "."); rgit(ext_c, "commit", "-q", "-m", "extc")
ext_sha = rgit(ext_c, "rev-parse", "HEAD")
wmeta(th_s, "td-frc", r_frc, proj=str(au1))
_r605 = subprocess.run(["/bin/bash", str(bin_d / "fm-teardown.sh"), "td-frc"], env=env_rt, capture_output=True, text=True)
assert _r605.returncode != 0, f"td-frc unforced must fail: out={_r605.stdout!r} err={_r605.stderr!r}"
_r606 = subprocess.run(["/bin/bash", str(bin_d / "fm-teardown.sh"), "td-frc", "--force"], env=env_rt, capture_output=True, text=True)
assert _r606.returncode != 0, f"td-frc --force without drop-file must fail: out={_r606.stdout!r} err={_r606.stderr!r}"
drop_f = work / "drop.txt"; drop_f.write_text("approved drop\n")
_r608 = subprocess.run(["/bin/bash", str(bin_d / "fm-teardown.sh"), "td-frc", "--force", "--drop-file", str(drop_f)], env=env_rt, capture_output=True, text=True)
assert _r608.returncode == 0, f"td-frc --force --drop-file rc={_r608.returncode} out={_r608.stdout!r} err={_r608.stderr!r}"
rec_f = th_c.read_lease("td-frc", 1)
assert rec_f.state == "reclaimed" and rec_f.quarantine_bundle and pathlib.Path(rec_f.quarantine_bundle).is_file()
rgit(th_c.bare_dir, "bundle", "verify", rec_f.quarantine_bundle)
assert rgit(th_c.bare_dir, "rev-parse", f"refs/fm/quarantine/td-frc/g1-{unl_f[:12]}") == unl_f
assert any(rgit(th_c.bare_dir, "rev-parse", ref) == ext_sha for ref in rgit(th_c.bare_dir, "for-each-ref", "--format=%(refname)", "refs/fm/custody/td-frc").splitlines())

# Instant reclaim (scan + reap), merge-prune (FM_IDLE_REAP_MERGE_PRUNE=1), and copy-sweep across rollback + 1799s vs 1801s
r_rp = th_c.acquire("reap-ok", holder_pid=dp); wmeta(th_s, "reap-ok", r_rp, pr="https://github.com/acme/mainrepo/pull/21", proj=str(au1))
r_unm1 = th_c.acquire("grace-1799", holder_pid=dp); r_unm1.created_at = 3201; th_c._write_lease(r_unm1); wmeta(th_s, "grace-1799", r_unm1, proj=str(au1))
scan_o = subprocess.run(["/bin/bash", str(bin_d / "fm-idle-session-reap.sh"), "scan"], env=dict(env_rt, FM_COPY_SWEEP_NOW="5000"), capture_output=True, text=True, check=True).stdout
assert "reap\treap-ok\tship\t0\t" in scan_o and ("wait-grace\tgrace-1799" in scan_o or "awaiting-merge\tgrace-1799" in scan_o or "awaiting-pipeline\tgrace-1799" in scan_o), scan_o
assert pathlib.Path(r_rp.worktree_path).is_dir() # read-only scan kept it!
# FM_IDLE_REAP_MERGE_PRUNE=1 classification agrees
mp_o = subprocess.run(["/bin/bash", "-c", '. "$1/fm-idle-reap-lib.sh" && FM_IDLE_REAP_MERGE_PRUNE=1 fm_idle_reap_classify "$2" "$3" "$4" "$5" && printf "%s\\n" "$IDLE_REAP_CLASS"', "_", str(bin_d), str(th_h), str(th_s), str(th_d), "reap-ok"], env=dict(env_rt, FM_COPY_SWEEP_NOW="5000"), capture_output=True, text=True, check=True).stdout.strip()
assert mp_o == "reap"
assert subprocess.run(["/bin/bash", str(bin_d / "fm-idle-session-reap.sh"), "reap"], env=dict(env_rt, FM_COPY_SWEEP_NOW="5000"), capture_output=True).returncode == 0
assert not pathlib.Path(r_rp.worktree_path).exists() and pathlib.Path(r_unm1.worktree_path).is_dir()

# Real bin/fm-merge-prune.sh driver on custody-cow: squash PR instant-reclaims cleanly with custody ref, while unmerged/unk/dirty/nested-dirty protect
r_mp = th_c.acquire("mp-ok", holder_pid=dp); wt_mp = pathlib.Path(r_mp.worktree_path)
(wt_mp / "mp.txt").write_text("mp\n"); rgit(wt_mp, "add", "."); rgit(wt_mp, "commit", "-q", "-m", "mp sq"); sq_mp = rgit(wt_mp, "rev-parse", "HEAD")
(au1 / "mp.txt").write_text("mp\n"); rgit(au1, "add", "."); rgit(au1, "commit", "-q", "-m", "mp sq main"); rgit(au1, "push", "-q", "origin", "main")
mc_mp = rgit(up1, "rev-parse", "main")
th_db.write_text(json.dumps({"20": {"branch": "fm/td-ok", "repo": "acme/mainrepo", "mc": mc_mp, "commits": [pg_unm.base_sha]}, "21": {"branch": "fm/reap-ok", "repo": "acme/mainrepo", "mc": mc_mp, "commits": [pg_unm.base_sha]}, "22": {"branch": r_mp.branch, "repo": "acme/mainrepo", "mc": mc_mp, "commits": [sq_mp]}}))
wmeta(th_s, "mp-ok", r_mp, pr="https://github.com/acme/mainrepo/pull/22", proj=str(au1))
mp_not = th_s / "mp-ok.pr-poll-merge-notified"; mp_not.write_text("fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\nacme/mainrepo\n22\n"); os.chmod(mp_not, 0o600)
subprocess.run(["/bin/bash", str(bin_d / "fm-merge-prune.sh"), "arm", "mp-ok"], env=dict(env_rt, FM_MERGE_PRUNE="1", FM_COPY_SWEEP_NOW="5000"), check=True)
subprocess.run(["/bin/bash", str(bin_d / "fm-merge-prune.sh"), "run", "mp-ok", "--now"], env=dict(env_rt, FM_MERGE_PRUNE="1", FM_COPY_SWEEP_NOW="5000"), check=True)
assert not wt_mp.exists() and not (th_s / "mp-ok.merge-prune").exists() and not (th_s / "mp-ok.meta").exists(), (
    f"mp-ok kept: wt={wt_mp.exists()} mp={(th_s / 'mp-ok.merge-prune').exists()} meta={(th_s / 'mp-ok.meta').exists()} "
    f"log={(th_d / 'mp-ok' / 'merge-prune.log').read_text() if (th_d / 'mp-ok' / 'merge-prune.log').exists() else 'NONE'} "
    f"rec={(th_s / 'mp-ok.merge-prune').read_text() if (th_s / 'mp-ok.merge-prune').exists() else 'NONE'}"
)
assert rgit(th_c.bare_dir, "rev-parse", f"refs/fm/custody/mp-ok/{sq_mp}") == sq_mp
assert "reaped: teardown completed" in (th_d / "mp-ok" / "merge-prune.log").read_text()
# Negative protection through real bin/fm-merge-prune.sh (dirty + nested-dirty keep worktree)
for mp_tid, is_nd in (("mp-dir", False), ("mp-nd", True)):
    r_mn = th_c.acquire(mp_tid, holder_pid=dp); wmeta(th_s, mp_tid, r_mn, pr="https://github.com/acme/mainrepo/pull/21", proj=str(au1))
    mn_n = th_s / f"{mp_tid}.pr-poll-merge-notified"; mn_n.write_text("fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\nacme/mainrepo\n21\n"); os.chmod(mn_n, 0o600)
    if is_nd:
        n_m = pathlib.Path(r_mn.worktree_path) / "nw"; rgit(th_c.bare_dir, "worktree", "add", "-q", "-b", f"nest/{mp_tid}", str(n_m), r_mn.base_sha); (n_m / "d.txt").write_text("x\n")
    else:
        (pathlib.Path(r_mn.worktree_path) / "d.txt").write_text("x\n")
    subprocess.run(["/bin/bash", str(bin_d / "fm-merge-prune.sh"), "arm", mp_tid], env=dict(env_rt, FM_MERGE_PRUNE="1", FM_COPY_SWEEP_NOW="5000"), check=True)
    subprocess.run(["/bin/bash", str(bin_d / "fm-merge-prune.sh"), "run", mp_tid, "--now"], env=dict(env_rt, FM_MERGE_PRUNE="1", FM_COPY_SWEEP_NOW="5000"), check=True)
    assert pathlib.Path(r_mn.worktree_path).is_dir(), f"{mp_tid} must stay under fm-merge-prune.sh!"

# Sweep under rollback treehouse preserves 1799s unmerged, quarantines clean unlanded at 1801s (not deleted!), and sweeps clean merged
r_sw_u = th_c.acquire("sw-1801", holder_pid=dp); r_sw_u.created_at = 3199; th_c._write_lease(r_sw_u); wmeta(th_s, "sw-1801", r_sw_u, proj=str(au1))
(pathlib.Path(r_sw_u.worktree_path) / "u.txt").write_text("u\n"); rgit(r_sw_u.worktree_path, "add", "."); rgit(r_sw_u.worktree_path, "commit", "-q", "-m", "u")
sw_o = subprocess.run(["/bin/bash", str(bin_d / "fm-copy-sweep.sh"), "--apply"], env=dict(env_rt, FM_COPY_SWEEP_NOW="5000", FM_COPY_SWEEP_INTERVAL="0"), capture_output=True, text=True).stdout
assert "protected_grace: grace-1799" in sw_o and "quarantined_unlanded: sw-1801" in sw_o and pathlib.Path(r_sw_u.worktree_path).is_dir() and pathlib.Path(r_unm1.worktree_path).is_dir()

# Quiet empty sweep when zero leases exist
empty_h, _, empty_d, empty_c, empty_sh, _, _ = mk_env("empty", up1, url1, "emptyrepo")
(empty_c / "workspace-custody-root").write_text(f"{work / 'empty-custody'}\n")
eq_out = subprocess.run(["/bin/bash", str(bin_d / "fm-copy-sweep.sh"), "--apply"], env=dict(os.environ, GIT_TERMINAL_PROMPT="0", FM_ROOT_OVERRIDE="", FM_HOME=str(empty_h), FM_STATE_OVERRIDE=str(empty_h/"state"), FM_DATA_OVERRIDE=str(empty_d), FM_CONFIG_OVERRIDE=str(empty_c), FM_COPY_SWEEP_TREEHOUSE_ROOT=str(work / "empty-treehouse"), PATH=f"{empty_sh}:{os.environ['PATH']}"), capture_output=True, text=True, check=True).stdout
assert "custody-sweep" not in eq_out, eq_out

# Negative PTY control: 401 Basic-auth remote must fail closed without GIT_TERMINAL_PROMPT hang
import http.server, pty, select, threading
class _Auth401(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(401); self.send_header("WWW-Authenticate", 'Basic realm="GitHub"'); self.end_headers()
    def log_message(self, *a): pass
_srv = http.server.HTTPServer(("127.0.0.1", 0), _Auth401)
threading.Thread(target=_srv.serve_forever, daemon=True).start()
try:
    th401, cl401 = work / "th-401", work / "th-401" / "p1" / "1"
    h401 = work / "h-401"
    for p in (h401 / "state", h401 / "data", h401 / "config", cl401): p.mkdir(parents=True, exist_ok=True)
    rgit(cl401, "init", "-q", "-b", "main"); (cl401 / ".gitignore").write_text(".claude/\n"); (cl401 / "f.txt").write_text("1\n")
    rgit(cl401, "add", "."); rgit(cl401, "commit", "-q", "-m", "i")
    rgit(cl401, "remote", "add", "origin", f"http://127.0.0.1:{_srv.server_port}/acme/priv.git")
    n401 = cl401 / ".claude" / "worktrees" / "w1"
    rgit(cl401, "worktree", "add", "-q", "-b", "feat/x", str(n401), "main")
    (th401 / "p1" / "treehouse-state.json").write_text(json.dumps({"worktrees": [{"name": "1", "path": str(cl401)}]}) + "\n")
    def _run_pty(cmd, env):
        pid, fd = pty.fork()
        if pid == 0: os.execve(cmd[0], cmd, env)
        buf, rc = b"", None
        dl = time.monotonic() + 60.0  # fixed-wait: negative-assertion - detect interactive git terminal prompt hang without blocking
        try:
            while time.monotonic() < dl:  # fixed-wait: negative-assertion - bounded read for terminal prompt detection
                rl, _, _ = select.select([fd], [], [], 0.1)
                if fd in rl:
                    try:
                        d = os.read(fd, 4096)
                        if d: buf += d
                    except OSError: pass
                    assert b"Username" not in buf and b"Password" not in buf, f"interactive prompt hang: {buf!r}"
                wp, st = os.waitpid(pid, os.WNOHANG)
                if wp == pid: rc = os.waitstatus_to_exitcode(st); break
            assert rc is not None, f"PTY timed out waiting for promptless exit: {buf!r}"
        finally:
            if rc is None: os.kill(pid, 9); os.waitpid(pid, 0)
            os.close(fd)
        return rc, buf.decode("utf-8", "replace")
    e401 = {k: v for k, v in os.environ.items() if k != "GIT_TERMINAL_PROMPT"}
    e401.update({"FM_ROOT_OVERRIDE": "", "FM_HOME": str(h401), "FM_STATE_OVERRIDE": str(h401/"state"), "FM_DATA_OVERRIDE": str(h401/"data"), "FM_CONFIG_OVERRIDE": str(h401/"config"), "FM_COPY_SWEEP_TREEHOUSE_ROOT": str(th401), "FM_COPY_SWEEP_INTERVAL": "0", "FM_DURATION_HOME": str(h401)})
    sw401_rc, sw401_out = _run_pty(["/bin/bash", str(bin_d / "fm-copy-sweep.sh"), "--apply"], e401)
    assert sw401_rc == 0 and "HELD-UNPUSHED" in sw401_out, (sw401_rc, sw401_out)
    tc_rc, tc_out = _run_pty(["/bin/bash", "-c", '. "$1/fm-task-copy-lib.sh" && fm_task_copy_resolve_default "$2" "$2"', "_", str(bin_d), str(cl401)], e401)
    assert tc_rc != 0, (tc_rc, tc_out)
    sh401 = h401 / "shim"; sh401.mkdir(exist_ok=True)
    (sh401 / "tmux").write_text("#!/bin/sh\necho 'no server running on /tmp/tmux-1000/default' >&2\nexit 1\n"); os.chmod(sh401 / "tmux", 0o755)
    (sh401 / "treehouse").write_text("#!/bin/sh\nexit 1\n"); os.chmod(sh401 / "treehouse", 0o755)
    (sh401 / "gh").write_text("#!/bin/sh\nexit 1\n"); os.chmod(sh401 / "gh", 0o755)
    (h401 / "state" / "td401.meta").write_text(f"worktree={n401}\nproject={cl401}\nbranch=feat/x\nwindow=fm:fm-td401\nbackend=tmux\nkind=ship\nworkspace_provider=treehouse\n")
    (h401 / "state" / "td401.status").write_text("done [at=100]: ok\n")
    td401_rc, td401_out = _run_pty(["/bin/bash", str(bin_d / "fm-teardown.sh"), "td401"], dict(e401, PATH=f"{sh401}:{os.environ['PATH']}"))
    assert td401_rc != 0 and "not landed" in td401_out, (td401_rc, td401_out)
finally:
    _srv.shutdown()
print("PART_C_OK")
PY
  pass "20-way parallel scale, multi-repo global isolation, WAL/S2==S1, forge boundaries, teardown & rollback routes verified"
}

test_slice2_fault_controls() {
  local work="$TMP_ROOT/faults"
  mkdir -p "$work"
  "$PY_BIN" - "$ROOT/bin" "$work" <<'PY' || fail "Slice-2 seeded single-sensor fault controls failed"
import concurrent.futures, json, os, pathlib, shutil, subprocess, sys

src_bin, work = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])

def prep_sb(name):
    b = work / name / "bin"
    b.mkdir(parents=True, exist_ok=True)
    for item in src_bin.iterdir():
        if item.is_file(): shutil.copy2(item, b / item.name)
    if (src_bin / "backends").is_dir():
        shutil.copytree(src_bin / "backends", b / "backends", dirs_exist_ok=True)
    return b

def run_probe(name, bd, code):
    res = subprocess.run([sys.executable, "-c", f"import sys; sys.path.insert(0, {str(bd)!r})\n{code}"], capture_output=True, text=True)
    assert res.returncode == 42, f"fault {name!r} expected exact breach code 42, got {res.returncode}!\nstdout={res.stdout}\nstderr={res.stderr}"

PRE = (
    "import concurrent.futures, json, os, pathlib, shutil, subprocess, sys\n"
    "from fm_workspace_custody import CustodyConfig, WorkspaceCustody, WorkspaceRefusedError\n"
    "from fm_workspace_custody_cli import verify_pr_merge_authenticated\n"
    "from fm_workspace_custody_ops import collect_workspace_snapshot\n"
    "def rgit(cwd, *a):\n"
    "    env = {k:v for k,v in os.environ.items() if k not in ('GIT_DIR','GIT_WORK_TREE','GIT_INDEX_FILE','GIT_COMMON_DIR')}\n"
    "    return subprocess.run(['git','-C',str(cwd),*a],capture_output=True,text=True,check=True,env=env).stdout.strip()\n"
    "def setup(w, tm_mode='dead', now=5000):\n"
    "    up, au = w/'up.git', w/'au'\n"
    "    rgit(w, 'init','--bare','--quiet','--initial-branch=main',str(up)); rgit(w,'clone','--quiet',str(up),str(au))\n"
    "    (au/'uv.lock').write_text('v=1\\n'); (au/'f').write_text('1\\n'); rgit(au,'add','.'); rgit(au,'commit','-q','-m','init'); rgit(au,'push','-q','origin','main')\n"
    "    hd = w/'home'; sd = hd/'state'; dd = hd/'data'; cd = hd/'config'; sh = hd/'shim'\n"
    "    for p in (sd,dd,cd,sh): p.mkdir(parents=True, exist_ok=True)\n"
    "    (cd/'workspace-provider').write_text('custody-cow\\n'); (cd/'backlog-backend').write_text('manual\\n')\n"
    "    (hd/'.tasks.toml').write_text('backend = \"markdown\"\\n\\n[markdown]\\npath = \"data/backlog.md\"\\n')\n"
    "    (dd/'backlog.md').write_text('# Backlog\\n\\n## In flight\\n\\n## Queued\\n\\n## Done\\n')\n"
    "    db = hd/'db.json'; db.write_text('{}')\n"
    "    t_sh = '#!/bin/sh\\necho \"no server running on /tmp/tmux-1000/default\" >&2\\nexit 1\\n' if tm_mode=='dead' else (f'#!/bin/sh\\ncase \"$*\" in *list-windows*) sed -n \"s/^window=[^:]*://p\" {str(sd)!r}/*.meta 2>/dev/null ;; *pane_current_command*) echo claude ;; *list-panes*) echo /dev/ttys000 ;; esac\\nexit 0\\n' if tm_mode=='live' else '#!/bin/sh\\necho transient error >&2\\nexit 1\\n')\n"
    "    (sh/'tmux').write_text(t_sh); os.chmod(sh/'tmux',0o755)\n"
    "    g = ('#!/usr/bin/env '+sys.executable+'\\nimport json,pathlib,sys\\ndb=json.loads(pathlib.Path('+repr(str(db))+').read_text()); a=sys.argv[1:]\\nif a[:2]==[\"api\",\"graphql\"]:\\n num=next(x.split(\"=\",1)[1] for x in a if x.startswith(\"num=\")); e=db.get(str(num))\\n if not e: print(json.dumps({\"data\":{\"repository\":{\"pullRequest\":{\"state\":\"OPEN\"}}}})); sys.exit(0)\\n cs=[{\"commit\":{\"oid\":o,\"committedDate\":\"2026-01-01T00:00:00Z\"}} for o in e[\"commits\"]]; tl=[{\"__typename\":\"PullRequestCommit\",\"commit\":{\"oid\":o,\"committedDate\":\"2026-01-01T00:00:00Z\"}} for o in e[\"commits\"]]+[{\"__typename\":\"MergedEvent\",\"createdAt\":\"2026-01-02T00:00:00Z\",\"commit\":{\"oid\":e[\"mc\"]}}]\\n print(json.dumps({\"data\":{\"repository\":{\"pullRequest\":{\"state\":\"MERGED\",\"mergedAt\":\"2026-01-02T00:00:00Z\",\"headRefName\":e[\"branch\"],\"headRefOid\":e.get(\"head_oid\",e[\"commits\"][-1]),\"isCrossRepository\":e.get(\"cross\",False),\"headRepository\":{\"nameWithOwner\":e.get(\"hrepo\",e[\"repo\"])},\"mergeCommit\":{\"oid\":e[\"mc\"]},\"commits\":{\"pageInfo\":{\"hasNextPage\":False},\"nodes\":cs},\"timelineItems\":{\"pageInfo\":{\"hasNextPage\":False},\"nodes\":tl}}}}})); sys.exit(0)\\nelif len(a)>=2 and a[0]==\"api\" and \"/pulls/\" in a[1]:\\n e=db.get(a[1].rsplit(\"/\",1)[-1]); print(json.dumps({\"merged\":bool(e),\"merge_commit_sha\":e[\"mc\"] if e else None})); sys.exit(0)\\nelse: sys.exit(1)\\n')\n"
    "    (sh/'gh').write_text(g); os.chmod(sh/'gh',0o755)\n"
    "    url='https://github.com/acme/repo.git'; c=WorkspaceCustody(hd/'workspace-custody',url,config=CustodyConfig(state_dir=sd,now_epoch=now))\n"
    "    c.ensure_bare_cache(); rgit(c.bare_dir,'config',f'url.{up}.insteadOf',url); os.environ['PATH']=f'{sh}:'+os.environ['PATH']\n"
    "    try:\n        os.kill(9_999_999, 0); dp=subprocess.Popen([sys.executable,'-c','pass'],start_new_session=True); dp.wait(); dp_pid=dp.pid\n    except ProcessLookupError: dp_pid=9_999_999\n"
    "    return hd,sd,dd,cd,sh,db,up,au,c,dp_pid\n"
    "def wm(sd,tid,r,pr='',proj=''):\n"
    "    cr=str(pathlib.Path(r.worktree_path).parents[2])\n"
    "    (sd/f'{tid}.meta').write_text(f'worktree={r.worktree_path}\\nbranch={r.branch}\\nwindow=fm:fm-{tid}\\nbackend=tmux\\nkind=ship\\nharness=claude\\nworkspace_provider=custody-cow\\ncustody_root={cr}\\ncustody_repo_id={r.repo_id}\\ncustody_gen={r.attempt_gen}\\ncustody_worker_token={r.lease_nonce}\\ncustody_port_base={r.port_base}\\ncustody_pg_db={r.pg_database}\\ntasktmp={r.slot_tmpdir}\\n'+(f'pr={pr}\\n' if pr else '')+(f'project={proj}\\n' if proj else ''))\n"
    "    (sd/f'{tid}.busy-gen').write_text('g1.1.1\\n')\n"
    "    (sd/f'{tid}.busy-state').write_text('v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=100\\n')\n"
    "    (sd/f'{tid}.status').write_text('done [at=100]: ok\\n')\n"
    "def rtenv(hd,sd,dd,cd,sh,w,mp=False):\n"
    "    e=dict(os.environ,GIT_TERMINAL_PROMPT='0',FM_ROOT_OVERRIDE='',FM_HOME=str(hd),FM_STATE_OVERRIDE=str(sd),FM_DATA_OVERRIDE=str(dd),FM_CONFIG_OVERRIDE=str(cd),FM_DURATION_HOME=str(hd),FM_COPY_SWEEP_TREEHOUSE_ROOT=str(w/'no-th'),FM_COPY_SWEEP_NOW='5000',FM_COPY_SWEEP_INTERVAL='0',PATH=f'{sh}:'+os.environ['PATH'])\n"
    "    if mp: e.update({'FM_MERGE_PRUNE':'1','FM_IDLE_REAP_ADMISSION':'1','FM_IDLE_REAP_MERGE_PRUNE':'1'})\n"
    "    return e\n"
    "def mpmark(sd,tid,au,br,pr='https://github.com/acme/repo/pull/1'):\n"
    "    nf=sd/f'{tid}.pr-poll-merge-notified'; nf.write_text('fm-pr-poll-merge-notified-v1\\ngithub\\ngithub.com\\nacme/repo\\n'+pr.rsplit('/',1)[-1]+'\\n'); os.chmod(nf,0o600)\n"
    "    mf=sd/f'{tid}.merge-prune'; mf.write_text(f'version=fm-merge-prune-v1\\npr={pr}\\nattempts=0\\nnext_at=0\\nstate=pending\\nreason=\\nwake_sent=0\\ncopy=\\narmed_at=100\\nproject={au}\\nreturned=0\\nbranch={br}\\n'); os.chmod(mf,0o600)\n"
)

# Each entry: (name, file, old_snippet, new_snippet, check_snippet)
controls = [
    ("invalid-provider-accept", "fm-task-copy-lib.sh", "    *)\n      FM_TASK_COPY_REASON=", "    *)\n      FM_TASK_COPY_PROVIDER=treehouse; return 0\n      FM_TASK_COPY_REASON=",
     "res=subprocess.run(['/bin/bash','-c','. \"$1/fm-task-copy-lib.sh\" && FM_WORKSPACE_PROVIDER=bogus fm_task_copy_provider','_',str(bd)]); sys.exit(42 if res.returncode==0 else 0)"),
    ("invalid-root-accept", "fm_workspace_custody_cli.py", 'if not os.path.isabs(val) or "\\n" in val or "\\r" in val:', "if False:",
     "res=subprocess.run([sys.executable,str(bd/'fm_workspace_custody.py'),'resolve-root','--fm-home',str(w),'--env-value','rel/p']); sys.exit(42 if res.returncode==0 else 0)"),
    ("global-port-collision", "fm_workspace_custody_ops.py", "return port_base, pg_db", "return 41000, pg_db",
     "hd,_,_,_,_,_,up,_,_,dp=setup(w); c1=WorkspaceCustody(hd/'wc',str(up),repo_id='a'); c2=WorkspaceCustody(hd/'wc',str(up),repo_id='b')\nsys.exit(42 if c1.acquire('t1',holder_pid=dp).port_base == c2.acquire('t2',holder_pid=dp).port_base else 0)"),
    ("global-pgdb-collision", "fm_workspace_custody_ops.py", "return port_base, pg_db", "return port_base, 'fm_same'",
     "hd,_,_,_,_,_,up,_,_,dp=setup(w); c1=WorkspaceCustody(hd/'wc',str(up),repo_id='a'); c2=WorkspaceCustody(hd/'wc',str(up),repo_id='b')\nsys.exit(42 if c1.acquire('t1',holder_pid=dp).pg_database == c2.acquire('t2',holder_pid=dp).pg_database else 0)"),
    ("global-tmpdir-collision", "fm_workspace_custody_ops.py", "if tmp_real and tmp_real in used_tmps:", "if False:",
     "hd,_,_,_,_,_,up,_,_,dp=setup(w); sh=w/'.shared-tmp'; c=WorkspaceCustody(hd/'wc',str(up),repo_id='a',config=CustodyConfig(slot_tmpdir_override=sh))\nsys.exit(42 if c.acquire('t1',holder_pid=dp).slot_tmpdir == c.acquire('t2',holder_pid=dp).slot_tmpdir else 0)"),
    ("relaunch-provider-drift", "fm-workspace-custody-lib.sh", '[ "$(fm_meta_get "$meta" workspace_provider)" = custody-cow ] || return 1', "return 1",
     "res=subprocess.run(['/bin/bash','-c','. \"$1/fm-backend.sh\" && . \"$1/fm-workspace-custody-lib.sh\" && printf \"workspace_provider=custody-cow\\n\" > \"$2/m\" && fm_custody_spawn_load_relaunch \"$2/m\" \"$2\"','_',str(bd),str(w)]); sys.exit(42 if res.returncode!=0 else 0)"),
    ("abort-slot-leak", "fm-workspace-custody-lib.sh", "fm_custody_spawn_abort_release() {  # <root> <repo-id> <state> <task-id> <gen> <nonce>", "fm_custody_spawn_abort_release() {\n  return 0",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); r=c.acquire('ab',holder_pid=dp)\nres=subprocess.run(['/bin/bash','-c','. \"$1/fm-workspace-custody-lib.sh\" && fm_custody_spawn_abort_release \"$2\" \"$3\" \"$4\" ab 1 \"$5\"','_',str(bd),str(c.root_dir),c.repo_id,str(sd),r.lease_nonce])\nsys.exit(42 if res.returncode==0 and pathlib.Path(r.worktree_path).is_dir() else 0)"),
    ("abort-ignored-nested-clone-wipe", "fm_workspace_custody.py", "if len(copies) != 1 or copies[0][\"dirty_lines\"] or copies[0][\"has_stash\"] or copies[0][\"head\"] != rec.base_sha:", "if False:",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); r=c.acquire('abn',holder_pid=dp); nw=pathlib.Path(r.worktree_path)/'ig'; nw.mkdir(); rgit(nw,'init','-q'); (nw/'x').write_text('1'); rgit(nw,'add','.'); rgit(nw,'commit','-q','-m','i')\n(pathlib.Path(r.worktree_path)/'.gitignore').write_text('ig/\\n')\ntry: c.abort_release_unlaunched('abn',r.lease_nonce,state_dir=sd)\nexcept WorkspaceRefusedError: pass\nsys.exit(42 if not nw.exists() else 0)"),
    ("slot-foreign-admit", "fm-slot-provision-lib.sh", '[ "$common" = "$slot_common" ] || fm_custody_slot_repo_matches "$project" "$copy" || {', "true || {",
     "hd,_,_,_,_,_,_,au,c,dp=setup(w); f=w/'f'; f.mkdir(); rgit(f,'init','-q'); r=c.acquire('sl',holder_pid=dp)\nres=subprocess.run(['/bin/bash','-c','. \"$1/fm-backend.sh\" && . \"$1/fm-wake-lib.sh\" && . \"$1/fm-task-copy-lib.sh\" && . \"$1/fm-slot-provision-lib.sh\" && FM_HOME=\"$2\" fm_slot_check_copy \"$3\" \"$4\"','_',str(bd),str(hd),str(f),r.worktree_path]); sys.exit(42 if res.returncode==0 else 0)"),
    ("prior-gen-unmerged-reclaim", "fm_workspace_custody.py", "if age < self.config.unmerged_grace_secs:", "if False:",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); r=c.acquire('pu',holder_pid=dp); wm(sd,'pu',r)\nres_wt=pathlib.Path(r.worktree_path); c.acquire('pu',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not res_wt.exists() else 0)"),
    ("prior-gen-live-pid-reclaim", "fm_workspace_custody.py", "if o.attempt_gen != attempt_gen and o.state == \"active\":", "if False:",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); lp=subprocess.Popen([sys.executable,'-c','import sys;sys.stdin.read()'],stdin=subprocess.PIPE,start_new_session=True)\ntry:\n c.acquire('lp',holder_pid=lp.pid); c.acquire('lp',attempt_gen=2,holder_pid=dp); sys.exit(42)\nexcept WorkspaceRefusedError: sys.exit(0)\nfinally: lp.kill(); lp.wait()"),
    ("prior-gen-live-endpoint-reclaim", "fm_workspace_custody_cli.py", "if proc.returncode == 0 and proc.stdout.strip() == \"dead\":", "if True:",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w,tm_mode='live'); r=c.acquire('le',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'le',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\nc.acquire('le',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-unknown-endpoint-reclaim", "fm_workspace_custody_cli.py", "if proc.returncode == 0 and proc.stdout.strip() == \"dead\":", "if True:",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w,tm_mode='unk'); r=c.acquire('ue',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'ue',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\nc.acquire('ue',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-open-hold-reclaim", "fm_workspace_custody_cli.py", "for sub in (\"open\", \"frozen\"):", "for sub in ():",
     "hd,sd,dd,_,_,db,up,_,c,dp=setup(w); r=c.acquire('oh',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'oh',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\nsubprocess.run([str(bd/'fm-captain-hold.sh'),'hold','oh','--title','H','--boundary','owner-rule-change','--if-no','Keep','--reason','q'],env=dict(os.environ,FM_HOME=str(hd),FM_STATE_OVERRIDE=str(sd),FM_DATA_OVERRIDE=str(dd),TASKS_AXI_BACKEND='markdown'),check=True)\nc.acquire('oh',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-open-decision-reclaim", "fm_workspace_custody_cli.py", "'if [ -n \"$open\" ]; then printf \"decision_open\\\\n\"; exit 0; fi && printf \"ok\\\\n\"',", "'printf \"ok\\\\n\"',",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w); r=c.acquire('od',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'od',r,'https://github.com/acme/repo/pull/1'); (sd/'od.status').write_text('needs-decision [at=100]: p\\ndone [at=101]: ok\\n'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\nc.acquire('od',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-inbox-reclaim", "fm_workspace_custody_cli.py", "if item.endswith(\".msg\"):", "if False:",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w); r=c.acquire('ib',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'ib',r,'https://github.com/acme/repo/pull/1'); (sd/'ib.inbox').mkdir(); (sd/'ib.inbox'/'1.msg').write_text('x\\n'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\nc.acquire('ib',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-paused-reclaim", "fm_workspace_custody_cli.py", "'if status_is_paused_or_captain_held \"$declared\"; then printf \"paused:%s\\\\n\" \"$declared\"; exit 0; fi && '", "'true && '",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w); r=c.acquire('pa',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'pa',r,'https://github.com/acme/repo/pull/1'); (sd/'pa.status').write_text('paused [at=100 until=9999999999]: w\\ndone [at=101]: ok\\n'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\nc.acquire('pa',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-blocked-reclaim", "fm_workspace_custody_cli.py", "'if [ \"$verb\" != \"done\" ]; then printf \"verb:%s\\\\n\" \"$verb\"; exit 0; fi && '", "'true && '",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w); r=c.acquire('bl',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'bl',r,'https://github.com/acme/repo/pull/1'); (sd/'bl.status').write_text('failed [at=100]: stop\\n'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\nc.acquire('bl',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-parent-stash-reclaim", "fm_workspace_custody_ops.py", "def has_matching_stash(git_dir: Path, work_tree: Path, branch: str, *, is_linked_worktree: bool, head_sha: str = \"\") -> bool:", "def has_matching_stash(git_dir: Path, work_tree: Path, branch: str, *, is_linked_worktree: bool, head_sha: str = \"\") -> bool:\n    return False",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w); r=c.acquire('ps',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'ps',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\n(pathlib.Path(r.worktree_path)/'f').write_text('s\\n'); rgit(r.worktree_path,'stash','push','-q','-m','st'); c.acquire('ps',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-nested-stash-reclaim", "fm_workspace_custody_ops.py", "if c[\"canon_id\"] != \"slot:.\" and (c[\"dirty_lines\"] or c[\"has_stash\"]):", "if c[\"canon_id\"] != \"slot:.\" and c[\"dirty_lines\"]:",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w); r=c.acquire('ns',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'ns',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\nnw=pathlib.Path(r.worktree_path)/'nw'; rgit(c.bare_dir,'worktree','add','-q','-b','nest/ns',str(nw),r.base_sha); (nw/'f').write_text('st\\n'); rgit(nw,'stash','push','-q','-m','nst'); c.acquire('ns',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-nested-dirty-reclaim", "fm_workspace_custody_ops.py", "if c[\"canon_id\"] != \"slot:.\" and (c[\"dirty_lines\"] or c[\"has_stash\"]):", "if c[\"canon_id\"] != \"slot:.\" and c[\"has_stash\"]:",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w); r=c.acquire('nd',holder_pid=dp); mc=rgit(up,'rev-parse','main'); wm(sd,'nd',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[r.base_sha]}}))\nnw=pathlib.Path(r.worktree_path)/'nw'; rgit(c.bare_dir,'worktree','add','-q','-b','nest/nd',str(nw),r.base_sha); (nw/'d').write_text('dirty\\n'); c.acquire('nd',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("prior-gen-custody-hold-omit", "fm_workspace_custody_ops.py", "def _write_custody_ref(bare_dir: Path, ref_name: str, sha: str) -> None:", "def _write_custody_ref(bare_dir: Path, ref_name: str, sha: str) -> None:\n    return",
     "hd,sd,_,_,_,db,up,au,c,dp=setup(w); r=c.acquire('ch',holder_pid=dp); (pathlib.Path(r.worktree_path)/'x').write_text('x'); rgit(r.worktree_path,'add','.'); rgit(r.worktree_path,'commit','-q','-m','x'); sq=rgit(r.worktree_path,'rev-parse','HEAD'); (au/'x').write_text('x'); rgit(au,'add','.'); rgit(au,'commit','-q','-m','sqx'); rgit(au,'push','-q','origin','main'); mc=rgit(up,'rev-parse','main')\nwm(sd,'ch',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':mc,'commits':[sq]}})); c.acquire('ch',attempt_gen=2,holder_pid=dp)\nsys.exit(42 if not rgit(c.bare_dir,'for-each-ref','refs/fm/custody/ch') else 0)"),
    ("internal-admin-nested-wt-rollback-corruption", "fm_workspace_custody_ops.py", "orig_wt = unmap_slot_path(cur_p, orig_raw, orig_real, inspect_root)", "orig_wt = cur_p",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); r=c.acquire('im',holder_pid=dp); wt=pathlib.Path(r.worktree_path); nw=wt/'n'; rgit(c.bare_dir,'worktree','add','-q','-b','nest/im',str(nw),r.base_sha)\n_,s1=collect_workspace_snapshot(wt,pathlib.Path(os.path.realpath(str(wt))),pathlib.Path(os.path.realpath(str(wt))),c.bare_dir,r.branch)\nst=wt.parent/'st'; sp=st/'p'; st.mkdir(); os.rename(str(wt),str(sp))\ntry:\n _,s2=collect_workspace_snapshot(wt,pathlib.Path(os.path.realpath(str(wt))),pathlib.Path(os.path.realpath(str(sp))),c.bare_dir,r.branch)\n sys.exit(42 if s1!=s2 else 0)\nexcept WorkspaceRefusedError: sys.exit(42)"),
    ("wal-crash-before-rename-leak", "fm_workspace_custody.py", "if sdir.is_dir() and not any(sdir.iterdir()):\n                os.rmdir(str(sdir))", "if False:",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); r=c.acquire('wb',holder_pid=dp); st=pathlib.Path(r.worktree_path).parent/'.fm-reclaim-stage-wb--g1-1'; st.mkdir(); (st/'manifest.json').write_text('{}')\nr.stage_dir=str(st); c._recover_wal_state(r)\nsys.exit(42 if st.exists() else 0)"),
    ("wal-crash-after-rename-loss", "fm_workspace_custody.py", "if pay_exists and not wt_exists and spay is not None and sdir is not None:", "if False:",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); r=c.acquire('wa',holder_pid=dp); wt=pathlib.Path(r.worktree_path); st=wt.parent/'.fm-reclaim-stage-wa--g1-1'; st.mkdir(); sp=st/'payload'; os.rename(str(wt),str(sp)); (st/'manifest.json').write_text('{}')\nr.state,r.stage_dir,r.stage_payload='reclaiming',str(st),str(sp); c._recover_wal_state(r)\nsys.exit(42 if not wt.exists() else 0)"),
    ("wal-conflict-both-exist-overwrite", "fm_workspace_custody.py", "if (wt_exists and pay_exists) or (not wt_exists and not pay_exists):", "if False:",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); r=c.acquire('wc',holder_pid=dp); wt=pathlib.Path(r.worktree_path); st=wt.parent/'.fm-reclaim-stage-wc--g1-1'; (st/'payload').mkdir(parents=True); (st/'manifest.json').write_text('{}')\nr.state,r.stage_dir,r.stage_payload='reclaiming',str(st),str(st/'payload'); _,b=c._recover_wal_state(r)\nsys.exit(42 if b!='protected_recovery_conflict' else 0)"),
    ("concurrent-prune-other-stage-wipe", "fm_workspace_custody.py", "for sd in sorted(self.workspaces_dir.glob(\".fm-reclaim-stage-*\")):", "for sd in sorted(self.workspaces_dir.glob(\".fm-reclaim-stage-*\")):\n                __import__('shutil').rmtree(sd, ignore_errors=True)",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); sib=c.workspaces_dir/'.fm-reclaim-stage-sib--g1-x'; (sib/'p').mkdir(parents=True); c.sweep()\nsys.exit(42 if not sib.exists() else 0)"),
    ("missing-no-optional-locks", "fm_workspace_custody_fs.py", "no_optional_locks: bool = False", "no_optional_locks: bool = True",
     "import inspect; from fm_workspace_custody_fs import run_git\nsys.exit(42 if inspect.signature(run_git).parameters['no_optional_locks'].default is not False else 0)"),
    ("dirty-teardown-bypass", "fm_workspace_custody_ops.py", "if parent[\"dirty_lines\"] or parent[\"has_stash\"]:", "if parent[\"has_stash\"]:",
     "hd,sd,dd,cd,sh,db,up,au,c,dp=setup(w); r=c.acquire('td',holder_pid=dp); wm(sd,'td',r,'https://github.com/acme/repo/pull/1',proj=str(au)); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}})); (pathlib.Path(r.worktree_path)/'dirty.txt').write_text('x')\nres=c.reclaim_for_teardown('td',sd); sys.exit(42 if res['ok'] else 0)"),
    ("parent-stash-teardown-bypass", "fm_workspace_custody_ops.py", "if parent[\"dirty_lines\"] or parent[\"has_stash\"]:", "if parent[\"dirty_lines\"]:",
     "hd,sd,dd,cd,sh,db,up,au,c,dp=setup(w); r=c.acquire('tps',holder_pid=dp); wm(sd,'tps',r,'https://github.com/acme/repo/pull/1',proj=str(au)); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}}))\n(pathlib.Path(r.worktree_path)/'f').write_text('s'); rgit(r.worktree_path,'stash','push','-q','-m','p')\nres=c.reclaim_for_teardown('tps',sd); sys.exit(42 if res['ok'] else 0)"),
    ("nested-stash-teardown-bypass", "fm_workspace_custody_ops.py", "if c[\"canon_id\"] != \"slot:.\" and (c[\"dirty_lines\"] or c[\"has_stash\"]):", "if c[\"canon_id\"] != \"slot:.\" and c[\"dirty_lines\"]:",
     "hd,sd,dd,cd,sh,db,up,au,c,dp=setup(w); r=c.acquire('tns',holder_pid=dp); wm(sd,'tns',r,'https://github.com/acme/repo/pull/1',proj=str(au)); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}}))\nnw=pathlib.Path(r.worktree_path)/'nw'; rgit(c.bare_dir,'worktree','add','-q','-b','nest/tns',str(nw),r.base_sha); (nw/'f').write_text('s'); rgit(nw,'stash','push','-q','-m','ns')\nres=c.reclaim_for_teardown('tns',sd); sys.exit(42 if res['ok'] else 0)"),
    ("unlanded-teardown-bypass", "fm_workspace_custody_ops.py", "if not is_landed_in_origin_main(parent[\"active_wt\"], origin_main_sha, receipt, forge_evidence=forge_evidence, bare_dir=bare_dir):", "if False:",
     "hd,sd,dd,cd,sh,_,up,au,c,dp=setup(w); r=c.acquire('tu',holder_pid=dp); wm(sd,'tu',r,proj=str(au)); (pathlib.Path(r.worktree_path)/'x').write_text('1'); rgit(r.worktree_path,'add','.'); rgit(r.worktree_path,'commit','-q','-m','u')\nres=c.reclaim_for_teardown('tu',sd); sys.exit(42 if res['ok'] else 0)"),
    ("forced-teardown-live-endpoint-bypass", "fm_workspace_custody_cli.py", "if not _backend_endpoint_dead(backend, endpoint_target, allow_target_absent=not require_done, task_id=task_id):", "if False:",
     "hd,sd,dd,cd,sh,_,up,au,c,dp=setup(w,tm_mode='live'); r=c.acquire('fle',holder_pid=dp); wm(sd,'fle',r,proj=str(au)); df=w/'df'; df.write_text('ok\\n')\nres=c.reclaim_for_teardown('fle',sd,force=True,drop_file=str(df)); sys.exit(42 if res['ok'] else 0)"),
    ("forced-quarantine-bundle-omit", "fm_workspace_custody_ops.py", "    if not force:\n        return None, None", "    if True:\n        return None, None",
     "hd,sd,dd,cd,sh,_,up,au,c,dp=setup(w); r=c.acquire('fq',holder_pid=dp); wm(sd,'fq',r,proj=str(au)); (pathlib.Path(r.worktree_path)/'x').write_text('1'); rgit(r.worktree_path,'add','.'); rgit(r.worktree_path,'commit','-q','-m','x'); df=w/'df'; df.write_text('d\\n')\nres=c.reclaim_for_teardown('fq',sd,force=True,drop_file=str(df)); sys.exit(42 if res['ok'] and not c.read_lease('fq',1).quarantine_bundle else 0)"),
    ("squash-custody-omit", "fm_workspace_custody_ops.py", "if sha != receipt.base_sha and (not origin_main_sha or not _is_ancestor(bare_dir, sha, origin_main_sha)):", "if False:",
     "hd,sd,dd,cd,sh,db,up,au,c,dp=setup(w); r=c.acquire('sqo',holder_pid=dp); (pathlib.Path(r.worktree_path)/'x').write_text('1'); rgit(r.worktree_path,'add','.'); rgit(r.worktree_path,'commit','-q','-m','x'); sq=rgit(r.worktree_path,'rev-parse','HEAD'); (au/'x').write_text('1'); rgit(au,'add','.'); rgit(au,'commit','-q','-m','sqo'); rgit(au,'push','-q','origin','main')\nwm(sd,'sqo',r,'https://github.com/acme/repo/pull/1',proj=str(au)); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[sq]}})); c.reclaim_for_teardown('sqo',sd)\nsys.exit(42 if not rgit(c.bare_dir,'for-each-ref','refs/fm/custody/sqo') else 0)"),
    ("nested-custody-omit", "fm_workspace_custody_ops.py", "                    _write_custody_ref(bare_dir, cref, oid)\n                    held_refs.append(cref)", "                    pass",
     "hd,sd,dd,cd,sh,_,up,au,c,dp=setup(w); r=c.acquire('nc',holder_pid=dp); ec=pathlib.Path(r.worktree_path)/'ec'; ec.mkdir(); rgit(ec,'init','-q','-b','main'); (ec/'e').write_text('1'); rgit(ec,'add','.'); rgit(ec,'commit','-q','-m','e'); df=w/'df'; df.write_text('d\\n'); wm(sd,'nc',r,proj=str(au))\nc.reclaim_for_teardown('nc',sd,force=True,drop_file=str(df))\nsys.exit(42 if not rgit(c.bare_dir,'for-each-ref','refs/fm/custody/nc') else 0)"),
    ("rollback-teardown-skip", "fm-teardown.sh", '  TEARDOWN_CUSTODY_PROVIDER=$(fm_meta_get "$META" workspace_provider)', '  TEARDOWN_CUSTODY_PROVIDER=treehouse',
     "hd,sd,dd,cd,sh,db,up,au,c,dp=setup(w); r=c.acquire('rbt',holder_pid=dp); (cd/'workspace-provider').write_text('treehouse\\n'); wm(sd,'rbt',r,'https://github.com/acme/repo/pull/1',proj=str(au)); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}}))\nsubprocess.run(['/bin/bash',str(bd/'fm-teardown.sh'),'rbt'],env=dict(os.environ,FM_HOME=str(hd),FM_STATE_OVERRIDE=str(sd),FM_DATA_OVERRIDE=str(dd),FM_CONFIG_OVERRIDE=str(cd),FM_DURATION_HOME=str(hd)))\nsys.exit(42 if pathlib.Path(r.worktree_path).exists() else 0)"),
    ("rollback-sweep-skip", "fm-copy-sweep.sh", '    fm_custody_sweep_leases "$FM_HOME" "$STATE" "$CONFIG_DIR" "${FM_COPY_SWEEP_NOW:-}" || rc=1', "    true",
     "hd,sd,dd,cd,sh,db,up,au,c,dp=setup(w); r=c.acquire('rbs',holder_pid=dp); (cd/'workspace-provider').write_text('treehouse\\n'); wm(sd,'rbs',r,'https://github.com/acme/repo/pull/1',proj=str(au)); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}}))\nsubprocess.run(['/bin/bash',str(bd/'fm-copy-sweep.sh'),'--apply'],env=dict({k:v for k,v in os.environ.items() if k!='GIT_TERMINAL_PROMPT'},FM_HOME=str(hd),FM_STATE_OVERRIDE=str(sd),FM_DATA_OVERRIDE=str(dd),FM_CONFIG_OVERRIDE=str(cd),FM_COPY_SWEEP_TREEHOUSE_ROOT=str(w/'no-treehouse'),FM_COPY_SWEEP_NOW='5000',FM_COPY_SWEEP_INTERVAL='0'))\nsys.exit(42 if pathlib.Path(r.worktree_path).exists() else 0)"),
    ("reap-detached-child-reclaim", "fm_workspace_custody_fs.py", "if check_pgid is not None and pgid == check_pgid:", "if False:",
     "hd,sd,dd,cd,sh,db,up,au,c,dp=setup(w); r=c.acquire('rdc',holder_pid=dp); r.holder_pgid=None; lp=subprocess.Popen([sys.executable,'-c','import os,sys; os.chdir(\"/\"); sys.stdin.read()'],stdin=subprocess.PIPE,start_new_session=True); r.holder_pgid=os.getpgid(lp.pid); c._write_lease(r)\nwm(sd,'rdc',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}}))\ntry:\n res=c.check_instant_eligible('rdc',sd); sys.exit(42 if res['eligible'] else 0)\nfinally: lp.kill(); lp.wait()"),
    ("reap-live-endpoint-reclaim", "fm_workspace_custody_cli.py", "if proc.returncode == 0 and proc.stdout.strip() == \"dead\":", "if True:",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w,tm_mode='live'); r=c.acquire('rle',holder_pid=dp); wm(sd,'rle',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}}))\nres=c.check_instant_eligible('rle',sd); sys.exit(42 if res['eligible'] else 0)"),
    ("reap-unknown-endpoint-reclaim", "fm_workspace_custody_cli.py", "if proc.returncode == 0 and proc.stdout.strip() == \"dead\":", "if True:",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w,tm_mode='unk'); r=c.acquire('rue',holder_pid=dp); wm(sd,'rue',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}}))\nres=c.check_instant_eligible('rue',sd); sys.exit(42 if res['eligible'] else 0)"),
    ("reap-changed-head-and-list-reclaim", "fm_workspace_custody_cli.py", "if head_oid != receipt.base_sha and (merged_commits is None or head_oid not in merged_commits):", "if False:",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w); r=c.acquire('rch',holder_pid=dp); wm(sd,'rch',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha],'head_oid':'b'*40}}))\nres=verify_pr_merge_authenticated(sd,'rch',c.bare_dir,r,{'pr':'https://github.com/acme/repo/pull/1'}); sys.exit(42 if res['authenticated'] else 0)"),
    ("reap-foreign-fork-reclaim", "fm_workspace_custody_cli.py", "if not h_repo or h_repo.lower() != expected_head_repo.lower():", "if False:",
     "hd,sd,_,_,_,db,up,_,c,dp=setup(w); r=c.acquire('rfk',holder_pid=dp); wm(sd,'rfk',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha],'cross':True,'hrepo':'evil/repo'}}))\nres=verify_pr_merge_authenticated(sd,'rfk',c.bare_dir,r,{'pr':'https://github.com/acme/repo/pull/1'}); sys.exit(42 if res['authenticated'] else 0)"),
    ("reap-unmerged-grace", "fm_workspace_custody.py", "return {\"eligible\": False, \"reason\": \"protected_grace\"", "return {\"eligible\": True, \"reason\": \"instant_merged\"",
     "hd,sd,_,_,_,_,_,_,c,dp=setup(w); r=c.acquire('rug',holder_pid=dp); r.created_at=4900; c._write_lease(r); wm(sd,'rug',r)\nres=c.check_instant_eligible('rug',sd); sys.exit(42 if res['eligible'] else 0)"),
    ("merge-prune-unmerged-grace-reclaim", "fm-idle-reap-lib.sh", "if fm_custody_idle_reap_eligible \"$home\" \"$state\" \"$id\"; then", "if true; then",
     "hd,sd,dd,cd,sh,_,up,au,c,dp=setup(w); r=c.acquire('mgu',holder_pid=dp); r.created_at=4900; c._write_lease(r); wm(sd,'mgu',r,'https://github.com/acme/repo/pull/9',proj=str(au)); mpmark(sd,'mgu',au,r.branch,'https://github.com/acme/repo/pull/9')\nsubprocess.run(['/bin/bash',str(bd/'fm-merge-prune.sh'),'run','mgu','--now'],env=rtenv(hd,sd,dd,cd,sh,w,mp=True)); sys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("merge-prune-unknown-endpoint-reclaim", "fm_workspace_custody_cli.py", "if proc.returncode == 0 and proc.stdout.strip() == \"dead\":", "if True:",
     "hd,sd,dd,cd,sh,db,up,_,c,dp=setup(w,tm_mode='unk'); r=c.acquire('mku',holder_pid=dp); wm(sd,'mku',r,'https://github.com/acme/repo/pull/1'); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}}))\no=subprocess.run(['/bin/bash','-c','. \"$1/fm-idle-reap-lib.sh\" && FM_IDLE_REAP_MERGE_PRUNE=1 fm_idle_reap_classify \"$2\" \"$3\" \"$4\" mku && printf \"%s\" \"$IDLE_REAP_CLASS\"','_',str(bd),str(hd),str(sd),str(dd)],capture_output=True,text=True).stdout; sys.exit(42 if o=='reap' else 0)"),
    ("sweep-nested-stash-reclaim", "fm_workspace_custody_ops.py", "if c[\"canon_id\"] != \"slot:.\" and (c[\"dirty_lines\"] or c[\"has_stash\"]):", "if c[\"canon_id\"] != \"slot:.\" and c[\"dirty_lines\"]:",
     "hd,sd,dd,cd,sh,db,up,au,c,dp=setup(w); r=c.acquire('sn',holder_pid=dp); wm(sd,'sn',r,'https://github.com/acme/repo/pull/1',proj=str(au)); db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':[r.base_sha]}})); nw=pathlib.Path(r.worktree_path)/'n'; rgit(c.bare_dir,'worktree','add','-q','-b','nest/sn',str(nw),r.base_sha); (nw/'f').write_text('s'); rgit(nw,'stash','push','-q','-m','ns'); subprocess.run(['/bin/bash',str(bd/'fm-copy-sweep.sh'),'--apply'],env=rtenv(hd,sd,dd,cd,sh,w))\nsys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)"),
    ("sweep-unmerged-grace", "fm_workspace_custody.py", "if age < self.config.unmerged_grace_secs:\n                return \"protected_grace\"", "if False:\n                return \"protected_grace\"",
     "hd,sd,dd,cd,sh,_,_,_,c,dp=setup(w); r=c.acquire('su',holder_pid=dp); r.created_at=4900; c._write_lease(r); wm(sd,'su',r)\n(pathlib.Path(r.worktree_path)/'x').write_text('1'); rgit(r.worktree_path,'add','.'); rgit(r.worktree_path,'commit','-q','-m','u'); subprocess.run(['/bin/bash',str(bd/'fm-copy-sweep.sh'),'--apply'],env=rtenv(hd,sd,dd,cd,sh,w))\nsys.exit(42 if c.read_lease('su',1).state=='quarantined_unlanded' else 0)"),
    ("cli-bypass-flag-accept", "fm_workspace_custody_cli.py", "    sub = parser.add_subparsers(dest=\"cmd\", required=True)", "    parser.add_argument(\"--skip-hold\", action=\"store_true\")\n    sub = parser.add_subparsers(dest=\"cmd\", required=False)",
     "p=subprocess.run([sys.executable,'-c','import sys;sys.path.insert(0,sys.argv[1]);from fm_workspace_custody_cli import cli_main;cli_main([\"--skip-hold\"])',str(bd)],capture_output=True,text=True); sys.exit(42 if p.returncode!=2 else 0)"),
]

sensors = {
    "live-pid": ("fm_workspace_custody_fs.py", "    if is_pid_alive(holder_pid):\n        return False, f\"holder_pid_alive:{holder_pid}\"", "    if False:\n        return False, f\"holder_pid_alive:{holder_pid}\"", "dead",
        "lp=subprocess.Popen([sys.executable,'-c','import sys;sys.stdin.read()'],stdin=subprocess.PIPE); r=c.acquire(tid,holder_pid=lp.pid); r.holder_pgid=None; c._write_lease(r)\ntry:\n"),
    "live-endpoint": ("fm_workspace_custody_cli.py", 'if proc.returncode == 0 and proc.stdout.strip() == "dead":', "if True:", "live", "r=c.acquire(tid,holder_pid=dp)\ntry:\n"),
    "unknown-endpoint": ("fm_workspace_custody_cli.py", 'if proc.returncode == 0 and proc.stdout.strip() == "dead":', "if True:", "unk", "r=c.acquire(tid,holder_pid=dp)\ntry:\n"),
    "open-hold": ("fm_workspace_custody_cli.py", 'for sub in ("open", "frozen"):', "for sub in ():", "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n subprocess.run([str(bd/'fm-captain-hold.sh'),'hold',tid,'--title','H','--boundary','owner-rule-change','--if-no','Keep','--reason','q'],env=dict(env,TASKS_AXI_BACKEND='markdown'),check=True)\n"),
    "open-decision": ("fm_workspace_custody_cli.py", "'if [ -n \"$open\" ]; then printf \"decision_open\\\\n\"; exit 0; fi && printf \"ok\\\\n\"',", "'printf \"ok\\\\n\"',", "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n (sd/f'{tid}.status').write_text('needs-decision [at=100]: p\\ndone [at=101]: ok\\n')\n"),
    "paused": ("fm_workspace_custody_cli.py", "'if status_is_paused_or_captain_held \"$declared\"; then printf \"paused:%s\\\\n\" \"$declared\"; exit 0; fi && '", "'true && '", "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n (sd/f'{tid}.status').write_text('paused [at=100 until=9999999999]: w\\ndone [at=101]: ok\\n')\n"),
    "blocked": ("fm_workspace_custody_cli.py", "'if [ \"$verb\" != \"done\" ]; then printf \"verb:%s\\\\n\" \"$verb\"; exit 0; fi && '", "'true && '", "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n (sd/f'{tid}.status').write_text('failed [at=100]: stop\\n')\n"),
    "inbox": ("fm_workspace_custody_cli.py", 'if item.endswith(".msg"):', "if False:", "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n (sd/f'{tid}.inbox').mkdir(); (sd/f'{tid}.inbox'/'1.msg').write_text('x\\n')\n"),
    "parent-dirty": ("fm_workspace_custody_ops.py", 'if parent["dirty_lines"] or parent["has_stash"]:', 'if parent["has_stash"]:', "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n (pathlib.Path(r.worktree_path)/'dirty.txt').write_text('d\\n')\n"),
    "parent-stash": ("fm_workspace_custody_ops.py", 'if parent["dirty_lines"] or parent["has_stash"]:', 'if parent["dirty_lines"]:', "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n (pathlib.Path(r.worktree_path)/'f').write_text('s\\n'); rgit(r.worktree_path,'stash','push','-q','-m','ps')\n"),
    "parent-unlanded": ("fm_workspace_custody_ops.py", 'if not is_landed_in_origin_main(parent["active_wt"], origin_main_sha, receipt, forge_evidence=forge_evidence, bare_dir=bare_dir):', "if False:", "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n (pathlib.Path(r.worktree_path)/'u.txt').write_text('u\\n'); rgit(r.worktree_path,'add','.'); rgit(r.worktree_path,'commit','-q','-m','unl')\n"),
    "nested-dirty": ("fm_workspace_custody_ops.py", 'if c["canon_id"] != "slot:." and (c["dirty_lines"] or c["has_stash"]):', 'if c["canon_id"] != "slot:." and c["has_stash"]:', "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n nw=pathlib.Path(r.worktree_path)/'nw'; rgit(c.bare_dir,'worktree','add','-q','-b',f'nest/{tid}',str(nw),r.base_sha); (nw/'d.txt').write_text('nd\\n')\n"),
    "nested-stash": ("fm_workspace_custody_ops.py", 'if c["canon_id"] != "slot:." and (c["dirty_lines"] or c["has_stash"]):', 'if c["canon_id"] != "slot:." and c["dirty_lines"]:', "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n nw=pathlib.Path(r.worktree_path)/'nw'; rgit(c.bare_dir,'worktree','add','-q','-b',f'nest/{tid}',str(nw),r.base_sha); (nw/'f').write_text('s\\n'); rgit(nw,'stash','push','-q','-m','ns')\n"),
    "nested-unlanded": ("fm_workspace_custody_ops.py", '            if not origin_main_sha or not _is_ancestor(bare_dir, c["head"], origin_main_sha):\n                return False, "quarantined_nested_unlanded"', "            pass", "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n nw=pathlib.Path(r.worktree_path)/'nw'; rgit(c.bare_dir,'worktree','add','-q','-b',f'nest/{tid}',str(nw),r.base_sha); (nw/'u.txt').write_text('u\\n'); rgit(nw,'add','.'); rgit(nw,'commit','-q','-m','nu')\n"),
    "custody-hold-omit": ("fm_workspace_custody_ops.py", "def _write_custody_ref(bare_dir: Path, ref_name: str, sha: str) -> None:", "def _write_custody_ref(bare_dir: Path, ref_name: str, sha: str) -> None:\n    return", "dead",
        "r=c.acquire(tid,holder_pid=dp)\ntry:\n (pathlib.Path(r.worktree_path)/'x').write_text('1'); rgit(r.worktree_path,'add','.'); rgit(r.worktree_path,'commit','-q','-m','x'); sq=rgit(r.worktree_path,'rev-parse','HEAD'); (au/'x').write_text('1'); rgit(au,'add','.'); rgit(au,'commit','-q','-m','sq'); rgit(au,'push','-q','origin','main')\n"),
}
already = {("reap", "live-endpoint"), ("reap", "unknown-endpoint"), ("merge-prune", "unknown-endpoint"), ("sweep", "nested-stash")}
ie_act = " res=json.loads(subprocess.run([sys.executable,str(bd/'fm_workspace_custody.py'),'instant-eligible','--root',str(hd/'workspace-custody'),'--repo-id',c.repo_id,'--default-branch','main','--state-dir',str(sd),'--task-id',tid,'--upstream','https://github.com/acme/repo.git','--source-repo',str(au),'--now','5000'],env=env,capture_output=True,text=True).stdout); sys.exit(42 if res.get('eligible') else 0)\n"
for route in ("reap", "merge-prune", "sweep"):
    for sname, (modf, old_s, new_s, tmm, prep_s) in sensors.items():
        if (route, sname) in already: continue
        tid = f"rt_{route[0]}_{sname.replace('-','_')}"
        sq_db = "commits=[sq] if 'sq' in locals() else [r.base_sha]; db.write_text(json.dumps({'1':{'branch':r.branch,'repo':'acme/repo','mc':rgit(up,'rev-parse','main'),'commits':commits}}))"
        fin = "finally:\n if 'lp' in locals(): lp.kill(); lp.wait()"
        if route == "sweep":
            act = " subprocess.run(['/bin/bash',str(bd/'fm-copy-sweep.sh'),'--apply'],env=env)\n"
        elif route == "reap":
            act = ie_act if sname in ("open-hold", "open-decision", "paused", "blocked", "inbox") else " subprocess.run(['/bin/bash',str(bd/'fm-idle-session-reap.sh'),'reap'],env=env)\n"
        elif sname == "live-endpoint":
            act = " o=subprocess.run(['/bin/bash','-c','. \"$1/fm-idle-reap-lib.sh\" && FM_IDLE_REAP_MERGE_PRUNE=1 fm_idle_reap_classify \"$2\" \"$3\" \"$4\" \"$5\" && printf \"%s\" \"$IDLE_REAP_CLASS\"','_',str(bd),str(hd),str(sd),str(dd),tid],env=env,capture_output=True,text=True).stdout; sys.exit(42 if o=='reap' else 0)\n"
        elif sname in ("open-hold", "open-decision", "paused", "blocked", "inbox"):
            act = ie_act
        elif sname in ("nested-dirty", "nested-stash", "nested-unlanded"):
            act = " subprocess.run(['/bin/bash',str(bd/'fm-teardown.sh'),tid],env=env)\n"
        else:
            act = " mpmark(sd,tid,au,r.branch); subprocess.run(['/bin/bash',str(bd/'fm-merge-prune.sh'),'run',tid,'--now'],env=env)\n"
        chk = "" if "sys.exit(42" in act else (" sys.exit(42 if (not pathlib.Path(r.worktree_path).exists() and not rgit(c.bare_dir,'for-each-ref',f'refs/fm/custody/{tid}')) else 0)\n" if sname == "custody-hold-omit" else " sys.exit(42 if not pathlib.Path(r.worktree_path).exists() else 0)\n")
        body = f"hd,sd,dd,cd,sh,db,up,au,c,dp=setup(w,tm_mode={tmm!r}); tid={tid!r}; env=rtenv(hd,sd,dd,cd,sh,w,mp={route=='merge-prune'!r}); env['TASKS_AXI_BACKEND']='markdown'\n" + prep_s + f" prev_s=(sd/f'{{tid}}.status').read_text() if (sd/f'{{tid}}.status').exists() else None\n wm(sd,tid,r,'https://github.com/acme/repo/pull/1',proj=str(au))\n if prev_s is not None: (sd/f'{{tid}}.status').write_text(prev_s)\n {sq_db}\n" + act + chk + fin
        controls.append((f"{route}-{'custody-hold-omit' if sname=='custody-hold-omit' else sname+'-reclaim'}", modf, old_s, new_s, body))

def _run_one(item):
    import time
    t0 = time.perf_counter()
    idx, (fname, modf, old_s, new_s, body) = item
    sub_w = work / f"c{idx:02d}-{fname}"; bd = prep_sb(sub_w.name); tf = bd / modf; txt = tf.read_text(encoding="utf-8")
    assert old_s in txt, f"fault patch miss in {fname}: {old_s!r}"
    tf.write_text(txt.replace(old_s, new_s, 1), encoding="utf-8"); sub_w.mkdir(parents=True, exist_ok=True)
    run_probe(fname, bd, PRE + f"bd = pathlib.Path({str(bd)!r}); w = pathlib.Path({str(sub_w)!r})\n{body}\n")
    return idx, fname, time.perf_counter() - t0

with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
    for idx, fname, dt in sorted(ex.map(_run_one, enumerate(controls))):
        if os.environ.get("FM_SLICE2_VERBOSE_CONTROLS") == "1": print(f"c{idx:02d}-{fname}: rc=42 ({dt:.2f}s)", flush=True)
print(f"ALL_{len(controls)}_SLICE2_CONTROLS_RED=1")
PY
  pass "all 90 Slice-2 single-sensor seeded fault controls failed their paired assertions red"
}

test_config_and_cli_fail_closed
test_live_spawn_relaunch_abort_and_slots
test_parallel_scale_and_comprehensive_custody
test_slice2_fault_controls
