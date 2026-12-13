# shellcheck shell=bash
# Implicit-home refusal guard and headless --lease-only worktree custody
# helpers extracted from bin/fm-spawn.sh.
#
# Sourcing contract:
# - Sourced by bin/fm-spawn.sh after FM_ROOT is resolved.
# - Callers invoke thin wrappers spawn_guard_implicit_home and
#   spawn_complete_lease_only, plus spawn_validate_lease_only_flags,
#   spawn_init_lease_only_launch_vars, and spawn_resolve_lease_only_contract.

_fm_spawn_guard_implicit_home_impl() {
  [ "$FM_SPAWN_IMPLICIT_HOME" = 1 ] || return 0
  # shellcheck source=bin/fm-primary-scope-lib.sh
  . "$SCRIPT_DIR/fm-primary-scope-lib.sh"
  if fm_root_is_dev_checkout "$FM_ROOT"; then
    echo "error: refusing implicit FM_HOME inside dev checkout $FM_ROOT; set FM_HOME explicitly to target an operational home" >&2
    exit 1
  fi
  if ! fm_root_is_primary_home "$FM_ROOT" && ! fm_root_is_secondmate_home "$FM_ROOT"; then
    local git_dirs="" git_dir="" git_common_dir=""
    if git_dirs=$(git -C "$FM_ROOT" rev-parse --path-format=absolute --git-dir --git-common-dir 2>/dev/null); then
      git_dir=$(printf '%s\n' "$git_dirs" | sed -n '1p')
      git_common_dir=$(printf '%s\n' "$git_dirs" | sed -n '2p')
      if [ -n "$git_dir" ] && [ -n "$git_common_dir" ] && [ "$git_dir" != "$git_common_dir" ]; then
        echo "error: refusing implicit FM_HOME inside linked git worktree $FM_ROOT; set FM_HOME explicitly to target an operational home" >&2
        exit 1
      fi
    fi
  fi
}

# Headless worktree custody lease (--lease-only): single-task ship/scout only,
# never combined with pane/harness/relaunch/secondmate/batch flags.
spawn_validate_lease_only_flags() {
  local lease_pos_count=0 lease_first_pos='' lease_pos lease_idpart
  if [ "$LEASE_ONLY" = 1 ]; then
    if [ "$RELAUNCH" = 1 ] || [ "$KIND" = secondmate ] || [ "$BATCH_FLAG_SET" = 1 ] \
      || [ "$BACKEND_SET" = 1 ] || [ "$HARNESS_SET" = 1 ] || [ "$CLAUDE_DEBUG" = 1 ] \
      || [ "$RECONCILE_ONLY" = 1 ]; then
      echo "error: --lease-only cannot be combined with --relaunch, --secondmate, --batch, --backend, --harness, --claude-debug, or --reconcile-only" >&2
      exit 2
    fi
    for lease_pos in ${POS[@]+"${POS[@]}"}; do
      [ "$lease_pos_count" -ne 0 ] || lease_first_pos=$lease_pos
      lease_pos_count=$((lease_pos_count + 1))
    done
    if [ "$lease_pos_count" -gt 0 ]; then
      lease_idpart=${lease_first_pos%%=*}
      if [ "$lease_first_pos" != "$lease_idpart" ]; then
        echo "error: --lease-only is single-task only and cannot be combined with batch id=repo pairs" >&2
        exit 2
      fi
    fi
    if [ "$lease_pos_count" -gt 2 ]; then
      echo "error: --lease-only does not accept a positional harness or launch command" >&2
      exit 2
    fi
  elif [ "$BATCH_FLAG_SET" = 1 ]; then
    echo "error: unsupported option --batch (pass id=repo positional pairs for batch dispatch)" >&2
    exit 2
  fi
}

spawn_init_lease_only_launch_vars() {
  # shellcheck disable=SC2034 # Caller-consumed launch metadata globals.
  HARNESS=headless
  # shellcheck disable=SC2034
  MODEL=headless
  # shellcheck disable=SC2034
  EFFORT=default
  # shellcheck disable=SC2034
  META_WINDOW=
  # shellcheck disable=SC2034
  WRITE_CONFINEMENT=headless-lease
  # shellcheck disable=SC2034
  RAW_LAUNCH=0
  # shellcheck disable=SC2034
  LAUNCH=
  # shellcheck disable=SC2034
  WORKER_ACCOUNT=
  # shellcheck disable=SC2034
  WORKER_ACCOUNT_DECLARED=
  # shellcheck disable=SC2034
  WORKER_ACCOUNT_PROVIDER=
  # shellcheck disable=SC2034
  CLAUDE_SESSION_ID=
  # shellcheck disable=SC2034
  DISPATCH_SWITCHED=false
}

spawn_resolve_lease_only_contract() {
  # shellcheck disable=SC2034 # Caller-consumed contract resolution globals.
  CONTRACT_PIN='' CONTRACT_PATH='' CONTRACT_V3_RECEIPT='' CONTRACT_DOD_ID='' CONTRACT_REAL='' CONTRACT_SHA256=''
  # shellcheck disable=SC2034
  SPAWN_VERIFIED_DOD_ID='' SPAWN_DOD_ALREADY_REGISTERED=0 SPAWN_SUPERSEDES_DOD_ID=''
  if [ -f "$BRIEF" ] && [ ! -L "$BRIEF" ]; then
    if CONTRACT_PATH=$(fm_brief_contract "$BRIEF" 2>/dev/null) && [ -n "$CONTRACT_PATH" ]; then
      if CONTRACT_REAL=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$CONTRACT_PATH" 2>/dev/null) \
        && fm_contract_within "$CONTRACT_REAL" "$DATA/$ID" \
        && [ -f "$CONTRACT_REAL" ] && [ ! -L "$CONTRACT_REAL" ]; then
        CONTRACT_SHA256=$(fm_sha256_file "$CONTRACT_REAL" 2>/dev/null || true)
        [ -z "$CONTRACT_SHA256" ] || CONTRACT_PIN="$CONTRACT_PATH@$CONTRACT_SHA256"
      fi
    fi
  elif [ -f "$DATA/$ID/contract.md" ] && [ ! -L "$DATA/$ID/contract.md" ]; then
    CONTRACT_PATH="$DATA/$ID/contract.md"
    CONTRACT_REAL=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$CONTRACT_PATH" 2>/dev/null || true)
    if [ -n "$CONTRACT_REAL" ]; then
      CONTRACT_SHA256=$(fm_sha256_file "$CONTRACT_REAL" 2>/dev/null || true)
      [ -z "$CONTRACT_SHA256" ] || CONTRACT_PIN="$CONTRACT_PATH@$CONTRACT_SHA256"
    fi
  fi
}

spawn_emit_standing_posture_notices() {
  [ "$LEASE_ONLY" != 1 ] || return 0
  # The registry holds the captain's standing posture, so dropping below it is
  # allowed (a current explicit captain instruction wins) but never silent. An
  # unregistered project resolves to the same direct-PR standing default, which
  # is why the notice names the standing posture rather than the registry line. A
  # conditional policy is excluded: both of its legs are legitimate classifications.
  if [ -n "$STANDING_MODE" ] &&
    [ "$(delivery_rigor_rank "$MODE")" -lt "$(delivery_rigor_rank "$STANDING_MODE")" ]; then
    echo "notice: $ID ships mode=$MODE while the standing posture for $PROJ_NAME is $STANDING_MODE - less rigor than the captain's standing posture; proceed only on a current explicit captain instruction or an intake judgment you can state" >&2
  fi
  # The registered ship-branch prefix (bin/fm-project-mode.sh) is the captain's
  # answer to "should this project's branches read as firstmate-authored", so a
  # spawn that ships the legacy fm/ prefix past a registered override is
  # announced, not refused: the brief-vs-spawn agreement above already
  # guarantees the worker's instructions match the branch this spawn selected.
  STANDING_BRANCH=$("$FM_ROOT/bin/fm-project-mode.sh" --branch-prefix "$PROJ_NAME" 2>/dev/null) || STANDING_BRANCH=
  if [ "$BRANCH" != "$STANDING_BRANCH$ID" ]; then
    echo "notice: $ID ships branch=$BRANCH while $PROJ_NAME registers the ship-branch prefix '$STANDING_BRANCH' (branch $STANDING_BRANCH$ID) - the task's branch and PR will read as firstmate-authored; proceed only on a current explicit captain instruction or an intake judgment you can state" >&2
  fi
}

_fm_spawn_complete_lease_only_impl() {
  local lease_commit_status=0 lease_delivery=""
  # shellcheck disable=SC2153 # STATE is a caller-owned global.
  if [ -e "$STATE/$ID.meta" ] || [ -L "$STATE/$ID.meta" ]; then
    echo "error: task $ID already has a task record at $STATE/$ID.meta; refusing duplicate --lease-only" >&2
    exit 1
  fi
  if [ -n "${SPAWN_BASE_ERROR:-}" ] && spawn_worktree_has_origin_config "$PROJ_ABS"; then
    echo "error: $SPAWN_BASE_ERROR for project '$PROJ_ABS'; refusing to lease from a potentially stale base (no copy was acquired)" >&2
    exit 1
  fi
  if fm_backlog_transition_applies "$CONFIG" "$DATA" "$KIND"; then
    if fm_backlog_row_probe "$DATA" "$ID"; then
      if [ -n "$FM_BACKLOG_ROW_KIND" ] && [ "$FM_BACKLOG_ROW_KIND" != "$KIND" ]; then
        echo "error: backlog item $ID has kind '$FM_BACKLOG_ROW_KIND' but --lease-only requested kind '$KIND'" >&2
        exit 1
      fi
    elif [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      echo "error: backlog item $ID not found in $DATA" >&2
      exit 1
    else
      echo "error: backlog item $ID could not be read ($FM_BACKLOG_ROW_ERROR)" >&2
      exit 1
    fi
  fi
  spawn_acquire_pool_slot
  TASK_TMP=${TASK_TMP:-/tmp/fm-$ID}
  mkdir -p "$TASK_TMP" 2>/dev/null || true
  SPAWN_GEN="s$(date +%s).${BASHPID:-$$}.$RANDOM"
  SPAWN_META_TMP="$STATE/.$ID.meta.spawn.${BASHPID:-$$}"
  # shellcheck disable=SC2034 # Rollback/cleanup globals owned by fm-spawn.sh.
  SPAWN_FRESH_COMMIT_PENDING=1
  (
    umask 077
    {
      echo "endpoint_task_id=$ID"
      echo "worktree=$WT"
      echo "project=$PROJ_ABS"
      echo "harness=headless"
      echo "kind=$KIND"
      [ -z "$MODE" ] || echo "mode=$MODE"
      [ -z "$YOLO" ] || echo "yolo=$YOLO"
      [ "$KIND" != ship ] || echo "role=$ROLE"
      [ -z "${BRANCH:-}" ] || echo "branch=$BRANCH"
      echo "tasktmp=$TASK_TMP"
      [ "$SPAWN_PROVIDER" != custody-cow ] || fm_custody_spawn_emit_meta
      echo "write_confinement=headless-lease"
      [ -z "$BASE_BRANCH" ] || echo "base_branch=$BASE_BRANCH"
      [ -z "$UPSTREAM_CONSENT" ] || echo "upstream_consent=$UPSTREAM_CONSENT"
      echo "model=headless"
      echo "effort=default"
      [ -z "${CONTRACT_PIN:-}" ] || echo "contract=$CONTRACT_PIN"
      echo "spawn_gen=$SPAWN_GEN"
    } >"$SPAWN_META_TMP"
  ) || {
    echo "error: could not stage headless task record for $ID" >&2
    exit 1
  }
  if ! fm_backlog_atomic_transition publish "$SPAWN_META_TMP" "$STATE/$ID.meta" "task record" "$STATE"; then
    echo "error: task record for $ID could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
  SPAWN_META_TMP=
  if ! fm_backlog_worker_meta_valid "$STATE/$ID.meta" "$KIND" "$STATE"; then
    spawn_fresh_commit_rollback || true
    echo "error: published task record for $ID failed validation ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
  if spawn_commit_backlog_transition; then
    # shellcheck disable=SC2034 # Rollback/cleanup global owned by fm-spawn.sh.
    SPAWN_FRESH_COMMIT_PENDING=0
  else
    lease_commit_status=$?
    spawn_fresh_commit_rollback || true
    if [ "$SPAWN_CUSTODY_ABORT_PENDING" = 1 ]; then
      fm_custody_spawn_abort_release "$CUSTODY_ROOT" "$CUSTODY_REPO_ID" "$STATE" "$ID" "$CUSTODY_GEN" "$CUSTODY_LEASE_NONCE" >/dev/null 2>&1 || true
      SPAWN_CUSTODY_ABORT_PENDING=0
    fi
    if [ -n "${SPAWN_LEASED_WORKTREE:-}" ]; then
      if spawn_treehouse_return_supports_if_holder; then
        (cd "$PROJ_ABS" && "${FM_TREEHOUSE_BIN:-treehouse}" return "$SPAWN_LEASED_WORKTREE" --if-lease-holder "$ID" </dev/null >/dev/null 2>&1) || true
      else
        (cd "$PROJ_ABS" && "${FM_TREEHOUSE_BIN:-treehouse}" return "$SPAWN_LEASED_WORKTREE" </dev/null >/dev/null 2>&1) || true
      fi
      SPAWN_LEASED_WORKTREE=
    fi
    if [ "$SPAWN_SLOT_CLAIMED" = 1 ] && [ -n "${WT:-}" ] && fm_treehouse_pool_slot "$PROJ_ABS" "$WT"; then
      fm_treehouse_slot_owner_release "$WT" "$ID" || true
      SPAWN_SLOT_CLAIMED=0
    fi
    echo "error: task $ID's backlog item could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR); its task record and leased worktree were rolled back" >&2
    exit "$lease_commit_status"
  fi
  SPAWN_CUSTODY_ABORT_PENDING=0
  SPAWN_LEASED_WORKTREE=
  SPAWN_SLOT_CLAIMED=0
  # shellcheck disable=SC2034
  SPAWN_LAUNCH_SENT=1
  if [ "$SPAWN_META_LOCK_HELD" = 1 ]; then
    SPAWN_META_LOCK_HELD=0
    fm_lock_release "$SPAWN_META_LOCK" || true
  fi
  [ -z "$MODE" ] || lease_delivery=" mode=$MODE yolo=$YOLO"
  echo "spawned $ID harness=headless kind=$KIND$lease_delivery window= worktree=$WT"
}
