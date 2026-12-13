#!/usr/bin/env bash
# shellcheck disable=SC2034 # CUSTODY_* and IDLE_REAP_CUSTODY_REASON globals are read by sourcing callers.
# fm-workspace-custody-lib.sh - shared shell adapter for WorkspaceCustody (custody-cow).
#
# Resolves workspace provider/root strictly (fail-closed on symlinks, unreadable
# files, invalid names, or relative custody roots) and bridges fm-spawn.sh,
# fm-slot-provision-lib.sh, fm-teardown.sh, fm-idle-reap-lib.sh, and
# fm-copy-sweep.sh to bin/fm_workspace_custody.py with zero bypass switches.

FM_CUSTODY_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
CUSTODY_ROOT=
CUSTODY_REPO_ID=
CUSTODY_GEN=
CUSTODY_LEASE_NONCE=
CUSTODY_PORT_BASE=
CUSTODY_PGDATABASE=
CUSTODY_SLOT_TMPDIR=
CUSTODY_WORKER_TOKEN=

fm_custody_spawn_load_relaunch() {  # <meta> <wt>
  local meta=$1 wt=$2
  [ "$(fm_meta_get "$meta" workspace_provider)" = custody-cow ] || return 1
  CUSTODY_ROOT=$(fm_meta_get "$meta" custody_root)
  CUSTODY_REPO_ID=$(fm_meta_get "$meta" custody_repo_id)
  CUSTODY_GEN=$(fm_meta_get "$meta" custody_gen)
  CUSTODY_WORKER_TOKEN=$(fm_meta_get "$meta" custody_worker_token)
  CUSTODY_PORT_BASE=$(fm_meta_get "$meta" custody_port_base)
  CUSTODY_PGDATABASE=$(fm_meta_get "$meta" custody_pg_db)
  CUSTODY_SLOT_TMPDIR=$(fm_meta_get "$meta" tasktmp)
  [ -n "$CUSTODY_SLOT_TMPDIR" ] || CUSTODY_SLOT_TMPDIR="$wt/.fm-slot-tmp"
}

fm_custody_spawn_task_tmp() {  # <provider> <id>
  if [ "$1" = custody-cow ] && [ -n "${CUSTODY_SLOT_TMPDIR:-}" ]; then
    printf '%s' "$CUSTODY_SLOT_TMPDIR"
  else
    printf '/tmp/fm-%s' "$2"
  fi
}

fm_custody_spawn_emit_meta() {
  echo "workspace_provider=custody-cow"
  echo "custody_root=$CUSTODY_ROOT"
  echo "custody_repo_id=$CUSTODY_REPO_ID"
  echo "custody_gen=$CUSTODY_GEN"
  [ -z "$CUSTODY_WORKER_TOKEN" ] || echo "custody_worker_token=$CUSTODY_WORKER_TOKEN"
  [ -z "$CUSTODY_PORT_BASE" ] || echo "custody_port_base=$CUSTODY_PORT_BASE"
  [ -z "$CUSTODY_PGDATABASE" ] || echo "custody_pg_db=$CUSTODY_PGDATABASE"
}

fm_custody_spawn_launch_prefix() {  # <task_tmp>
  local qtmp qp qdb qtok
  qtmp=$(printf "'%s'" "${1//\'/\'\\\'\'}")
  qp=$(printf "'%s'" "${CUSTODY_PORT_BASE//\'/\'\\\'\'}")
  qdb=$(printf "'%s'" "${CUSTODY_PGDATABASE//\'/\'\\\'\'}")
  qtok=
  [ -z "$CUSTODY_WORKER_TOKEN" ] || qtok=" FM_CUSTODY_TOKEN=$(printf "'%s'" "${CUSTODY_WORKER_TOKEN//\'/\'\\\'\'}")"
  printf 'export PORT_BASE=%s PGDATABASE=%s TMPDIR=%s TMP=%s TEMP=%s%s' "$qp" "$qdb" "$qtmp" "$qtmp" "$qtmp" "$qtok"
}

fm_custody_home_dir() {
  printf '%s' "${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$FM_CUSTODY_LIB_DIR/.." && pwd)}}"
}

fm_custody_config_dir() {
  local explicit=${1:-}
  if [ -n "$explicit" ]; then
    printf '%s' "$explicit"
  elif [ -n "${CONFIG:-}" ]; then
    printf '%s' "$CONFIG"
  elif [ -n "${CONFIG_DIR:-}" ]; then
    printf '%s' "$CONFIG_DIR"
  elif [ -n "${FM_CONFIG_OVERRIDE:-}" ]; then
    printf '%s' "$FM_CONFIG_OVERRIDE"
  else
    printf '%s/config' "$(fm_custody_home_dir)"
  fi
}

CUSTODY_HELPER_ERROR=
CUSTODY_PROVIDER_VALUE=

fm_custody_helper_ready() {
  local helper="$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py"
  CUSTODY_HELPER_ERROR=
  if [ ! -f "$helper" ] || [ -L "$helper" ]; then
    CUSTODY_HELPER_ERROR="workspace custody helper '$helper' is missing or symlinked"
    return 1
  elif ! command -v python3 >/dev/null 2>&1; then
    CUSTODY_HELPER_ERROR="python3 is unavailable for workspace custody"
    return 1
  fi
}

fm_custody_resolve_provider_file() {
  local cfg out
  CUSTODY_PROVIDER_VALUE=
  cfg=$(fm_custody_config_dir)
  if [ -e "$cfg/workspace-provider" ] || [ -L "$cfg/workspace-provider" ]; then
    fm_custody_helper_ready || return 1
    if ! out=$(python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" resolve-provider --config-dir "$cfg" 2>&1); then
      CUSTODY_HELPER_ERROR=${out:-"invalid workspace-provider setting in '$cfg/workspace-provider'"}
      return 1
    fi
    CUSTODY_PROVIDER_VALUE=$out
  fi
}

fm_custody_cow_root() {  # [<config-dir>]
  local cfg home out
  fm_custody_helper_ready || return 1
  home=$(fm_custody_home_dir)
  cfg=$(fm_custody_config_dir "${1:-}")
  if ! out=$(python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" resolve-root \
    --fm-home "$home" --config-dir "$cfg" 2>&1); then
    printf '%s\n' "$out" >&2
    return 1
  fi
  printf '%s' "$out"
}

# The address of a repository's origin, without sign-in details. An http(s) address
# can carry a token; it identifies no repository and every copy of it is a leak, so
# neither a store's name nor its own origin ever contains one. The name in an ssh or
# scp address is part of the route, so those forms are returned as they are.
# bin/fm_workspace_custody_sign_in.py lets the store still sign in as the project does.
fm_custody_origin_url() {  # <project-dir>
  local url rest authority
  url=$(GIT_TERMINAL_PROMPT=0 git -C "$1" remote get-url origin </dev/null 2>/dev/null) || return 0
  case "$url" in
    http://*|https://*)
      rest=${url#*://}
      authority=${rest%%[/?#]*}
      url="${url%%://*}://${authority##*@}${rest#"$authority"}"
      ;;
  esac
  printf '%s' "$url"
}

# The readable part of a store name: the project folder's own name.
fm_custody_repo_slug() {  # <project-dir>
  python3 - "$1" <<'PY'
import os, re, sys
p = os.path.realpath(sys.argv[1])
print((re.sub(r"[^A-Za-z0-9._-]+", "-", os.path.basename(p) or "repo").strip("-.") or "repo")[:48])
PY
}

fm_custody_repo_id() {  # <project-dir>
  local slug
  slug=$(fm_custody_repo_slug "$1") || return 1
  python3 - "$1" "$slug" "$(fm_custody_origin_url "$1")" <<'PY'
import hashlib, os, sys
ident = sys.argv[3] or os.path.realpath(sys.argv[1])
print(f"{sys.argv[2]}-{hashlib.sha256(ident.encode('utf-8')).hexdigest()[:8]}")
PY
}

fm_custody_default_branch() {  # <project-dir> [<explicit-base>]
  local proj=$1 explicit=${2:-}
  if [ -n "$explicit" ]; then
    printf '%s' "$explicit"
    return 0
  fi
  fm_task_copy_default_branch "$proj" 2>/dev/null || printf 'main'
}

# True when <slot-dir> is checked out of <project-dir>'s store. A store named while
# the project's address still carried sign-in details keeps that name, so a store is
# also the project's when it sits in the same custody root, is named for the same
# project folder, and fetches from the same address.
fm_custody_slot_repo_matches() {  # <project-dir> <slot-dir>
  local proj=$1 copy=$2 slot_common root repos slug store url
  slot_common=$(git -C "$copy" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  slot_common=$(CDPATH='' cd -- "$slot_common" 2>/dev/null && pwd -P) || return 1
  root=$(fm_custody_cow_root 2>/dev/null) || return 1
  repos=$(CDPATH='' cd -- "$root/repos" 2>/dev/null && pwd -P) || return 1
  [ "${slot_common%/*}" = "$repos" ] || return 1
  store=${slot_common##*/}
  [ "$store" != "$(fm_custody_repo_id "$proj" 2>/dev/null).git" ] || return 0
  slug=$(fm_custody_repo_slug "$proj" 2>/dev/null) || return 1
  case "${store#"$slug"}" in
    -[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f].git) ;;
    *) return 1 ;;
  esac
  url=$(fm_custody_origin_url "$proj")
  [ -n "$url" ] && [ "$(fm_custody_origin_url "$slot_common")" = "$url" ]
}

fm_custody_spawn_acquire() {
  # Args: <state> <config> <project> <task-id> <branch-or-empty> <base-branch-or-empty> <backend> <target> [<pane-pid>]
  local state=$1 config=$2 proj=$3 id=$4 branch=$5 base_branch=$6 backend=$7 target=$8 holder_pid=${9:-}
  local root repo_id upstream def_branch out json_args=()
  fm_custody_helper_ready || return 1
  root=$(fm_custody_cow_root "$config") || return 1
  repo_id=$(fm_custody_repo_id "$proj") || return 1
  upstream=$(fm_custody_origin_url "$proj")
  def_branch=$(fm_custody_default_branch "$proj" "$base_branch")
  if [ -n "$upstream" ] && [ "$(git -C "$proj" remote get-url origin 2>/dev/null)" != "$upstream" ]; then
    python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody_sign_in.py" "$root" "$repo_id" "$proj" "$upstream" "$def_branch" || return 1
  fi
  json_args=(
    acquire
    --root "$root"
    --repo-id "$repo_id"
    --default-branch "$def_branch"
    --state-dir "$state"
    --task-id "$id"
    --source-repo "$proj"
  )
  [ -z "$upstream" ] || json_args+=(--upstream "$upstream")
  [ -n "$upstream" ] || json_args+=(--no-origin)
  [ -z "$branch" ] || json_args+=(--branch "$branch")
  [ -z "$backend" ] || json_args+=(--backend "$backend")
  [ -z "$target" ] || json_args+=(--endpoint-target "$target")
  [ -z "$holder_pid" ] || json_args+=(--holder-pid "$holder_pid")

  out=$(python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" "${json_args[@]}") || return 1
  eval "$(python3 - "$out" <<'PY'
import json, shlex, sys
d = json.loads(sys.argv[1])
mapping = {
    "CUSTODY_WT": d["worktree_path"],
    "CUSTODY_BRANCH": d["branch"],
    "CUSTODY_BASE_SHA": d["base_sha"],
    "CUSTODY_PORT_BASE": str(d["port_base"]),
    "CUSTODY_PGDATABASE": d["pg_database"],
    "CUSTODY_SLOT_TMPDIR": d["slot_tmpdir"],
    "CUSTODY_LEASE_NONCE": d["lease_nonce"],
    "CUSTODY_WORKER_TOKEN": d.get("worker_token", ""),
    "CUSTODY_GEN": str(d["attempt_gen"]),
}
for k, v in mapping.items():
    print(f"{k}={shlex.quote(v)}")
PY
)" || return 1
  CUSTODY_ROOT=$root
  CUSTODY_REPO_ID=$repo_id
}

fm_custody_spawn_set_runtime() {  # <root> <repo-id> <state> <task-id> <gen> <backend> <target> [<pid>]
  local root=$1 repo_id=$2 state=$3 id=$4 gen=$5 backend=$6 target=$7 pid=${8:-}
  local args=(
    set-runtime --root "$root" --repo-id "$repo_id" --state-dir "$state"
    --task-id "$id" --attempt-gen "$gen" --backend "$backend" --endpoint-target "$target"
  )
  [ -z "$pid" ] || args+=(--holder-pid "$pid")
  python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" "${args[@]}"
}

fm_custody_spawn_abort_release() {  # <root> <repo-id> <state> <task-id> <gen> <nonce>
  python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" abort-release \
    --root "$1" --repo-id "$2" --state-dir "$3" \
    --task-id "$4" --attempt-gen "$5" --lease-nonce "$6"
}

fm_custody_spawn_relaunch_verify() {  # <provider> <meta> <state> <task-id>
  [ "$1" = custody-cow ] || return 0
  fm_custody_verify_meta_slot "$2" "$3" "$4" || return 1
  TASK_TMP=$CUSTODY_SLOT_TMPDIR
}

fm_custody_verify_meta_slot() {  # <meta> <state> <task-id>
  local meta=$1 state=$2 id=$3 root repo_id gen
  root=$(fm_meta_get "$meta" custody_root)
  [ -n "$root" ] || root=$(fm_custody_cow_root) || return 1
  repo_id=$(fm_meta_get "$meta" custody_repo_id)
  [ -n "$repo_id" ] || repo_id=$(fm_custody_repo_id "$(fm_meta_get "$meta" project)") || return 1
  gen=$(fm_meta_get "$meta" custody_gen)
  local args=(verify-slot --root "$root" --repo-id "$repo_id" --task-id "$id" --resumed)
  [ -z "$gen" ] || args+=(--attempt-gen "$gen")
  python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" "${args[@]}"
}

fm_custody_meta_resolve_coords() {  # <meta> -> sets CUSTODY_ROOT CUSTODY_REPO_ID CUSTODY_UPSTREAM CUSTODY_DEF_BRANCH CUSTODY_PROJECT
  local meta=$1 proj base_br
  proj=$(fm_meta_get "$meta" project)
  base_br=$(fm_meta_get "$meta" base_branch)
  CUSTODY_PROJECT=$proj
  CUSTODY_ROOT=$(fm_meta_get "$meta" custody_root)
  [ -n "$CUSTODY_ROOT" ] || CUSTODY_ROOT=$(fm_custody_cow_root) || return 1
  CUSTODY_REPO_ID=$(fm_meta_get "$meta" custody_repo_id)
  if [ -z "$CUSTODY_REPO_ID" ] && [ -n "$proj" ]; then
    CUSTODY_REPO_ID=$(fm_custody_repo_id "$proj") || return 1
  fi
  [ -n "$CUSTODY_REPO_ID" ] || return 1
  CUSTODY_UPSTREAM=
  [ -z "$proj" ] || [ ! -d "$proj" ] || CUSTODY_UPSTREAM=$(fm_custody_origin_url "$proj")
  CUSTODY_DEF_BRANCH=${base_br:-main}
  if [ -z "$base_br" ] && [ -n "$proj" ] && [ -d "$proj" ]; then
    CUSTODY_DEF_BRANCH=$(fm_custody_default_branch "$proj" "")
  fi
}

fm_custody_append_repo_args() {  # appends --upstream / --no-origin / --source-repo onto caller's args array
  if [ -n "${CUSTODY_UPSTREAM:-}" ]; then
    args+=(--upstream "$CUSTODY_UPSTREAM")
  else
    args+=(--no-origin)
  fi
  [ -z "${CUSTODY_PROJECT:-}" ] || [ ! -d "${CUSTODY_PROJECT:-}" ] || args+=(--source-repo "$CUSTODY_PROJECT")
}

fm_custody_teardown_precheck() {  # <meta> <state> <task-id> [<force-flag>] [<drop-file>]
  local meta=$1 state=$2 id=$3 force=${4:-} drop_file=${5:-} out rc=0 args=()
  fm_custody_meta_resolve_coords "$meta" || {
    echo "blocked: custody coordinates missing or invalid for $id" >&2
    return 1
  }
  args=(
    precheck --root "$CUSTODY_ROOT" --repo-id "$CUSTODY_REPO_ID"
    --default-branch "$CUSTODY_DEF_BRANCH" --state-dir "$state" --task-id "$id"
  )
  fm_custody_append_repo_args
  [ "$force" != --force ] || args+=(--force)
  [ -z "$drop_file" ] || args+=(--drop-file "$drop_file")
  [ -z "${FM_COPY_SWEEP_NOW:-}" ] || args+=(--now "$FM_COPY_SWEEP_NOW")
  out=$(python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" "${args[@]}" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] && return 0
  printf 'blocked: custody precheck failed for %s: %s\n' "$id" "$out" >&2
  return 1
}

fm_custody_teardown_reclaim() {  # <meta> <state> <task-id> [<force-flag>] [<drop-file>]
  local meta=$1 state=$2 id=$3 force=${4:-} drop_file=${5:-} out rc=0 args=()
  fm_custody_meta_resolve_coords "$meta" || {
    echo "error: custody coordinates missing or invalid for $id" >&2
    return 1
  }
  args=(
    reclaim --root "$CUSTODY_ROOT" --repo-id "$CUSTODY_REPO_ID"
    --default-branch "$CUSTODY_DEF_BRANCH" --state-dir "$state" --task-id "$id"
  )
  fm_custody_append_repo_args
  [ "$force" != --force ] || args+=(--force)
  [ -z "$drop_file" ] || args+=(--drop-file "$drop_file")
  [ "${FM_IDLE_REAP_ADMISSION:-0}" != 1 ] || args+=(--require-done)
  [ -z "${FM_COPY_SWEEP_NOW:-}" ] || args+=(--now "$FM_COPY_SWEEP_NOW")
  out=$(python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" "${args[@]}" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] && return 0
  printf 'error: custody WAL reclaim blocked for %s: %s\n' "$id" "$out" >&2
  return 1
}

fm_custody_idle_reap_eligible() {  # <home> <state> <task-id>
  local home=$1 state=$2 id=$3 meta="$2/$3.meta" out rc=0 args=()
  IDLE_REAP_CUSTODY_REASON=
  if ! FM_HOME="$home" fm_custody_meta_resolve_coords "$meta" 2>/dev/null; then
    IDLE_REAP_CUSTODY_REASON="protected_state_unreadable"
    return 1
  fi
  args=(
    instant-eligible --root "$CUSTODY_ROOT" --repo-id "$CUSTODY_REPO_ID"
    --default-branch "$CUSTODY_DEF_BRANCH" --state-dir "$state" --task-id "$id"
  )
  fm_custody_append_repo_args
  [ -z "${FM_COPY_SWEEP_NOW:-}" ] || args+=(--now "$FM_COPY_SWEEP_NOW")
  out=$(python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" "${args[@]}" 2>&1) || rc=$?
  IDLE_REAP_CUSTODY_REASON=$(python3 -c '
import json, sys
try:
    print(json.loads(sys.argv[1]).get("reason", ""))
except Exception:
    print(sys.argv[1].strip())
' "$out" 2>/dev/null)
  [ "$rc" -eq 0 ]
}

fm_custody_sweep_leases() {  # <home> <state> <config> [<now>]
  local home=$1 state=$2 config=$3 now=${4:-} root lease_repo repo_id args=() out rc=0 overall=0
  fm_custody_helper_ready || return 1
  root=$(FM_HOME="$home" fm_custody_cow_root "$config") || return 1
  [ -d "$root/leases" ] || return 0
  for lease_repo in "$root/leases"/*; do
    [ -d "$lease_repo" ] && [ ! -L "$lease_repo" ] || continue
    repo_id=${lease_repo##*/}
    case "$repo_id" in ''|.*) continue ;; esac
    args=(sweep --root "$root" --repo-id "$repo_id" --state-dir "$state" --json)
    [ -z "$now" ] || args+=(--now "$now")
    out=$(python3 "$FM_CUSTODY_LIB_DIR/fm_workspace_custody.py" "${args[@]}" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ]; then
      printf 'fm-copy-sweep: custody sweep failed for %s: %s\n' "$repo_id" "$out" >&2
      overall=1
    elif ! python3 - "$repo_id" "$out" <<'PY'
import json, sys
rid, data = sys.argv[1], json.loads(sys.argv[2])
errs = data.get("protected_recovery_conflict") or []
for bucket, items in sorted(data.items()):
    if items:
        print(f"custody-sweep repo={rid} {bucket}: {','.join(items)}")
sys.exit(1 if errs else 0)
PY
    then
      overall=1
    fi
  done
  return "$overall"
}

fm_custody_spawn_claude_trust() {  # <provider> <kind> <fm-root> <args...>
  local prov=$1 kind=$2 fm_root=$3
  shift 3
  if [ "$prov" != custody-cow ] || [ "$kind" = secondmate ]; then
    "$fm_root/bin/fm-claude-trust.sh" "$@" >/dev/null
    return $?
  fi
  local wt=$1 proj=$2 wt_real wt_git wt_common proj_real cfg cfg_real store home_real
  wt_real=$(cd -P -- "$wt" 2>/dev/null && pwd -P) || return 1
  proj_real=$(cd -P -- "$proj" 2>/dev/null && pwd -P) || return 1
  wt_git=$(git -C "$wt_real" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  wt_common=$(git -C "$wt_real" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [ "$wt_git" != "$wt_common" ] || return 1
  fm_custody_slot_repo_matches "$proj_real" "$wt_real" || return 1
  cfg=${CLAUDE_CONFIG_DIR:-${HOME:-}}
  [ -n "$cfg" ] || return 1
  case ${CLAUDE_CONFIG_DIR:-} in ''|/*) ;; *) return 1 ;; esac
  mkdir -p "$cfg" 2>/dev/null || true
  cfg_real=$(cd -P -- "$cfg" 2>/dev/null && pwd -P) || return 1
  home_real=$(cd -P -- "${HOME:-}" 2>/dev/null && pwd -P || true)
  [ "$wt_real" != / ] && [ "$wt_real" != "$cfg_real" ] && [ "$wt_real" != "${home_real:-}" ] || return 1
  store="$cfg_real/.claude.json"
  python3 - "$store" "$wt_real" "$proj_real" <<'PY'
import hashlib, json, os, sys
store_arg, target, project = sys.argv[1:4]
store = os.path.realpath(store_arg) if os.path.islink(store_arg) else store_arg
if os.path.exists(store) and (not os.path.isfile(store) or os.stat(store).st_uid != os.getuid() or not os.access(store, os.W_OK)):
    sys.exit(1)
raw = open(store, "rb").read() if os.path.exists(store) else None
fp_before = hashlib.sha256(raw).hexdigest() if raw is not None else "absent"
root = json.loads(raw.decode("utf-8")) if (raw and raw.strip()) else {}
if not isinstance(root, dict):
    sys.exit(1)
projects = root.setdefault("projects", {})
if not isinstance(projects, dict):
    sys.exit(1)
pe = projects.get(project)
if isinstance(pe, dict) and pe.get("hasClaudeMdExternalIncludesApproved") is False and pe.get("hasClaudeMdExternalIncludesWarningShown") is True:
    sys.exit(1)
carry = isinstance(pe, dict) and pe.get("hasClaudeMdExternalIncludesApproved") is True
flags = ["hasTrustDialogAccepted", "hasClaudeMdExternalIncludesApproved", "hasClaudeMdExternalIncludesWarningShown"] if carry else ["hasTrustDialogAccepted"]
for key in (target, project):
    entry = projects.get(key)
    if not isinstance(entry, dict):
        entry = {}
    for fl in flags:
        entry[fl] = True
    projects[key] = entry
cur_raw = open(store, "rb").read() if os.path.exists(store) else None
cur_fp = hashlib.sha256(cur_raw).hexdigest() if cur_raw is not None else "absent"
if cur_fp != fp_before:
    sys.exit(1)
tmp = os.path.join(os.path.dirname(store), f".claude.json.fm-custody.{os.getpid()}.{os.urandom(6).hex()}")
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
try:
    os.write(fd, (json.dumps(root, indent=2) + "\n").encode("utf-8"))
finally:
    os.close(fd)
os.replace(tmp, store)
back = json.loads(open(store, "r", encoding="utf-8").read())
for key in (target, project):
    if not all(back.get("projects", {}).get(key, {}).get(fl) is True for fl in flags):
        sys.exit(1)
PY
}

fm_custody_spawn_agy_trust() {  # <provider> <kind> <fm-root> <args...>
  local prov=$1 kind=$2 fm_root=$3
  shift 3
  if [ "$prov" != custody-cow ] || [ "$kind" = secondmate ]; then
    "$fm_root/bin/fm-agy-trust.sh" "$@" >/dev/null
    return $?
  fi
  local wt=$1 proj=$2 wt_real wt_logical proj_real home_real sdir store
  wt_real=$(cd -P -- "$wt" 2>/dev/null && pwd -P) || return 1
  wt_logical=$(cd -- "$wt" 2>/dev/null && pwd -L) || wt_logical=$wt_real
  proj_real=$(cd -P -- "$proj" 2>/dev/null && pwd -P) || return 1
  fm_custody_slot_repo_matches "$proj_real" "$wt_real" || return 1
  home_real=$(cd -P -- "${HOME:-}" 2>/dev/null && pwd -P) || return 1
  [ "$wt_real" != / ] && [ "$wt_real" != "$home_real" ] || return 1
  sdir="$home_real/.gemini/antigravity-cli"
  mkdir -p "$sdir" 2>/dev/null || return 1
  store="$sdir/settings.json"
  python3 - "$store" "$wt_logical" "$wt_real" <<'PY'
import json, os, sys
store_arg, wtl, wtr = sys.argv[1:4]
store = os.path.realpath(store_arg) if os.path.islink(store_arg) else store_arg
if os.path.exists(store) and (not os.path.isfile(store) or os.stat(store).st_uid != os.getuid()):
    sys.exit(1)
raw = open(store, "r", encoding="utf-8").read() if os.path.exists(store) else ""
data = json.loads(raw) if raw.strip() else {}
if not isinstance(data, dict):
    sys.exit(1)
tw = data.setdefault("trustedWorkspaces", [])
if not isinstance(tw, list):
    sys.exit(1)
for p in (wtl, wtr):
    if p not in tw:
        tw.append(p)
tmp = os.path.join(os.path.dirname(store), f".settings.json.fm-custody.{os.getpid()}")
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
try:
    os.write(fd, (json.dumps(data, indent=2) + "\n").encode("utf-8"))
finally:
    os.close(fd)
os.replace(tmp, store)
PY
}
