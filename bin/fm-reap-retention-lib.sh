#!/usr/bin/env bash
# shellcheck disable=SC2034 # Episode outputs are read by the two reaper callers.
# Shared retry accounting for merge-prune and copy-sweep; never a removal proof.
# Stop at the earlier of 24 failed attempts or 24 hours after first refusal.
# The old 24-attempt wake threshold let six-hour retained retries last 5.75 days
# (the reported incident reached 56 attempts); Main 1817 adopted the age cap.
# Changed inputs get a fresh assessment, not a later clock. Exhaustion ends
# reap retries, not custody;
# failed wake publication retries separately. Every existing reap proof still
# runs before any eventual removal.
# Local copy metadata, Git custody/refs, task records, pool state and process
# occupancy form the input signature. A changed signature starts a fresh count.
# This is change detection, never evidence that work is landed or disposable.
# An unreadable signature cannot reopen an exhausted episode. Notification
# failure retries publication only, not teardown, preservation or the driver.
# To explicitly retry, the owner removes the named episode record; merge-prune
# run <id> --now also reopens an exhausted episode, retaining all reap proofs.
# Callers serialize records with their existing sweep/task locks.

FM_REAP_RETENTION_LIMIT=24
# measured: owner policy calibration Main 1817 s3, 2026-11-07; not a command timeout.
FM_REAP_RETENTION_MAX_AGE=86400
FM_REAP_RETENTION_DIR="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"

fm_reap_retention_copy_identity() {  # <copy>: stable across writes, different for a replacement directory
  if [ "${_FM_UNAME:-}" = Darwin ]; then
    /usr/bin/stat -L -f '%d:%i:%B' "$1" 2>/dev/null
  else
    stat -L -c '%d:%i:%W' "$1" 2>/dev/null
  fi
}

fm_reap_retention_begin() {  # <scope> <task> <copy> <process-occupancy> [input-path ...]
  local scope=$1 task=$2 copy=$3 occupancy=$4 key line signature='' old='' attempts=0 sent=0 reason='' old_identity='' old_task='' identity output_log='' observation_failed=0
  shift 4
  if [ -d "$copy" ]; then
    copy=$(cd -- "$copy" && pwd -P) || return 1
  fi
  key=$copy
  case "$copy" in ''|-) key="task:$task" ;; esac
  key=$(printf '%s' "$key" | shasum -a 256) || return 1
  key=${key%% *}
  REAP_RECORD="$STATE/reap-retention/$scope/$key"
  REAP_SCOPE=$scope REAP_TASK=$task REAP_COPY=$copy
  REAP_CHANGED=0 REAP_NEW_COPY=0 REAP_ATTEMPTS=0 REAP_SENT=0 REAP_REASON='' REAP_SIGNATURE='' REAP_EPISODE=''
  REAP_FIRST_AT=0 REAP_AGE_UNKNOWN=0 REAP_IDENTITY='' REAP_ATTEMPTS_UNKNOWN=0 REAP_CUSTODY_REASON='' REAP_OBSERVATION_FAILED=0
  REAP_TASK_CHANGED=0
  if [ -f "$REAP_RECORD" ] && [ ! -L "$REAP_RECORD" ]; then
    while IFS= read -r line; do
      case "$line" in
        signature=*) old=${line#signature=} ;;
        attempts=*) attempts=${line#attempts=} ;;
        sent=*) sent=${line#sent=} ;;
        episode=*) REAP_EPISODE=${line#episode=} ;;
        first_refused_at=*) REAP_FIRST_AT=${line#first_refused_at=} ;;
        age_unknown=*) REAP_AGE_UNKNOWN=${line#age_unknown=} ;;
        identity=*) old_identity=${line#identity=} ;;
        task=*) old_task=${line#task=} ;;
        attempts_unknown=*) REAP_ATTEMPTS_UNKNOWN=${line#attempts_unknown=} ;;
        custody_reason=*) REAP_CUSTODY_REASON=${line#custody_reason=} ;;
        observation_failed=*) observation_failed=${line#observation_failed=} ;;
        reason=*) reason=${line#reason=} ;;
      esac
    done < "$REAP_RECORD"
  fi
  case "$attempts" in ''|*[!0-9]*) attempts=$FM_REAP_RETENTION_LIMIT ;; esac
  case "$sent" in 0|1) ;; *) sent=0 ;; esac
  case "$REAP_FIRST_AT" in ''|*[!0-9]*) REAP_FIRST_AT=0 REAP_AGE_UNKNOWN=1 ;; esac
  case "$REAP_AGE_UNKNOWN" in 0|1) ;; *) REAP_AGE_UNKNOWN=1 ;; esac
  case "$REAP_ATTEMPTS_UNKNOWN" in 0|1) ;; *) REAP_ATTEMPTS_UNKNOWN=1 ;; esac
  identity=$(fm_reap_retention_copy_identity "$copy") || identity=
  if [ "$task" = unrecorded ] && [ -n "$old_task" ] && [ "$old_task" != unrecorded ] \
    && [ -n "$identity" ] && [ "$identity" = "$old_identity" ]; then
    case "$old_task" in
      *[!a-zA-Z0-9._-]*) ;;
      *) task=$old_task REAP_TASK=$old_task ;;
    esac
  fi
  [ -z "$old_task" ] || [ "$task" = unrecorded ] || [ "$task" = "$old_task" ] || REAP_TASK_CHANGED=1
  case "$scope" in
    merge-prune) output_log="${DATA:-$FM_HOME/data}/$task/merge-prune.log" ;;
    copy-sweep) output_log="${DATA_DIR:-$FM_HOME/data}/copy-sweep.log" ;;
  esac
  # A caller whose process probe failed passes "unobserved": no signature.
  # A caller that defers observation passes "deferred": the stored one stands.
  case "$occupancy" in
    deferred) REAP_OBSERVATION_FAILED=$observation_failed ;;
    unobserved) REAP_OBSERVATION_FAILED=1 ;;
    *)
      signature=$(python3 "$FM_REAP_RETENTION_DIR/fm-reap-retention-inputs.py" "$copy" "$occupancy" "$task" "$scope" "$STATE" "$output_log" "$@") || signature=
      [ -n "$signature" ] || REAP_OBSERVATION_FAILED=1
      ;;
  esac
  if [ -n "$signature" ] && { [ "$signature" != "$old" ] || [ "$observation_failed" = 1 ]; } \
    && { [ -n "$old" ] || [ "$observation_failed" = 1 ]; }; then
    attempts=0 sent=0 reason='' REAP_CHANGED=1 REAP_EPISODE='' REAP_ATTEMPTS_UNKNOWN=0 REAP_CUSTODY_REASON=''
  fi
  if [ -n "$old_identity" ] && [ -n "$identity" ] && [ "$identity" != "$old_identity" ]; then
    attempts=0 sent=0 reason='' REAP_CHANGED=1 REAP_NEW_COPY=1 REAP_EPISODE='' REAP_ATTEMPTS_UNKNOWN=0 REAP_CUSTODY_REASON=''
    REAP_FIRST_AT=0 REAP_AGE_UNKNOWN=0
  fi
  REAP_IDENTITY=${identity:-$old_identity}
  REAP_SIGNATURE=${signature:-$old}
  REAP_ATTEMPTS=$attempts REAP_SENT=$sent REAP_REASON=$reason
  if [ "$REAP_TASK" != unrecorded ] && [ -z "$REAP_CUSTODY_REASON" ]; then
    REAP_CUSTODY_REASON=recorded
  fi
  # Unavailability itself cannot reopen a stopped copy. Remember it even when
  # sent=1, so successful repair is observable if all original bytes match.
  # A record enrolled before any observation takes its first one as its baseline.
  if { { [ "$REAP_OBSERVATION_FAILED" = 1 ] && [ "$observation_failed" != 1 ]; } \
    || { [ -z "$old" ] && [ -n "$signature" ] && [ "$observation_failed" != 1 ]; }; } \
    && [ -f "$REAP_RECORD" ] && [ ! -L "$REAP_RECORD" ]; then
    fm_reap_retention_save || return 1
  fi
}

fm_reap_retention_save() {
  local tmp
  REAP_REASON=${REAP_REASON//$'\n'/ }
  REAP_REASON=${REAP_REASON//$'\r'/ }
  REAP_CUSTODY_REASON=${REAP_CUSTODY_REASON//$'\n'/ }
  REAP_CUSTODY_REASON=${REAP_CUSTODY_REASON//$'\r'/ }
  mkdir -p "${REAP_RECORD%/*}" || return 1
  tmp=$(mktemp "${REAP_RECORD%/*}/.episode.XXXXXX") || return 1
  [ -n "$REAP_EPISODE" ] || REAP_EPISODE=${tmp##*/}
  if printf 'signature=%s\nattempts=%s\nsent=%s\nepisode=%s\nfirst_refused_at=%s\nage_unknown=%s\nidentity=%s\ntask=%s\ncopy=%s\nattempts_unknown=%s\ncustody_reason=%s\nobservation_failed=%s\nreason=%s\n' \
    "$REAP_SIGNATURE" "$REAP_ATTEMPTS" "$REAP_SENT" "$REAP_EPISODE" "$REAP_FIRST_AT" "$REAP_AGE_UNKNOWN" "$REAP_IDENTITY" "$REAP_TASK" "$REAP_COPY" "$REAP_ATTEMPTS_UNKNOWN" "$REAP_CUSTODY_REASON" "$REAP_OBSERVATION_FAILED" "$REAP_REASON" > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$REAP_RECORD"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

fm_reap_retention_receipt() {  # <root-home>: one bounded receipt per source copy record
  local key
  key=$(printf '%s' "$REAP_RECORD" | shasum -a 256) || return 1
  printf '%s/state/reap-retention-delivery/%s\n' "$1" "${key%% *}"
}

fm_reap_retention_published_row() {  # <receipt> <event-key> <clean-payload>
  local row
  row=$(FM_REAP_MATCH_KEY=$2 FM_REAP_MATCH_PAYLOAD=$3 awk -F '\t' '
    NF == 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 == "check" \
      && $4 == ENVIRON["FM_REAP_MATCH_KEY"] && $5 == ENVIRON["FM_REAP_MATCH_PAYLOAD"] { print; exit }
  ' "$1") || return 2
  [ -n "$row" ] || return 1
  printf '%s' "$row"
}

fm_reap_retention_publish_locked() {  # <receipt> <event-key> <payload>; queue lock held
  local receipt=$1 key=$2 payload=$3 clean row='' rc=1 tmp
  [ ! -L "$receipt" ] && { [ ! -e "$receipt" ] || [ -f "$receipt" ]; } || return 1
  clean=$(printf '%s' "$payload" | fm_wake_clean_field) || return 1
  if [ -f "$receipt" ]; then
    rc=0
    row=$(fm_reap_retention_published_row "$receipt" "$key" "$clean") || rc=$?
  fi
  case "$rc" in
    0) ;;  # An earlier append succeeded, even if sent-state persistence failed.
    1)
      [ ! -L "$FM_WAKE_QUEUE" ] && { [ ! -e "$FM_WAKE_QUEUE" ] || [ -f "$FM_WAKE_QUEUE" ]; } || return 1
      (umask 077; : >> "$FM_WAKE_QUEUE") || return 1
      mkdir -p "${receipt%/*}" || return 1
      tmp=$(mktemp "${receipt}.XXXXXX") || return 1
      rm -f -- "$tmp" || return 1
      # Link BEFORE append, while the drain is excluded. If this process dies
      # after append, the receipt keeps that queue inode even after the real
      # drain atomically replaces it (fm-wake-drain.sh). Before-append death
      # leaves no matching row and is safe to publish on the next invocation.
      if ! ln "$FM_WAKE_QUEUE" "$tmp" || ! mv -f -- "$tmp" "$receipt"; then
        rm -f -- "$tmp"
        return 1
      fi
      fm_wake_append_locked check "$key" "$payload" || true
      row=$(fm_reap_retention_published_row "$receipt" "$key" "$clean") || return 1
      ;;
    *) return 1 ;;  # Unreadable publication evidence is not proof of absence.
  esac
  # Compact to our single row with atomic replacement. On failure the hard link
  # remains valid; no full queue is copied and future episodes reuse this path.
  if tmp=$(mktemp "${receipt}.XXXXXX"); then
    if ! { printf '%s\n' "$row" > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$receipt"; }; then
      rm -f -- "$tmp"
    fi
  fi
  REAP_SENT=1
  fm_reap_retention_save
}

fm_reap_retention_forget() {
  local root receipt enrollment="$STATE/reap-retention-enrollment/$REAP_SCOPE/${REAP_RECORD##*/}"
  if root=$(fm_firstmate_root_home "$FM_HOME") && receipt=$(fm_reap_retention_receipt "$root") \
    && { [ -e "$receipt" ] || [ -L "$receipt" ]; }; then
    local STATE="$root/state" FM_WAKE_QUEUE="$root/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$root/state/.wake-queue.lock"
    if fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"; then
      rm -f -- "$receipt"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK" || true
    fi
  fi
  rm -f -- "$enrollment" "$REAP_RECORD"
}

fm_reap_retention_forget_task() {  # <scope> <task>: the task ended, so its episodes end with it
  local record
  for record in "$STATE/reap-retention/$1"/*; do
    [ -f "$record" ] && [ ! -L "$record" ] || continue
    grep -Fxq -- "task=$2" "$record" || continue
    REAP_SCOPE=$1 REAP_RECORD=$record
    fm_reap_retention_forget
  done
}

fm_reap_retention_root_wake() {  # <event-key> <detail>: one check event in root Main's queue
  local root
  root=$(fm_firstmate_root_home "$FM_HOME") || return 1
  local STATE="$root/state" FM_WAKE_QUEUE="$root/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$root/state/.wake-queue.lock"
  fm_wake_append check "$1" "check: pool health owner=Main home=$root $2"
}

fm_reap_retention_notify() {
  local root step receipt key rc=0
  [ "$REAP_SENT" = 0 ] || return 0
  [ -n "$REAP_EPISODE" ] && grep -Fxq "episode=$REAP_EPISODE" "$REAP_RECORD" || return 1
  root=$(fm_firstmate_root_home "$FM_HOME") || return 1
  # Parse the producer's class and anchored cause, never words occurring in a
  # payload name or diagnostic detail. Keep the original proof in the event.
  local proof=${REAP_REASON//"$REAP_COPY"/'<copy>'} class='' cause=''
  proof=${proof#REFUSED: }
  case "$proof" in
    "HELD-DIRTY: "*|"HELD-UNPUSHED: "*|"HELD-LOCKED: "*|"HELD-LIVE-TASK: "*|"WAITING: "*|"ORPHAN-NO-RECORD: "*)
      class=${proof%%:*}; proof=${proof#*: } ;;
  esac
  case "$proof" in
    [0-9]*" uncommitted or untracked path(s), first: "*|"<copy> has changed or untracked files ("*|"<copy> holds "[0-9]*" stash entries of its own work"|"<copy> holds an ignored file that is neither scratch nor on the preserve list: "*|"it holds ignored files that exist nowhere else: "*|"content changing:"*) cause=work ;;
    "the ship deliverable is not landed;"*|"<copy> has commits that are not in the merged pull request:"*|"<copy> has "[0-9]*" commit(s) on no remote"|[0-9]*" commit(s) are on no remote "*) cause=landing ;;
    "cannot "*|"git status failed in "*|"git stash list failed in "*|"process check of "*|"its HEAD cannot be resolved"|"its HEAD cannot be compared with the remotes"|"its lock state cannot be read"|"its previous driver disposition cannot be checked"|"its ignored files cannot be listed,"*|"its registered nested copies cannot be listed,"*|"its preservable ignored content cannot be read"|"the process scan failed,"*|"the active task records of "*|"it is not a readable git worktree root"|"the pool slot's owner claim cannot be read"|"the lease of the pool slot "*) cause='read' ;;
    "automatic reap ineligible:"*|"process(es) inside "*|"process "[0-9]*" is running inside it"|"task "*"'s active record names it as its "*|"the worker session is not confirmed stopped,"*|"the idle shell "*) cause=process ;;
    "worktree lock:"*|"driver retained this copy:"*|"Vernant's closeout driver did not release "*|"another supervision actor holds the task lease"|"another operation holds or is queued for the task's project lock"|"another lifecycle action is already running for task "*|"the pool slot is claimed for task "*|"the pool slot was reassigned to task "*|"the pool slot "*" is still leased in Treehouse state"|"another registered copy is inside it: "*) cause=custody ;;
    '<copy>/'*) cause=nested ;;
  esac
  if [ -z "$cause" ]; then
    case "$class" in
      HELD-DIRTY|WAITING) cause=work ;;
      HELD-UNPUSHED) cause=landing ;;
      HELD-LOCKED) cause=custody ;;
      HELD-LIVE-TASK) cause=process ;;
    esac
  fi
  case "$cause" in
    landing) step="Land the reported work or establish its existing remote/default-branch containment through the normal owner workflow" ;;
    read) step="Restore readability of the reported proof input/tool and rerun its read successfully; a failed read must never be treated as absence" ;;
    process) step="Finish or explicitly close the owning task/process named by the proof; a held task must be reconciled by its owner" ;;
    work) step="Preserve or commit the named local work and clear the reported dirty/unique-payload proof without discarding it" ;;
    custody) step="Have the lock/lease or closeout-driver owner reconcile the exact reported disposition through its supported release route" ;;
    nested) step="Preserve or commit the named nested path's work and have its task/copy owner reconcile the reported child proof through supported closeout; land unlanded work or restore unreadable inputs when that is the reported refusal" ;;
    *) step="Investigate and resolve the exact reported refusal through the task or copy owner's supported closeout workflow" ;;
  esac
  step="$step; rerun the same reaper with every proof intact. Remove $REAP_RECORD to request a fresh proof attempt."
  # Override the wake library's already-resolved paths, not merely FM_HOME:
  # a secondmate's escalation belongs to root Main, not its own unattended queue.
  local STATE="$root/state" FM_WAKE_QUEUE="$root/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$root/state/.wake-queue.lock"
  receipt=$(fm_reap_retention_receipt "$root") || return 1
  key="reap-retention:$REAP_SCOPE:$REAP_TASK:${REAP_RECORD##*/}:$REAP_EPISODE"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  fm_reap_retention_publish_locked "$receipt" "$key" \
    "check: pool health owner=Main home=$root task=$REAP_TASK copy=$REAP_COPY attempts=$REAP_ATTEMPTS first_refused_at=$REAP_FIRST_AT age_unknown=$REAP_AGE_UNKNOWN attempts_unknown=$REAP_ATTEMPTS_UNKNOWN custody=$REAP_CUSTODY_REASON proof=$REAP_REASON clears=$step" || rc=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || true
  return "$rc"
}

fm_reap_retention_limit_reached() {
  local now
  # Changed inputs get one fresh assessment, not a restarted age clock.
  [ "$REAP_ATTEMPTS" -gt 0 ] || return 1
  [ "$REAP_ATTEMPTS" -lt "$FM_REAP_RETENTION_LIMIT" ] || return 0
  [ "$REAP_AGE_UNKNOWN" = 0 ] || return 0
  [ "$REAP_FIRST_AT" -gt 0 ] || return 1
  fm_epoch_seconds_to now || return 0
  [ "$now" -ge "$((REAP_FIRST_AT + FM_REAP_RETENTION_MAX_AGE))" ]
}

fm_reap_retention_next_at() {  # <backoff candidate>: never schedule beyond the age deadline
  local next=$1 deadline
  if [ "$REAP_AGE_UNKNOWN" = 1 ]; then
    next=0
  elif [ "$REAP_FIRST_AT" -gt 0 ]; then
    deadline=$((REAP_FIRST_AT + FM_REAP_RETENTION_MAX_AGE))
    [ "$next" -le "$deadline" ] || next=$deadline
  fi
  printf '%s\n' "$next"
}

fm_reap_retention_stopped() {
  fm_reap_retention_limit_reached || return 1
  fm_reap_retention_notify || true
  return 0
}

fm_reap_retention_fail() {  # <exact failed proof> [existing attempt count]: 2 when unsaved, 1 when undelivered
  REAP_REASON=$1
  REAP_ATTEMPTS=${2:-$((REAP_ATTEMPTS + 1))}
  if [ "$REAP_FIRST_AT" = 0 ] && [ "$REAP_AGE_UNKNOWN" = 0 ]; then
    fm_epoch_seconds_to REAP_FIRST_AT || REAP_AGE_UNKNOWN=1
  fi
  # Persist the bound before publishing; a failed publication must not restart
  # expensive attempts, and a later invocation retries only the notification.
  fm_reap_retention_save || return 2
  if fm_reap_retention_limit_reached; then
    fm_reap_retention_notify
  fi
}
