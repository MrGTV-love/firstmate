# shellcheck shell=bash
# Worker metadata custody validation and same-home bootstrap backlog
# reconciliation extracted from bin/fm-backlog-transition-lib.sh and
# bin/fm-bootstrap.sh.
#
# Sourcing contract:
# - Sourced by bin/fm-backlog-transition-lib.sh after fm-timeout-lib.sh and
#   fm-pr-lib.sh; callers invoke the thin wrappers fm_backlog_worker_meta_valid
#   (in bin/fm-backlog-transition-lib.sh) and backlog_record_reconcile
#   (in bin/fm-bootstrap.sh).

# Validate that <meta> is a regular non-symlink worker record inside <state>
# with non-empty key=value lines, zero NUL bytes, non-empty project= and
# worktree=, and a valid worker kind (ship|scout, or legacy implicit ship only
# when kind= is omitted and window= is non-empty). When <expected-kind> is
# non-empty, effective kind must equal it.
_fm_backlog_worker_meta_valid_impl() {  # <meta> <expected-kind> <state>
  local meta=$1 expected_kind=${2:-} state=$3
  local line trimmed key val raw_kind='' project='' worktree='' window='' eff_kind='' has_kv=0 has_kind=0
  FM_BACKLOG_TRANSITION_ERROR=
  fm_backlog_record_present "$meta" "task record" "$state" || return 1
  if [ ! -r "$meta" ]; then
    FM_BACKLOG_TRANSITION_ERROR="task record is unreadable at $meta"
    return 1
  fi
  if [ ! -s "$meta" ]; then
    FM_BACKLOG_TRANSITION_ERROR="task record is empty at $meta"
    return 1
  fi
  if ! perl -0777 -e 'my $s = <>; exit(defined($s) && index($s, "\0") == -1 ? 0 : 1)' < "$meta" 2>/dev/null; then
    FM_BACKLOG_TRANSITION_ERROR="task record contains NUL bytes or is unreadable at $meta"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed=${line#"${line%%[![:space:]]*}"}
    case "$trimmed" in
      ''|'#'*) continue ;;
    esac
    case "$line" in
      *=*)
        key=${line%%=*}
        val=${line#*=}
        case "$key" in
          ''|*[!A-Za-z0-9_.-]*)
            FM_BACKLOG_TRANSITION_ERROR="task record has invalid key '$key' at $meta"
            return 1
            ;;
        esac
        has_kv=1
        case "$key" in
          kind) has_kind=1; raw_kind=$val ;;
          project) project=$val ;;
          worktree) worktree=$val ;;
          window) window=$val ;;
        esac
        ;;
      *)
        FM_BACKLOG_TRANSITION_ERROR="task record contains malformed line without '=' at $meta"
        return 1
        ;;
    esac
  done < "$meta"
  if [ "$has_kv" != 1 ]; then
    FM_BACKLOG_TRANSITION_ERROR="task record has no key=value fields at $meta"
    return 1
  fi
  if [ -z "$project" ]; then
    FM_BACKLOG_TRANSITION_ERROR="task record is missing non-empty project= at $meta"
    return 1
  fi
  if [ -z "$worktree" ]; then
    FM_BACKLOG_TRANSITION_ERROR="task record is missing non-empty worktree= at $meta"
    return 1
  fi
  if [ "$has_kind" = 1 ]; then
    case "$raw_kind" in
      ship|scout) eff_kind=$raw_kind ;;
      *)
        FM_BACKLOG_TRANSITION_ERROR="task record has unsupported worker kind '$raw_kind' at $meta"
        return 1
        ;;
    esac
  elif [ -n "$window" ]; then
    eff_kind=ship
  else
    FM_BACKLOG_TRANSITION_ERROR="task record is missing kind= (and has no legacy window=) at $meta"
    return 1
  fi
  if [ -n "$expected_kind" ] && [ "$eff_kind" != "$expected_kind" ]; then
    FM_BACKLOG_TRANSITION_ERROR="task record has kind '$eff_kind' but expected '$expected_kind' at $meta"
    return 1
  fi
  FM_BACKLOG_TRANSITION_ERROR=
  return 0
}

# Same-home record reconciliation. Every ordinary dispatch and completion now
# moves the backlog row inside the script that moves the task's record
# (bin/fm-backlog-transition-lib.sh), so remaining recovery cases include a
# process killed mid-transition and drift this home was already carrying. Heal
# this home's OWN books on its own restart rather than waiting for a parent's
# cross-home nudge; the fleet snapshot's classifier and
# bin/fm-secondmate-reconcile.sh's nudge stay as backstops for what this cannot
# see. Never reads or writes another home.
_fm_bootstrap_backlog_record_reconcile_impl() {
  local marker meta control_lock meta_lock id row label has_record=0 has_close_marker=0 need_list=0 gate_status row_states have_row_states expected_kind row_entry r_id r_state r_kind r_rest
  # A fresh home with no state directory has no physical task records to pair.
  # Keep bootstrap diagnostics working without creating state just for a no-op.
  [ -e "$STATE" ] || [ -L "$STATE" ] || return 0
  if ! fm_backlog_directory_present "$STATE" "state directory"; then
    echo "error: backlog reconciliation refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    return 2
  fi
  # shellcheck disable=SC2153 # CONFIG and DATA are caller-owned globals.
  if fm_backlog_transition_applies "$CONFIG" "$DATA" "$BOOTSTRAP_BACKLOG_GATE_KIND"; then
    :
  else
    gate_status=$?
    if [ "$gate_status" -eq 2 ]; then
      echo "error: backlog reconciliation cannot access configured data directory $DATA ($FM_BACKLOG_TRANSITION_ERROR)" >&2
      return 2
    fi
    return 0
  fi
  # Keep the wake/lock library's source-time state-directory creation inside
  # this mutating sweep, so FM_BOOTSTRAP_DETECT_ONLY remains read-only.
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh"

  # Finish any close an interrupted cleanup recorded but never landed.
  for marker in "$STATE"/*.backlog-close; do
    [ -e "$marker" ] || [ -L "$marker" ] || continue
    if ! fm_backlog_record_present "$marker" "pending-close record" "$STATE"; then
      echo "BACKLOG_RECONCILE: unsafe pending close refused: $FM_BACKLOG_TRANSITION_ERROR"
      return 2
    fi
    label=$(basename "$marker" .backlog-close)
    if fm_teardown_return_pending "$STATE" "$label"; then
      echo "BACKLOG_RECONCILE: $label: its teardown still owes a pool slot return; leaving the recorded close for the teardown retry"
      continue
    fi
    control_lock="$STATE/.control-$label.lock"
    meta_lock=$(fm_meta_lock_path "$STATE/$label.meta") || continue
    fm_lock_try_acquire "$control_lock" || continue
    if ! fm_lock_try_acquire "$meta_lock"; then
      fm_lock_release "$control_lock"
      continue
    fi
    if fm_backlog_close_marker_replay "$STATE" "$marker" "$DATA" "$CONFIG"; then
      case "$FM_BACKLOG_CLOSE_REPLAY_RESULT" in
        closed)
          echo "BOOTSTRAP_INFO: closed the backlog item for $label that an interrupted cleanup left open"
          ;;
        closed_incomplete)
          echo "BOOTSTRAP_INFO: closed the backlog item for $label after interrupted cleanup; its endpoint or local copy may remain and should be reconciled"
          ;;
        retained)
          echo "BOOTSTRAP_INFO: kept the captain call for $label open with its deliverable recorded after an interrupted cleanup"
          ;;
        retained_incomplete)
          echo "BOOTSTRAP_INFO: kept the captain call for $label open with its deliverable recorded after interrupted cleanup; its endpoint or local copy may remain and should be reconciled"
          ;;
        answered)
          echo "BOOTSTRAP_INFO: finished the interrupted cleanup for $label; the captain had already answered its call"
          ;;
      esac
    else
      echo "BACKLOG_RECONCILE: $label: recorded backlog close could not be replayed: $FM_BACKLOG_TRANSITION_ERROR"
    fi
    fm_lock_release "$meta_lock"
    fm_lock_release "$control_lock"
  done

  for marker in "$STATE"/*.backlog-close; do
    [ -e "$marker" ] || [ -L "$marker" ] || continue
    has_close_marker=1
    break
  done

  # A home that owns no records has nothing to pair, so it never pays for a
  # backlog read unless a pending close marker survived or the markdown backlog
  # contains in-flight rows that could be orphaned.
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || [ -L "$meta" ] || continue
    if ! fm_backlog_record_present "$meta" "task record" "$STATE"; then
      echo "BACKLOG_RECONCILE: unsafe worker record refused: $FM_BACKLOG_TRANSITION_ERROR"
      return 2
    fi
    has_record=1
    break
  done

  if [ "$has_record" = 1 ] || [ "$has_close_marker" = 1 ]; then
    need_list=1
  else
    fm_backlog_tasks_axi_addressing "$DATA" 2>/dev/null || true
    if [ -n "${FM_BACKLOG_AXI_FILE:-}" ]; then
      if [ -f "$FM_BACKLOG_AXI_FILE" ] \
         && grep -Eq '(^## In flight|,in_flight,)' "$FM_BACKLOG_AXI_FILE" 2>/dev/null; then
        need_list=1
      fi
    elif fm_backlog_config_present "$FM_HOME" "$FM_HOME"; then
      need_list=1
    fi
  fi
  [ "$need_list" = 1 ] || return 0

  # One read of every row's state and kind lets queued records skip unnecessary
  # per-record reads and surfaces orphaned in-flight ship/scout rows without
  # extra tasks-axi show calls.
  row_states=
  have_row_states=0
  if row_states=$(fm_backlog_row_states "$DATA" --with-kind); then
    have_row_states=1
    # Command substitution drops the final newline; restore it so the last row
    # is delimited on both sides like every other.
    row_states=$'\n'"$row_states"$'\n'
  else
    # A bound hit here means the backend is wedged. Latch it, as every other
    # bounded read does, so the per-record reads below do not wait it out again.
    # shellcheck disable=SC2034 # Latch read by fm-backlog-transition-lib.sh.
    [ "$?" -ne 124 ] || FM_BACKLOG_ROW_SHOW_WEDGED=1
  fi
  if [ "$has_record" = 1 ]; then
    for meta in "$STATE"/*.meta; do
      [ -e "$meta" ] || [ -L "$meta" ] || continue
      if ! fm_backlog_record_present "$meta" "task record" "$STATE"; then
        echo "BACKLOG_RECONCILE: unsafe worker record refused: $FM_BACKLOG_TRANSITION_ERROR"
        return 2
      fi
      id=$(basename "$meta" .meta)
      control_lock="$STATE/.control-$id.lock"
      meta_lock=$(fm_meta_lock_path "$meta") || continue
      fm_lock_try_acquire "$control_lock" || continue
      if ! fm_lock_try_acquire "$meta_lock"; then
        fm_lock_release "$control_lock"
        continue
      fi
      if [ -e "$STATE/$id.backlog-close" ] || [ -L "$STATE/$id.backlog-close" ]; then
        fm_lock_release "$meta_lock"
        fm_lock_release "$control_lock"
        continue
      fi
      if ! fm_backlog_record_present "$meta" "task record" "$STATE"; then
        echo "BACKLOG_RECONCILE: $id: post-lock worker record check refused: $FM_BACKLOG_TRANSITION_ERROR"
        fm_lock_release "$meta_lock"
        fm_lock_release "$control_lock"
        return 2
      fi
      if [ "$(fm_meta_get "$meta" kind)" != secondmate ] \
         && [ "$(fm_meta_get "$meta" cleanup_recovery)" != orca ]; then
        row=
        if [ "$have_row_states" = 1 ]; then
          case "$row_states" in
            *$'\n'"$id:queued:"*$'\n'*) ;;
            *$'\n'"$id:"*)
              fm_lock_release "$meta_lock"
              fm_lock_release "$control_lock"
              continue
              ;;
          esac
        fi
        if fm_backlog_row_probe "$DATA" "$id"; then
          row=$FM_BACKLOG_ROW_STATE
        elif [ "$FM_BACKLOG_ROW_RESULT" != not_found ]; then
          echo "BACKLOG_RECONCILE: $id: worker record exists but its backlog item could not be read: $FM_BACKLOG_ROW_ERROR"
        fi
        # Heal only the unambiguous case: a queued row for a valid worker
        # record this home already owns. A held row is the captain's to move,
        # and a closed row is a contradiction this sweep must not resurrect.
        if [ "$row" = "queued no no" ]; then
          expected_kind=${FM_BACKLOG_ROW_KIND:-}
          case "$expected_kind" in
            ship|scout) ;;
            *) expected_kind= ;;
          esac
          if ! fm_backlog_worker_meta_valid "$meta" "$expected_kind" "$STATE"; then
            echo "BACKLOG_RECONCILE: $id: invalid worker record refused: $FM_BACKLOG_TRANSITION_ERROR"
          elif fm_backlog_start "$DATA" "$id"; then
            echo "BOOTSTRAP_INFO: marked $id in flight to match the worker this home already owns"
          else
            echo "BACKLOG_RECONCILE: $id: worker record exists but its backlog item could not be moved to In flight: $FM_BACKLOG_TRANSITION_ERROR"
          fi
        fi
      fi
      fm_lock_release "$meta_lock"
      fm_lock_release "$control_lock"
    done
  fi

  # Orphan in-flight & invalid-marker scan: report any in-flight ship/scout row
  # lacking both a valid close marker and a valid worker record without closing
  # unverified work.
  if [ "$have_row_states" = 1 ]; then
    while IFS= read -r row_entry; do
      [ -n "$row_entry" ] || continue
      r_id=${row_entry%%:*}
      r_rest=${row_entry#*:}
      r_state=${r_rest%%:*}
      r_kind=${r_rest#*:}
      [ "$r_state" = in_flight ] || continue
      case "$r_kind" in ship|scout) ;; *) continue ;; esac
      control_lock="$STATE/.control-$r_id.lock"
      meta_lock=$(fm_meta_lock_path "$STATE/$r_id.meta") || continue
      fm_lock_try_acquire "$control_lock" || continue
      if ! fm_lock_try_acquire "$meta_lock"; then
        fm_lock_release "$control_lock"
        continue
      fi
      if fm_backlog_close_marker_validate "$STATE/$r_id.backlog-close" "$DATA" "$r_id" "$STATE"; then
        fm_lock_release "$meta_lock"
        fm_lock_release "$control_lock"
        continue
      fi
      if ! fm_backlog_worker_meta_valid "$STATE/$r_id.meta" "$r_kind" "$STATE"; then
        echo "BACKLOG_RECONCILE: $r_id: in-flight $r_kind item has no valid worker record ($FM_BACKLOG_TRANSITION_ERROR); attach a lease via bin/fm-spawn.sh --lease-only or complete with proof"
      fi
      fm_lock_release "$meta_lock"
      fm_lock_release "$control_lock"
    done <<EOF
$row_states
EOF
  fi
}
