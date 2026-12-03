#!/usr/bin/env bash
# Tear down a finished task: delegate worktree, pool-slot lease, landed-work,
# nested/foreign copy, and process-custody transactions to
# bin/fm_copy_custody.py; kill the recorded runtime endpoint, clean Docker
# stacks and volatile state, transition this home's backlog item atomically,
# retire persistent secondmate homes (local and remote), and sync/prune the
# project clone.
#
# Exit codes:
#   0  cleanup and any backlog transition completed cleanly
#   1  refusal or operational error (durable task records retained for retry)
#   2  invalid request or arguments
#   4  cleaned up, but a returned Treehouse pool slot was lost (dirty/unverified)
#   75 contention / daemon-read stall retryable by idle reaper or merge-prune
#      (FM_PROJECT_LOCK_BUSY_EXIT)
#
# Usage:
#   fm-teardown.sh <task-id> [--force [--drop-file <path>]] [--legacy-record]
#   fm-teardown.sh --copy <path> [--record-id <id>]
#
# Recorded bundle preservation (attended cleanup alternative, not proof of
# delivery): a copy whose commits are not landed can still be removed when a
# verified bundle holds them and the captain's land-or-drop call is filed.
# The idle reaper, the supervision branch, and away or quiet cleanup cannot
# use it; they still require landing.
# The record is $FM_HOME/data/<task-id>/preservation-bundles.tsv: exactly ONE
# line of three TAB-separated fields: absolute bundle path, lowercase SHA-256
# (64 hex), and space-separated full commit tips advertised by
# git bundle list-heads. The record and the bundle must be regular nonsymlink
# files. Admission stores the proved bundle as
# data/<task-id>/preserved-bundles/<sha256>.bundle.
# Teardown runs no creator. To create a self-contained bundle and its record,
# set copy, task and FM_HOME explicitly, then run under bash:
#   bundle=/durable/preservation/task.bundle
#   mkdir -p "${bundle%/*}" "$FM_HOME/data/$task"
#   git -C "$copy" bundle create "$bundle" --all &&
#   git -C "$copy" bundle verify "$bundle" &&
#   digest=$(shasum -a 256 "$bundle" | awk '{print $1}') &&
#   tips=$(git bundle list-heads "$bundle" | awk '{print $1}' | LC_ALL=C sort -u | paste -sd ' ' -) &&
#   printf '%s\t%s\t%s\n' "$bundle" "$digest" "$tips" > "$FM_HOME/data/$task/preservation-bundles.tsv"
# then file the captain's call with the bin/fm-captain-hold.sh command that the
# refusal prints. Restore from the stored path:
#   git -C <restore-repo> fetch <stored-bundle-path> <tip-sha>:refs/heads/recovered
# Retiring a firstmate home refuses while any
# data/*/preserved-bundles/*.bundle remains in it.
set -eu

TEARDOWN_START_PWD=$(pwd -P 2>/dev/null && printf .) || TEARDOWN_START_PWD=
TEARDOWN_START_PWD=${TEARDOWN_START_PWD%.}
TEARDOWN_START_PWD=${TEARDOWN_START_PWD%$'\n'}
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SECONDMATE_REG="$DATA/secondmates.md"
SUB_HOME_MARKER=".fm-secondmate-home"
SUB_HOME_PARENT_MARKER=".fm-secondmate-parent"

teardown_require_source() {  # <path>
  if [ ! -f "$1" ] || [ ! -r "$1" ]; then
    echo "error: teardown refused: required source $(basename "$1") is missing or unreadable; nothing was changed" >&2
    exit 1
  fi
}

teardown_require_backend_prerequisites() {  # <backend> <task-id>
  local backend=$1 task_id=$2
  if ! fm_backend_source "$backend"; then
    echo "error: teardown refused: required $backend source is missing or unreadable for $task_id; nothing was changed" >&2
    return 1
  fi
}

for _teardown_source in \
  fm-tasks-axi-lib.sh \
  fm-backlog-transition-lib.sh \
  fm-timeout-lib.sh \
  fm-task-docker-lib.sh \
  fm-backend.sh \
  fm-control-lib.sh \
  fm-lock-lib.sh \
  fm-classify-lib.sh \
  fm-status-record-lib.sh \
  fm-status-decision-lib.sh \
  fm-status-event-lib.sh \
  fm-status-wake-lib.sh \
  fm-status-io-lib.sh \
  fm-file-identity-lib.sh \
  fm-status-cap-lib.sh \
  fm-utc-lib.sh \
  fm-gate-refuse-lib.sh \
  fm-pr-lib.sh \
  fm-public-followup-lib.sh \
  fm-x-lib.sh \
  fm-env-lib.sh \
  fm-secondmate-registry-lib.sh \
  fm-secondmate-parent-lib.sh \
  fm-pending-reply-lib.sh \
  fm-operational-input.sh \
  fm-marker-lib.sh \
  fm-tmux-lib.sh \
  fm-composer-lib.sh \
  fm-cursor-lib.sh \
  fm-nm-run-lib.sh \
  fm-wake-lib.sh \
  fm-project-lock-lib.sh \
  fm-path-lib.sh \
  fm-refuse-lib.sh \
  fm-hold-reason-lib.sh \
  fm-lease-lib.sh \
  fm-busy-lib.sh
do
  teardown_require_source "$SCRIPT_DIR/$_teardown_source"
done
unset _teardown_source

# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-task-docker-lib.sh
. "$SCRIPT_DIR/fm-task-docker-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-project-lock-lib.sh
. "$SCRIPT_DIR/fm-project-lock-lib.sh"
# shellcheck source=bin/fm-path-lib.sh
. "$SCRIPT_DIR/fm-path-lib.sh"
# shellcheck source=bin/fm-refuse-lib.sh
. "$SCRIPT_DIR/fm-refuse-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-branch-ref-dirs-lib.sh
. "$SCRIPT_DIR/fm-branch-ref-dirs-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"

teardown_custody() {
  PYTHONDONTWRITEBYTECODE=1 \
    FM_HOME="$FM_HOME" \
    FM_STATE_OVERRIDE="$STATE" \
    FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" \
    python3 -I "$SCRIPT_DIR/fm_copy_custody.py" "$@"
}

# --copy <path> [--record-id <id>] by-path record-less nested worktree removal
TEARDOWN_BY_PATH_COPY=
TEARDOWN_BY_PATH_RECORD_ID=
if [ "${1:-}" = --copy ]; then
  [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "error: --copy requires a path" >&2; exit 2; }
  TEARDOWN_BY_PATH_COPY=$2
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --record-id)
        if [ "$#" -lt 2 ] || ! fm_task_id_path_safe "$2"; then
          echo "error: --record-id requires a path-safe id" >&2
          exit 2
        fi
        TEARDOWN_BY_PATH_RECORD_ID=$2
        shift
        ;;
      --force|--drop-file|--legacy-record)
        echo "error: teardown --copy takes no $1: a record-less copy is removed only when every proof holds, and nothing here authorizes discarding work; nothing was changed" >&2
        exit 2
        ;;
      *)
        echo "error: invalid teardown request" >&2
        exit 2
        ;;
    esac
    shift
  done
  fm_backlog_directory_present "$STATE" "state directory" || {
    echo "error: teardown refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
  fm_refuse_if_gate_agent
  if [ "${FM_TEARDOWN_GUARD_DONE:-0}" != 1 ]; then
    "$FM_ROOT/bin/fm-guard.sh" || true
  fi
  TEARDOWN_FRICTION_GUARD=FM-TEARDOWN-PRESERVATION
  ID=${TEARDOWN_BY_PATH_RECORD_ID:-by-path}
  FM_HOME="$FM_HOME" fm_friction_outcome retried "$TEARDOWN_FRICTION_GUARD" nested-copy "" "$ID" || true
  by_path_args=(
    release-task
    --home "$FM_HOME"
    --state-dir "$STATE"
    --data-dir "$DATA"
    --config-dir "$CONFIG"
    --copy "$TEARDOWN_BY_PATH_COPY"
    --actor "$(fm_lease_actor)"
  )
  [ -z "$TEARDOWN_BY_PATH_RECORD_ID" ] || by_path_args+=(--record-id "$TEARDOWN_BY_PATH_RECORD_ID")
  [ "${FM_IDLE_REAP_ADMISSION:-0}" != 1 ] || by_path_args+=(--idle-reap-admission)
  if teardown_custody "${by_path_args[@]}"; then
    FM_HOME="$FM_HOME" fm_friction_outcome completed "$TEARDOWN_FRICTION_GUARD" nested-copy "$TEARDOWN_BY_PATH_COPY" "$ID" || true
    exit 0
  else
    exit $?
  fi
fi

if [ "$#" -lt 1 ] || ! fm_task_id_path_safe "$1"; then
  echo "error: invalid teardown request" >&2
  exit 2
fi
ID=$1
TEARDOWN_LOST_SLOT_EXIT=4
TEARDOWN_TREEHOUSE_LOCK_REFUSED=2
TEARDOWN_TREEHOUSE_CUSTODY_REFUSED=5
TEARDOWN_PROCEVENT_RESTORE_FAILED=4
TEARDOWN_SLOT_REASSIGNED_RC=3
TEARDOWN_FRICTION_GUARD=FM-TEARDOWN-PRESERVATION
FORCE=
LEGACY_RECORD_GIVEN=0
DROP_FILE=
shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --force) FORCE=--force ;;
    --drop-file)
      shift
      DROP_FILE=${1:-}
      [ -n "$DROP_FILE" ] || { echo "error: --drop-file requires a path" >&2; exit 2; }
      ;;
    --legacy-record) LEGACY_RECORD_GIVEN=1 ;;
    *)
      echo "error: invalid teardown request" >&2
      exit 2
      ;;
  esac
  shift
done

fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: teardown refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}

if [ "$FORCE" = --force ] && [ "$(fm_lease_actor)" = branch ]; then
  echo "error: forced teardown refused - the supervision branch cannot discard work" >&2
  exit "$FM_LEASE_REFUSE_EXIT"
fi
fm_lease_guard "$ID" "teardown (fm-teardown)"

teardown_friction_outcome() {  # <outcome> [<copy>]
  FM_HOME="$FM_HOME" fm_friction_outcome "$1" "$TEARDOWN_FRICTION_GUARD" nested-copy "${2:-}" "$ID" || true
}
teardown_friction_outcome retried

META="$STATE/$ID.meta"
TREEHOUSE_PROJECT_LOCK=
TREEHOUSE_PROJECT_LOCK_HELD=0
TREEHOUSE_SLOT_LOCK_REQUIRED=0
TEARDOWN_META_REMOVED=0
TEARDOWN_RUN_DIR=
TEARDOWN_SCAN_TMP=
TEARDOWN_PLAN_FILE=
TEARDOWN_FIN_JSON=
TEARDOWN_PREP_JSON=
TEARDOWN_MC_JSON=
TEARDOWN_OWNED_PROCS_FILE=
TEARDOWN_POOL_SLOT_LOST=0

CONTROL_LOCK="$STATE/.control-$ID.lock"
CONTROL_LOCK_HELD=0
SM_LIVENESS_LOCK=
META_LOCK=
META_LOCK_HELD=0
BACKLOG_CLOSE_STAGE=
DESCENDANT_LOCK_PATHS=()
DESCENDANT_TASK_STATES=()
DESCENDANT_TASK_IDS=()
DESCENDANT_TASK_KINDS=()
DESCENDANT_TASK_HOMES=()
DESCENDANT_TREEHOUSE_LOCK_PATHS=()
DESCENDANT_LEGACY_CUSTODY=0
DESCENDANT_LEASED_SLOTS=()

REMOTE_HANDOFF_DIR_PRESENT=0
REMOTE_HANDOFF_DIR_REAL=
REMOTE_OUTBOX_PRESENT=0
PENDING_REPLIES_DIR_PRESENT=0
PENDING_REPLIES_DIR_REAL=
REMOTE_HANDOFF_LOCK=
REMOTE_REGISTRY_LOCK=
REMOTE_REPLY_LIFECYCLE_LOCK=
LOCAL_HANDOFF_LOCK=
LOCAL_REGISTRY_LOCK=
HANDOFF_WAKE_RETIRE_MARKER=
HANDOFF_WAKE_RETIRE_VALUE=
HANDOFF_WAKE_RETIRE_CORR=
HANDOFF_WAKE_RETIRE_LOCK=
HANDOFF_WAKE_RETIRE_STAGE=

TEARDOWN_HERDR_LOCK_RECORDS=
TEARDOWN_HERDR_ADMITTED_METAS=()
TEARDOWN_HERDR_ADMITTED_IDENTITIES=()
TEARDOWN_HERDR_ADMITTED_LOCK_PATHS=()

teardown_descendant_slot_leased() {  # <slot>
  local slot s
  slot=$(cd "$1" 2>/dev/null && pwd -P) || return 1
  for s in ${DESCENDANT_LEASED_SLOTS[@]+"${DESCENDANT_LEASED_SLOTS[@]}"}; do
    [ "$s" != "$slot" ] || return 0
  done
  return 1
}

teardown_project_lock_held() {
  [ "${TREEHOUSE_PROJECT_LOCK_HELD:-0}" = 1 ] || [ -n "${DESCENDANT_TREEHOUSE_LOCK_PATHS[*]+held}" ]
}

teardown_scan_limit_to() {  # <var>
  local _tl_value=${FM_TEARDOWN_SCAN_DEADLINE_SECS:-600}
  case "$_tl_value" in
    ''|*[!0-9]*) _tl_value=600 ;;
    *) _tl_value=$((10#$_tl_value)); [ "$_tl_value" -gt 0 ] || _tl_value=600 ;;
  esac
  printf -v "$1" '%s' "$_tl_value"
}

teardown_scan_window_to() {  # <limit-var> <end-var>
  local _tw_limit=0 _tw_end=0
  if teardown_project_lock_held; then
    teardown_scan_limit_to _tw_limit
    _tw_end=$((SECONDS + _tw_limit))
  fi
  printf -v "$1" '%s' "$_tw_limit"
  printf -v "$2" '%s' "$_tw_end"
}

teardown_scan_deadline_refuse() {  # <limit> <what>
  echo "REFUSED: $2 ran past its ${1}s scan deadline (FM_TEARDOWN_SCAN_DEADLINE_SECS) while holding the project lock, so it stopped before the next step and released the lock; nothing more was changed; retry the teardown" >&2
  exit 1
}

teardown_scan_deadline_check() {  # <end> <limit> <what>
  [ "$1" -le 0 ] || [ "$SECONDS" -lt "$1" ] || teardown_scan_deadline_refuse "$2" "$3"
}

teardown_project_lock_wait() {  # <lock> <operation>
  fm_project_lock_acquire "$1" "$2" && return 0
  [ -z "$FM_PROJECT_LOCK_ERROR" ] || return 1
  return "$FM_PROJECT_LOCK_BUSY_EXIT"
}

teardown_acquire_project_lock() {  # [wait]
  local rc=0 owed_rc=0
  [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ] || return 0
  if [ "${FM_IDLE_REAP_ADMISSION:-0}" = 1 ] && [ "${1:-}" != wait ]; then
    teardown_custody owes-slot --home "$FM_HOME" --state-dir "$STATE" --task "$ID" >/dev/null 2>&1 || owed_rc=$?
  else
    owed_rc=1
  fi
  if [ "${FM_IDLE_REAP_ADMISSION:-0}" = 1 ] && [ "${1:-}" != wait ] && [ "$owed_rc" -ne 0 ]; then
    fm_project_lock_try "$TREEHOUSE_PROJECT_LOCK" "teardown $ID" || rc=$?
  else
    teardown_project_lock_wait "$TREEHOUSE_PROJECT_LOCK" "teardown $ID" || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    echo "REFUSED: cannot acquire the shared Treehouse project lock for $PROJ; the task record and slot are retained" >&2
    return "$rc"
  fi
  TREEHOUSE_PROJECT_LOCK_HELD=1
}

teardown_release_project_lock() {
  [ "$TREEHOUSE_PROJECT_LOCK_HELD" = 1 ] || return 0
  fm_project_lock_release "$TREEHOUSE_PROJECT_LOCK" || return 1
  TREEHOUSE_PROJECT_LOCK_HELD=0
}

teardown_release_herdr_locks() {
  local lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 0
  while IFS=$'\t' read -r lock_session lock_path; do
    [ -n "$lock_path" ] || continue
    fm_lock_release "$lock_path" || true
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  TEARDOWN_HERDR_LOCK_RECORDS=
}

teardown_release_locks() {
  local status=$? i
  if [ -n "$BACKLOG_CLOSE_STAGE" ]; then
    fm_backlog_record_remove "$BACKLOG_CLOSE_STAGE" "pending-close staged record" "$STATE" || true
  fi
  [ -z "${TEARDOWN_RUN_DIR:-}" ] || rm -rf "${TEARDOWN_RUN_DIR:?}"
  [ -z "${TEARDOWN_SCAN_TMP:-}" ] || rm -f "$TEARDOWN_SCAN_TMP"
  [ -z "${TEARDOWN_PLAN_FILE:-}" ] || [ "$status" -ne 0 ] || rm -f "$TEARDOWN_PLAN_FILE"
  [ -z "${TEARDOWN_FIN_JSON:-}" ] || rm -f "$TEARDOWN_FIN_JSON"
  [ -z "${TEARDOWN_PREP_JSON:-}" ] || rm -f "$TEARDOWN_PREP_JSON"
  [ -z "${TEARDOWN_MC_JSON:-}" ] || rm -f "$TEARDOWN_MC_JSON"
  if declare -F teardown_release_herdr_locks >/dev/null 2>&1; then
    teardown_release_herdr_locks || true
  fi
  for ((i=${#DESCENDANT_TREEHOUSE_LOCK_PATHS[@]} - 1; i >= 0; i--)); do
    fm_project_lock_release "${DESCENDANT_TREEHOUSE_LOCK_PATHS[$i]}" || true
  done
  DESCENDANT_TREEHOUSE_LOCK_PATHS=()
  for ((i=${#DESCENDANT_LOCK_PATHS[@]} - 1; i >= 0; i--)); do
    fm_lock_release "${DESCENDANT_LOCK_PATHS[$i]}" || true
  done
  DESCENDANT_LOCK_PATHS=()
  if [ -n "${HANDOFF_WAKE_RETIRE_LOCK:-}" ]; then
    fm_lock_release "$HANDOFF_WAKE_RETIRE_LOCK" || true
    HANDOFF_WAKE_RETIRE_LOCK=
  fi
  if [ -n "${LOCAL_HANDOFF_LOCK:-}" ]; then
    fm_lock_release "$LOCAL_HANDOFF_LOCK" || true
    LOCAL_HANDOFF_LOCK=
  fi
  if [ -n "${LOCAL_REGISTRY_LOCK:-}" ]; then
    fm_lock_release "$LOCAL_REGISTRY_LOCK" || true
    LOCAL_REGISTRY_LOCK=
  fi
  if [ "$META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$META_LOCK" || true
    META_LOCK_HELD=0
  fi
  if [ -n "${SM_LIVENESS_LOCK:-}" ]; then
    fm_lock_release "$SM_LIVENESS_LOCK" || true
    SM_LIVENESS_LOCK=
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CONTROL_LOCK" || true
    CONTROL_LOCK_HELD=0
  fi
  if [ "$TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    fm_project_lock_release "$TREEHOUSE_PROJECT_LOCK" || true
    TREEHOUSE_PROJECT_LOCK_HELD=0
  fi
  fm_lease_guard_release || true
  return "$status"
}

trap teardown_release_locks EXIT
fm_lock_try_acquire "$CONTROL_LOCK" || {
  echo "error: another lifecycle action is already running for task $ID; nothing was changed" >&2
  exit 1
}
CONTROL_LOCK_HELD=1
fm_refuse_if_gate_agent
FM_LOCK_LOG_PREFIX=teardown

fm_backlog_record_present "$META" "task record" "$STATE" || {
  if fm_backlog_record_parent_authorized "$META" "task record" "$STATE" parent-only \
      && teardown_custody retained-closed-note --meta "$META" --state-dir "$STATE" --data-dir "$DATA" --task "$ID"; then
    exit 0
  fi
  echo "error: teardown refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}

META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
META_LOCK_HELD=1
fm_backlog_record_present "$META" "task record" "$STATE" || {
  echo "error: teardown refused after locking: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}

if [ "${FM_IDLE_REAP_ADMISSION:-0}" = 1 ]; then
  if [ -n "$FORCE" ] || ! (
    trap - EXIT
    teardown_require_source "$SCRIPT_DIR/fm-idle-reap-lib.sh"
    # shellcheck source=/dev/null # Analyzed separately as a canonical lint root; subshell-only.
    . "$SCRIPT_DIR/fm-idle-reap-lib.sh"
    fm_idle_reap_classify "$FM_HOME" "$STATE" "$DATA" "$ID"
    if [ "$IDLE_REAP_CLASS" != reap ]; then
      printf 'REFUSED: automatic reap ineligible: %s: %s\n' "$IDLE_REAP_CLASS" "$IDLE_REAP_DETAIL" >&2
      exit 1
    fi
  ); then
    exit 1
  fi
fi

TEARDOWN_META_KIND=$(fm_meta_get "$META" kind)
[ -n "$TEARDOWN_META_KIND" ] || TEARDOWN_META_KIND=ship
if [ "$FORCE" = --force ] && { [ "$TEARDOWN_META_KIND" != secondmate ] || [ -n "$DROP_FILE" ]; }; then
  if ! fm_backlog_drop_words_file_valid "$DROP_FILE"; then
    echo "REFUSED: discarding assigned work requires --drop-file with the captain's own words (1..8192 bytes)." >&2
    exit 1
  fi
elif [ -n "$DROP_FILE" ]; then
  echo "error: --drop-file is only valid with --force" >&2
  exit 2
fi

[ "$TEARDOWN_META_KIND" != secondmate ] || fm_lease_forbid_branch "secondmate retirement (fm-teardown)"
if [ "$TEARDOWN_META_KIND" = secondmate ]; then
  fm_lock_try_acquire "$STATE/.secondmate-liveness-$ID.lock" || {
    echo "error: a secondmate liveness check is in progress for $ID; nothing was changed - retry teardown" >&2
    exit 1
  }
  SM_LIVENESS_LOCK="$STATE/.secondmate-liveness-$ID.lock"
fi

TEARDOWN_CLEANUP_RECOVERY=$(fm_meta_get "$META" cleanup_recovery)
TEARDOWN_META_SPAWN_GEN=
TEARDOWN_LEGACY_PENDING=0
TEARDOWN_LEGACY_ACCEPTED=0
TEARDOWN_LEGACY_ENDPOINT=
TEARDOWN_LEGACY_RETAINED_STAMP=
TEARDOWN_LEGACY_PRESTAMP_SIZE=0
TEARDOWN_BACKLOG_APPLIES=0
TEARDOWN_BACKLOG_SKIP_REASON=
TEARDOWN_WINDOWLESS=0
TEARDOWN_WINDOWLESS_SHAPE=0

TEARDOWN_WINDOW_COUNT=$(LC_ALL=C grep -c '^window=' "$META" 2>/dev/null || true)
TEARDOWN_BACKEND_COUNT=$(LC_ALL=C grep -c '^backend=' "$META" 2>/dev/null || true)
case "$TEARDOWN_WINDOW_COUNT:$(fm_meta_get "$META" window)" in
  0:|1:)
    case "$TEARDOWN_BACKEND_COUNT:$(fm_meta_get "$META" backend)" in
      0:|1:tmux)
        TEARDOWN_FOREIGN_ENDPOINT_KEYS='^terminal='
        for TEARDOWN_FOREIGN_BACKEND in $FM_BACKEND_KNOWN; do
          [ "$TEARDOWN_FOREIGN_BACKEND" = tmux ] \
            || TEARDOWN_FOREIGN_ENDPOINT_KEYS="$TEARDOWN_FOREIGN_ENDPOINT_KEYS|^${TEARDOWN_FOREIGN_BACKEND}_"
        done
        if ! LC_ALL=C grep -Eq "$TEARDOWN_FOREIGN_ENDPOINT_KEYS" "$META" 2>/dev/null; then
          TEARDOWN_SHAPE_META=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-teardown-shape.XXXXXX") || exit 1
          { LC_ALL=C grep -v '^window=' "$META" || true; printf 'window=leftover:fm-%s\n' "$ID"; } \
            > "$TEARDOWN_SHAPE_META"
          if fm_backend_validate_task_endpoint "$TEARDOWN_SHAPE_META" "$ID" 2>/dev/null; then
            TEARDOWN_WINDOWLESS_SHAPE=1
          fi
          rm -f "$TEARDOWN_SHAPE_META"
        fi
        ;;
    esac
    ;;
esac

if [ "$TEARDOWN_CLEANUP_RECOVERY" != orca ]; then
  if fm_backlog_transition_applies "$CONFIG" "$DATA" "$TEARDOWN_META_KIND"; then
    TEARDOWN_BACKLOG_APPLIES=1
  else
    TEARDOWN_BACKLOG_GATE_STATUS=$?
    if [ "$TEARDOWN_BACKLOG_GATE_STATUS" -eq 2 ]; then
      echo "error: task $ID cannot be torn down because its backlog data directory is inaccessible: $DATA ($FM_BACKLOG_TRANSITION_ERROR)" >&2
      exit 1
    fi
    TEARDOWN_BACKLOG_SKIP_REASON=$FM_BACKLOG_TRANSITION_SKIP
    fm_backlog_transition_skip_event "$ID"
  fi
fi

if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  if ! fm_backlog_meta_spawn_gen "$META" "$STATE"; then
    TEARDOWN_LEGACY_GEN_COUNT=$(LC_ALL=C awk -F= '$1 == "spawn_gen" { count++ } END { print count + 0 }' "$META" 2>/dev/null || printf '0\n')
    if [ "$TEARDOWN_LEGACY_GEN_COUNT" = 0 ] && [ "$TEARDOWN_WINDOWLESS_SHAPE" = 1 ]; then
      TEARDOWN_WINDOWLESS=1
      TEARDOWN_LEGACY_PENDING=1
    elif [ "$TEARDOWN_LEGACY_GEN_COUNT" = 0 ] && [ "$LEGACY_RECORD_GIVEN" = 1 ]; then
      TEARDOWN_LEGACY_PENDING=1
    elif [ "$TEARDOWN_LEGACY_GEN_COUNT" = 0 ]; then
      echo "error: task $ID's record has no spawn_gen that identifies one exact incarnation ($FM_BACKLOG_TRANSITION_ERROR); refusing automatic teardown - relaunch the task to publish an unambiguous incarnation, then retry teardown, or pass --legacy-record once its recorded endpoint is confirmed dead or agent-less" >&2
      exit 1
    else
      echo "error: task $ID's record has an unreadable spawn_gen that identifies one exact incarnation ($FM_BACKLOG_TRANSITION_ERROR); refusing automatic teardown - fix the record, then retry teardown" >&2
      exit 1
    fi
  else
    case "$FM_BACKLOG_META_SPAWN_GEN" in
      legacy-*)
        if [ "$TEARDOWN_WINDOWLESS_SHAPE" = 1 ]; then
          TEARDOWN_WINDOWLESS=1
        elif [ "$LEGACY_RECORD_GIVEN" != 1 ]; then
          echo "error: task $ID's record carries the legacy incarnation stamp $FM_BACKLOG_META_SPAWN_GEN left by an abandoned --legacy-record teardown, not an incarnation published by a spawn; refusing automatic teardown - relaunch the task to publish an unambiguous incarnation, then retry teardown, or pass --legacy-record once its recorded endpoint is confirmed dead or agent-less" >&2
          exit 1
        fi
        TEARDOWN_LEGACY_PENDING=1
        TEARDOWN_LEGACY_RETAINED_STAMP=$FM_BACKLOG_META_SPAWN_GEN
        ;;
    esac
  fi
  [ "$TEARDOWN_LEGACY_PENDING" = 1 ] || TEARDOWN_META_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
fi

TEARDOWN_BACKLOG_TRANSITION=close
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  TEARDOWN_CAPTAIN_OPEN_STATUS=0
  TEARDOWN_CAPTAIN_OPEN_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" 2>&1) || TEARDOWN_CAPTAIN_OPEN_STATUS=$?
  case "$TEARDOWN_CAPTAIN_OPEN_STATUS" in
    0) TEARDOWN_BACKLOG_TRANSITION=retain ;;
    1) ;;
    *)
      echo "error: task $ID cannot be torn down because whether its backlog item is still held for the captain could not be read; fix that read and retry rather than risk closing a captain call with no recorded answer" >&2
      [ -z "$TEARDOWN_CAPTAIN_OPEN_OUT" ] || printf '%s\n' "$TEARDOWN_CAPTAIN_OPEN_OUT" >&2
      exit 1
      ;;
  esac
fi

handoff_wake_retire_validate() {
  local marker="$STATE/.backlog-handoff-$ID.wake-pending" value corr rec confirmation
  HANDOFF_WAKE_RETIRE_MARKER=
  HANDOFF_WAKE_RETIRE_VALUE=
  HANDOFF_WAKE_RETIRE_CORR=
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  [ -f "$marker" ] && [ ! -L "$marker" ] || {
    echo "REFUSED: receiver wake state for secondmate $ID is unsafe" >&2
    return 1
  }
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
    pending|confirmed) ;;
    prepared:*)
      corr=${value#prepared:}
      corr=${corr%%:*}
      printf '%s' "$value" | grep -Eq '^prepared:[a-f0-9]{16}:[a-f0-9]{16}$' || {
        echo "REFUSED: receiver wake state for secondmate $ID is invalid" >&2
        return 1
      }
      ;;
    pending:*|confirmed:*)
      corr=${value#*:}
      printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || {
        echo "REFUSED: receiver wake state for secondmate $ID is invalid" >&2
        return 1
      }
      ;;
    *)
      echo "REFUSED: receiver wake state for secondmate $ID is invalid" >&2
      return 1
      ;;
  esac
  if [ -n "$corr" ]; then
    rec=$(fm_pending_reply_path "$STATE" "$corr")
    if [ -e "$rec" ] || [ -L "$rec" ]; then
      [ -f "$rec" ] && [ ! -L "$rec" ] \
        && [ "$(fm_pending_reply_get "$rec" task_id)" = "$ID" ] || {
        echo "REFUSED: receiver wake correlation for secondmate $ID is unsafe or belongs to another task" >&2
        return 1
      }
    fi
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$corr")
    if [ -e "$confirmation" ] || [ -L "$confirmation" ]; then
      [ -f "$confirmation" ] && [ ! -L "$confirmation" ] || {
        echo "REFUSED: receiver wake delivery state for secondmate $ID is unsafe" >&2
        return 1
      }
    fi
    HANDOFF_WAKE_RETIRE_CORR=$corr
  fi
  HANDOFF_WAKE_RETIRE_MARKER=$marker
  HANDOFF_WAKE_RETIRE_VALUE=$value
}

handoff_wake_retire() {
  local marker=$HANDOFF_WAKE_RETIRE_MARKER corr=$HANDOFF_WAKE_RETIRE_CORR lock rec confirmation rc=0
  [ -n "$marker" ] || return 0
  [ -f "$marker" ] && [ ! -L "$marker" ] \
    && [ "$(cat "$marker" 2>/dev/null || true)" = "$HANDOFF_WAKE_RETIRE_VALUE" ] || return 1
  if [ -n "$corr" ]; then
    lock="$STATE/.pending-reply-$corr.lock"
    fm_lock_acquire_wait "$lock" || return 1
    rec=$(fm_pending_reply_path "$STATE" "$corr")
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$corr")
    if { [ ! -e "$rec" ] && [ ! -L "$rec" ]; } \
      || { [ -f "$rec" ] && [ ! -L "$rec" ] \
        && [ "$(fm_pending_reply_get "$rec" task_id)" = "$ID" ]; }; then
      rm -f -- "$confirmation" "$rec" "$marker" || rc=$?
    else
      rc=1
    fi
    fm_lock_release "$lock"
    return "$rc"
  fi
  rm -f -- "$marker"
}

handoff_wake_retire_stage_restore() {
  local stage=$HANDOFF_WAKE_RETIRE_STAGE marker rec confirmation name destination
  [ -n "$stage" ] || return 0
  marker="$STATE/.backlog-handoff-$ID.wake-pending"
  rec=
  confirmation=
  if [ -n "$HANDOFF_WAKE_RETIRE_CORR" ]; then
    rec=$(fm_pending_reply_path "$STATE" "$HANDOFF_WAKE_RETIRE_CORR")
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$HANDOFF_WAKE_RETIRE_CORR")
  fi
  for name in record confirmation marker; do
    [ -e "$stage/$name" ] || continue
    case "$name" in
      record) destination=$rec ;;
      confirmation) destination=$confirmation ;;
      marker) destination=$marker ;;
    esac
    [ -n "$destination" ] && [ ! -e "$destination" ] && [ ! -L "$destination" ] \
      && mv -- "$stage/$name" "$destination" || return 1
  done
  rm -f -- "$stage/corr" || return 1
  rmdir -- "$stage" || return 1
  if [ -n "$HANDOFF_WAKE_RETIRE_LOCK" ]; then
    fm_lock_release "$HANDOFF_WAKE_RETIRE_LOCK" || return 1
    HANDOFF_WAKE_RETIRE_LOCK=
  fi
  HANDOFF_WAKE_RETIRE_STAGE=
}

handoff_wake_retire_stage_commit() {
  local stage=$HANDOFF_WAKE_RETIRE_STAGE retired
  [ -n "$stage" ] || return 0
  retired="$stage.retired.$$"
  [ ! -e "$retired" ] && [ ! -L "$retired" ] || return 1
  mv -- "$stage" "$retired" || return 1
  HANDOFF_WAKE_RETIRE_STAGE=
  if [ -n "$HANDOFF_WAKE_RETIRE_LOCK" ]; then
    fm_lock_release "$HANDOFF_WAKE_RETIRE_LOCK" || return 1
    HANDOFF_WAKE_RETIRE_LOCK=
  fi
  rm -rf -- "$retired" || echo "warning: retired receiver wake state remains at $retired" >&2
}

handoff_wake_retire_stage_recover() {
  local home=$1 stage="$STATE/.backlog-handoff-$ID.wake-retiring" corr staged
  [ -e "$stage" ] || [ -L "$stage" ] || return 0
  [ -d "$stage" ] && [ ! -L "$stage" ] || {
    echo "REFUSED: receiver wake retirement state for secondmate $ID is unsafe" >&2
    return 1
  }
  if [ ! -e "$stage/corr" ] && [ ! -L "$stage/corr" ]; then
    rmdir -- "$stage" 2>/dev/null && return 0
    echo "REFUSED: receiver wake retirement state for secondmate $ID is incomplete" >&2
    return 1
  fi
  [ -f "$stage/corr" ] && [ ! -L "$stage/corr" ] || {
    echo "REFUSED: receiver wake retirement state for secondmate $ID is unsafe" >&2
    return 1
  }
  corr=$(cat "$stage/corr" 2>/dev/null || true)
  [ -z "$corr" ] || printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || {
    echo "REFUSED: receiver wake retirement correlation for secondmate $ID is invalid" >&2
    return 1
  }
  for staged in "$stage/marker" "$stage/record" "$stage/confirmation"; do
    [ ! -e "$staged" ] && [ ! -L "$staged" ] && continue
    [ -f "$staged" ] && [ ! -L "$staged" ] || {
      echo "REFUSED: receiver wake retirement state for secondmate $ID is unsafe" >&2
      return 1
    }
  done
  HANDOFF_WAKE_RETIRE_CORR=$corr
  HANDOFF_WAKE_RETIRE_STAGE=$stage
  if [ -n "$corr" ]; then
    HANDOFF_WAKE_RETIRE_LOCK="$STATE/.pending-reply-$corr.lock"
    fm_lock_acquire_wait "$HANDOFF_WAKE_RETIRE_LOCK" || return 1
  fi
  if [ -e "$home" ] || [ -L "$home" ]; then
    handoff_wake_retire_stage_restore
  else
    handoff_wake_retire_stage_commit
  fi
}

handoff_wake_retire_stage() {
  local stage="$STATE/.backlog-handoff-$ID.wake-retiring" marker=$HANDOFF_WAKE_RETIRE_MARKER
  local corr=$HANDOFF_WAKE_RETIRE_CORR rec confirmation
  [ -n "$marker" ] || return 0
  [ ! -e "$stage" ] && [ ! -L "$stage" ] || return 1
  (umask 077; mkdir -- "$stage") || return 1
  HANDOFF_WAKE_RETIRE_STAGE=$stage
  printf '%s\n' "$corr" > "$stage/corr" || { handoff_wake_retire_stage_restore || true; return 1; }
  if [ -n "$corr" ]; then
    HANDOFF_WAKE_RETIRE_LOCK="$STATE/.pending-reply-$corr.lock"
    fm_lock_acquire_wait "$HANDOFF_WAKE_RETIRE_LOCK" || {
      HANDOFF_WAKE_RETIRE_LOCK=
      handoff_wake_retire_stage_restore || true
      return 1
    }
    rec=$(fm_pending_reply_path "$STATE" "$corr")
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$corr")
    if [ -e "$rec" ] && ! mv -- "$rec" "$stage/record"; then
      handoff_wake_retire_stage_restore || true
      return 1
    fi
    if [ -e "$confirmation" ] && ! mv -- "$confirmation" "$stage/confirmation"; then
      handoff_wake_retire_stage_restore || true
      return 1
    fi
  fi
  if ! mv -- "$marker" "$stage/marker"; then
    handoff_wake_retire_stage_restore || true
    return 1
  fi
}

remote_teardown_locks_release() {
  if [ -n "$REMOTE_REPLY_LIFECYCLE_LOCK" ]; then
    fm_lock_release "$REMOTE_REPLY_LIFECYCLE_LOCK"
    REMOTE_REPLY_LIFECYCLE_LOCK=
  fi
  if [ -n "$REMOTE_HANDOFF_LOCK" ]; then
    fm_lock_release "$REMOTE_HANDOFF_LOCK"
    REMOTE_HANDOFF_LOCK=
  fi
  if [ -n "$REMOTE_REGISTRY_LOCK" ]; then
    fm_lock_release "$REMOTE_REGISTRY_LOCK"
    REMOTE_REGISTRY_LOCK=
  fi
}

pending_replies_recovery_validate() {
  local mode=${1:-initial} pending_dir real rec base corr
  pending_dir="$STATE/pending-replies"
  if [ -e "$pending_dir" ] || [ -L "$pending_dir" ]; then
    [ -d "$pending_dir" ] && [ ! -L "$pending_dir" ] \
      || { echo "REFUSED: pending-replies recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$pending_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      PENDING_REPLIES_DIR_PRESENT=1
      PENDING_REPLIES_DIR_REAL=$real
    elif [ "$PENDING_REPLIES_DIR_PRESENT" -ne 1 ] || [ "$PENDING_REPLIES_DIR_REAL" != "$real" ]; then
      echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
      return 1
    fi
    for rec in "$pending_dir"/*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] \
        || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
      base=$(basename "$rec")
      printf '%s' "$base" | grep -Eq '^[a-f0-9]{16}$' \
        || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
      corr=$(fm_meta_get "$rec" corr_id)
      if [ -n "$corr" ]; then
        printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' \
          || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
        [ "$corr" = "$base" ] \
          || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
      fi
    done
  elif [ "$mode" != initial ] && [ "$PENDING_REPLIES_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
    return 1
  fi
}

remote_recovery_paths_validate() {
  local mode=${1:-initial} handoff_dir outbox real
  handoff_dir="$DATA/handoff"
  outbox="$handoff_dir/$ID.outbox.md"
  if [ -e "$handoff_dir" ] || [ -L "$handoff_dir" ]; then
    [ -d "$handoff_dir" ] && [ ! -L "$handoff_dir" ] \
      || { echo "REFUSED: remote handoff recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$handoff_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      REMOTE_HANDOFF_DIR_PRESENT=1
      REMOTE_HANDOFF_DIR_REAL=$real
    elif [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 1 ] || [ "$REMOTE_HANDOFF_DIR_REAL" != "$real" ]; then
      echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
    return 1
  fi
  if [ -e "$outbox" ] || [ -L "$outbox" ]; then
    [ -f "$outbox" ] && [ ! -L "$outbox" ] \
      || { echo "REFUSED: remote backlog outbox is unsafe" >&2; return 1; }
    if [ "$mode" = initial ]; then
      REMOTE_OUTBOX_PRESENT=1
    elif [ "$REMOTE_OUTBOX_PRESENT" -ne 1 ]; then
      echo "REFUSED: remote backlog outbox changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_OUTBOX_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote backlog outbox changed during retirement" >&2
    return 1
  fi
  pending_replies_recovery_validate "$mode" || return 1
}

pending_replies_cleanup_for_task() {
  local pending_dir=$1 expected_real=${2-} rec base corr task_id
  [ -d "$pending_dir" ] || return 0
  (
    CDPATH='' cd -- "$pending_dir" 2>/dev/null || exit 1
    if [ -n "$expected_real" ]; then
      [ "$(pwd -P)" = "$expected_real" ] || exit 1
    fi
    for rec in ./*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] || exit 1
      task_id=$(fm_meta_get "$rec" task_id)
      [ "$task_id" = "$ID" ] || continue
      base=${rec#./}
      printf '%s' "$base" | grep -Eq '^[a-f0-9]{16}$' || exit 1
      corr=$(fm_meta_get "$rec" corr_id)
      [ -z "$corr" ] || [ "$corr" = "$base" ] || exit 1
      rm -f -- "./.delivery-confirmed-$base" "$rec" || exit 1
    done
  )
}

remote_pending_replies_cleanup() {
  [ "$PENDING_REPLIES_DIR_PRESENT" -eq 1 ] || return 0
  pending_replies_cleanup_for_task "$STATE/pending-replies" "$PENDING_REPLIES_DIR_REAL"
}

secondmate_unresolved_pending_replies_refuse() {
  local rec task_id phase
  [ -d "$STATE/pending-replies" ] || return 0
  for rec in "$STATE/pending-replies"/*; do
    [ -f "$rec" ] || continue
    task_id=$(fm_meta_get "$rec" task_id)
    [ "$task_id" = "$ID" ] || continue
    phase=$(fm_meta_get "$rec" phase)
    [ "$phase" = resolved ] || {
      echo "REFUSED: secondmate $ID still has an unresolved routed reply" >&2
      return 1
    }
  done
  return 0
}

remote_outbox_cleanup() {
  [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ] || return 0
  (
    CDPATH='' cd -- "$DATA/handoff" 2>/dev/null || exit 1
    [ "$(pwd -P)" = "$REMOTE_HANDOFF_DIR_REAL" ] || exit 1
    [ -f "$ID.outbox.md" ] && [ ! -L "$ID.outbox.md" ] || exit 1
    rm -f -- "$ID.outbox.md"
  )
}

remote_secondmate_teardown() {
  local remote_host remote_root remote_home kind route_host route_root route_home out rc tmp
  remote_host=$(fm_meta_get "$META" remote_host)
  [ -n "$remote_host" ] || return 3
  kind=$(fm_meta_get "$META" kind)
  [ "$kind" = secondmate ] || { echo "REFUSED: remote placement metadata is valid only for a secondmate" >&2; return 1; }
  remote_root=$(fm_meta_get "$META" remote_root)
  remote_home=$(fm_meta_get "$META" home)
  [ -n "$remote_root" ] && [ -n "$remote_home" ] || { echo "REFUSED: remote secondmate metadata is incomplete" >&2; return 1; }
  secondmate_registry_line_for_id "$SECONDMATE_REG" "$ID" || { echo "REFUSED: remote secondmate route is missing or ambiguous" >&2; return 1; }
  [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || { echo "REFUSED: secondmate registry route is not remote" >&2; return 1; }
  route_host=$SECONDMATE_REGISTRY_HOST
  route_root=$SECONDMATE_REGISTRY_ROOT
  route_home=$SECONDMATE_REGISTRY_HOME
  [ "$route_host" = "$remote_host" ] && [ "$route_root" = "$remote_root" ] && [ "$route_home" = "$remote_home" ] \
    || { echo "REFUSED: remote secondmate metadata does not match its registry route" >&2; return 1; }
  handoff_wake_retire_validate || return 1
  remote_recovery_paths_validate initial || return 1
  if [ "$FORCE" != --force ] && [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ]; then
    echo "REFUSED: remote secondmate $ID still has a pending backlog outbox; deliver it or explicitly discard with --force" >&2
    return 1
  fi
  if [ "$FORCE" != --force ]; then
    secondmate_unresolved_pending_replies_refuse || return 1
  fi
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-quiesce-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "REFUSED: remote secondmate $ID still has an unhandled captured reply" >&2
    return 1
  }
  "$FM_ROOT/bin/fm-guard.sh" || true
  if [ "$FORCE" = --force ]; then
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" --force < /dev/null 2>&1); then rc=0; else rc=$?; fi
  else
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" < /dev/null 2>&1); then rc=0; else rc=$?; fi
  fi
  if [ "$rc" -ne 0 ] && [ "$rc" -ne "$TEARDOWN_LOST_SLOT_EXIT" ]; then
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ "$rc" -eq 255 ]; then
      echo "error: remote retirement completion is unknown; preserving the route and local records for same-host reconciliation" >&2
    elif ! "$SCRIPT_DIR/fm-procevent-remote-reply.sh" arm-locked "$ID" >/dev/null 2>&1; then
      echo "error: remote retirement failed and the reply source could not be re-armed" >&2
    fi
    return "$rc"
  fi
  if [ "$rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
    printf '%s\n' "$out" | grep -E '^(warning: treehouse return left pool slot |  )' >&2 || true
  fi
  remote_recovery_paths_validate recheck || {
    echo "error: remote home retired but local recovery paths changed; preserving the local route for retry" >&2
    return 1
  }
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-finalize-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "error: remote home retired but reply-source cleanup is incomplete; preserving the local route for retry" >&2
    return 1
  }
  if [ "$FORCE" = --force ]; then
    remote_outbox_cleanup || { echo "error: remote outbox cleanup failed; preserving the local route for retry" >&2; return 1; }
  fi
  remote_pending_replies_cleanup \
    || { echo "error: remote pending-reply cleanup failed; preserving the local route for retry" >&2; return 1; }
  handoff_wake_retire \
    || { echo "error: remote receiver wake cleanup failed; preserving the local route for retry" >&2; return 1; }
  tmp="$SECONDMATE_REG.tmp.$$"
  grep -vE "^- $ID( |$)" "$SECONDMATE_REG" > "$tmp" || true
  mv -f -- "$tmp" "$SECONDMATE_REG"
  [ ! -e "$CONFIG/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" cleaned_up "$ID" || true
  status_retire_presentation_task "$STATE" "$ID" || return 1
  fm_backlog_atomic_transition remove "$STATE/$ID.meta" "task record" "$STATE" || return 1
  rm -f -- "$STATE/$ID.turn-ended" "$STATE/$ID.progress" \
    "$(fm_wake_signal_seen_path "$STATE" "$STATE/$ID.turn-ended")" \
    "$STATE/.secondmate-relaunch-$ID" "$STATE/.secondmate-relaunch-bound-$ID" \
    "$STATE/$ID.control-exit" "$STATE/.session-end-relaunch-$ID" "$STATE/.session-end-handled-$ID" \
    "$STATE/.session-launch-refused-$ID" "$STATE/.$ID.wait-identity"
  printf 'teardown %s complete (remote %s:%s)\n' "$ID" "$remote_host" "$remote_home"
  return "$rc"
}

remote_secondmate_teardown_locked() {
  local rc
  [ -n "$(fm_meta_get "$META" remote_host)" ] || return 3
  REMOTE_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$REMOTE_REGISTRY_LOCK" || return 1
  REMOTE_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
  fm_lock_acquire_wait "$REMOTE_HANDOFF_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  REMOTE_REPLY_LIFECYCLE_LOCK=$(secondmate_reply_lifecycle_lock_path "$STATE" "$ID")
  fm_lock_acquire_wait "$REMOTE_REPLY_LIFECYCLE_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  if remote_secondmate_teardown; then rc=0; else rc=$?; fi
  remote_teardown_locks_release
  return "$rc"
}

if remote_secondmate_teardown_locked; then
  remote_teardown_rc=0
else
  remote_teardown_rc=$?
fi
if [ "$remote_teardown_rc" -eq 0 ] || [ "$remote_teardown_rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
  "$SCRIPT_DIR/fm-home-summary-refresh.sh" --detach || true
  exit "$remote_teardown_rc"
fi
[ "$remote_teardown_rc" -eq 3 ] || exit "$remote_teardown_rc"

WT=$(fm_meta_get "$META" worktree)
PROJ=$(fm_meta_get "$META" project)
KIND=$TEARDOWN_META_KIND
T_ORCA=
if [ "$TEARDOWN_WINDOWLESS" = 1 ]; then
  BACKEND=tmux
  T=
else
  fm_backend_validate_task_endpoint "$META" "$ID" || exit 1
  BACKEND=$FM_BACKEND_VALIDATED_BACKEND
  T=$FM_BACKEND_VALIDATED_TARGET
  [ "$BACKEND" != orca ] || T_ORCA=$T
fi
teardown_require_backend_prerequisites "$BACKEND" "$ID" || exit 1
if [ "${FM_TEARDOWN_GUARD_DONE:-0}" != 1 ]; then
  "$FM_ROOT/bin/fm-guard.sh" || true
fi

HOME_PATH=$(fm_meta_get "$META" home)
PR_URL=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
TASK_TMP=$(fm_meta_get "$META" tasktmp)
BUSY_GEN=$(fm_meta_get "$META" busy_gen)
if [ -z "$BUSY_GEN" ]; then
  BUSY_GEN=$(cat "$STATE/$ID.busy-gen" 2>/dev/null || true)
fi
ORCA_WORKTREE_ID=$(fm_meta_get "$META" orca_worktree_id)
CLEANUP_RECOVERY=$TEARDOWN_CLEANUP_RECOVERY
MODE=$(fm_meta_get "$META" mode)
[ -n "$MODE" ] || MODE=no-mistakes

if [ "$TEARDOWN_LEGACY_PENDING" = 1 ]; then
  if [ "$TEARDOWN_WINDOWLESS" = 1 ]; then
    TEARDOWN_LEGACY_ENDPOINT=missing
  else
    TEARDOWN_LEGACY_ENDPOINT=$(fm_backend_agent_state "$BACKEND" "$T")
    case "$TEARDOWN_LEGACY_ENDPOINT" in
      dead|missing) ;;
      *)
        echo "REFUSED: task $ID's record predates spawn_gen and its recorded endpoint reads '$TEARDOWN_LEGACY_ENDPOINT', not confidently dead or agent-less; --legacy-record teardown is refused while an agent may still be bound to it. Nothing was changed." >&2
        echo "Reconcile the endpoint first (bin/fm-crew-state.sh $ID), or relaunch the task to publish an unambiguous incarnation, then retry teardown." >&2
        exit 1
        ;;
    esac
  fi
  if [ -n "$TEARDOWN_LEGACY_RETAINED_STAMP" ]; then
    TEARDOWN_META_SPAWN_GEN=$TEARDOWN_LEGACY_RETAINED_STAMP
  else
    TEARDOWN_META_SPAWN_GEN="legacy-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  fi
  TEARDOWN_LEGACY_ACCEPTED=1
fi

PUBLIC_FOLLOWUP_HOME=$FM_HOME
PUBLIC_FOLLOWUP_STATE=$STATE
PUBLIC_FOLLOWUP_WORK_HOME=main
PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=0
PUBLIC_FOLLOWUP_RELAY_ACTIVE=0

public_followup_canonical_home() {
  local home=$1
  case "$home" in /*) ;; *) return 1 ;; esac
  CDPATH='' cd -- "$home" 2>/dev/null && pwd -P
}

public_followup_resolve_primary_home() {
  local parent=$1 child=$2 id=$3 parent_meta registry meta_home
  fm_pf_home_id_valid "secondmate:$id" || return 1
  parent=$(public_followup_canonical_home "$parent") || return 1
  child=$(public_followup_canonical_home "$child") || return 1
  [ "$parent" != "$child" ] || return 1
  parent_meta="$parent/state/$id.meta"
  [ -f "$parent_meta" ] && [ ! -L "$parent_meta" ] || return 1
  [ "$(fm_meta_get "$parent_meta" kind)" = secondmate ] || return 1
  meta_home=$(fm_meta_get "$parent_meta" home)
  meta_home=$(CDPATH='' cd -- "$meta_home" 2>/dev/null && pwd -P) || return 1
  [ "$meta_home" = "$child" ] || return 1
  registry="$parent/data/secondmates.md"
  secondmate_registry_validate_bindings "$registry" secondmate_registry_path_key "$id" "$child" || return 1
  printf '%s\n' "$parent"
}

if [ -f "$FM_HOME/$SUB_HOME_MARKER" ]; then
  SECOND_MATE_ID=$(sed -n '1p' "$FM_HOME/$SUB_HOME_MARKER")
  PARENT_ROUTE_FILE="$FM_HOME/$SUB_HOME_PARENT_MARKER"
  PARENT_ROUTE_RECORD=absent
  PARENT_ROUTE=
  PARENT_ROUTE_HOME=
  if [ -e "$PARENT_ROUTE_FILE" ] || [ -L "$PARENT_ROUTE_FILE" ]; then
    PARENT_ROUTE_RECORD=invalid
    if fm_secondmate_parent_record_parse "$PARENT_ROUTE_FILE"; then
      PARENT_ROUTE=$FM_SECONDMATE_PARENT_ROUTE
      PARENT_ROUTE_HOME=$FM_SECONDMATE_PARENT_HOME
      PARENT_ROUTE_RECORD=valid
    fi
  fi
  if [ "$PARENT_ROUTE_RECORD" = invalid ]; then
    PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
  elif [ "$PARENT_ROUTE" = remote ]; then
    if [ -f "$FM_HOME/.env" ]; then
      HOME_ENV_TOKEN=$(fmx_env_get FMX_PAIRING_TOKEN "$FM_HOME/.env")
      [ -z "$HOME_ENV_TOKEN" ] || PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
    fi
    if [ "$PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE" = 1 ]; then
      PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
    else
      PUBLIC_FOLLOWUP_HOME=
      PUBLIC_FOLLOWUP_STATE=
    fi
  elif [ "$PARENT_ROUTE" = local ]; then
    PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
    PRIMARY_HOME_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-$PARENT_ROUTE_HOME}
    PARENT_BINDINGS_MATCH=1
    if [ -n "${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}" ]; then
      LIVE_PARENT_HOME=$(public_followup_canonical_home "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME") || PARENT_BINDINGS_MATCH=0
      DURABLE_PARENT_HOME=$(public_followup_canonical_home "$PARENT_ROUTE_HOME") || PARENT_BINDINGS_MATCH=0
      if [ "$PARENT_BINDINGS_MATCH" = 1 ] && [ "$LIVE_PARENT_HOME" != "$DURABLE_PARENT_HOME" ]; then
        PARENT_BINDINGS_MATCH=0
      fi
    fi
    if [ "$PARENT_BINDINGS_MATCH" = 1 ] && fm_pf_home_id_valid "secondmate:$SECOND_MATE_ID"; then
      PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$SECOND_MATE_ID"
      if PUBLIC_FOLLOWUP_HOME=$(public_followup_resolve_primary_home "$PRIMARY_HOME_CANDIDATE" "$FM_HOME" "$SECOND_MATE_ID"); then
        PUBLIC_FOLLOWUP_STATE="$PUBLIC_FOLLOWUP_HOME/state"
        PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
        if [ "$FORCE" != "--force" ] && fm_pf_relay_active "$PUBLIC_FOLLOWUP_HOME"; then
          PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
        fi
      else
        PUBLIC_FOLLOWUP_HOME=
        PUBLIC_FOLLOWUP_STATE=
      fi
    fi
  else
    PRIMARY_HOME_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}
    if [ -n "$PRIMARY_HOME_CANDIDATE" ]; then
      if fm_pf_relay_active "$PRIMARY_HOME_CANDIDATE"; then
        PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
      fi
    elif fm_pf_relay_active "$FM_HOME"; then
      PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
    fi
    if [ "$PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE" = 1 ]; then
      PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
      if fm_pf_home_id_valid "secondmate:$SECOND_MATE_ID"; then
        PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$SECOND_MATE_ID"
        if PUBLIC_FOLLOWUP_HOME=$(public_followup_resolve_primary_home "$PRIMARY_HOME_CANDIDATE" "$FM_HOME" "$SECOND_MATE_ID"); then
          PUBLIC_FOLLOWUP_STATE="$PUBLIC_FOLLOWUP_HOME/state"
          PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
          if [ "$FORCE" != "--force" ] && fm_pf_relay_active "$PUBLIC_FOLLOWUP_HOME"; then
            PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
          fi
        else
          PUBLIC_FOLLOWUP_HOME=
          PUBLIC_FOLLOWUP_STATE=
        fi
      fi
    else
      PUBLIC_FOLLOWUP_HOME=
      PUBLIC_FOLLOWUP_STATE=
    fi
  fi
elif [ "$KIND" = secondmate ]; then
  PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$ID"
  if [ "$FORCE" != "--force" ] && fm_pf_relay_active "$FM_HOME"; then
    PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
  fi
elif [ "$FORCE" != "--force" ] && fm_pf_relay_active "$FM_HOME"; then
  PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
fi

meta_value() {
  local meta=$1 key=$2
  fm_meta_get "$meta" "$key"
}

require_orca_worktree_id() {
  local meta=$1 id
  id=$(meta_value "$meta" orca_worktree_id)
  if [ -z "$id" ]; then
    echo "error: missing orca_worktree_id in $meta; cannot remove Orca worktree" >&2
    return 1
  fi
  printf '%s\n' "$id"
}

if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  ORCA_WORKTREE_ID=$(require_orca_worktree_id "$META") || exit 1
  T_ORCA=$(meta_value "$META" terminal)
  [ -z "$T_ORCA" ] || T=$T_ORCA
fi

remove_grok_turnend_auth() {
  local state_dir=$1 id=$2 token_path token='' path
  token_path=$(fm_control_harness_turnend_token_path grok "$state_dir" "$id") || return 1
  if [ -n "$token_path" ] && [ -f "$token_path" ]; then
    IFS= read -r token < "$token_path" || [ -n "$token" ] || return 1
  fi
  path=$(fm_control_harness_turnend_auth_path grok "$token") || return 1
  [ -n "$path" ] || return 0
  rm -f -- "$path"
}

remove_kimi_turnend_auth() {
  local state_dir=$1 id=$2 token_path token='' path
  token_path=$(fm_control_harness_turnend_token_path kimi "$state_dir" "$id") || return 1
  if [ -n "$token_path" ] && [ -f "$token_path" ]; then
    IFS= read -r token < "$token_path" || [ -n "$token" ] || return 1
  fi
  path=$(fm_control_harness_turnend_auth_path kimi "$token") || return 1
  [ -n "$path" ] || return 0
  rm -f -- "$path"
}

TEARDOWN_BUSY_ERROR=
teardown_busy_retire_ready() {  # <state-dir> <id> <gen>
  local gen_file="$1/$2.busy-gen" current
  if [ -n "$3" ]; then
    fm_busy_token_valid "$3" || { TEARDOWN_BUSY_ERROR="invalid busy-state gen for $2"; return 1; }
    if current=$(fm_busy_current_gen "$1" "$2"); then
      [ "$current" = "$3" ] || { TEARDOWN_BUSY_ERROR="stale busy-state gen for $2"; return 1; }
    elif [ -e "$gen_file" ] || [ -L "$gen_file" ]; then
      TEARDOWN_BUSY_ERROR="no armed busy-state gen for $2"
      return 1
    fi
  elif [ -f "$gen_file" ]; then
    fm_busy_current_gen "$1" "$2" >/dev/null || { TEARDOWN_BUSY_ERROR="no armed busy-state gen for $2"; return 1; }
  fi
  return 0
}

retire_busy_state() {
  local state_dir=$1 id=$2 gen=${3:-}
  if [ -n "$gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --gen "$gen"
  elif [ -f "$state_dir/$id.busy-gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --current-gen
  fi
}

validate_pr_poll_cleanup() {
  local state_dir=$1 id=$2 state_device artifact has_artifact=0
  fm_task_id_path_safe "$id" || return 0
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.merge-authority" "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    has_artifact=1
  done
  [ "$has_artifact" -eq 1 ] || return 0
  [ -d "$state_dir" ] && [ ! -L "$state_dir" ] || return 1
  state_device=$(fm_pr_file_device "$state_dir") || return 1
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.merge-authority" "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    if [ ! -f "$artifact" ] || [ -L "$artifact" ] \
      || [ "$(fm_pr_file_device "$artifact")" != "$state_device" ] \
      || [ "$(fm_pr_file_link_count "$artifact")" != 1 ] \
      || { [ "$artifact" = "$state_dir/$id.merge-authority" ] \
        && [ "$(fm_pr_file_mode "$artifact")" != 600 ]; }; then
      echo "REFUSED: unsafe task PR-check artifact; preserving task state." >&2
      return 1
    fi
  done
  if [ -e "$state_dir/$id.pr-poll-retirement" ] \
    || [ -L "$state_dir/$id.pr-poll-retirement" ]; then
    fm_pr_poll_retirement_state_valid "$state_dir" "$id" || {
      echo "REFUSED: invalid PR-poll retirement receipt; preserving task state." >&2
      return 1
    }
  fi
}

remove_pr_poll_artifacts() {
  local state_dir=$1 id=$2
  validate_pr_poll_cleanup "$state_dir" "$id" || return 1
  fm_pr_poll_retirement_recover_one "$state_dir" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" || return 1
  fm_pr_poll_merge_notified_remove "$state_dir" "$id" || return 1
  rm -f "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.merge-authority" "$state_dir/$id.check-trust" \
    "$state_dir/.pr-ready-reconcile/$id.refused" || return 1
  fm_check_stop_episode_clear "$state_dir" "$id"
}

TEARDOWN_RUNTIME_PATHS=()
teardown_task_runtime_paths() {
  TEARDOWN_RUNTIME_PATHS=("$STATE/$ID.turn-ended" "$STATE/$ID.progress"
    "$(fm_wake_signal_seen_path "$STATE" "$STATE/$ID.turn-ended")"
    "$STATE/$ID.pi-ext.ts" "$STATE/$ID.omp-ext.ts" "$STATE/$ID.omp-fallback.yml" "$STATE/$ID.live-model"
    "$STATE/$ID.grok-turnend-token"
    "$STATE/$ID.omp-session.json" "$STATE/$ID.reboot-notice" "$STATE/$ID.write-confinement.sb"
    "$STATE/$ID.kimi-turnend-token" "$STATE/$ID.muse-session"
    "$STATE/$ID.muse-session-current" "$STATE/$ID.cursor-session"
    "$STATE/$ID.control-relaunch" "$STATE/$ID.control-relaunch.meta-prior"
    "$STATE/$ID.control-relaunch.brief-prior" "$STATE/$ID.control-relaunch.note"
    "$STATE/$ID.reconcile-nudged" "$STATE/$ID.gemini-settings.json"
    "$STATE/$ID.claude-settings.json" "$STATE/$ID.devin-config.json" "$STATE/$ID.dsh-session"
    "$STATE/.$ID.branch-outcome-index"
    "$STATE/.secondmate-relaunch-$ID" "$STATE/.secondmate-relaunch-bound-$ID"
    "$STATE/$ID.control-exit" "$STATE/.session-end-relaunch-$ID" "$STATE/.session-end-handled-$ID"
    "$STATE/.session-launch-refused-$ID" "$STATE/.$ID.wait-identity")
}

TEARDOWN_PREFLIGHT_ERROR=
teardown_preflight_removable() {  # <path> <label>
  { [ -e "$1" ] || [ -L "$1" ]; } || return 0
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's $2 at $1 is a directory, which cleanup cannot remove"
    return 1
  fi
  fm_backlog_path_deletable "$1" && return 0
  TEARDOWN_PREFLIGHT_ERROR="task $ID's $2 at $1 cannot be removed by this user"
  return 1
}

teardown_device_of() {  # <path>
  local path=$1 device
  while [ -n "$path" ] && [ ! -e "$path" ]; do path=${path%/*}; done
  [ -n "$path" ] || path=/
  case "$(uname -s)" in
    Darwin|*BSD) device=$(stat -f %d "$path" 2>/dev/null) || return 1 ;;
    *) device=$(stat -c %d "$path" 2>/dev/null) || return 1 ;;
  esac
  case "$device" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$device"
}

teardown_bundle_store_pending() {
  [ -e "$DATA/$ID/preservation-bundles.tsv" ] || [ -L "$DATA/$ID/preservation-bundles.tsv" ]
}

teardown_run_dir_prepare() {
  local dir device target target_device
  local -a targets=("$STATE")
  if ! dir=$(umask 077; mktemp -d "$STATE/.teardown-run.$ID.XXXXXX" 2>/dev/null) \
     || [ ! -d "$dir" ] || [ -L "$dir" ] || [ ! -w "$dir" ] || [ ! -x "$dir" ] \
     || ! : > "$dir/.write-check" 2>/dev/null || ! rm -f "$dir/.write-check"; then
    [ -z "${dir:-}" ] || rm -rf "${dir:?}"
    TEARDOWN_PREFLIGHT_ERROR="task $ID's private teardown directory could not be created and written under $STATE"
    return 1
  fi
  if ! device=$(teardown_device_of "$dir"); then
    rm -rf "${dir:?}"
    TEARDOWN_PREFLIGHT_ERROR="the filesystem of task $ID's private teardown directory under $STATE could not be read"
    return 1
  fi
  if [ "$FORCE" = --force ] && [ -n "$DROP_FILE" ] && [ "$KIND" != secondmate ]; then
    targets+=("$DATA/$ID")
  fi
  ! teardown_bundle_store_pending || targets+=("$DATA/$ID/preserved-bundles")
  for target in "${targets[@]}"; do
    if ! target_device=$(teardown_device_of "$target"); then
      rm -rf "${dir:?}"
      TEARDOWN_PREFLIGHT_ERROR="the filesystem of $target could not be read, so a rename from task $ID's private teardown directory into it cannot be proved atomic"
      return 1
    fi
    if [ "$target_device" != "$device" ]; then
      rm -rf "${dir:?}"
      TEARDOWN_PREFLIGHT_ERROR="task $ID's private teardown directory and $target are not on one filesystem, so a rename between them would not be atomic"
      return 1
    fi
  done
  TEARDOWN_RUN_DIR=$dir
}

TEARDOWN_DROPPING=0
teardown_is_dropping() {
  local report="$DATA/$ID/report.md"
  [ -n "$DROP_FILE" ] && [ "$KIND" != secondmate ] || return 1
  if [ "$KIND" = scout ]; then
    [ -f "$report" ] && [ ! -L "$report" ] && [ -s "$report" ] && return 1
    return 0
  fi
  return 0
}

BACKLOG_DONE_ARGS=()
TEARDOWN_RECORDED_PR_ONLY=0
TEARDOWN_BUNDLE_PROOF=
backlog_done_args() {
  local data_relative
  BACKLOG_DONE_ARGS=()
  if [ "$TEARDOWN_DROPPING" = 1 ]; then
    BACKLOG_DONE_ARGS=(--note dropped)
    return 0
  fi
  case "$KIND" in
    scout)
      data_relative=$(fm_backlog_data_relative "$DATA") || return 1
      BACKLOG_DONE_ARGS=(--report "$data_relative/$ID/report.md")
      ;;
    *)
      if [ -n "$TEARDOWN_BUNDLE_PROOF" ]; then
        BACKLOG_DONE_ARGS=(--note "preserved in bundle $TEARDOWN_BUNDLE_PROOF, not landed")
      elif [ "$MODE" = local-only ] && [ "$TEARDOWN_RECORDED_PR_ONLY" = 0 ]; then
        BACKLOG_DONE_ARGS=(--note "local main")
      elif [ -n "$PR_URL" ]; then
        BACKLOG_DONE_ARGS=(--pr "$PR_URL")
      fi
      ;;
  esac
}

backlog_refresh_reminder() {
  local backlog_display root backend=markdown
  [ "$KIND" = secondmate ] && return 0
  [ "$CLEANUP_RECOVERY" = orca ] && return 0
  if root=$(fm_backlog_root "$DATA"); then
    backend=$(fm_tasks_axi_backend "$root") || return 2
  fi
  if [ "$backend" != markdown ]; then
    backlog_display="this home's configured tasks-axi backend (data directory $DATA)"
  elif backlog_display=$(fm_backlog_file "$DATA"); then
    :
  else
    backlog_display="${DATA%/}/backlog.md"
  fi
  if [ "$BACKLOG_CLOSED" = 1 ] && [ "$BACKLOG_TRANSITION" = retain ]; then
    printf '%s\n' "Backlog: $ID stays open in $backlog_display, still held for the captain with its deliverable recorded. Relay the question and close it only with bin/fm-captain-hold.sh answer."
  elif [ "$BACKLOG_CLOSED" = 1 ]; then
    printf '%s\n' "Backlog: $ID is closed in $backlog_display. Run bin/fm-tasks-axi.sh ready for dependency-cleared candidates, check date gates, and dispatch only work whose blockers are gone and date is due."
  else
    printf '%s\n' "Backlog: $ID just finished ($BACKLOG_SKIP_REASON). Update $backlog_display - move $ID to Done, keep Done to the 10 most recent, then re-scan Queued and dispatch only work whose blockers are gone and date is due."
  fi
}

# Pure Bash path helpers for copy clearance, secondmate tree validation, and Docker exclusions
teardown_canonical_dir_to() {  # <var> <path>
  local out
  [ -n "$2" ] && [ -d "$2" ] || return 1
  out=$(CDPATH='' cd -- "$2" 2>/dev/null && pwd -P) || return 1
  printf -v "$1" '%s' "$out"
}

teardown_paths_overlap() {  # <a> <b>
  [ -n "$1" ] && [ -n "$2" ] || return 1
  case "$1" in "$2"|"$2"/*) return 0 ;; esac
  case "$2" in "$1"|"$1"/*) return 0 ;; esac
  return 1
}

TEARDOWN_RECORD_PATHS=()
teardown_record_paths_to() {  # <meta>
  local line
  TEARDOWN_RECORD_PATHS=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      worktree=?*) TEARDOWN_RECORD_PATHS+=("worktree ${line#worktree=}") ;;
      home=?*) TEARDOWN_RECORD_PATHS+=("home ${line#home=}") ;;
      prior_worktree=?*) TEARDOWN_RECORD_PATHS+=("prior_worktree ${line#prior_worktree=}") ;;
    esac
  done < "$1"
}

teardown_ancestor_current() {  # <meta> <state> <field> <copy> <target>
  local meta=$1 state=$2 field=$3 copy=$4 target=$5 home owner parent id depth=0
  case "$field" in worktree|home) ;; *) return 1 ;; esac
  case "$target" in "$copy"/*) ;; *) return 1 ;; esac
  [ "$(fm_meta_get "$meta" kind)" = secondmate ] || return 1
  owner=$(fm_meta_get "$meta" home)
  [ -n "$owner" ] || owner=$(fm_meta_get "$meta" worktree)
  teardown_canonical_dir_to owner "$owner" || return 1
  teardown_canonical_dir_to home "$state" || return 1
  home=${home%/*}
  while [ "$depth" -lt 64 ]; do
    fm_secondmate_parent_record_parse "$home/.fm-secondmate-parent" || return 1
    [ "$FM_SECONDMATE_PARENT_ROUTE" = local ] || return 1
    teardown_canonical_dir_to parent "$FM_SECONDMATE_PARENT_HOME" || return 1
    if [ "$home" = "$owner" ]; then
      [ "${meta%/*}" -ef "$parent/state" ] || return 1
      id=${meta##*/}; id=${id%.meta}
      secondmate_registry_validate_bindings "$parent/data/secondmates.md" \
        secondmate_registry_path_key "$id" "$home" || return 1
      [ "$SECONDMATE_REGISTRY_MATCH_REMOTE" = 0 ]
      return
    fi
    home=$parent
    depth=$((depth + 1))
  done
  return 1
}

teardown_clearance_deadline_refuse() {  # <task-id> <limit>
  echo "REFUSED: the copy-clearance scan for task $1 ran past its ${2}s scan deadline (FM_TEARDOWN_SCAN_DEADLINE_SECS) while holding the project lock, so it released the lock without changing anything; retry the teardown" >&2
}

require_cleanup_copy_clearance() {
  local record_meta=$1 record_id=$2 record_state=$3 target=$4 allow_current=${5:-0} target_kind=${6:-}
  local canonical state_dir other_meta line field copy copy_real copy_common retiring i owner_home keep_current overlaps own skipped rec_kind
  local -a rec_lines=()
  local scan_limit=600 scan_end=0
  teardown_canonical_dir_to canonical "$target" || return 0
  teardown_scan_window_to scan_limit scan_end
  fm_local_firstmate_state_dirs "$record_state" tolerant
  for skipped in ${FM_LOCAL_FIRSTMATE_SKIPPED[@]+"${FM_LOCAL_FIRSTMATE_SKIPPED[@]}"}; do
    if [ "$KIND" = secondmate ] && [ -n "${HOME_PATH:-$WT}" ] && [ ! -e "${HOME_PATH:-$WT}" ] \
       && [ ! -L "${HOME_PATH:-$WT}" ] \
       && [ "$skipped" = "registered local Firstmate home is unavailable: ${HOME_PATH:-$WT}" ]; then
      continue
    fi
    echo "REFUSED: $skipped; nothing was changed" >&2
    return 1
  done
  for state_dir in "${DESCENDANT_TASK_STATES[@]+"${DESCENDANT_TASK_STATES[@]}"}"; do
    FM_LOCAL_FIRSTMATE_STATES+=("$state_dir")
  done
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for other_meta in "$state_dir"/*.meta; do
      [ -f "$other_meta" ] && [ ! -L "$other_meta" ] || continue
      if [ "$scan_end" -gt 0 ] && [ "$SECONDS" -ge "$scan_end" ]; then
        teardown_clearance_deadline_refuse "$record_id" "$scan_limit"
        return 1
      fi
      retiring=0
      own=0
      if [ "${other_meta##*/}" = "${record_meta##*/}" ] && [ "$other_meta" -ef "$record_meta" ]; then
        own=1
      fi
      if [ "$allow_current" != 0 ]; then
        if [ "$own" = 1 ]; then
          retiring=1
        elif [ "$KIND" = secondmate ]; then
          if [ "${other_meta##*/}" = "${META##*/}" ] && [ "$other_meta" -ef "$META" ]; then
            retiring=1
          fi
          for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
            if [ "${other_meta##*/}" = "${DESCENDANT_TASK_IDS[$i]}.meta" ] \
               && [ "$other_meta" -ef "${DESCENDANT_TASK_STATES[$i]}/${DESCENDANT_TASK_IDS[$i]}.meta" ]; then
              if [ "$allow_current" = home ]; then
                retiring=1
              elif fm_meta_get_to rec_kind "$other_meta" kind; [ "$rec_kind" = secondmate ]; then
                fm_meta_get_to owner_home "$other_meta" home
                [ -n "$owner_home" ] || fm_meta_get_to owner_home "$other_meta" worktree
                case "$record_state" in "$owner_home"/state|"$owner_home"/*/state) retiring=1 ;; esac
              fi
            fi
          done
        fi
      fi
      keep_current=0
      if [ "$retiring" = 1 ] && [ "$allow_current" = home ] \
         && teardown_preserves_reassociated_copy "$other_meta" \
           "$(fm_meta_get "$other_meta" kind)" "$(fm_backend_of_meta "$other_meta")" \
           "$(fm_meta_get "$other_meta" project)" "$(fm_meta_get "$other_meta" worktree)"; then
        keep_current=1
      fi
      teardown_record_paths_to "$other_meta"
      rec_lines=(${TEARDOWN_RECORD_PATHS[@]+"${TEARDOWN_RECORD_PATHS[@]}"})
      for line in ${rec_lines[@]+"${rec_lines[@]}"}; do
        field=${line%% *}
        if [ "$retiring" = 1 ] && [ "$field" != prior_worktree ]; then
          [ "$keep_current" = 1 ] || continue
        fi
        if [ "$own" = 1 ] && [ "$field" = prior_worktree ] \
           && [ "$target_kind" = slot ] && [ "$record_meta" = "$META" ]; then
          continue
        fi
        copy=${line#* }
        teardown_canonical_dir_to copy_real "$copy" || continue
        overlaps=0
        fm_meta_get_to rec_kind "$other_meta" kind
        if [ "$target_kind" = slot ] && [ "$field" = worktree ] && [ "$retiring" = 0 ] \
           && [ "$rec_kind" != secondmate ] && [ "$own" = 0 ]; then
          [ "$canonical" != "$copy_real" ] || overlaps=1
        elif teardown_paths_overlap "$canonical" "$copy_real"; then
          overlaps=1
        fi
        if [ "$overlaps" = 1 ] \
           && ! teardown_ancestor_current "$other_meta" "$record_state" "$field" "$copy_real" "$canonical"; then
          echo "REFUSED: task $record_id's cleanup target $canonical is also task $(basename "$other_meta" .meta)'s recorded $field ($copy_real); preserved $field custody overlaps it, so nothing was changed - not even with --force." >&2
          return 1
        fi
        if [ -z "$TEARDOWN_SCAN_TMP" ] && ! TEARDOWN_SCAN_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-teardown-scan.XXXXXX"); then
          TEARDOWN_SCAN_TMP=
          echo "REFUSED: task $record_id's copy-clearance scan could not create its scratch file under ${TMPDIR:-/tmp}, so no other holder of $canonical is proved absent; nothing was changed; fix the directory (or TMPDIR) and retry the teardown" >&2
          return 1
        fi
        copy_common=
        git -C "$copy_real" rev-parse --path-format=absolute --git-common-dir > "$TEARDOWN_SCAN_TMP" 2>/dev/null \
          && IFS= read -r copy_common < "$TEARDOWN_SCAN_TMP" || copy_common=
        if [ -z "$copy_common" ] || ! teardown_canonical_dir_to copy_common "$copy_common"; then
          continue
        fi
        teardown_paths_overlap "$canonical" "$copy_common" || continue
        echo "REFUSED: task $record_id's cleanup target $canonical overlaps Git common-dir storage $copy_common for task $(basename "$other_meta" .meta)'s recorded $field ($copy_real); preserved $field custody overlaps it, so nothing was changed - not even with --force." >&2
        return 1
      done
    done
  done
  return 0
}

teardown_is_pool_slot() {  # <project> <worktree>
  [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ -d "$1" ] && [ -d "$2" ] || return 1
  teardown_custody pool-slot-check --project "$1" --worktree "$2" >/dev/null 2>&1
}

teardown_require_registered_slot_copies() {  # <task> <slot>
  local task=$1 slot=$2 canonical_slot list_out copy first_copy=""
  if ! canonical_slot=$(teardown_custody canonical-dir --path "$slot" 2>/dev/null); then
    echo "REFUSED: cannot canonicalize pool slot $slot; retain its records and lease and inspect the slot path before retrying." >&2
    return 1
  fi
  slot=$canonical_slot
  if ! list_out=$(teardown_custody list-nested --clone "$slot" 2>/dev/null); then
    echo "REFUSED: cannot inspect registered copies in pool slot $slot; retain its records and lease and report the Git inspection failure." >&2
    return 1
  fi
  [ -n "$list_out" ] || return 0
  while IFS= read -r copy; do
    [ -n "$copy" ] || continue
    [ -n "$first_copy" ] || first_copy=$copy
    echo "REFUSED: pool slot $slot contains registered copy $(fm_refuse_text "$copy") that is not one of task $task's proven copies; its record and lease must stay in place, even with --force." >&2
  done <<EOF
$list_out
EOF
  [ -z "$first_copy" ] || {
    echo "Keep each listed copy and its records. Inspect or release registered copy $first_copy before releasing pool slot $slot; --force does not waive this check." >&2
    return 1
  }
}

teardown_preserves_reassociated_copy() {
  local meta=$1 kind=$2 backend=$3 project=$4 worktree=$5 line
  [ "$kind" != secondmate ] && [ "$backend" != orca ] || return 1
  ! teardown_is_pool_slot "$project" "$worktree" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in prior_worktree=?*|released_worktree=?*) return 0 ;; esac
  done < "$meta"
  return 1
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] && [ -n "$path" ] && [ "$ancestor" != "$path" ] || return 1
  case "$path" in "$ancestor"/*) return 0 ;; esac
  return 1
}

removal_target_abs_path() {
  local target=$1
  if [ -d "$target" ]; then
    cd "$target" && pwd -P
  else
    cd "$(dirname "$target")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$target")"
  fi
}

worktree_registered_for_project() {
  local project=$1 target=$2 abs_target listed line listed_abs
  [ -n "$project" ] && [ -d "$project" ] || return 1
  git -C "$project" rev-parse --git-dir >/dev/null 2>&1 || return 1
  abs_target=$(removal_target_abs_path "$target")
  listed=$(git -C "$project" -c core.quotePath=false worktree list --porcelain 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in
      worktree\ *)
        listed_abs=$(removal_target_abs_path "${line#worktree }" 2>/dev/null || true)
        [ "$listed_abs" = "$abs_target" ] && return 0
        ;;
    esac
  done <<EOF
$listed
EOF
  return 1
}

# Docker stacks cleanup & lane helpers
TASK_REGISTERED_LANES=()
TASK_LANE_SOURCES=()
TASK_LANE_SOURCES_SEEN=
TASK_PIDS_FAILED_DIR=
TASK_PIDS_ERROR=

task_canonical_path() {  # <path>
  local dir=$1 rest=""
  while [ ! -d "$dir" ]; do
    case "$dir" in /?*) ;; *) return 1 ;; esac
    rest=/${dir##*/}$rest
    dir=${dir%/*}
    [ -n "$dir" ] || dir=/
  done
  dir=$(CDPATH='' cd -- "$dir" && pwd -P) || return 1
  printf '%s%s\n' "${dir%/}" "$rest"
}

task_nested_lane_for_path() {  # <root> <path>
  local root=$1 path=$2 dir lane top git_dir common_dir
  [ -e "$path" ] || path=${path% (deleted)}
  for lane in ${TASK_REGISTERED_LANES[@]+"${TASK_REGISTERED_LANES[@]}"}; do
    case "$path" in "$lane"|"$lane"/*) printf '%s\n' "$lane"; return 0 ;; esac
  done
  dir=$path
  while [ ! -d "$dir" ]; do
    case "$dir" in "$root"/*) dir=${dir%/*} ;; "$root") return 0 ;; *) return 1 ;; esac
  done
  while :; do
    if ! top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null); then
      git -C "$root" rev-parse --show-toplevel >/dev/null 2>&1 && return 1
      return 0
    fi
    top=$(CDPATH='' cd -- "$top" && pwd -P) || return 1
    case "$top" in "$root"/*) ;; *) return 0 ;; esac
    git_dir=$(git -C "$top" rev-parse --absolute-git-dir 2>/dev/null) || return 1
    common_dir=$(git -C "$top" rev-parse --git-common-dir 2>/dev/null) || return 1
    case "$common_dir" in /*) ;; *) common_dir=$top/$common_dir ;; esac
    git_dir=$(CDPATH='' cd -- "$git_dir" && pwd -P) || return 1
    common_dir=$(CDPATH='' cd -- "$common_dir" && pwd -P) || return 1
    if [ "$git_dir" != "$common_dir" ]; then
      printf '%s\n' "$top"
      return 0
    fi
    dir=${top%/*}
  done
}

task_lane_source_add() {  # <path>
  case "$TASK_LANE_SOURCES_SEEN" in *$'\n'"$1"$'\n'*) return 0 ;; esac
  TASK_LANE_SOURCES_SEEN="$TASK_LANE_SOURCES_SEEN$1"$'\n'
  git -C "$1" rev-parse --show-toplevel >/dev/null 2>&1 || return 0
  TASK_LANE_SOURCES+=("$1")
}

task_registered_lanes_under_roots() {  # <canonical-root>...
  local root src registry line lane state_dir meta project scan_limit scan_end
  TASK_REGISTERED_LANES=()
  TASK_LANE_SOURCES=()
  TASK_LANE_SOURCES_SEEN=$'\n'
  for root in "$@"; do
    task_lane_source_add "$root"
  done
  [ -z "$PROJ" ] || task_lane_source_add "$PROJ"
  fm_local_firstmate_state_dirs "$STATE" || {
    echo "REFUSED: $FM_LOCAL_FIRSTMATE_ERROR; nothing was changed" >&2
    return 1
  }
  teardown_scan_window_to scan_limit scan_end
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for meta in "$state_dir"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      teardown_scan_deadline_check "$scan_end" "$scan_limit" "the registered-lane walk for task ${ID:-?}"
      project=$(fm_meta_get "$meta" project)
      [ -n "$project" ] || continue
      task_lane_source_add "$project"
    done
  done
  for src in ${TASK_LANE_SOURCES[@]+"${TASK_LANE_SOURCES[@]}"}; do
    if ! registry=$(git -C "$src" worktree list --porcelain 2>/dev/null); then
      TASK_PIDS_FAILED_DIR=$src
      TASK_PIDS_ERROR="worktree registration could not be read"
      return 1
    fi
    while IFS= read -r line; do
      case "$line" in worktree\ *) ;; *) continue ;; esac
      if ! lane=$(task_canonical_path "${line#worktree }"); then
        TASK_PIDS_FAILED_DIR=${line#worktree }
        TASK_PIDS_ERROR="registered worktree path could not be resolved"
        return 1
      fi
      for root in "$@"; do
        case "$lane" in "$root"/*) TASK_REGISTERED_LANES+=("$lane") ;; esac
      done
    done <<EOF
$registry
EOF
  done
}

fm_task_docker_path_excluded() {  # <root> <path>
  local lane
  [ "$1" != "$2" ] || return 1
  lane=$(task_nested_lane_for_path "$1" "$2") || return 0
  [ -n "$lane" ]
}

teardown_supabase_project_id() {  # <task-id> <project>
  [ -n "$2" ] && { [ -e "$2/supabase/config.toml" ] || [ -L "$2/supabase/config.toml" ]; } || return 0
  python3 - "$2/supabase/config.toml" <<'PY' || {
import sys
import tomllib
with open(sys.argv[1], "rb") as config:
    project = tomllib.load(config).get("project_id")
if not isinstance(project, str) or not project or any(c.isspace() for c in project):
    raise SystemExit("invalid Supabase project_id")
print(project)
PY
    echo "error: cannot identify the shared Supabase stack for $1; retaining task records" >&2
    return 1
  }
}

teardown_docker_stacks_preflight() {  # <task-id> <meta>
  command -v docker >/dev/null 2>&1 || return 0
  if ! fm_local_firstmate_state_dirs "$STATE"; then
    TEARDOWN_PREFLIGHT_ERROR=$FM_LOCAL_FIRSTMATE_ERROR
    return 1
  fi
  teardown_supabase_project_id "$1" "$(meta_value "$2" project)" >/dev/null
}

teardown_docker_stacks() {
  local ID=$1 META=$2 STATE=$3 reassigned=$4 PROJ WT
  local state_dir other other_id siblings="" ambiguous=0 canon protected="" scan_limit scan_end
  local -a roots
  roots=()
  command -v docker >/dev/null 2>&1 || return 0
  WT=$(meta_value "$META" worktree)
  PROJ=$(meta_value "$META" project)
  fm_local_firstmate_state_dirs "$STATE" || {
    echo "REFUSED: $FM_LOCAL_FIRSTMATE_ERROR; nothing was changed" >&2
    return 1
  }
  teardown_scan_window_to scan_limit scan_end
  for state_dir in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    for other in "$state_dir"/*.meta; do
      [ -f "$other" ] || continue
      teardown_scan_deadline_check "$scan_end" "$scan_limit" "the docker-stack walk for task $ID"
      [ "${other##*/}" = "${META##*/}" ] && [ "$other" -ef "$META" ] && continue
      other_id=$(basename "$other" .meta)
      [ "$other_id" != "$ID" ] || ambiguous=1
      siblings="$siblings $other_id"
    done
  done
  if [ "$(meta_value "$META" kind)" != secondmate ] && [ "$reassigned" != 1 ] && [ -n "$WT" ]; then
    if canon=$(task_canonical_path "$WT" 2>/dev/null); then
      roots+=("$canon")
    fi
  fi
  if [ "${#roots[@]}" -gt 0 ]; then
    TASK_PIDS_FAILED_DIR=
    TASK_PIDS_ERROR=
    if ! task_registered_lanes_under_roots "${roots[@]}"; then
      echo "error: cannot establish nested worktree lanes for $ID${TASK_PIDS_ERROR:+ ($TASK_PIDS_ERROR: $TASK_PIDS_FAILED_DIR)}; retaining task records" >&2
      return 1
    fi
  fi
  protected=$(teardown_supabase_project_id "$ID" "$PROJ") || return 1
  fm_task_docker_cleanup "$ID" "$siblings" "$ambiguous" "$protected" "$META" ${roots[@]+"${roots[@]}"}
}

TEARDOWN_NM_BEAT=
teardown_nm_beat_start() {
  local _every
  _every=$(( $(fm_progress_quiet_secs) / 10 ))
  [ "$_every" -gt 0 ] || _every=1
  (
    s=
    trap 'kill "$s" 2>/dev/null; exit 0' TERM
    while kill -0 "$$" 2>/dev/null; do
      sleep "$_every" 2>/dev/null & s=$!
      wait "$s"
      echo "teardown: $ID is still waiting on a no-mistakes read" >&2
    done
  ) >/dev/null &
  TEARDOWN_NM_BEAT=$!
}

teardown_nm_beat_stop() {
  kill "$TEARDOWN_NM_BEAT" 2>/dev/null || true
  wait "$TEARDOWN_NM_BEAT" 2>/dev/null || true
  TEARDOWN_NM_BEAT=
}

endpoint_close_refusal() {  # <subject> <backend> <target> <honors-force>
  local subject=$1 backend=$2 target=$3 honors_force=$4
  echo "error: the $backend endpoint $target for $subject could not be closed, so it may still be live." >&2
  if [ "$honors_force" = 1 ] && [ "$FORCE" = "--force" ]; then
    echo "error: --force authorizes continuing past a close that failed, so this cleanup proceeds toward removing the task's records; reconcile $target yourself, because nothing here can still be relied on to name it." >&2
    return 0
  fi
  echo "error: stopping this cleanup without removing the task's records, so the record naming $target is still here to reconcile from." >&2
  echo "error: that retention is not durable across a session start: if this task carries a backlog transition, the next session replays its pending close and removes the retained record, so reconcile the surviving endpoint yourself rather than trusting the retention." >&2
  if [ "$honors_force" = 1 ]; then
    echo "error: rerun teardown once the close can succeed, or rerun with --force to discard this task's records deliberately." >&2
  fi
  return 1
}

teardown_herdr_require_prerequisites() {  # <task-id>
  local task_id=$1 prerequisite
  teardown_require_backend_prerequisites herdr "$task_id" || return 1
  for prerequisite in \
    fm_backend_herdr_parse_target \
    fm_backend_herdr_pane_presence_state \
    fm_backend_herdr_workspace_presence_state \
    fm_backend_herdr_endpoint_confirmed_gone \
    fm_backend_herdr_explicit_close_pane_confirmed \
    fm_backend_herdr_presentation_session_lock_path; do
    if ! declare -F "$prerequisite" >/dev/null 2>&1; then
      echo "error: herdr teardown prerequisites are unavailable for $task_id; retaining its durable records - restore the adapter and rerun teardown" >&2
      return 1
    fi
  done
}

teardown_herdr_session_lock_held() {  # <session>
  local session=$1 lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 1
  while IFS=$'\t' read -r lock_session lock_path; do
    [ "$lock_session" != "$session" ] || return 0
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  return 1
}

teardown_herdr_presence_admit() {
  local session=$1 pane=$2 task_id=$3 presence
  presence=$(fm_backend_herdr_pane_presence_state "$session" "$pane")
  case "$presence" in
    dead|present) return 0 ;;
  esac
  echo "error: herdr endpoint $session:$pane for $task_id has ambiguous structured presence; retaining its durable records" >&2
  return 1
}

teardown_herdr_preflight_target() {  # <target> <task-id> [<expected-lock-path>]
  local target=$1 task_id=$2 expected_lock_path=${3-} session pane lock_path verified_lock_path lock_session held_path attempt
  teardown_herdr_require_prerequisites "$task_id" || return 1
  if ! fm_backend_herdr_parse_target "$target"; then
    echo "error: herdr endpoint $target for $task_id could not be parsed exactly; retaining its durable records - repair the endpoint metadata and rerun teardown" >&2
    return 1
  fi
  session=$FM_BACKEND_HERDR_SESSION
  pane=$FM_BACKEND_HERDR_PANE
  if ! lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session"); then
    echo "error: herdr session presentation lock could not be resolved for $task_id; retaining its durable records - rerun teardown once the session is reachable and unambiguous" >&2
    return 1
  fi
  if [ -n "$expected_lock_path" ] && [ "$lock_path" != "$expected_lock_path" ]; then
    echo "error: herdr session identity changed after admission for $task_id; retaining its durable records" >&2
    return 1
  fi
  if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
    while IFS=$'\t' read -r lock_session held_path; do
      if [ "$lock_session" = "$session" ]; then
        if [ "$held_path" != "$lock_path" ]; then
          echo "error: herdr session presentation lock changed during preflight for $task_id; retaining its durable records - rerun teardown once session identity is stable" >&2
          return 1
        fi
        teardown_herdr_presence_admit "$session" "$pane" "$task_id"
        return $?
      fi
    done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  fi
  attempt=0
  while [ "$attempt" -lt 50 ]; do
    if fm_lock_try_acquire "$lock_path"; then
      if ! verified_lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") \
        || [ "$verified_lock_path" != "$lock_path" ]; then
        fm_lock_release "$lock_path" || true
        echo "error: herdr session presentation lock changed during preflight for $task_id; retaining its durable records - rerun teardown once session identity is stable" >&2
        return 1
      fi
      if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
        TEARDOWN_HERDR_LOCK_RECORDS="$TEARDOWN_HERDR_LOCK_RECORDS
$session	$lock_path"
      else
        TEARDOWN_HERDR_LOCK_RECORDS="$session	$lock_path"
      fi
      teardown_herdr_presence_admit "$session" "$pane" "$task_id"
      return $?
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  echo "error: herdr session presentation lock is contended for $task_id; retaining its durable records - rerun teardown once the contention clears" >&2
  return 1
}

teardown_herdr_meta_identity() {
  local meta=$1 task_id=$2 state=$3 key value
  fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
  [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ] || return 1
  for key in backend window worktree project endpoint_task_id \
      herdr_session herdr_workspace_id herdr_tab_id herdr_pane_id; do
    value=$(fm_backend_meta_exact_value "$meta" "$key") || return 1
    printf '%s=%s\n' "$key" "$value"
  done
  fm_backlog_meta_spawn_gen_optional "$meta" "$state" || {
    echo "error: herdr task $task_id has ambiguous spawn generation ($FM_BACKLOG_TRANSITION_ERROR); retaining its durable records" >&2
    return 1
  }
  printf 'spawn_gen=%s\nkind=%s\nhome=%s\n' "$FM_BACKLOG_META_SPAWN_GEN" \
    "$(meta_value "$meta" kind)" "$(meta_value "$meta" home)"
}

teardown_herdr_admit_meta() {
  local meta=$1 task_id=$2 state=$3 identity target session lock_path lock_session held_path i
  fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
  [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ] || return 1
  target=$FM_BACKEND_VALIDATED_TARGET
  for ((i=0; i < ${#TEARDOWN_HERDR_ADMITTED_METAS[@]}; i++)); do
    [ "${TEARDOWN_HERDR_ADMITTED_METAS[$i]}" != "$meta" ] \
      || { teardown_herdr_reacquire_meta "$meta" "$task_id" "$state"; return $?; }
  done
  teardown_herdr_preflight_target "$target" "$task_id" || return 1
  identity=$(teardown_herdr_meta_identity "$meta" "$task_id" "$state") || return 1
  fm_backend_herdr_parse_target "$target" || return 1
  session=$FM_BACKEND_HERDR_SESSION
  lock_path=
  while IFS=$'\t' read -r lock_session held_path; do
    [ "$lock_session" != "$session" ] || lock_path=$held_path
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  [ -n "$lock_path" ] || return 1
  TEARDOWN_HERDR_ADMITTED_METAS+=("$meta")
  TEARDOWN_HERDR_ADMITTED_IDENTITIES+=("$identity")
  TEARDOWN_HERDR_ADMITTED_LOCK_PATHS+=("$lock_path")
}

teardown_herdr_reacquire_meta() {
  local meta=$1 task_id=$2 state=$3 identity target i
  for ((i=0; i < ${#TEARDOWN_HERDR_ADMITTED_METAS[@]}; i++)); do
    [ "${TEARDOWN_HERDR_ADMITTED_METAS[$i]}" = "$meta" ] || continue
    fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
    [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ] || return 1
    target=$FM_BACKEND_VALIDATED_TARGET
    teardown_herdr_preflight_target "$target" "$task_id" \
      "${TEARDOWN_HERDR_ADMITTED_LOCK_PATHS[$i]}" || return 1
    identity=$(teardown_herdr_meta_identity "$meta" "$task_id" "$state") || return 1
    if [ "$identity" != "${TEARDOWN_HERDR_ADMITTED_IDENTITIES[$i]}" ]; then
      echo "error: herdr endpoint metadata or spawn generation changed after admission for $task_id; retaining its durable records" >&2
      return 1
    fi
    return 0
  done
  echo "error: herdr task $task_id was not admitted; retaining its durable records" >&2
  return 1
}

HERDR_PRESENTATION_JOURNAL="$STATE/$ID.herdr-presentation"
teardown_herdr_journal_orphaned() {
  fm_backend_source herdr || return 1
  fm_backend_herdr_projection_journal_snapshot "$HERDR_PRESENTATION_JOURNAL" "$ID" || return 1
  if [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 1 ]; then
    fm_backend_herdr_projection_token_workspace_gone \
      "$TEARDOWN_HERDR_SESSION" "$HERDR_PRESENTATION_JOURNAL" "$ID"
  else
    [ "$FM_BACKEND_HERDR_JOURNAL_SESSION:$FM_BACKEND_HERDR_JOURNAL_PANE_ID" = "$T" ]
  fi
}

teardown_legacy_stamp_apply_and_publish() {
  if [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ] && [ -z "$TEARDOWN_LEGACY_RETAINED_STAMP" ]; then
    TEARDOWN_LEGACY_PRESTAMP_SIZE=$(wc -c < "$META" | tr -d ' ')
    TEARDOWN_LEGACY_STAMP_FAILED=
    if [ -s "$META" ] && [ -n "$(tail -c 1 -- "$META" 2>/dev/null)" ]; then
      printf '\n' >> "$META" || TEARDOWN_LEGACY_STAMP_FAILED=newline
    fi
    if [ -z "$TEARDOWN_LEGACY_STAMP_FAILED" ]; then
      printf 'spawn_gen=%s\n' "$TEARDOWN_META_SPAWN_GEN" >> "$META" \
        || TEARDOWN_LEGACY_STAMP_FAILED=append
    fi
    if [ -z "$TEARDOWN_LEGACY_STAMP_FAILED" ] \
       && ! fm_backlog_meta_spawn_gen "$META" "$STATE"; then
      TEARDOWN_LEGACY_STAMP_FAILED=validate
    fi
    if [ -n "$TEARDOWN_LEGACY_STAMP_FAILED" ]; then
      perl -e 'truncate($ARGV[0], $ARGV[1]) or exit 1' -- "$META" "$TEARDOWN_LEGACY_PRESTAMP_SIZE" 2>/dev/null \
        || echo "error: the legacy incarnation stamp on $ID's record could not be rolled back; re-run teardown with --legacy-record after reconciling its endpoint" >&2
      if [ "$TEARDOWN_LEGACY_STAMP_FAILED" = validate ]; then
        echo "error: the stamped legacy incarnation does not validate for $ID ($FM_BACKLOG_TRANSITION_ERROR); refusing destructive teardown" >&2
      else
        echo "error: could not stamp the accepted legacy incarnation into task $ID's record; refusing destructive teardown" >&2
      fi
      return 1
    fi
  fi
  if ! fm_backlog_atomic_transition publish "$BACKLOG_CLOSE_STAGE" "$BACKLOG_CLOSE_MARKER" \
      "pending-close record" "$STATE"; then
    if [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ] && [ -z "$TEARDOWN_LEGACY_RETAINED_STAMP" ] \
       && [ "$TEARDOWN_LEGACY_PRESTAMP_SIZE" -gt 0 ] 2>/dev/null \
       && perl -e 'truncate($ARGV[0], $ARGV[1]) or exit 1' -- "$META" "$TEARDOWN_LEGACY_PRESTAMP_SIZE" \
       && [ "$(wc -c < "$META" | tr -d ' ')" = "$TEARDOWN_LEGACY_PRESTAMP_SIZE" ]; then
      echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); the accepted legacy incarnation was rolled back, retaining every durable task record" >&2
    else
      echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); retaining every durable task record" >&2
    fi
    return 1
  fi
  BACKLOG_CLOSE_STAGE=
  BACKLOG_CLOSED=1
}

teardown_close_herdr_or_generic_endpoint() {
  HERDR_PRESENTATION_RETIRE_CANDIDATE=0
  HERDR_PRESENTATION_SESSION=
  HERDR_PRESENTATION_PANE=
  if [ "$BACKEND" = herdr ] \
     && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
    fm_backend_source herdr || true
    HERDR_PRESENTATION_SESSION=$(meta_value "$META" herdr_session)
    HERDR_PRESENTATION_WORKSPACE=$(meta_value "$META" herdr_workspace_id)
    HERDR_PRESENTATION_PANE=$(meta_value "$META" herdr_pane_id)
    if [ -n "$HERDR_PRESENTATION_SESSION" ] \
       && [ -n "$HERDR_PRESENTATION_WORKSPACE" ] \
       && [ -n "$HERDR_PRESENTATION_PANE" ] \
       && [ "$T" = "$HERDR_PRESENTATION_SESSION:$HERDR_PRESENTATION_PANE" ] \
       && fm_backend_herdr_projection_endpoint_matches_journal \
         "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_WORKSPACE" \
         "$HERDR_PRESENTATION_JOURNAL" "$ID"; then
      HERDR_PRESENTATION_RETIRE_CANDIDATE=1
    fi
  fi

  if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
    if teardown_herdr_session_lock_held "$HERDR_PRESENTATION_SESSION"; then
      fm_backend_herdr_projection_close_pane_focus_preserving \
        "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE" || true
    else
      echo "warning: herdr presentation focus lock unavailable; refusing a concurrent focus-unsafe pane close" >&2
    fi
  elif [ "$BACKEND" = herdr ]; then
    if teardown_herdr_session_lock_held "$TEARDOWN_HERDR_SESSION"; then
      fm_backend_herdr_kill_serialized "$TEARDOWN_HERDR_SESSION" "$TEARDOWN_HERDR_PANE" 2>/dev/null || true
    else
      echo "warning: herdr session presentation lock path is unavailable; skipping the pane close rather than closing unlocked" >&2
    fi
  fi

  if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
    if [ "$(fm_backend_herdr_pane_agent_state "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE")" = dead ]; then
      rm -f "$HERDR_PRESENTATION_JOURNAL"
    else
      echo "warning: exact herdr task-pane close could not be confirmed for $ID; retaining the presentation journal and attempting no workspace cleanup" >&2
    fi
  elif [ "$BACKEND" = herdr ] \
       && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
    echo "warning: herdr presentation journal for $ID was not retired by its close; no workspace cleanup was attempted" >&2
  fi
  teardown_release_herdr_locks

  if [ "$BACKEND" != herdr ] && [ "$BACKEND" != orca ] && [ "$TEARDOWN_WINDOWLESS" != 1 ]; then
    teardown_custody endpoint-anchor --backend "$BACKEND" --target "$T" --task "$ID" --require-closeable >/dev/null \
      || return 1
    fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" \
      || endpoint_close_refusal "$ID" "$BACKEND" "$T" 1 || return 1
  fi
  if [ "$BACKEND" = herdr ]; then
    fm_backend_source herdr || true
    if ! declare -F fm_backend_herdr_endpoint_confirmed_gone >/dev/null 2>&1; then
      echo "error: herdr endpoint confirmation is unavailable for $ID; retaining every durable task record" >&2
      return 1
    fi
    if ! fm_backend_herdr_endpoint_confirmed_gone "$T"; then
      echo "error: herdr pane $T for $ID is not confirmed gone after its close was refused, skipped, or failed; retaining every durable task record - rerun teardown once the close can run under the session lock" >&2
      return 1
    fi
  fi
}

teardown_retire_volatile_state() {
  remove_grok_turnend_auth "$STATE" "$ID" || return 1
  remove_kimi_turnend_auth "$STATE" "$ID" || return 1
  fm_backend_clear_transition "$BACKEND" "$STATE" "$T" || true
  [ -n "$TASK_TMP" ] && rm -rf "$TASK_TMP"
  if [ -n "$LAUNCH_HOME_TOKEN" ]; then
    rm -rf "/tmp/fm-$ID+$LAUNCH_HOME_TOKEN"
  fi
  remove_pr_poll_artifacts "$STATE" "$ID" || return 1
  retire_busy_state "$STATE" "$ID" "$BUSY_GEN" || return 1
  [ ! -e "$CONFIG/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" cleaned_up "$ID" || true
  status_retire_presentation_task "$STATE" "$ID" "$TEARDOWN_RUN_DIR" || return 1
  fm_wake_queue_prune_task "$STATE" "$ID" "$T" 2>/dev/null || true
  teardown_task_runtime_paths
  rm -f "${TEARDOWN_RUNTIME_PATHS[@]}"
  chmod u+w "$STATE/$ID.git-hooks" 2>/dev/null || true
  rm -rf "$STATE/$ID.inbox" "$STATE/$ID.git-hooks" "$STATE/.nm-read-cache-$ID" "$STATE/$ID.dsh"
  if [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; then
    if teardown_herdr_journal_orphaned; then
      rm -f "$HERDR_PRESENTATION_JOURNAL"
    else
      echo "warning: retaining herdr presentation journal for $ID; it still names a projected workspace the session-start sweep owns, not the closed endpoint" >&2
    fi
  fi
}

teardown_entry_checks_common() {
  local path harness token_path token
  TEARDOWN_PREFLIGHT_ERROR=
  path=$(fm_backlog_close_marker_path "$STATE" "$ID") || return 1
  if ! fm_backlog_record_removable "$path" "pending-close record" "$STATE"; then
    TEARDOWN_PREFLIGHT_ERROR="the previous pending backlog $TEARDOWN_BACKLOG_TRANSITION for $ID could not be cleared ($FM_BACKLOG_TRANSITION_ERROR)"
    return 1
  fi
  if [ "$KIND" != secondmate ] && { [ -e "$META" ] || [ -L "$META" ]; } \
     && ! fm_backlog_record_removable "$META" "task record" "$STATE"; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's record could not be removed ($FM_BACKLOG_TRANSITION_ERROR)"
    return 1
  fi
  if ! teardown_busy_retire_ready "$STATE" "$ID" "$BUSY_GEN"; then
    TEARDOWN_PREFLIGHT_ERROR="$TEARDOWN_BUSY_ERROR (event rejected)"
    return 1
  fi
  if [ -n "$BUSY_GEN" ] || [ -f "$STATE/$ID.busy-gen" ]; then
    for path in "$STATE/$ID.busy-gen" "$STATE/$ID.busy-state" "$STATE/$ID.progress"; do
      teardown_preflight_removable "$path" "busy-state record" || return 1
    done
  fi
  if ! validate_pr_poll_cleanup "$STATE" "$ID"; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's PR-poll records are not in a shape cleanup can retire"
    return 1
  fi
  path="$STATE/$ID.pr-poll-merge-notified"
  if { [ -e "$path" ] || [ -L "$path" ]; } && { [ ! -f "$path" ] || [ -L "$path" ]; }; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's PR merge-notified record at $path is not a regular file"
    return 1
  fi
  if [ -e "$STATE/$ID.custody-close" ] || [ -L "$STATE/$ID.custody-close" ]; then
    if [ ! -f "$STATE/$ID.custody-close" ] || [ -L "$STATE/$ID.custody-close" ]; then
      TEARDOWN_PREFLIGHT_ERROR="task $ID's custody-close marker at $STATE/$ID.custody-close is not a regular file"
      return 1
    fi
    if ! fm_backlog_record_removable "$STATE/$ID.custody-close" "custody-close marker" "$STATE"; then
      TEARDOWN_PREFLIGHT_ERROR="task $ID's custody-close marker at $STATE/$ID.custody-close could not be removed ($FM_BACKLOG_TRANSITION_ERROR)"
      return 1
    fi
  fi
  if [ "$KIND" != secondmate ] && { [ -e "$STATE/$ID.teardown-return-pending" ] || [ -L "$STATE/$ID.teardown-return-pending" ]; } \
     && ! fm_backlog_record_removable "$STATE/$ID.teardown-return-pending" "return-pending record" "$STATE"; then
    TEARDOWN_PREFLIGHT_ERROR="task $ID's return-pending record path $STATE/$ID.teardown-return-pending cannot take the pool slot's return record ($FM_BACKLOG_TRANSITION_ERROR)"
    return 1
  fi
  for path in "$path" "$STATE/$ID.check.sh" "$STATE/$ID.pr-poll" "$STATE/$ID.pr-poll-registration" \
      "$STATE/$ID.pr-poll-retirement" "$STATE/$ID.merge-authority" "$STATE/$ID.check-trust" \
      "$STATE/.pr-ready-reconcile/$ID.refused" "$STATE/$ID.check-stopped"; do
    teardown_preflight_removable "$path" "PR-poll record" || return 1
  done
  for harness in grok kimi; do
    token_path=$(fm_control_harness_turnend_token_path "$harness" "$STATE" "$ID") || token_path=
    token=
    if [ -n "$token_path" ] && [ -f "$token_path" ]; then
      if ! { IFS= read -r token < "$token_path" || [ -n "$token" ]; }; then
        TEARDOWN_PREFLIGHT_ERROR="task $ID's $harness turn-end token at $token_path cannot be read"
        return 1
      fi
    fi
    path=$(fm_control_harness_turnend_auth_path "$harness" "$token") || path=
    [ -z "$path" ] || teardown_preflight_removable "$path" "$harness turn-end authorization" || return 1
  done
  for path in "$STATE/$ID.status" "$STATE/.$ID.open-decisions-cursor" "$STATE/.$ID.home-appends" \
      "$(status_signal_seen_marker_path "$STATE" "$ID")" "$(status_heartbeat_seen_marker_path "$STATE" "$ID")" \
      "$(status_daemon_seen_marker_path "$STATE" "$ID")"; do
    teardown_preflight_removable "$path" "status record" || return 1
  done
  teardown_task_runtime_paths
  for path in "${TEARDOWN_RUNTIME_PATHS[@]}"; do
    teardown_preflight_removable "$path" "runtime record" || return 1
  done
  if ! status_retire_presentation_task_ready "$STATE" "$ID" "$TEARDOWN_RUN_DIR"; then
    TEARDOWN_PREFLIGHT_ERROR="the shared status manifest $STATE/.status-presentation-cursor cannot be retired for task $ID (not a readable regular file, a row that does not parse, or a state directory that cannot be written)"
    return 1
  fi
  if [ "$STATUS_RETIRE_REWRITES" = 1 ]; then
    teardown_preflight_removable "$STATE/.status-presentation-cursor" "status manifest" || return 1
  fi
  if [ "$FORCE" = "--force" ] && [ -n "$DROP_FILE" ] && [ "$KIND" != secondmate ] \
     && ! fm_backlog_drop_record_writable "$DATA" "$ID" "$DROP_FILE"; then
    TEARDOWN_PREFLIGHT_ERROR="the captain's words for $ID cannot be retained at $DATA/$ID/captain-drop.md"
    return 1
  fi
  [ "$KIND" = secondmate ] || teardown_docker_stacks_preflight "$ID" "$META" || return 1
}

teardown_launch_home_token() {
  local home=$1 root hash
  root=$(cd "$home" 2>/dev/null && pwd -P) || root=$home
  if command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | shasum -a 256 | awk '{print $1}')
  elif command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | sha256sum | awk '{print $1}')
  else
    return 1
  fi
  case "$hash" in *[!0-9a-fA-F]*|'') return 1 ;; esac
  printf '%s' "$hash"
}
LAUNCH_HOME_TOKEN=$(teardown_launch_home_token "$FM_HOME") || LAUNCH_HOME_TOKEN=

if [ "$FORCE" != "--force" ] && [ "$PUBLIC_FOLLOWUP_PARENT_UNRESOLVED" = 1 ]; then
  echo "REFUSED: cannot resolve the primary home for marked secondmate $SECOND_MATE_ID; refusing cleanup without its durable parent binding." >&2
  exit 1
fi
require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$TASK_TMP" || exit 1
if [ -n "$LAUNCH_HOME_TOKEN" ]; then
  require_cleanup_copy_clearance "$META" "$ID" "$STATE" "/tmp/fm-$ID+$LAUNCH_HOME_TOKEN" || exit 1
fi

# ---------------------------------------------------------------------------
# Secondmate Retirement Path (local & forced recursive descendant cleanup)
# ---------------------------------------------------------------------------
if [ "$KIND" = secondmate ]; then
  teardown_secondmate_ancestors() {
    local p n=0 out=""
    p=$$
    while [ -n "$p" ] && [ "$p" -gt 1 ] && [ "$n" -lt 64 ]; do
      out="${out:+$out,}$p"
      p=$(LC_ALL=C ps -o ppid= -p "$p" 2>/dev/null | tr -d '[:space:]') || break
      n=$((n + 1))
    done
    printf '%s' "$out"
  }

  teardown_return_holders_proven() {  # <dir> <label> <owner-task> <backend> <target> [runner-home]
    local dir=$1 label=$2 owner=$3 be=$4 tgt=$5 rhome=${6:-}
    local -a args=(
      return-holders-proven
      --dir "$dir"
      --label "$label"
      --task "$owner"
      --home "$FM_HOME"
      --state-dir "$STATE"
      --backend "$be"
      --target "$tgt"
      --ancestors "$(teardown_secondmate_ancestors)"
    )
    [ -z "$rhome" ] || args+=(--runner-home "$rhome")
    [ -z "$TEARDOWN_OWNED_PROCS_FILE" ] || args+=(--owned-file "$TEARDOWN_OWNED_PROCS_FILE")
    teardown_custody "${args[@]}"
  }

  teardown_treehouse_return() {  # <dir> <cd-dir> <label> <owner-task> <be> <tgt> [scrub=1] [runner-home] [owned-file]
    local dir=$1 cd_dir=$2 label=$3 owner=$4 be=$5 tgt=$6 scrub=${7:-0} rhome=${8:-} ofile=${9:-}
    local rc=0
    local -a args=(
      treehouse-return
      --dir "$dir"
      --cd-dir "$cd_dir"
      --label "$label"
      --owner "$owner"
      --home "$FM_HOME"
      --state-dir "$STATE"
      --project "$cd_dir"
      --backend "$be"
      --target "$tgt"
      --ancestors "$(teardown_secondmate_ancestors)"
      --force
      --note-dirty-return
    )
    [ "$scrub" != 1 ] || args+=(--scrub)
    [ -z "$rhome" ] || args+=(--runner-home "$rhome")
    [ -z "$ofile" ] || args+=(--owned-file "$ofile")
    teardown_custody "${args[@]}" || rc=$?
    return "$rc"
  }

  firstmate_home_has_treehouse_slot() {
    worktree_registered_for_project "$FM_ROOT" "$1"
  }

  validate_removal_target() {
    local target=$1 label=$2 abs_target abs_home abs_root
    [ -n "$target" ] && [ -e "$target" ] || return 0
    abs_target=$(removal_target_abs_path "$target")
    abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P) || abs_home=
    abs_root=$(cd "$FM_ROOT" && pwd -P)
    case "$abs_target" in
      ''|/) echo "REFUSED: unsafe $label removal target $target" >&2; return 1 ;;
    esac
    if [ -n "$abs_home" ] && [ "$abs_target" = "$abs_home" ]; then
      echo "REFUSED: unsafe $label removal target $target is the active firstmate home" >&2
      return 1
    fi
    if [ "$abs_target" = "$abs_root" ]; then
      echo "REFUSED: unsafe $label removal target $target is the firstmate repo" >&2
      return 1
    fi
    if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_target" "$abs_home"; then
      echo "REFUSED: unsafe $label removal target $target is an ancestor of the active firstmate home" >&2
      return 1
    fi
    if path_is_ancestor_of "$abs_target" "$abs_root"; then
      echo "REFUSED: unsafe $label removal target $target is an ancestor of the firstmate repo" >&2
      return 1
    fi
    if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_home" "$abs_target"; then
      echo "REFUSED: unsafe $label removal target $target is inside the active firstmate home" >&2
      return 1
    fi
    if path_is_ancestor_of "$abs_root" "$abs_target"; then
      echo "REFUSED: unsafe $label removal target $target is inside the firstmate repo" >&2
      return 1
    fi
    printf '%s\n' "$abs_target"
  }

  registered_descendant_home_for_removal() {
    local reg=$1 target=$2 line id registered_home registered_abs
    [ -f "$reg" ] || return 1
    if ! secondmate_registry_validate_bindings "$reg" secondmate_registry_path_key; then
      echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2
      return 2
    fi
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "- "*)
          secondmate_registry_parse_line "$line" || {
            echo "REFUSED: malformed secondmate registry entry: $line" >&2
            return 2
          }
          id=$SECONDMATE_REGISTRY_ID
          registered_home=$SECONDMATE_REGISTRY_HOME
          registered_abs=$(removal_target_abs_path "$registered_home" 2>/dev/null || true)
          [ -n "$registered_abs" ] || continue
          [ "$registered_abs" = "$target" ] && continue
          if path_is_ancestor_of "$target" "$registered_abs"; then
            printf '%s\t%s\n' "$id" "$registered_abs"
            return 0
          fi
          ;;
      esac
    done < "$reg"
    return 1
  }

  validate_firstmate_operational_dirs_for_removal() {
    local home=$1 label=$2 name dir abs_home abs_dir
    abs_home=$(removal_target_abs_path "$home")
    for name in data state config projects; do
      dir="$home/$name"
      [ -e "$dir" ] || [ -L "$dir" ] || continue
      if [ -L "$dir" ] && [ ! -e "$dir" ]; then
        echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
        return 1
      fi
      if [ -d "$dir" ]; then
        abs_dir=$(cd "$dir" && pwd -P)
      elif [ -e "$dir" ]; then
        echo "REFUSED: unsafe $label $name path $dir is not a directory" >&2
        return 1
      else
        abs_dir=
      fi
      if [ -z "$abs_dir" ] || ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
        echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
        return 1
      fi
    done
  }

  validate_child_worktree_for_removal() {
    local target=$1 project=$2 abs_target abs_home abs_root
    [ -n "$target" ] && [ -e "$target" ] || return 0
    abs_target=$(validate_removal_target "$target" "child worktree") || return 1
    if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
      if path_is_ancestor_of "$abs_home" "$abs_target"; then
        echo "REFUSED: unsafe child worktree removal target $target is inside the active firstmate home" >&2
        return 1
      fi
    fi
    abs_root=$(cd "$FM_ROOT" && pwd -P)
    if path_is_ancestor_of "$abs_root" "$abs_target"; then
      echo "REFUSED: unsafe child worktree removal target $target is inside the firstmate repo" >&2
      return 1
    fi
    if ! worktree_registered_for_project "$project" "$target"; then
      echo "REFUSED: unsafe child worktree removal target $target is not a git worktree for ${project:-the recorded project}" >&2
      return 1
    fi
    printf '%s\n' "$abs_target"
  }

  safe_rm_rf() {
    validate_removal_target "$1" "$2" >/dev/null || return 1
    rm -rf -- "$1"
  }

  safe_rm_rf_child_worktree() {  # <target> <project> <owner-task>
    local target=$1 project=$2 owner=$3
    validate_child_worktree_for_removal "$target" "$project" >/dev/null || return 1
    if teardown_is_pool_slot "$project" "$target"; then
      teardown_require_registered_slot_copies "$owner" "$target" || return 1
    fi
    rm -rf -- "$target"
  }

  validate_firstmate_home_for_removal() {
    local home=$1 label=$2 expected_id=$3 registry=$4 abs_home_path marker_id conflict conflict_rc child_id child_home bundle
    local -a stored=()
    [ -n "$home" ] && [ -e "$home" ] || return 0
    abs_home_path=$(validate_removal_target "$home" "$label") || return 1
    if [ ! -f "$abs_home_path/$SUB_HOME_MARKER" ]; then
      echo "REFUSED: unsafe $label removal target $home is not a seeded secondmate home" >&2
      return 1
    fi
    if [ -n "$expected_id" ]; then
      marker_id=$(cat "$abs_home_path/$SUB_HOME_MARKER" 2>/dev/null || true)
      if [ "$marker_id" != "$expected_id" ]; then
        echo "REFUSED: unsafe $label removal target $home is marked for secondmate ${marker_id:-unknown}, expected $expected_id" >&2
        return 1
      fi
      if [ -e "$registry" ] || [ -L "$registry" ]; then
        if ! secondmate_registry_validate_bindings "$registry" secondmate_registry_path_key "$expected_id" "$abs_home_path"; then
          case "$SECONDMATE_REGISTRY_ERROR" in
            overlapping\ secondmate\ home\ assignment:*)
              echo "REFUSED: unsafe $label removal target $home contains registered secondmate home; $SECONDMATE_REGISTRY_ERROR" >&2
              ;;
            *) echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2 ;;
          esac
          return 1
        fi
      fi
    fi
    validate_firstmate_operational_dirs_for_removal "$abs_home_path" "$label" || return 1
    conflict=
    if conflict=$(registered_descendant_home_for_removal "$SECONDMATE_REG" "$abs_home_path"); then
      :
    else
      conflict_rc=$?
      [ "$conflict_rc" -eq 1 ] || return 1
    fi
    if [ -z "$conflict" ]; then
      if conflict=$(registered_descendant_home_for_removal "$abs_home_path/data/secondmates.md" "$abs_home_path"); then
        :
      else
        conflict_rc=$?
        [ "$conflict_rc" -eq 1 ] || return 1
      fi
    fi
    if [ -n "$conflict" ]; then
      IFS=$'\t' read -r child_id child_home <<EOF
$conflict
EOF
      echo "REFUSED: unsafe $label removal target $home contains registered secondmate home $child_home for $child_id" >&2
      return 1
    fi
    for bundle in "$abs_home_path"/data/*/preserved-bundles/*.bundle; do
      [ -e "$bundle" ] || [ -L "$bundle" ] || continue
      stored+=("$bundle")
    done
    if [ "${#stored[@]}" -gt 0 ]; then
      echo "REFUSED: $label $abs_home_path holds bundle-preserved commits that only its data/ keeps:" >&2
      printf '  %s\n' "${stored[@]}" >&2
      echo "Remove each stored bundle once its land-or-drop call is answered, or move it to a durable location outside this home and update data/<task>/preservation-bundles.tsv; then retry teardown." >&2
      return 1
    fi
    printf '%s\n' "$abs_home_path"
  }

  firstmate_home_has_process_events() {
    local home=$1 path owner claim_root
    for path in "$home/state/procevent"/*.source "$home/state/procevent"/*.runner; do
      if [ -e "$path" ] || [ -L "$path" ]; then
        return 0
      fi
    done
    claim_root=${FM_PROCEVENT_CLAIM_ROOT:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/procevent-claims}
    for path in "$claim_root"/*.claim; do
      [ -f "$path" ] && [ ! -L "$path" ] || continue
      IFS= read -r owner < "$path" 2>/dev/null || continue
      [ "$owner" = "$home" ] && return 0
    done
    return 1
  }

  snapshot_firstmate_home_process_events() {
    local home=$1 label=$2 backup path
    if ! firstmate_home_has_process_events "$home"; then
      printf '\n'
      return 0
    fi
    backup=$(umask 077; mktemp -d "${home%/*}/.fm-procevent-restore.XXXXXX") || {
      echo "REFUSED: cannot stage recoverable process-event state for $label $home" >&2
      return 1
    }
    for path in "$home/state/procevent"/*.source; do
      [ -e "$path" ] || continue
      if [ ! -f "$path" ] || [ -L "$path" ] || ! cp -p -- "$path" "$backup/"; then
        rm -rf -- "$backup"
        echo "REFUSED: cannot preserve process-event registrations for $label $home" >&2
        return 1
      fi
    done
    printf '%s\n' "$backup"
  }

  restore_firstmate_home_process_events() {
    local home=$1 label=$2 backup=$3 reg source tmp runner
    [ -n "$backup" ] || return 0
    [ -d "$backup" ] && [ ! -L "$backup" ] || {
      echo "error: process-event restoration failed for $label $home; recovery backup is unavailable at $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    reg="$home/state/procevent"
    (umask 077; mkdir -p "$reg") || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    [ -d "$reg" ] && [ ! -L "$reg" ] || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    for source in "$backup"/*.source; do
      [ -e "$source" ] || continue
      [ -f "$source" ] && [ ! -L "$source" ] || {
        echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
        return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
      }
      tmp=$(umask 077; mktemp "$reg/.restore.XXXXXX") || {
        echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
        return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
      }
      if ! cp -- "$source" "$tmp" || ! chmod 0600 "$tmp" || ! mv -f -- "$tmp" "$reg/${source##*/}"; then
        rm -f -- "$tmp"
        echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
        return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
      fi
    done
    runner="$home/bin/fm-procevent.sh"
    if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
      runner="$SCRIPT_DIR/fm-procevent.sh"
    fi
    if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$FM_ROOT" "$runner" reconcile >/dev/null; then
      echo "error: process-event restoration could not rearm $label $home; active waits may remain retired; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    fi
    rm -rf -- "$backup"
  }

  cleanup_firstmate_home_process_events() {
    local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
    firstmate_home_has_process_events "$home" || return 0
    if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
      echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
      return 1
    fi
    if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$runner" sweep-home; then
      echo "REFUSED: process-event cleanup is incomplete for $label $home; preserving the home, lease, and retirement records for retry" >&2
      return 1
    fi
    if firstmate_home_has_process_events "$home"; then
      echo "REFUSED: process-event state remains for $label $home after its bounded sweep; preserving the home, lease, and retirement records for retry" >&2
      return 1
    fi
  }

  preflight_firstmate_home_process_events() {
    local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
    firstmate_home_has_process_events "$home" || return 0
    if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
      echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
      return 1
    fi
    if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$runner" sweep-home --preflight >/dev/null; then
      echo "REFUSED: process-event cleanup cannot safely proceed for $label $home; preserving the home, lease, and retirement records for retry" >&2
      return 1
    fi
  }

  preflight_firstmate_home_process_event_tree() {
    local home=$1 label=$2 sub_state child_meta child_kind child_home child_wt child_id
    sub_state="$home/state"
    if [ -d "$sub_state" ]; then
      for child_meta in "$sub_state"/*.meta; do
        [ -e "$child_meta" ] || continue
        child_kind=$(meta_value "$child_meta" kind)
        [ "$child_kind" = secondmate ] || continue
        child_id=$(basename "$child_meta" .meta)
        child_wt=$(meta_value "$child_meta" worktree)
        child_home=$(meta_value "$child_meta" home)
        [ -n "$child_home" ] || child_home=$child_wt
        preflight_firstmate_home_process_event_tree "$child_home" "child firstmate home for $child_id" || return 1
      done
    fi
    preflight_firstmate_home_process_events "$home" "$label"
  }

  remove_firstmate_home() {
    local home=$1 label=$2 expected_id=$3 registry=$4 ret_be=${5:-tmux} ret_t=${6:-} abs_home_path process_event_backup ret_rc=0
    [ -n "$home" ] && [ -e "$home" ] || return 0
    abs_home_path=$(validate_firstmate_home_for_removal "$home" "$label" "$expected_id" "$registry") || return 1
    [ -n "$abs_home_path" ] || return 0
    process_event_backup=$(snapshot_firstmate_home_process_events "$abs_home_path" "$label") || return 1
    if ! cleanup_firstmate_home_process_events "$abs_home_path" "$label"; then
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    fi
    find "$abs_home_path/state" -type d -name '*.git-hooks' -exec chmod u+w {} + 2>/dev/null || true
    if firstmate_home_has_treehouse_slot "$abs_home_path"; then
      command -v treehouse >/dev/null 2>&1 || {
        echo "error: treehouse command not found; cannot return $label $abs_home_path" >&2
        restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
        return 1
      }
      if teardown_treehouse_return "$abs_home_path" "$FM_ROOT" "$label" "$expected_id" "$ret_be" "$ret_t" 0 "$abs_home_path" "$TEARDOWN_OWNED_PROCS_FILE"; then
        ret_rc=0
      else
        ret_rc=$?
      fi
      if [ "$ret_rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
        TEARDOWN_POOL_SLOT_LOST=1
        [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
        return 0
      elif [ "$ret_rc" -eq 0 ]; then
        [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
        return 0
      fi
      echo "error: treehouse return failed for $label $abs_home_path; lease may still be held" >&2
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    fi
    if safe_rm_rf "$abs_home_path" "$label"; then
      [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
      return 0
    fi
    restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
    return 1
  }

  collect_descendant_task_locks() {
    local home=$1 sub_state child_meta child_id child_kind child_wt child_home task_set_lock registry_lock
    local -a child_ids
    sub_state="$home/state"
    if [ -L "$sub_state" ]; then
      echo "REFUSED: secondmate home $home has a symbolic-link state path at $sub_state; forced teardown changed nothing" >&2
      return 1
    fi
    if [ -e "$sub_state" ] && [ ! -d "$sub_state" ]; then
      echo "REFUSED: secondmate home $home has a non-directory state path at $sub_state; forced teardown changed nothing" >&2
      return 1
    fi
    if ! mkdir -p -- "$sub_state"; then
      echo "REFUSED: secondmate home $home state directory could not be established at $sub_state; forced teardown changed nothing" >&2
      return 1
    fi
    if [ -L "$sub_state" ] || [ ! -d "$sub_state" ]; then
      echo "REFUSED: secondmate home $home state path is not a safe directory at $sub_state; forced teardown changed nothing" >&2
      return 1
    fi
    task_set_lock=$(fm_task_set_lock_path "$sub_state") || {
      echo "REFUSED: secondmate home $home has an invalid task-set lock path; forced teardown changed nothing" >&2
      return 1
    }
    if ! fm_lock_try_acquire "$task_set_lock"; then
      echo "REFUSED: secondmate home $home is publishing a task right now (task-set lock is held); forced teardown changed nothing" >&2
      return 1
    fi
    if ! fm_lock_set_role "$task_set_lock" forced-teardown; then
      fm_lock_release "$task_set_lock" || true
      echo "REFUSED: secondmate home $home could not record its task-set lock holder; forced teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$task_set_lock")
    registry_lock=$(secondmate_registry_lock_path "$sub_state")
    if ! fm_lock_try_acquire "$registry_lock"; then
      echo "REFUSED: secondmate home $home is updating its registry right now; forced teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$registry_lock")
    child_ids=()
    for child_meta in "$sub_state"/*.meta; do
      [ -e "$child_meta" ] || continue
      child_ids+=("$(basename "$child_meta" .meta)")
    done
    [ "${#child_ids[@]}" -gt 0 ] || return 0
    while IFS= read -r child_id; do
      child_meta="$sub_state/$child_id.meta"
      child_kind=$(meta_value "$child_meta" kind)
      [ -n "$child_kind" ] || child_kind=ship
      child_home=
      if [ "$child_kind" = secondmate ]; then
        child_wt=$(meta_value "$child_meta" worktree)
        child_home=$(meta_value "$child_meta" home)
        [ -n "$child_home" ] || child_home=$child_wt
      fi
      DESCENDANT_TASK_STATES+=("$sub_state")
      DESCENDANT_TASK_IDS+=("$child_id")
      DESCENDANT_TASK_KINDS+=("$child_kind")
      DESCENDANT_TASK_HOMES+=("$child_home")
      [ "$child_kind" != secondmate ] \
        || collect_descendant_task_locks "$child_home" \
        || return 1
    done < <(printf '%s\n' "${child_ids[@]}" | LC_ALL=C sort)
  }

  preflight_descendant_task_locks() {
    local home=$1 i state task_id meta control_lock meta_lock kind child_wt child_home
    DESCENDANT_TASK_STATES=()
    DESCENDANT_TASK_IDS=()
    DESCENDANT_TASK_KINDS=()
    DESCENDANT_TASK_HOMES=()
    DESCENDANT_TREEHOUSE_LOCK_PATHS=()
    collect_descendant_task_locks "$home" || return 1
    for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
      state=${DESCENDANT_TASK_STATES[$i]}
      task_id=${DESCENDANT_TASK_IDS[$i]}
      meta="$state/$task_id.meta"
      control_lock="$state/.control-$task_id.lock"
      meta_lock=$(fm_meta_lock_path "$meta") || {
        echo "REFUSED: descendant task $task_id has an invalid metadata lock path; forced teardown changed nothing" >&2
        return 1
      }
      if ! fm_lock_try_acquire "$control_lock"; then
        echo "REFUSED: descendant task $task_id has a lifecycle action in flight (control lock is held); forced teardown changed nothing" >&2
        return 1
      fi
      DESCENDANT_LOCK_PATHS+=("$control_lock")
      if ! fm_lock_try_acquire "$meta_lock"; then
        echo "REFUSED: descendant task $task_id has a metadata update in flight (metadata lock is held); forced teardown changed nothing" >&2
        return 1
      fi
      DESCENDANT_LOCK_PATHS+=("$meta_lock")
      [ -f "$meta" ] || {
        echo "REFUSED: descendant task $task_id changed while forced teardown acquired its locks; forced teardown changed nothing" >&2
        return 1
      }
      kind=$(meta_value "$meta" kind)
      [ -n "$kind" ] || kind=ship
      [ "$kind" = "${DESCENDANT_TASK_KINDS[$i]}" ] || {
        echo "REFUSED: descendant task $task_id changed kind while forced teardown acquired its locks; forced teardown changed nothing" >&2
        return 1
      }
      if [ "$kind" = secondmate ]; then
        child_wt=$(meta_value "$meta" worktree)
        child_home=$(meta_value "$meta" home)
        [ -n "$child_home" ] || child_home=$child_wt
        [ "$child_home" = "${DESCENDANT_TASK_HOMES[$i]}" ] || {
          echo "REFUSED: descendant task $task_id changed home while forced teardown acquired its locks; forced teardown changed nothing" >&2
          return 1
        }
      fi
    done
  }

  teardown_slot_owner_info() {  # <project> <slot> <task-id> [<task-home>] -> sets TEARDOWN_SLOT_OWN_RC (0=mine/absent, 3=reassigned, 1=error)
    local project=$1 slot=$2 tid=$3 task_home=${4:-$FM_HOME} j out_vars ownership owner_t owner_h reason
    TEARDOWN_SLOT_OWN_RC=0
    j=$(teardown_custody pool-slot-check --home "$task_home" --project "$project" --worktree "$slot" --task "$tid" --json 2>/dev/null) || {
      teardown_is_pool_slot "$project" "$slot" || return 0
    }
    if [ -n "$j" ]; then
      out_vars=$(PYTHONDONTWRITEBYTECODE=1 python3 -I -c '
import json, sys
d = json.loads(sys.stdin.read())
for val in (d.get("ownership") or "none", d.get("owner_task") or "", d.get("owner_home") or "", d.get("reason") or ""):
    print(":" + str(val).replace("\r", " ").replace("\n", " "))
' <<<"$j" 2>/dev/null) || out_vars=""
      {
        IFS= read -r ownership
        IFS= read -r owner_t
        IFS= read -r owner_h
        IFS= read -r reason
      } <<EOF
$out_vars
EOF
      ownership=${ownership#:}; owner_t=${owner_t#:}; owner_h=${owner_h#:}; reason=${reason#:}
      if [ "$ownership" = "unverified" ]; then
        echo "REFUSED: pool slot $slot carries an unverified or unreadable ownership state ($reason); nothing was changed" >&2
        TEARDOWN_SLOT_OWN_RC=1
        return 1
      fi
      if [ "$ownership" = "other-home" ] || { [ "$ownership" = "this-home" ] && [ -n "$owner_t" ] && [ "$owner_t" != "$tid" ]; }; then
        echo "warning: task $tid's recorded worktree $slot was reassigned to task $owner_t${owner_h:+ (home $owner_h)}, which claimed that pool slot after this record was written; that slot is no longer $tid's, so its processes, copy, and claim are left untouched and only $tid's own cleanup runs." >&2
        TEARDOWN_SLOT_OWN_RC=$TEARDOWN_SLOT_REASSIGNED_RC
        return "$TEARDOWN_SLOT_REASSIGNED_RC"
      fi
    fi
    return 0
  }

  teardown_child_copy_route() {  # <meta> <id> <kind> <backend> <project> <worktree>
    TEARDOWN_CHILD_ROUTE=
    TEARDOWN_CHILD_OWNER_RC=0
    if [ "$3" != secondmate ] && teardown_is_pool_slot "$5" "$6"; then
      teardown_slot_owner_info "$5" "$6" "$2" "$(dirname "$(dirname "$1")")" || TEARDOWN_CHILD_OWNER_RC=$?
      case "$TEARDOWN_CHILD_OWNER_RC" in
        0|"$TEARDOWN_SLOT_REASSIGNED_RC") ;;
        *) return 1 ;;
      esac
    fi
    if [ "$3" = secondmate ]; then
      TEARDOWN_CHILD_ROUTE=home
    elif [ "$4" = orca ]; then
      TEARDOWN_CHILD_ROUTE=orca
    elif teardown_preserves_reassociated_copy "$1" "$3" "$4" "$5" "$6"; then
      TEARDOWN_CHILD_ROUTE=keep
    elif [ "$TEARDOWN_CHILD_OWNER_RC" -eq "$TEARDOWN_SLOT_REASSIGNED_RC" ]; then
      TEARDOWN_CHILD_ROUTE=reassigned
    elif teardown_is_pool_slot "$5" "$6"; then
      TEARDOWN_CHILD_ROUTE=pool
    elif [ -z "$6" ] || [ ! -d "$6" ]; then
      TEARDOWN_CHILD_ROUTE=none
    elif [ -n "$5" ] && [ -d "$5" ] && command -v treehouse >/dev/null 2>&1; then
      TEARDOWN_CHILD_ROUTE='return'
    else
      TEARDOWN_CHILD_ROUTE=remove
    fi
  }

  teardown_child_route_returns() {
    case "$TEARDOWN_CHILD_ROUTE" in
      return|pool|orca|remove) return 0 ;;
      *) return 1 ;;
    esac
  }

  preflight_descendant_treehouse_slots() {
    local i j state task_id meta kind backend target worktree project lock_path held owner_rc
    local LC_ALL=C res_json line cust slot_p
    local -a project_locks=() project_tasks=()
    local -a reserve_args=()
    for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
      state=${DESCENDANT_TASK_STATES[$i]}
      task_id=${DESCENDANT_TASK_IDS[$i]}
      meta="$state/$task_id.meta"
      kind=$(meta_value "$meta" kind)
      [ -n "$kind" ] || kind=ship
      backend=$(fm_backend_of_meta "$meta")
      worktree=$(meta_value "$meta" worktree)
      project=$(meta_value "$meta" project)
      if [ "$kind" = secondmate ] || [ "$backend" = orca ]; then
        continue
      fi
      teardown_is_pool_slot "$project" "$worktree" || continue
      lock_path=$(fm_treehouse_project_lock_path "$project") || {
        echo "REFUSED: cannot resolve the shared Treehouse project lock for child $task_id; forced teardown changed nothing" >&2
        return 1
      }
      held=0
      [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] || [ "$TREEHOUSE_PROJECT_LOCK" != "$lock_path" ] || held=1
      for target in "${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]+"${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]}"}"; do
        [ "$target" != "$lock_path" ] || held=1
      done
      for target in "${project_locks[@]+"${project_locks[@]}"}"; do
        [ "$target" != "$lock_path" ] || held=1
      done
      if [ "$held" = 0 ]; then
        j=${#project_locks[@]}
        while [ "$j" -gt 0 ] && [[ "${project_locks[$((j - 1))]}" > "$lock_path" ]]; do
          project_locks[j]=${project_locks[$((j - 1))]}
          project_tasks[j]=${project_tasks[$((j - 1))]}
          j=$((j - 1))
        done
        project_locks[j]=$lock_path
        project_tasks[j]=$task_id
      fi
    done
    for ((i=0; i < ${#project_locks[@]}; i++)); do
      lock_path=${project_locks[$i]}
      task_id=${project_tasks[$i]}
      fm_project_lock_try "$lock_path" "teardown $ID child $task_id" || {
        echo "REFUSED: another Treehouse slot allocation or return is in progress for child $task_id; forced teardown changed nothing" >&2
        return 1
      }
      DESCENDANT_TREEHOUSE_LOCK_PATHS+=("$lock_path")
    done
    for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
      state=${DESCENDANT_TASK_STATES[$i]}
      task_id=${DESCENDANT_TASK_IDS[$i]}
      meta="$state/$task_id.meta"
      kind=$(meta_value "$meta" kind)
      [ -n "$kind" ] || kind=ship
      backend=$(fm_backend_of_meta "$meta")
      worktree=$(meta_value "$meta" worktree)
      project=$(meta_value "$meta" project)
      if [ "$kind" = secondmate ] || [ "$backend" = orca ]; then
        continue
      fi
      teardown_is_pool_slot "$project" "$worktree" || continue
      fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
      owner_rc=0
      teardown_slot_owner_info "$project" "$worktree" "$task_id" "${state%/state}" || owner_rc=$?
      case "$owner_rc" in
        0)
          require_cleanup_copy_clearance "$meta" "$task_id" "$state" "$worktree" 1 slot || return 1
          teardown_require_registered_slot_copies "$task_id" "$worktree" || return 1
          reserve_args+=(--reserve "$project" "$worktree" "$task_id" "${state%/state}")
          ;;
        "$TEARDOWN_SLOT_REASSIGNED_RC") ;;
        *) return 1 ;;
      esac
    done
    if [ "${#reserve_args[@]}" -gt 0 ]; then
      res_json=$(teardown_custody treehouse-reserve --home "$FM_HOME" --state-dir "$STATE" "${reserve_args[@]}" --json) || return 1
      while IFS= read -r cust && IFS= read -r slot_p; do
        [ -n "$cust" ] || continue
        if [ "$cust" = project ]; then
          DESCENDANT_LEGACY_CUSTODY=1
        else
          DESCENDANT_LEASED_SLOTS+=("$slot_p")
        fi
      done < <(PYTHONDONTWRITEBYTECODE=1 python3 -I -c '
import json, sys
for item in json.loads(sys.stdin.read()):
    print(str(item.get("slot_custody", "")).replace("\r", " ").replace("\n", " "))
    print(str(item.get("slot", "")).replace("\r", " ").replace("\n", " "))
' <<<"$res_json")
    fi
    if [ "$DESCENDANT_LEGACY_CUSTODY" != 1 ]; then
      local lock_p
      for lock_p in "${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]+"${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]}"}"; do
        fm_project_lock_release "$lock_p" || return 1
      done
      DESCENDANT_TREEHOUSE_LOCK_PATHS=()
    fi
  }

  teardown_release_descendant_project_locks() {
    local lock_path
    for lock_path in "${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]+"${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]}"}"; do
      fm_project_lock_release "$lock_path" || return 1
    done
    DESCENDANT_TREEHOUSE_LOCK_PATHS=()
  }

  validate_firstmate_home_children_removal() {
    local home=$1 removal_root=${2:-$1} sub_state child_meta child_id child_wt child_proj child_kind child_home child_backend child_copy_mode child_keep_copy
    sub_state="$home/state"
    [ -d "$sub_state" ] || return 0
    for child_meta in "$sub_state"/*.meta; do
      [ -e "$child_meta" ] || continue
      child_id=$(basename "$child_meta" .meta)
      fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
      validate_pr_poll_cleanup "$sub_state" "$child_id" || return 1
      child_wt=$(meta_value "$child_meta" worktree)
      child_kind=$(meta_value "$child_meta" kind)
      [ -n "$child_kind" ] || child_kind=ship
      child_backend=$(fm_backend_of_meta "$child_meta")
      child_proj=$(meta_value "$child_meta" project)
      child_keep_copy=0
      if teardown_preserves_reassociated_copy "$child_meta" "$child_kind" "$child_backend" "$child_proj" "$child_wt"; then
        child_keep_copy=1
      fi
      child_copy_mode=1
      [ "$child_kind" != secondmate ] || child_copy_mode=home
      if [ "$child_kind" != secondmate ] && [ "$child_backend" != orca ] \
         && teardown_is_pool_slot "$child_proj" "$child_wt"; then
        teardown_slot_owner_info "$child_proj" "$child_wt" "$child_id" "$home" || { [ $? -eq "$TEARDOWN_SLOT_REASSIGNED_RC" ] || return 1; }
        [ "$TEARDOWN_SLOT_OWN_RC" = "$TEARDOWN_SLOT_REASSIGNED_RC" ] || require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_wt" 1 slot || return 1
      else
        require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_wt" "$child_copy_mode" || return 1
      fi
      require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$removal_root" home || return 1
      teardown_require_backend_prerequisites "$child_backend" "$child_id" || return 1
      if [ "$child_kind" = secondmate ]; then
        child_home=$(meta_value "$child_meta" home)
        [ -n "$child_home" ] || child_home=$child_wt
        require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_home" home || return 1
        validate_firstmate_home_for_removal "$child_home" "child firstmate home" "$child_id" "$home/data/secondmates.md" >/dev/null || return 1
        if teardown_is_pool_slot "$FM_ROOT" "$child_home"; then
          teardown_require_registered_slot_copies "$child_id" "$child_home" || return 1
        fi
        validate_firstmate_home_children_removal "$child_home" "$removal_root" || return 1
      elif [ "$child_backend" = orca ]; then
        require_orca_worktree_id "$child_meta" >/dev/null || return 1
        if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
          validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        fi
      elif [ "$child_keep_copy" != 1 ] && [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      fi
    done
  }

  preflight_firstmate_home_herdr_children() {  # <home>
    local home=$1 sub_state child_meta child_id child_backend child_kind child_home child_wt
    sub_state="$home/state"
    [ -d "$sub_state" ] || return 0
    for child_meta in "$sub_state"/*.meta; do
      [ -e "$child_meta" ] || continue
      child_id=$(basename "$child_meta" .meta)
      fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
      child_backend=$FM_BACKEND_VALIDATED_BACKEND
      if [ "$child_backend" = herdr ]; then
        teardown_herdr_admit_meta "$child_meta" "$child_id" "$sub_state" || return 1
      fi
      child_kind=$(meta_value "$child_meta" kind)
      [ -n "$child_kind" ] || child_kind=ship
      if [ "$child_kind" = secondmate ]; then
        child_wt=$(meta_value "$child_meta" worktree)
        child_home=$(meta_value "$child_meta" home)
        [ -n "$child_home" ] || child_home=$child_wt
        preflight_firstmate_home_herdr_children "$child_home" || return 1
      fi
    done
  }

  teardown_endpoint_closable() {  # <label> <backend> <target>
    local label=$1 be=$2 tgt=$3 anchor_out parsed_out st note
    anchor_out=$(teardown_custody endpoint-anchor --backend "${be:-tmux}" --target "${tgt:-}" --json 2>/dev/null) || {
      echo "REFUSED: the endpoint ${tgt:-<none>} of $label cannot be read; teardown closes and signals nothing" >&2
      return 1
    }
    parsed_out=$(PYTHONDONTWRITEBYTECODE=1 python3 -I -c '
import json, sys
d = json.loads(sys.stdin.read())
print(":" + str(d.get("state") or "").replace("\r", " ").replace("\n", " "))
print(":" + str(d.get("note") or "").replace("\r", " ").replace("\n", " "))
' <<<"$anchor_out" 2>/dev/null) || parsed_out=""
    {
      IFS= read -r st
      IFS= read -r note
    } <<EOF
$parsed_out
EOF
    st=${st#:}; note=${note#:}
    case "$st" in
      proven|absent|noreader) return 0 ;;
    esac
    echo "REFUSED: the endpoint ${tgt:-<none>} of $label cannot be closed safely: $note. Teardown closes and signals nothing; every durable task record is kept." >&2
    return 1
  }

  teardown_forced_holders_preflight() {  # <home>
    local home=$1 sub_state child_meta child_id child_wt child_proj child_kind child_home child_backend child_t
    sub_state="$home/state"
    if [ -d "$sub_state" ]; then
      for child_meta in "$sub_state"/*.meta; do
        [ -e "$child_meta" ] || continue
        child_id=$(basename "$child_meta" .meta)
        child_wt=$(meta_value "$child_meta" worktree)
        child_proj=$(meta_value "$child_meta" project)
        child_kind=$(meta_value "$child_meta" kind)
        [ -n "$child_kind" ] || child_kind=ship
        child_backend=$(fm_backend_of_meta "$child_meta")
        if [ "$child_backend" = orca ]; then
          child_t=$(meta_value "$child_meta" terminal)
        else
          child_t=$(fm_backend_target_of_meta "$child_meta")
        fi
        teardown_endpoint_closable "child $child_id" "$child_backend" "$child_t" || return 1
        teardown_child_copy_route "$child_meta" "$child_id" "$child_kind" "$child_backend" "$child_proj" "$child_wt" || return 1
        if [ "$TEARDOWN_CHILD_ROUTE" = home ]; then
          child_home=$(meta_value "$child_meta" home)
          [ -n "$child_home" ] || child_home=$child_wt
          [ -n "$child_home" ] && [ -d "$child_home" ] || continue
          teardown_forced_holders_preflight "$child_home" || return 1
          continue
        fi
        teardown_child_route_returns || continue
        teardown_return_holders_proven "$child_wt" "child $child_id worktree" "$child_id" "$child_backend" "$child_t" || return 1
      done
    fi
    firstmate_home_has_treehouse_slot "$home" || return 0
    teardown_return_holders_proven "$home" "firstmate home" "$ID" "$BACKEND" "$T" "$home"
  }

  remove_secondmate_registry_entry() {
    local id=$1 reg=$2 tmp
    [ -f "$reg" ] || return 0
    tmp="$reg.tmp.$$"
    grep -vE "^- $id( |$)" "$reg" > "$tmp" || true
    mv "$tmp" "$reg"
  }

  cleanup_firstmate_home_children() {
    local home=$1 sub_state child_meta child_id child_t child_wt child_proj child_kind child_home child_backend child_orca_worktree_id child_return_rc child_busy_gen child_owner_rc child_admission_i child_copy_mode child_route child_pool_return child_project_lock child_leased slot_info slot_state
    local scan_limit scan_end
    sub_state="$home/state"
    [ -d "$sub_state" ] || return 0
    teardown_scan_window_to scan_limit scan_end
    for child_meta in "$sub_state"/*.meta; do
      [ -e "$child_meta" ] || continue
      teardown_scan_deadline_check "$scan_end" "$scan_limit" "the child cleanup walk of $home"
      child_id=$(basename "$child_meta" .meta)
      for ((child_admission_i=0; child_admission_i < ${#TEARDOWN_HERDR_ADMITTED_METAS[@]}; child_admission_i++)); do
        [ "${TEARDOWN_HERDR_ADMITTED_METAS[$child_admission_i]}" = "$child_meta" ] || continue
        teardown_herdr_reacquire_meta "$child_meta" "$child_id" "$sub_state" || return 1
        break
      done
      child_wt=$(meta_value "$child_meta" worktree)
      child_proj=$(meta_value "$child_meta" project)
      child_kind=$(meta_value "$child_meta" kind)
      [ -n "$child_kind" ] || child_kind=ship
      child_backend=$(fm_backend_of_meta "$child_meta")
      child_pool_return=0
      child_copy_mode=1
      [ "$child_kind" != secondmate ] || child_copy_mode=home
      if [ "$child_kind" != secondmate ] && [ "$child_backend" != orca ] \
         && teardown_is_pool_slot "$child_proj" "$child_wt"; then
        teardown_slot_owner_info "$child_proj" "$child_wt" "$child_id" "$home" || { [ $? -eq "$TEARDOWN_SLOT_REASSIGNED_RC" ] || return 1; }
        [ "$TEARDOWN_SLOT_OWN_RC" = "$TEARDOWN_SLOT_REASSIGNED_RC" ] || require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_wt" 1 slot || return 1
      else
        require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_wt" "$child_copy_mode" || return 1
      fi
      if [ "$child_backend" = orca ]; then
        child_t=$(meta_value "$child_meta" terminal)
      else
        child_t=$(fm_backend_target_of_meta "$child_meta")
      fi
      if [ "$child_backend" = orca ] && [ "$child_kind" != secondmate ]; then
        child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
        if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
          validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        fi
      fi
      teardown_child_copy_route "$child_meta" "$child_id" "$child_kind" "$child_backend" "$child_proj" "$child_wt" || return 1
      child_route=$TEARDOWN_CHILD_ROUTE
      child_owner_rc=$TEARDOWN_CHILD_OWNER_RC
      if [ -n "$child_t" ]; then
        if [ "$child_backend" = herdr ]; then
          fm_backend_herdr_parse_target "$child_t" || return 1
          if ! teardown_herdr_session_lock_held "$FM_BACKEND_HERDR_SESSION"; then
            echo "error: herdr session presentation lock is not held for child $child_id; retaining that child's durable identity records and stopping forced cleanup" >&2
            return 1
          fi
          fm_backend_herdr_kill_serialized "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" 2>/dev/null || true
          if ! fm_backend_herdr_endpoint_confirmed_gone "$child_t"; then
            echo "error: herdr pane $child_t for child $child_id is not confirmed gone; retaining that child's durable identity records and stopping forced cleanup" >&2
            return 1
          fi
          teardown_release_herdr_locks
        elif [ "$child_backend" = zellij ]; then
          ( unset FM_ROOT_OVERRIDE; FM_HOME=$home FM_ROOT=$home fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" ) \
            || { endpoint_close_refusal "child $child_id" "$child_backend" "$child_t" 0; return 1; }
        else
          fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" \
            || { endpoint_close_refusal "child $child_id" "$child_backend" "$child_t" 0; return 1; }
        fi
      fi
      if [ "$child_kind" = secondmate ]; then
        child_home=$(meta_value "$child_meta" home)
        [ -n "$child_home" ] || child_home=$child_wt
        require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_home" home || return 1
      fi
      if [ "$child_owner_rc" -eq "$TEARDOWN_SLOT_REASSIGNED_RC" ]; then
        teardown_docker_stacks "$child_id" "$child_meta" "$sub_state" 1 || return 1
      else
        teardown_docker_stacks "$child_id" "$child_meta" "$sub_state" 0 || return 1
      fi
      case "$child_route" in
        home)
          if [ -n "$child_home" ] && [ -d "$child_home" ]; then
            cleanup_firstmate_home_children "$child_home" || return $?
            remove_firstmate_home "$child_home" "child firstmate home" "$child_id" "$home/data/secondmates.md" "$child_backend" "$child_t" || return $?
          fi
          remove_secondmate_registry_entry "$child_id" "$home/data/secondmates.md" || return 1
          ;;
        orca)
          if [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
            validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
            rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
              "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend"
            fm_backend_remove_worktree "$child_backend" "$child_orca_worktree_id" || return 1
          fi
          ;;
        pool)
          child_pool_return=1
          validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
          rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
            "$child_wt/.opencode/plugins/fm-busy-state.js" \
            "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend"
          ;;
        return|remove)
          validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
          rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
            "$child_wt/.opencode/plugins/fm-busy-state.js" \
            "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend"
          if [ "$child_route" = return ]; then
            child_return_rc=0
            teardown_treehouse_return "$child_wt" "$child_proj" "child worktree" "$child_id" "$child_backend" "$child_t" 1 "" "$TEARDOWN_OWNED_PROCS_FILE" || child_return_rc=$?
            if [ "$child_return_rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
              TEARDOWN_POOL_SLOT_LOST=1
            elif [ "$child_return_rc" -ne 0 ]; then
              if [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_LOCK_REFUSED" ] \
                 || [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED" ]; then
                return "$child_return_rc"
              fi
              safe_rm_rf_child_worktree "$child_wt" "$child_proj" "$child_id" || return 1
            fi
          else
            safe_rm_rf_child_worktree "$child_wt" "$child_proj" "$child_id" || return 1
          fi
          ;;
        keep|reassigned|none) ;;
      esac
      remove_grok_turnend_auth "$sub_state" "$child_id" || return 1
      remove_kimi_turnend_auth "$sub_state" "$child_id" || return 1
      remove_pr_poll_artifacts "$sub_state" "$child_id" || return 1
      child_busy_gen=$(meta_value "$child_meta" busy_gen)
      [ -n "$child_busy_gen" ] || child_busy_gen=$(cat "$sub_state/$child_id.busy-gen" 2>/dev/null || true)
      retire_busy_state "$sub_state" "$child_id" "$child_busy_gen" || return 1
      status_retire_presentation_task "$sub_state" "$child_id" || return 1
      fm_wake_queue_prune_task "$sub_state" "$child_id" "$child_t" 2>/dev/null || true
      if [ "$child_pool_return" = 1 ]; then
        if [ "$DESCENDANT_LEGACY_CUSTODY" != 1 ]; then
          child_project_lock=$(fm_treehouse_project_lock_path "$child_proj") || return 1
          teardown_project_lock_wait "$child_project_lock" "teardown $ID return child $child_id" || return $?
          DESCENDANT_TREEHOUSE_LOCK_PATHS+=("$child_project_lock")
        fi
        child_owner_rc=0
        teardown_slot_owner_info "$child_proj" "$child_wt" "$child_id" "$home" || child_owner_rc=$?
        case "$child_owner_rc" in
          0|"$TEARDOWN_SLOT_REASSIGNED_RC") ;;
          *) return 1 ;;
        esac
      fi
      if [ "$child_pool_return" = 1 ] && [ "$child_owner_rc" != "$TEARDOWN_SLOT_REASSIGNED_RC" ]; then
        require_cleanup_copy_clearance "$child_meta" "$child_id" "$sub_state" "$child_wt" 1 slot || return 1
        teardown_require_registered_slot_copies "$child_id" "$child_wt" || return 1
        child_leased=0
        ! teardown_descendant_slot_leased "$child_wt" || child_leased=1
        if [ "$child_leased" = 1 ]; then
          slot_info=$(teardown_custody pool-slot-check --home "$home" --project "$child_proj" --worktree "$child_wt" --task "$child_id" --json 2>/dev/null) || slot_info=""
          slot_state=$(PYTHONDONTWRITEBYTECODE=1 python3 -I -c 'import json,sys; print(json.loads(sys.stdin.read()).get("state",""))' <<<"$slot_info" 2>/dev/null || true)
          if [ "$slot_state" != held ] && [ "$slot_state" != recovered ]; then
            echo "REFUSED: child $child_id pool slot is no longer durably reserved; retaining its task record and contents" >&2
            return 1
          fi
        fi
        if command -v treehouse >/dev/null 2>&1; then
          child_return_rc=0
          teardown_treehouse_return "$child_wt" "$child_proj" "child worktree" "$child_id" "$child_backend" "$child_t" 1 "" "$TEARDOWN_OWNED_PROCS_FILE" || child_return_rc=$?
          if [ "$child_return_rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
            TEARDOWN_POOL_SLOT_LOST=1
          elif [ "$child_return_rc" -ne 0 ]; then
            if [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_LOCK_REFUSED" ] \
               || [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED" ]; then
              return "$child_return_rc"
            fi
            if [ "$child_leased" = 1 ]; then
              echo "REFUSED: child $child_id pool slot is durably leased and its return failed; retaining the slot, its task record and the pending-return record for a retry" >&2
              return 1
            fi
            safe_rm_rf_child_worktree "$child_wt" "$child_proj" "$child_id" || return 1
          fi
        else
          if [ "$child_leased" = 1 ]; then
            echo "REFUSED: child $child_id pool slot is durably leased and treehouse is not installed to return it; retaining the slot, its task record and the pending-return record for a retry" >&2
            return 1
          fi
          safe_rm_rf_child_worktree "$child_wt" "$child_proj" "$child_id" || return 1
        fi
      fi
      fm_backlog_atomic_transition remove "$sub_state/$child_id.meta" "task record" "$sub_state" || return 1
      [ "$DESCENDANT_LEGACY_CUSTODY" = 1 ] || teardown_release_descendant_project_locks || return 1
      rm -f "$sub_state/$child_id.turn-ended" "$sub_state/$child_id.progress" \
        "$(fm_wake_signal_seen_path "$sub_state" "$sub_state/$child_id.turn-ended")" \
        "$sub_state/$child_id.pi-ext.ts" "$sub_state/$child_id.omp-ext.ts" "$sub_state/$child_id.omp-fallback.yml" \
        "$sub_state/$child_id.live-model" \
        "$sub_state/$child_id.omp-session.json" "$sub_state/$child_id.reboot-notice" \
        "$sub_state/$child_id.write-confinement.sb" \
        "$sub_state/$child_id.grok-turnend-token" "$sub_state/$child_id.kimi-turnend-token" \
        "$sub_state/$child_id.muse-session" "$sub_state/$child_id.muse-session-current" \
        "$sub_state/$child_id.cursor-session" "$sub_state/$child_id.reconcile-nudged" \
        "$sub_state/$child_id.claude-settings.json" "$sub_state/$child_id.devin-config.json" \
        "$sub_state/.$child_id.branch-outcome-index" "$sub_state/.$child_id.wait-identity"
      chmod u+w "$sub_state/$child_id.git-hooks" 2>/dev/null || true
      rm -rf "$sub_state/$child_id.git-hooks"
    done
  }

  validate_pr_poll_cleanup "$STATE" "$ID" || exit 1
  LOCAL_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$LOCAL_REGISTRY_LOCK" || exit 1
  LOCAL_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
  fm_lock_acquire_wait "$LOCAL_HANDOFF_LOCK" || exit 1
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  validate_firstmate_home_for_removal "$HOME_PATH" "secondmate home" "$ID" "$SECONDMATE_REG" >/dev/null || exit 1
  if teardown_is_pool_slot "$FM_ROOT" "$HOME_PATH"; then
    teardown_require_registered_slot_copies "$ID" "$HOME_PATH" || exit 1
  fi
  if [ "$FORCE" = "--force" ]; then
    preflight_descendant_task_locks "$HOME_PATH" || exit 1
    validate_firstmate_home_children_removal "$HOME_PATH" || exit 1
    require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$HOME_PATH" home || exit 1
    require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$WT" home || exit 1
    if [ "$BACKEND" = herdr ]; then
      teardown_herdr_admit_meta "$META" "$ID" "$STATE" || exit 1
    fi
    preflight_firstmate_home_herdr_children "$HOME_PATH" || exit 1
  else
    require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$HOME_PATH" 1 || exit 1
    require_cleanup_copy_clearance "$META" "$ID" "$STATE" "$WT" 1 || exit 1
    SUB_STATE="$HOME_PATH/state"
    if [ -d "$SUB_STATE" ]; then
      for child_meta in "$SUB_STATE"/*.meta; do
        [ -e "$child_meta" ] || continue
        echo "REFUSED: secondmate $ID still has in-flight work in $SUB_STATE." >&2
        echo "Found $(basename "$child_meta"). Let that home finish or explicitly discard with --force." >&2
        exit 1
      done
    fi
    secondmate_unresolved_pending_replies_refuse || exit 1
  fi

  handoff_wake_retire_stage_recover "$HOME_PATH" || exit 1
  handoff_wake_retire_validate || exit 1
  pending_replies_recovery_validate initial || exit 1
  preflight_firstmate_home_process_event_tree "$HOME_PATH" "secondmate home" || exit 1

  if ! teardown_entry_checks_common; then
    [ -z "$TEARDOWN_PREFLIGHT_ERROR" ] \
      || echo "REFUSED: $TEARDOWN_PREFLIGHT_ERROR; nothing was changed and every task record is retained. Fix what is named and re-run." >&2
    exit 1
  fi
  if ! teardown_run_dir_prepare; then
    [ -z "$TEARDOWN_PREFLIGHT_ERROR" ] \
      || echo "REFUSED: $TEARDOWN_PREFLIGHT_ERROR; nothing was changed and every task record is retained. Fix what is named and re-run." >&2
    exit 1
  fi
  TEARDOWN_OWNED_PROCS_FILE="$TEARDOWN_RUN_DIR/owned-procs.tsv"

  [ "$FORCE" != "--force" ] || preflight_descendant_treehouse_slots || exit 1
  teardown_endpoint_closable "task $ID" "$BACKEND" "$T" || exit "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"
  teardown_forced_holders_preflight "$HOME_PATH" || exit "$TEARDOWN_TREEHOUSE_CUSTODY_REFUSED"

  if [ "$FORCE" != "--force" ] \
    && [ -n "$PUBLIC_FOLLOWUP_STATE" ] \
    && [ "$PUBLIC_FOLLOWUP_RELAY_ACTIVE" = 1 ] \
    && fm_pf_has_registrations "$PUBLIC_FOLLOWUP_STATE"; then
    if ! PUBLIC_FOLLOWUP_BLOCKING=$(FM_HOME="$PUBLIC_FOLLOWUP_HOME" FM_STATE_OVERRIDE="$PUBLIC_FOLLOWUP_STATE" \
        "$SCRIPT_DIR/fm-public-followup.sh" guard-work "$PUBLIC_FOLLOWUP_WORK_HOME" "$ID" 2>/dev/null); then
      echo "REFUSED: task $ID still owes a public reply through the myfirstmate relay." >&2
      printf '%s\n' "$PUBLIC_FOLLOWUP_BLOCKING" >&2
      echo "Deliver it with bin/fm-public-followup.sh deliver <obligation-id>, waive it with bin/fm-tasks-axi.sh public-followup waive, or use --force after explicit discard approval." >&2
      exit 1
    fi
  fi

  if [ "$FORCE" = "--force" ]; then
    teardown_release_herdr_locks
    cleanup_firstmate_home_children "$HOME_PATH" || exit $?
  fi

  if [ "$BACKEND" = herdr ]; then
    if ! teardown_herdr_admit_meta "$META" "$ID" "$STATE"; then
      echo "error: teardown stopped before pane mutation; owned task processes may already have stopped" >&2
      exit 1
    fi
    fm_backend_herdr_parse_target "$T" || exit 1
    TEARDOWN_HERDR_SESSION=$FM_BACKEND_HERDR_SESSION
    TEARDOWN_HERDR_PANE=$FM_BACKEND_HERDR_PANE
  fi
  teardown_close_herdr_or_generic_endpoint || exit 1

  handoff_wake_retire_stage \
    || { echo "error: receiver wake cleanup could not be staged; preserving the secondmate home and route" >&2; exit 1; }
  pending_replies_recovery_validate recheck \
    || { echo "error: local pending-reply recovery paths changed; preserving the secondmate home and route" >&2; exit 1; }
  if remove_firstmate_home "$HOME_PATH" "secondmate home" "$ID" "$SECONDMATE_REG" "$BACKEND" "$T"; then
    :
  else
    rc=$?
    handoff_wake_retire_stage_restore \
      || echo "error: receiver wake restoration failed; recovery state remains at $HANDOFF_WAKE_RETIRE_STAGE" >&2
    exit "$rc"
  fi
  handoff_wake_retire_stage_commit \
    || { echo "error: receiver wake cleanup failed; preserving the secondmate route for retry" >&2; exit 1; }
  if [ "$PENDING_REPLIES_DIR_PRESENT" -eq 1 ]; then
    pending_replies_cleanup_for_task "$STATE/pending-replies" "$PENDING_REPLIES_DIR_REAL" \
      || { echo "error: local pending-reply cleanup failed; preserving the secondmate route for retry" >&2; exit 1; }
  fi
  remove_secondmate_registry_entry "$ID" "$SECONDMATE_REG" || exit 1

  teardown_retire_volatile_state || exit 1
  if [ ! -e "$STATE" ] && [ ! -L "$STATE" ]; then
    :
  else
    fm_backlog_atomic_transition remove "$STATE/$ID.meta" "task record" "$STATE" || {
      fm_lock_release "$META_LOCK"
      META_LOCK_HELD=0
      echo "error: $ID's endpoint and local home are cleaned up, but its task record could not be removed ($FM_BACKLOG_TRANSITION_ERROR)" >&2
      exit 1
    }
  fi
  fm_lock_release "$META_LOCK"
  META_LOCK_HELD=0
  [ "$TEARDOWN_POOL_SLOT_LOST" != 0 ] || teardown_friction_outcome completed
  if [ -d "$STATE" ]; then
    "$SCRIPT_DIR/fm-home-summary-refresh.sh" --detach || true
  fi
  if [ "$TEARDOWN_POOL_SLOT_LOST" = 1 ]; then
    echo "teardown $ID finished its cleanup and removed its task record, but a returned pool slot did not come back clean (see the warning above); clear those paths so the pool can reuse the slot" >&2
    exit "$TEARDOWN_LOST_SLOT_EXIT"
  elif [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ]; then
    echo "teardown $ID complete (window ${T:-none}, worktree $WT, legacy record accepted without spawn_gen: endpoint $TEARDOWN_LEGACY_ENDPOINT, incarnation $TEARDOWN_META_SPAWN_GEN)"
  else
    echo "teardown $ID complete (window ${T:-none}, worktree $WT)"
  fi
  exit 0
fi

# ---------------------------------------------------------------------------
# Ordinary Ship / Scout Task Custody Path (delegated to bin/fm_copy_custody.py)
# ---------------------------------------------------------------------------
if [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ] && [ -n "$PROJ" ] && [ -d "$PROJ" ] && [ -n "$WT" ]; then
  _pre_slot_json=$(teardown_custody pool-slot-check --home "$FM_HOME" --project "$PROJ" --worktree "$WT" --task "$ID" --json 2>/dev/null) || true
  if [ -n "$_pre_slot_json" ] && PYTHONDONTWRITEBYTECODE=1 python3 -I -c '
import json, sys
d = json.loads(sys.stdin.read())
sys.exit(0 if (d.get("is_pool_slot") or d.get("enclosing_slot")) else 1)
' <<<"$_pre_slot_json" 2>/dev/null; then
    TREEHOUSE_SLOT_LOCK_REQUIRED=1
    TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$PROJ") || {
      echo "REFUSED: cannot resolve the shared Treehouse project lock for ${PROJ:-<missing>}; nothing was changed" >&2
      exit 1
    }
    teardown_acquire_project_lock || exit $?
    teardown_release_project_lock || exit $?
  fi
fi

if [ "$KIND" = scout ] && [ "$FORCE" != "--force" ]; then
  REPORT="$DATA/$ID/report.md"
  if [ ! -f "$REPORT" ] || [ -L "$REPORT" ] || [ ! -s "$REPORT" ]; then
    echo "REFUSED: scout task $ID has no report at $REPORT." >&2
    echo "The report is the work product. Have the crewmate write it, or use --force after explicit discard approval." >&2
    exit 1
  fi
  if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-captain-hold.sh" verify "$ID" >/dev/null; then
    echo "REFUSED: scout task $ID has not passed the captain-call completion gate." >&2
    echo "Inventory its report and any visual review through bin/fm-captain-hold.sh before teardown." >&2
    exit 1
  fi
fi

if [ "$FORCE" != "--force" ] \
  && [ -n "$PUBLIC_FOLLOWUP_STATE" ] \
  && [ "$PUBLIC_FOLLOWUP_RELAY_ACTIVE" = 1 ] \
  && fm_pf_has_registrations "$PUBLIC_FOLLOWUP_STATE"; then
  if ! PUBLIC_FOLLOWUP_BLOCKING=$(FM_HOME="$PUBLIC_FOLLOWUP_HOME" FM_STATE_OVERRIDE="$PUBLIC_FOLLOWUP_STATE" \
      "$SCRIPT_DIR/fm-public-followup.sh" guard-work "$PUBLIC_FOLLOWUP_WORK_HOME" "$ID" 2>/dev/null); then
    echo "REFUSED: task $ID still owes a public reply through the myfirstmate relay." >&2
    printf '%s\n' "$PUBLIC_FOLLOWUP_BLOCKING" >&2
    echo "Deliver it with bin/fm-public-followup.sh deliver <obligation-id>, waive it with bin/fm-tasks-axi.sh public-followup waive, or use --force after explicit discard approval." >&2
    exit 1
  fi
fi

if [ "$KIND" = ship ] && [ -n "$PR_URL" ] \
    && [ -n "$PUBLIC_FOLLOWUP_STATE" ] \
    && [ "${PUBLIC_FOLLOWUP_RELAY_ACTIVE:-0}" = 1 ] \
    && fm_pf_has_delivered_open_loops "$PUBLIC_FOLLOWUP_STATE"; then
  echo "warning: an open public loop with nothing owed is still recorded in the consent-holding home while cleaning up ship task $ID. Hand it on with bin/fm-public-followup.sh rechain or close it with retire --reason." >&2
fi

X_REQUEST=$(grep '^x_request=' "$META" 2>/dev/null | tail -1 | cut -d= -f2- || true)
if [ -n "$X_REQUEST" ]; then
  echo "warning: task $ID still carries an unreconciled Relay request link ($X_REQUEST) on its task record." >&2
fi

if ! teardown_entry_checks_common; then
  [ -z "$TEARDOWN_PREFLIGHT_ERROR" ] \
    || echo "REFUSED: $TEARDOWN_PREFLIGHT_ERROR; nothing was changed and every task record is retained. Fix what is named and re-run." >&2
  exit 1
fi
if ! teardown_run_dir_prepare; then
  [ -z "$TEARDOWN_PREFLIGHT_ERROR" ] \
    || echo "REFUSED: $TEARDOWN_PREFLIGHT_ERROR; nothing was changed and every task record is retained. Fix what is named and re-run." >&2
  exit 1
fi

TEARDOWN_PLAN_FILE="$TEARDOWN_RUN_DIR/custody-plan.json"
TEARDOWN_PREP_JSON="$TEARDOWN_RUN_DIR/prepare.json"
TEARDOWN_MC_JSON="$TEARDOWN_RUN_DIR/mark-closing.json"
TEARDOWN_REAP_JSON="$TEARDOWN_RUN_DIR/reap.json"
TEARDOWN_FIN_JSON="$TEARDOWN_RUN_DIR/finalize.json"

custody_common_args=(
  --home "$FM_HOME"
  --state-dir "$STATE"
  --data-dir "$DATA"
  --config-dir "$CONFIG"
  --task "$ID"
  --plan-file "$TEARDOWN_PLAN_FILE"
  --run-dir "$TEARDOWN_RUN_DIR"
  --actor "$(fm_lease_actor)"
)
[ -z "$TASK_TMP" ] || custody_common_args+=(--task-tmp "$TASK_TMP")
[ "$FORCE" != --force ] || custody_common_args+=(--force)
[ -z "$DROP_FILE" ] || custody_common_args+=(--drop-file "$DROP_FILE")
[ "${FM_IDLE_REAP_ADMISSION:-0}" != 1 ] || custody_common_args+=(--idle-reap-admission)

prep_rc=0
teardown_custody release-task "${custody_common_args[@]}" --stage prepare --result-file "$TEARDOWN_PREP_JSON" || prep_rc=$?
[ "$prep_rc" -eq 0 ] || exit "$prep_rc"

prep_fields=$(PYTHONDONTWRITEBYTECODE=1 python3 -I - "$TEARDOWN_PREP_JSON" "$TEARDOWN_PLAN_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f1, open(sys.argv[2], encoding="utf-8") as f2:
    res = json.load(f1)
    plan = json.load(f2)
vals = [
    str(res.get("route") or ""),
    str(res.get("returned_slot") or ""),
    str(res.get("enclosing_slot") or ""),
    str(res.get("bundle_stored") or ""),
    "1" if res.get("recorded_pr_only") else "0",
    "1" if (plan.get("foreign_copies") or plan.get("own_nested_copies")) else "0",
    "1" if plan.get("held_copies") else "0",
    str(res.get("other_owner") or ""),
    str(res.get("other_owner_home") or ""),
]
for v in vals:
    print(":" + v.replace("\r", " ").replace("\n", " "))
PY
)
{
  IFS= read -r PREP_ROUTE
  IFS= read -r PREP_RETURN_SLOT
  IFS= read -r PREP_ENCLOSING_SLOT
  IFS= read -r PREP_BUNDLE_STORED
  IFS= read -r TEARDOWN_RECORDED_PR_ONLY
  IFS= read -r PREP_HAS_NESTED_CLOSEOUT
  IFS= read -r PREP_HAS_HELD
  IFS= read -r PREP_OTHER_OWNER
  IFS= read -r PREP_OTHER_HOME
} <<EOF
$prep_fields
EOF
PREP_ROUTE=${PREP_ROUTE#:}
PREP_RETURN_SLOT=${PREP_RETURN_SLOT#:}
PREP_ENCLOSING_SLOT=${PREP_ENCLOSING_SLOT#:}
PREP_BUNDLE_STORED=${PREP_BUNDLE_STORED#:}
TEARDOWN_RECORDED_PR_ONLY=${TEARDOWN_RECORDED_PR_ONLY#:}
PREP_HAS_NESTED_CLOSEOUT=${PREP_HAS_NESTED_CLOSEOUT#:}
PREP_HAS_HELD=${PREP_HAS_HELD#:}
PREP_OTHER_OWNER=${PREP_OTHER_OWNER#:}
PREP_OTHER_HOME=${PREP_OTHER_HOME#:}

TEARDOWN_SLOT_REASSIGNED=0
[ "$PREP_ROUTE" != reassigned ] || TEARDOWN_SLOT_REASSIGNED=1

if [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ]; then
  case "$PREP_ROUTE" in
    exclusive|enclosed|held|shared) TREEHOUSE_SLOT_LOCK_REQUIRED=1 ;;
    *) [ -z "$PREP_RETURN_SLOT" ] || TREEHOUSE_SLOT_LOCK_REQUIRED=1 ;;
  esac
fi
if [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ]; then
  TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$PROJ") || {
    echo "REFUSED: cannot resolve the shared Treehouse project lock for ${PROJ:-<missing>}; nothing was changed" >&2
    exit 1
  }
fi

TEARDOWN_HERDR_SESSION=
TEARDOWN_HERDR_PANE=
if [ "$BACKEND" = herdr ]; then
  teardown_herdr_admit_meta "$META" "$ID" "$STATE" || exit 1
  fm_backend_herdr_parse_target "$T" || exit 1
  TEARDOWN_HERDR_SESSION=$FM_BACKEND_HERDR_SESSION
  TEARDOWN_HERDR_PANE=$FM_BACKEND_HERDR_PANE
fi
teardown_release_herdr_locks

TEARDOWN_BUNDLE_PROOF=$PREP_BUNDLE_STORED
if teardown_is_dropping; then
  TEARDOWN_DROPPING=1
fi
BACKLOG_CLOSED=0
BACKLOG_TRANSITION=$TEARDOWN_BACKLOG_TRANSITION
BACKLOG_TRANSITION_FLAGS=()
[ "$BACKLOG_TRANSITION" = close ] || BACKLOG_TRANSITION_FLAGS=(--retain)
BACKLOG_SKIP_REASON=
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  backlog_done_args || {
    echo "error: the pending backlog $BACKLOG_TRANSITION for $ID is not replayable; refusing destructive teardown" >&2
    exit 1
  }
  BACKLOG_CLOSE_MARKER=$(fm_backlog_close_marker_path "$STATE" "$ID") || exit 1
  if ! fm_backlog_close_marker_stage "$TEARDOWN_RUN_DIR/backlog-close" \
      "$ID" "$DATA" "$TEARDOWN_META_SPAWN_GEN" "$STATE" 0 \
      "${BACKLOG_TRANSITION_FLAGS[@]+"${BACKLOG_TRANSITION_FLAGS[@]}"}" \
      "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
    echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); retaining every durable task record" >&2
    exit 1
  fi
  BACKLOG_CLOSE_STAGE="$TEARDOWN_RUN_DIR/backlog-close"
else
  if [ "$CLEANUP_RECOVERY" = orca ]; then
    BACKLOG_SKIP_REASON="Orca cleanup recovery is not a launched backlog worker"
  else
    BACKLOG_SKIP_REASON=$TEARDOWN_BACKLOG_SKIP_REASON
  fi
fi

# Reserve slot & record durable close/held intent under project custody if needed
teardown_acquire_project_lock || exit $?
mc_args=("${custody_common_args[@]}" --stage mark-closing --result-file "$TEARDOWN_MC_JSON")
[ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] || mc_args+=(--project-lock-held)
mc_rc=0
teardown_custody release-task "${mc_args[@]}" || mc_rc=$?
[ "$mc_rc" -eq 0 ] || exit "$mc_rc"

mc_fields=$(PYTHONDONTWRITEBYTECODE=1 python3 -I - "$TEARDOWN_MC_JSON" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    res = json.load(f)
for v in (
    str(res.get("slot_custody") or ""),
    str(res.get("route") or ""),
    "1" if res.get("needs_reassigned_reproof") else "0",
):
    print(":" + v.replace("\r", " ").replace("\n", " "))
PY
)
{
  IFS= read -r MC_SLOT_CUSTODY
  IFS= read -r MC_ROUTE
  IFS= read -r MC_NEEDS_REPROOF
} <<EOF
$mc_fields
EOF
MC_SLOT_CUSTODY=${MC_SLOT_CUSTODY#:}
MC_ROUTE=${MC_ROUTE#:}
MC_NEEDS_REPROOF=${MC_NEEDS_REPROOF#:}
if [ "$MC_SLOT_CUSTODY" != project ]; then
  teardown_release_project_lock || exit 1
fi
if [ "$MC_NEEDS_REPROOF" = 1 ]; then
  prep_rc=0
  teardown_custody release-task "${custody_common_args[@]}" --stage prepare --result-file "$TEARDOWN_PREP_JSON" || prep_rc=$?
  [ "$prep_rc" -eq 0 ] || exit "$prep_rc"
  reprep_fields=$(PYTHONDONTWRITEBYTECODE=1 python3 -I - "$TEARDOWN_PREP_JSON" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    res = json.load(f)
for v in (
    str(res.get("route") or ""),
    "1" if res.get("recorded_pr_only") else "0",
):
    print(":" + v.replace("\r", " ").replace("\n", " "))
PY
  )
  {
    IFS= read -r PREP_ROUTE
    IFS= read -r TEARDOWN_RECORDED_PR_ONLY
  } <<EOF
$reprep_fields
EOF
  PREP_ROUTE=${PREP_ROUTE#:}
  TEARDOWN_RECORDED_PR_ONLY=${TEARDOWN_RECORDED_PR_ONLY#:}
  [ "$PREP_ROUTE" != reassigned ] || TEARDOWN_SLOT_REASSIGNED=1
  if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
    backlog_done_args || {
      echo "error: the pending backlog $BACKLOG_TRANSITION for $ID is not replayable; refusing destructive teardown" >&2
      exit 1
    }
    if ! fm_backlog_close_marker_stage "$TEARDOWN_RUN_DIR/backlog-close.reproof" \
        "$ID" "$DATA" "$TEARDOWN_META_SPAWN_GEN" "$STATE" 0 \
        "${BACKLOG_TRANSITION_FLAGS[@]+"${BACKLOG_TRANSITION_FLAGS[@]}"}" \
        "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
      echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); retaining every durable task record" >&2
      exit 1
    fi
    BACKLOG_CLOSE_STAGE="$TEARDOWN_RUN_DIR/backlog-close.reproof"
  fi
elif [ "$MC_ROUTE" = reassigned ]; then
  PREP_ROUTE=reassigned
  TEARDOWN_SLOT_REASSIGNED=1
fi

if [ "$FORCE" = "--force" ] && [ -n "$DROP_FILE" ]; then
  fm_backlog_drop_record "$DATA" "$ID" "$DROP_FILE" "$TEARDOWN_RUN_DIR" || {
    echo "REFUSED: cannot retain the captain's words for $ID; nothing was discarded." >&2
    exit 1
  }
fi

if ! fm_backlog_close_marker_clear "$STATE" "$ID"; then
  echo "error: the previous pending backlog $BACKLOG_TRANSITION for $ID could not be cleared ($FM_BACKLOG_TRANSITION_ERROR); refusing process cleanup" >&2
  exit 1
fi

reap_rc=0
teardown_custody release-task "${custody_common_args[@]}" --stage reap --result-file "$TEARDOWN_REAP_JSON" || reap_rc=$?
[ "$reap_rc" -eq 0 ] || exit "$reap_rc"

if [ "$KIND" = ship ] && [ "$PREP_ROUTE" != shared ] && [ "$PREP_ROUTE" != reassigned ] \
   && [ "$PREP_ROUTE" != keep ] && [ "$PREP_ROUTE" != none ] && [ -e "$CONFIG/pipeline-spend" ]; then
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-pipeline-spend.sh" record "$ID" >/dev/null \
    || echo "warning: could not record $ID's no-mistakes pipeline spend; cleanup continues" >&2
fi

if ! teardown_docker_stacks "$ID" "$META" "$STATE" "$TEARDOWN_SLOT_REASSIGNED"; then
  echo "error: stopping this cleanup without removing the task's records, so the Docker objects still named for $ID can be reconciled and a rerun can retry." >&2
  exit 1
fi

if [ "$BACKEND" = herdr ]; then
  teardown_herdr_reacquire_meta "$META" "$ID" "$STATE" || {
    echo "error: teardown stopped before pane mutation; owned task processes may already have stopped, but no pending backlog transition was published" >&2
    exit 1
  }
fi

if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  teardown_legacy_stamp_apply_and_publish || exit 1
fi

# The custody finalize deletes the task branch (the checked-out one and the recorded one).
# Deleting the last loose ref under the ship-branch prefix makes git remove
# the empty folder a confined worker's next commit cannot create, so note the
# names before finalize and restore the folders right after it, whatever it returned.
TEARDOWN_REF_BRANCH_RECORDED=$(meta_value "$META" branch)
[ -n "$TEARDOWN_REF_BRANCH_RECORDED" ] || [ "$KIND" != ship ] || TEARDOWN_REF_BRANCH_RECORDED="fm/$ID"
TEARDOWN_REF_BRANCH_CHECKED=
[ ! -d "$WT" ] || TEARDOWN_REF_BRANCH_CHECKED=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null) || TEARDOWN_REF_BRANCH_CHECKED=
[ "$TEARDOWN_REF_BRANCH_CHECKED" != HEAD ] || TEARDOWN_REF_BRANCH_CHECKED=
teardown_restore_branch_ref_dirs() {
  [ -n "$PROJ" ] && [ -d "$PROJ" ] || return 0
  fm_restore_branch_ref_dirs "$PROJ" "$(basename "$PROJ")" "$TEARDOWN_REF_BRANCH_RECORDED" >/dev/null 2>&1 || true
  [ -z "$TEARDOWN_REF_BRANCH_CHECKED" ] || [ "$TEARDOWN_REF_BRANCH_CHECKED" = "$TEARDOWN_REF_BRANCH_RECORDED" ] \
    || fm_restore_branch_ref_dirs "$PROJ" "$(basename "$PROJ")" "$TEARDOWN_REF_BRANCH_CHECKED" >/dev/null 2>&1 || true
}

teardown_fin_is_lost_slot() {
  [ -s "$TEARDOWN_FIN_JSON" ] && PYTHONDONTWRITEBYTECODE=1 python3 -I - "$TEARDOWN_FIN_JSON" <<'PY' >/dev/null 2>&1
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    d = json.load(f)
sys.exit(0 if isinstance(d, dict) and d.get("lost_slot") is True else 1)
PY
}

if [ "$BACKEND" = orca ]; then
  fin_args=("${custody_common_args[@]}" --stage finalize --skip-skipped-copies --result-file "$TEARDOWN_FIN_JSON")
  fin_rc=0
  teardown_custody release-task "${fin_args[@]}" || fin_rc=$?
  teardown_restore_branch_ref_dirs
  if [ "$fin_rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
    if teardown_fin_is_lost_slot; then
      TEARDOWN_POOL_SLOT_LOST=1
    else
      exit 1
    fi
  elif [ "$fin_rc" -ne 0 ]; then
    exit "$fin_rc"
  fi
  if [ -n "$T_ORCA" ]; then
    fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" \
      || { endpoint_close_refusal "$ID" "$BACKEND" "$T" 0; exit 1; }
  fi
  if [ "$PREP_ROUTE" = orca ] && [ -d "$WT" ]; then
    fm_backend_remove_worktree "$BACKEND" "$ORCA_WORKTREE_ID" || exit 1
  fi
else
  teardown_close_herdr_or_generic_endpoint || exit 1
fi

REPORT_RC=0
teardown_nm_beat_start
FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
  "$SCRIPT_DIR/fm-inactive-reconcile.sh" report "$ID" ${FORCE:+"$FORCE"} || REPORT_RC=$?
teardown_nm_beat_stop
if [ "$REPORT_RC" -eq "$FM_PROJECT_LOCK_BUSY_EXIT" ]; then
  echo "UNKNOWN: the no-mistakes daemon went silent, so whether $ID's final outcome is accepted is unknown; every durable task record is kept, retry teardown." >&2
  exit "$FM_PROJECT_LOCK_BUSY_EXIT"
elif [ "$REPORT_RC" -ne 0 ]; then
  echo "error: $ID's final outcome has not reached the parent channel; retaining every durable task record so a rerun can retry the delivery" >&2
  exit 1
fi

teardown_retire_volatile_state || exit 1

if [ "$BACKEND" != orca ]; then
  if [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ] && [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] \
     && { [ "$PREP_HAS_NESTED_CLOSEOUT" != 1 ] || [ "$MC_SLOT_CUSTODY" = project ]; }; then
    teardown_acquire_project_lock wait || exit $?
  fi
  fin_args=("${custody_common_args[@]}" --stage finalize --skip-skipped-copies --result-file "$TEARDOWN_FIN_JSON")
  [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] || fin_args+=(--project-lock-held)
  fin_rc=0
  teardown_custody release-task "${fin_args[@]}" || fin_rc=$?
  teardown_restore_branch_ref_dirs
  if [ "$fin_rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
    if teardown_fin_is_lost_slot; then
      TEARDOWN_POOL_SLOT_LOST=1
    else
      exit 1
    fi
  elif [ "$fin_rc" -ne 0 ]; then
    exit "$fin_rc"
  fi
fi

FIN_ROUTE=
FIN_BUNDLE_STORED=
FIN_HELD_SLOT=
FIN_ENCLOSING_SLOT=
FIN_OTHER_OWNER=
FIN_OTHER_HOME=
FIN_PEER_IDS_SPACED=
FIN_FIRST_RETAINED=
FIN_FIRST_RETAINED_RECEIPT=
FIN_RETAINED_COPIES=()
FIN_PRIOR_COPIES_LEFT=()
FIN_HELD_NOTICES=()

if [ -f "$TEARDOWN_FIN_JSON" ]; then
  fin_meta=$(PYTHONDONTWRITEBYTECODE=1 python3 -I - "$TEARDOWN_FIN_JSON" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    d = json.load(f)
ret = d.get("retained_receipts") or []
first_ret = ret[0][0] if ret else ""
first_rec = ret[0][1] if ret and len(ret[0]) > 1 else ""
vals = [
    str(d.get("route") or ""),
    str(d.get("bundle_stored") or ""),
    str(d.get("held_slot") or ""),
    str(d.get("enclosing_slot") or ""),
    str(d.get("other_owner") or ""),
    str(d.get("other_owner_home") or ""),
    " ".join(str(x) for x in (d.get("peer_ids") or [])),
    str(first_ret),
    str(first_rec),
]
for v in vals:
    print(":" + v.replace("\r", " ").replace("\n", " "))
for key in ("held_notices", "retained_copies", "prior_copies_left"):
    items = [sub for ln in (d.get(key) or []) for sub in str(ln).splitlines() if sub]
    print(len(items))
    for sub in items:
        print(":" + sub)
PY
)
  {
    IFS= read -r FIN_ROUTE
    IFS= read -r FIN_BUNDLE_STORED
    IFS= read -r FIN_HELD_SLOT
    IFS= read -r FIN_ENCLOSING_SLOT
    IFS= read -r FIN_OTHER_OWNER
    IFS= read -r FIN_OTHER_HOME
    IFS= read -r FIN_PEER_IDS_SPACED
    IFS= read -r FIN_FIRST_RETAINED
    IFS= read -r FIN_FIRST_RETAINED_RECEIPT
    IFS= read -r _fin_cnt || _fin_cnt=0
    while [ "${_fin_cnt:-0}" -gt 0 ]; do
      IFS= read -r _ln || break
      FIN_HELD_NOTICES+=("${_ln#:}")
      _fin_cnt=$((_fin_cnt - 1))
    done
    IFS= read -r _fin_cnt || _fin_cnt=0
    while [ "${_fin_cnt:-0}" -gt 0 ]; do
      IFS= read -r _ln || break
      FIN_RETAINED_COPIES+=("${_ln#:}")
      _fin_cnt=$((_fin_cnt - 1))
    done
    IFS= read -r _fin_cnt || _fin_cnt=0
    while [ "${_fin_cnt:-0}" -gt 0 ]; do
      IFS= read -r _ln || break
      FIN_PRIOR_COPIES_LEFT+=("${_ln#:}")
      _fin_cnt=$((_fin_cnt - 1))
    done
  } <<EOF
$fin_meta
EOF
  FIN_ROUTE=${FIN_ROUTE#:}
  FIN_BUNDLE_STORED=${FIN_BUNDLE_STORED#:}
  FIN_HELD_SLOT=${FIN_HELD_SLOT#:}
  FIN_ENCLOSING_SLOT=${FIN_ENCLOSING_SLOT#:}
  FIN_OTHER_OWNER=${FIN_OTHER_OWNER#:}
  FIN_OTHER_HOME=${FIN_OTHER_HOME#:}
  FIN_PEER_IDS_SPACED=${FIN_PEER_IDS_SPACED#:}
  FIN_FIRST_RETAINED=${FIN_FIRST_RETAINED#:}
  FIN_FIRST_RETAINED_RECEIPT=${FIN_FIRST_RETAINED_RECEIPT#:}
fi

if [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ]; then
  fm_backlog_atomic_transition remove "$META" "task record" "$STATE" || exit 1
  TEARDOWN_META_REMOVED=1
  teardown_release_project_lock || exit 1
fi

for _ln in "${FIN_HELD_NOTICES[@]+"${FIN_HELD_NOTICES[@]}"}"; do
  printf '%s\n' "$_ln"
done

if [ -n "$FIN_BUNDLE_STORED" ] && [ "$FIN_BUNDLE_STORED" != "$TEARDOWN_BUNDLE_PROOF" ]; then
  TEARDOWN_BUNDLE_PROOF=$FIN_BUNDLE_STORED
  backlog_done_args || true
fi

TEARDOWN_CLOSE_META=$META
[ "$TEARDOWN_META_REMOVED" != 1 ] || TEARDOWN_CLOSE_META=
if [ "$BACKLOG_CLOSED" = 1 ]; then
  if ! fm_backlog_atomic_transition "$BACKLOG_TRANSITION" "$TEARDOWN_CLOSE_META" "$BACKLOG_CLOSE_MARKER" \
      "$DATA" "$ID" "$STATE" "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
    fm_lock_release "$META_LOCK"
    META_LOCK_HELD=0
    if [ "$BACKLOG_TRANSITION" = retain ]; then
      echo "error: $ID's endpoint and local copy are cleaned up, but its captain-held backlog item could not be returned to Queued atomically ($FM_BACKLOG_TRANSITION_ERROR); the pending retention is recorded and the next session start retries it" >&2
    else
      echo "error: $ID's endpoint and local copy are cleaned up, but its backlog item could not be closed atomically ($FM_BACKLOG_TRANSITION_ERROR); the pending close is recorded and the next session start retries it" >&2
    fi
    exit 1
  fi
elif [ "$TEARDOWN_META_REMOVED" != 1 ]; then
  if ! fm_backlog_atomic_transition remove "$STATE/$ID.meta" "task record" "$STATE"; then
    fm_lock_release "$META_LOCK"
    META_LOCK_HELD=0
    echo "error: $ID's endpoint and local copy are cleaned up, but its task record could not be removed ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
fi

if [ "${#FIN_RETAINED_COPIES[@]}" -gt 0 ]; then
  mrc_args=(mark-retained-closed --data-dir "$DATA" --task "$ID")
  for _ln in "${FIN_RETAINED_COPIES[@]}"; do
    mrc_args+=(--retained "$_ln")
  done
  teardown_custody "${mrc_args[@]}" || true
fi

fm_lock_release "$META_LOCK"
META_LOCK_HELD=0

if [ "$BACKLOG_CLOSED" = 1 ] && [ "$BACKLOG_TRANSITION" = close ]; then
  fm_backlog_ledger_closed "$STATE" "$CONFIG" "$ID" "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"
fi

[ "$TEARDOWN_POOL_SLOT_LOST" != 0 ] || teardown_friction_outcome completed

case "${FIN_ROUTE:-$PREP_ROUTE}" in
  exclusive|enclosed|worktree|orca|held|peer)
    if [ "$KIND" != scout ] && [ "$MODE" != local-only ] && [ -n "$PROJ" ]; then
      "$FM_ROOT/bin/fm-fleet-sync.sh" "$PROJ" || true
    fi
    ;;
esac

if [ -d "$STATE" ]; then
  "$SCRIPT_DIR/fm-home-summary-refresh.sh" --detach || true
fi

if [ "$TEARDOWN_POOL_SLOT_LOST" = 1 ]; then
  echo "teardown $ID finished its cleanup and removed its task record, but a returned pool slot did not come back clean (see the warning above); clear those paths so the pool can reuse the slot" >&2
elif [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ]; then
  echo "teardown $ID complete (window ${T:-none}, worktree $WT, legacy record accepted without spawn_gen: endpoint $TEARDOWN_LEGACY_ENDPOINT, incarnation $TEARDOWN_META_SPAWN_GEN)"
elif [ "${FIN_ROUTE:-$PREP_ROUTE}" = shared ]; then
  echo "teardown $ID complete (window ${T:-none}; shared pool slot ${PREP_RETURN_SLOT:-$WT} and every copy inside it left untouched; only this task's own slot claim, if present, released)"
elif [ "${FIN_ROUTE:-$PREP_ROUTE}" = held ] && [ -n "$FIN_FIRST_RETAINED" ]; then
  echo "teardown $ID complete (window ${T:-none}; the task's own work is landed and its record is closed, but own nested copy $FIN_FIRST_RETAINED was kept by Vernant's closeout driver and stays untouched in pool slot $FIN_HELD_SLOT, reserved under a durable lease and unreturned; retained record: $FIN_FIRST_RETAINED_RECEIPT)"
elif [ "${FIN_ROUTE:-$PREP_ROUTE}" = held ]; then
  echo "teardown $ID complete (window ${T:-none}; the task's own work is landed and its record is closed, but pool slot $FIN_HELD_SLOT is reserved under a durable lease and unreturned, with every foreign copy in it exactly as it was)"
elif [ "${FIN_ROUTE:-$PREP_ROUTE}" = peer ]; then
  echo "teardown $ID complete (window ${T:-none}; nested reassociated worktree $WT removed; pool slot ${FIN_ENCLOSING_SLOT:-$PREP_ENCLOSING_SLOT} left in place, since task ${FIN_PEER_IDS_SPACED} still works in it)"
elif [ "${FIN_ROUTE:-$PREP_ROUTE}" = enclosed ]; then
  echo "teardown $ID complete (window ${T:-none}; nested reassociated worktree $WT removed and its pool slot ${FIN_ENCLOSING_SLOT:-$PREP_ENCLOSING_SLOT} returned)"
elif [ "${FIN_ROUTE:-$PREP_ROUTE}" = keep ] && [ -n "${FIN_ENCLOSING_SLOT:-$PREP_ENCLOSING_SLOT}" ] && [ ! -d "$WT" ]; then
  echo "teardown $ID complete (window ${T:-none}; nested reassociated worktree $WT was already removed by an earlier teardown, and its pool slot ${FIN_ENCLOSING_SLOT:-$PREP_ENCLOSING_SLOT} is no longer this task's, so it was left alone)"
elif [ "${FIN_ROUTE:-$PREP_ROUTE}" = keep ]; then
  echo "teardown $ID complete (window ${T:-none}; reassociated worktree $WT left in place, since it is not a pool slot)"
elif [ "${FIN_ROUTE:-$PREP_ROUTE}" = reassigned ]; then
  echo "teardown $ID complete (window ${T:-none}; pool slot $WT left to task ${FIN_OTHER_OWNER:-$PREP_OTHER_OWNER}${FIN_OTHER_HOME:+ (home $FIN_OTHER_HOME)}, which it was reassigned to)"
else
  echo "teardown $ID complete (window ${T:-none}, worktree $WT)"
fi

for _cp in "${FIN_PRIOR_COPIES_LEFT[@]+"${FIN_PRIOR_COPIES_LEFT[@]}"}"; do
  echo "notice: $ID's prior copy $_cp (from a reassociation) was left untouched; return or remove it only after confirming its contents are landed or unwanted"
done

cleanup_sk_args=(cleanup-skipped-copies --home "$FM_HOME" --data-dir "$DATA" --task "$ID")
[ -z "$PROJ" ] || cleanup_sk_args+=(--project "$PROJ")
teardown_custody "${cleanup_sk_args[@]}" || true

backlog_refresh_reminder
[ "$TEARDOWN_POOL_SLOT_LOST" = 0 ] || exit "$TEARDOWN_LOST_SLOT_EXIT"
