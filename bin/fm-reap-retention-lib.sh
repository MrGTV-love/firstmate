#!/usr/bin/env bash
# shellcheck disable=SC2034 # Episode outputs are read by the two reaper callers.
# Shared retry accounting for merge-prune and copy-sweep; never a removal proof.
# An unchanged copy gets at most 24 failed attempts per episode, reusing the
# merge-prune threshold that previously only woke and kept retrying (the reported
# incident reached 56 attempts). Exhaustion ends reap retries, not custody;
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
FM_REAP_RETENTION_DIR="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"

fm_reap_retention_begin() {  # <scope> <task> <copy> <process-occupancy> [input-path ...]
  local scope=$1 task=$2 copy=$3 occupancy=$4 key line signature old='' attempts=0 sent=0 reason=''
  shift 4
  key=$(printf '%s' "$copy" | shasum -a 256) || return 1
  key=${key%% *}
  REAP_RECORD="$STATE/reap-retention/$scope/$key"
  REAP_SCOPE=$scope REAP_TASK=$task REAP_COPY=$copy
  REAP_CHANGED=0 REAP_ATTEMPTS=0 REAP_SENT=0 REAP_REASON='' REAP_SIGNATURE=''
  if [ -f "$REAP_RECORD" ] && [ ! -L "$REAP_RECORD" ]; then
    while IFS= read -r line; do
      case "$line" in
        signature=*) old=${line#signature=} ;;
        attempts=*) attempts=${line#attempts=} ;;
        sent=*) sent=${line#sent=} ;;
        reason=*) reason=${line#reason=} ;;
      esac
    done < "$REAP_RECORD"
  fi
  case "$attempts" in ''|*[!0-9]*) attempts=$FM_REAP_RETENTION_LIMIT ;; esac
  case "$sent" in 0|1) ;; *) sent=0 ;; esac
  signature=$(python3 "$FM_REAP_RETENTION_DIR/fm-reap-retention-inputs.py" "$copy" "$occupancy" "$task" "$@") || signature=
  if [ -n "$old" ] && [ -n "$signature" ] && [ "$signature" != "$old" ]; then
    attempts=0 sent=0 reason='' REAP_CHANGED=1
  fi
  REAP_SIGNATURE=${signature:-$old}
  REAP_ATTEMPTS=$attempts REAP_SENT=$sent REAP_REASON=$reason
}

fm_reap_retention_save() {
  local tmp
  mkdir -p "${REAP_RECORD%/*}" || return 1
  tmp=$(mktemp "${REAP_RECORD%/*}/.episode.XXXXXX") || return 1
  if printf 'signature=%s\nattempts=%s\nsent=%s\ntask=%s\ncopy=%s\nreason=%s\n' \
    "$REAP_SIGNATURE" "$REAP_ATTEMPTS" "$REAP_SENT" "$REAP_TASK" "$REAP_COPY" "$REAP_REASON" > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$REAP_RECORD"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

fm_reap_retention_notify() {
  local root step
  [ "$REAP_SENT" = 0 ] || return 0
  root=$(fm_firstmate_root_home "$FM_HOME") || return 1
  case "$REAP_REASON" in
    *process*|*launcher*|*live*|*busy*|*parked*|*paused*|*ineligible*)
      step="Finish or explicitly close the owning task/process named by the proof; a held task must be reconciled by its owner" ;;
    *ignored*|*uncommitted*|*untracked*|*changed*|*dirty*|*stash*)
      step="Preserve or commit the named local work and clear the reported dirty/unique-payload proof without discarding it" ;;
    *unlanded*|*"not landed"*|*"no remote"*|*HEAD*|*commit*)
      step="Land the reported work or establish its existing remote/default-branch containment through the normal owner workflow" ;;
    *lock*|*lease*|*driver*|*disposition*)
      step="Have the lock/lease or closeout-driver owner reconcile the exact reported disposition through its supported release route" ;;
    *) step="Investigate and resolve the exact reported refusal through the task or copy owner's supported closeout workflow" ;;
  esac
  step="$step; rerun the same reaper with every proof intact. Remove $REAP_RECORD to request a fresh proof attempt."
  # Override the wake library's already-resolved paths, not merely FM_HOME:
  # a secondmate's escalation belongs to root Main, not its own unattended queue.
  local STATE="$root/state" FM_WAKE_QUEUE="$root/state/.wake-queue" FM_WAKE_QUEUE_LOCK="$root/state/.wake-queue.lock"
  if fm_wake_append check "reap-retention:$REAP_SCOPE:$REAP_TASK:${REAP_RECORD##*/}" \
      "check: pool health owner=Main home=$root task=$REAP_TASK copy=$REAP_COPY attempts=$REAP_ATTEMPTS proof=$REAP_REASON clears=$step"; then
    REAP_SENT=1
    fm_reap_retention_save
  else
    return 1
  fi
}

fm_reap_retention_stopped() {
  [ "$REAP_ATTEMPTS" -ge "$FM_REAP_RETENTION_LIMIT" ] || return 1
  fm_reap_retention_notify || true
  return 0
}

fm_reap_retention_fail() {  # <exact failed proof> [existing attempt count]
  REAP_REASON=${1//$'\n'/ }
  REAP_REASON=${REAP_REASON//$'\r'/ }
  REAP_ATTEMPTS=${2:-$((REAP_ATTEMPTS + 1))}
  # Persist the bound before publishing; a failed publication must not restart
  # expensive attempts, and a later invocation retries only the notification.
  fm_reap_retention_save || return 1
  [ "$REAP_ATTEMPTS" -lt "$FM_REAP_RETENTION_LIMIT" ] || fm_reap_retention_notify
}
