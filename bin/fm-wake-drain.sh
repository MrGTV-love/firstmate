#!/usr/bin/env bash
# Present durable watcher wake records, retire rows no actor could ever consume,
# optionally acknowledge handled records,
# annotate every unread line for validated signal status keys, surface unread
# informational status lines, latest captain-facing statuses not covered by a
# newer branch outcome, OPEN DECISIONS, captain-call record divergence, and on
# a supervision-host home the supervision session's new and unprocessed
# outcomes (BRANCH OUTCOMES), then assert liveness.
# Overdue open-work rows that need an action (OVERDUE) are presented first; only an
# open-loop-ledger-resurface drain adds covered rows (STANDING) and the WAITING OPEN WORK
# list. Acknowledgement prevents consumption while a row this actor presented still needs an action;
# docs/configuration.md "Open-work ledger" owns that gate, receipt standing, and invalidation.
# Acknowledgement also rejects consumption, exit 1 naming each id, while a "check: captain inbox note <id>"
# row this actor would consume at or below the cutoff has a note not demonstrably acked;
# bin/fm-inbox.sh pending owns that record (an absent or unreadable inbox, an unreadable queue
# and an id with no record all reject too), and bin/fm-inbox.sh drain --ack <id> clears it.
# One bounded exemption, recorded as the wake-ack-unacked-inbox-note guard reassessment in
# docs/guards/registry.json: only the away supervise daemon (FM_WAKE_ACK_AWAY_DAEMON=1 while
# state/.afk exists), which cannot read notes, may add --keep-unacked-notes.
# That mode keeps each held note row queued and retires every other row.
# It never acks a note, so the reader that opens the whole note acks it and retires the row.
# Its harm model: no captain inbox note wake is ever consumed, so no note is lost or retired unread.
# Any other actor passing it gets the ordinary exit-1 rejection naming the ids.
# The note check runs again after external receipts before atomic sqlite commit, so a note
# published while unlocked is never consumed unread.
# Durable queue, per-actor claims, branch grants, holds, status cursors, and incremental
# decision folds live in state/supervision.sqlite (bin/fm_supervision_store.py).
#
# Keep sequence-bound row consumption independent from generation-bound episode
# retirement; docs/watcher-continuity.md owns the recovery contract.
# --reemit is the context-refresh presentation mode; the same document's
# "Who presents queued wakes between turns" section owns its delivery exclusion.
# --queued is a standalone read-only query, not a presentation or acknowledgement.
# It prints append-order TSV rows (epoch, sequence, kind, key, payload), preserving
# row fields without same-key deduplication. It is main's view only: rows not
# reserved by a live branch grant. A missing/stale grant reserves nothing.
# FM_STATUS_PRESENTATION_LOCK_TIMEOUT sets the positive whole-second wait for
# presentation-path locks (default 10).
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"

KEEP_UNACKED_NOTES=false
ACK_THROUGH=
ACK_GENERATION=
REEMIT=false
ACK_BATCH_ID=
PRESENTATION_TMP=
PREPARED_TMP=
PRESENTATION_LOCK_TIMEOUT=${FM_STATUS_PRESENTATION_LOCK_TIMEOUT:-10}
BRANCH_OUTCOMES_RC=0
case "$PRESENTATION_LOCK_TIMEOUT" in ''|*[!0-9]*|0) PRESENTATION_LOCK_TIMEOUT=10 ;; esac

ACTOR=$(fm_lease_actor) || exit 2
ELIGIBLE_ROWS_FILE="$STATE/.branch-eligible-rows"

# A branch-actor drain or ack requires a non-empty active branch grant in the
# supervision store (published by .pi/extensions/lib/fm-branch-dispatch.ts or
# bin/fm-wake-grant.sh).
require_branch_eligible_rows() {
  echo "wake drain: no branch-eligible row snapshot at $ELIGIBLE_ROWS_FILE; refusing to guess what this actor may consume" >&2
  return 1
}

case "${1:-}" in
  '') ;;
  --reemit)
    [ "$#" -eq 1 ] || { echo "wake drain: unexpected re-emit arguments" >&2; exit 2; }
    REEMIT=true
    ;;
  --queued)
    [ "$#" -eq 1 ] || { echo "wake drain: unexpected queued arguments" >&2; exit 2; }
    [ "$ACTOR" = main ] || { echo "wake drain: --queued is main's view only" >&2; exit 2; }
    fm_wake_main_rows
    exit $?
    ;;
  --ack-through)
    ACK_THROUGH=${2:-}
    case "$ACK_THROUGH" in ''|*[!0-9]*) echo "wake drain: invalid acknowledgement sequence" >&2; exit 2 ;; esac
    [ "${3:-}" = --recovery-generation ] \
      || { echo "wake drain: acknowledgement requires its recovery generation" >&2; exit 2; }
    ACK_GENERATION=${4:-}
    case "$ACK_GENERATION" in ''|*[!A-Za-z0-9._-]*) echo "wake drain: invalid recovery generation" >&2; exit 2 ;; esac
    case "$#:${5:-}" in
      4:) ;;
      5:--keep-unacked-notes) KEEP_UNACKED_NOTES=true ;;
      *) echo "wake drain: unexpected acknowledgement arguments" >&2; exit 2 ;;
    esac
    ;;
  *) echo "usage: fm-wake-drain.sh [--reemit | --queued | --ack-through SEQUENCE --recovery-generation GENERATION [--keep-unacked-notes]]" >&2; exit 2 ;;
esac

# Defense in depth for the supervision chain: assert supervision health after draining.
assert_watcher_liveness() {
  "$SCRIPT_DIR/fm-guard.sh" || true
}

acknowledge_inactive_outcomes() { # <mode> <newline-separated-fingerprints>
  local mode=$1 fingerprints=$2 fingerprint
  while IFS= read -r fingerprint; do
    [ -n "$fingerprint" ] || continue
    "$SCRIPT_DIR/fm-inactive-reconcile.sh" "$mode" "$fingerprint" || return 1
  done <<EOF
$fingerprints
EOF
}

BRANCH_OUTCOME_INDEX_VERSION=fm-branch-outcome-index-v1
BRANCH_OUTCOME_INDEX_MAX_BYTES=512
BRANCH_OUTCOME_INDEX_STATE=ok
BRANCH_OUTCOME_INDEX_ENDPOINT=
BRANCH_OUTCOME_INDEX_IDENT=
STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=

outcome_index_ready_ok() { # <ready-path>
  local seq
  [ -f "$1" ] && [ -r "$1" ] && [ ! -L "$1" ] || return 1
  seq=$(LC_ALL=C command cat "$1" 2>/dev/null) || return 1
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

load_branch_outcome_index() { # <task>
  local task=$1 path data version seq endpoint ident extra size
  BRANCH_OUTCOME_INDEX_STATE=ok
  BRANCH_OUTCOME_INDEX_ENDPOINT=
  BRANCH_OUTCOME_INDEX_IDENT=
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  path="$STATE/.$task.branch-outcome-index"
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if [ ! -f "$path" ] || [ ! -r "$path" ] || [ -L "$path" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  size=$(_fm_status_file_size "$path") || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  if [ "$size" -gt "$BRANCH_OUTCOME_INDEX_MAX_BYTES" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  data=$(LC_ALL=C command cat "$path" 2>/dev/null) \
    || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  case "$data" in *$'\n'*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  IFS=$'\t' read -r version seq endpoint ident extra <<EOF
$data
EOF
  if [ "$version" != "$BRANCH_OUTCOME_INDEX_VERSION" ] || [ -n "$extra" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  case "$seq:$endpoint" in *[!0-9:]*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  [ -n "$seq" ] && [ -n "$endpoint" ] && [ -n "$ident" ] \
    && [ "${#seq}" -le 16 ] && [ "${#endpoint}" -le 16 ] \
    && [ "$seq" -le 9007199254740991 ] && [ "$endpoint" -le 9007199254740991 ] \
    || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  BRANCH_OUTCOME_INDEX_ENDPOINT=$endpoint
  BRANCH_OUTCOME_INDEX_IDENT=$ident
}

print_status_outcome_backstop_section() {  # <candidates-tsv>
  local candidates=$1 task ident event_endpoint event line
  local output='' used=0 shown=0 omitted=0 bytes item_bytes=220 global_bytes=4000 rc=0 store lock ready
  [ "$ACTOR" = main ] || return 0

  store="$STATE/branch-outcomes.jsonl"
  lock="$STATE/.branch-outcomes.lock"
  if [ -e "$store" ] || [ -L "$store" ]; then
    if [ ! -f "$store" ] || [ ! -r "$store" ] || [ -L "$store" ]; then
      printf 'STATUS OUTCOME BACKSTOP SKIPPED: branch outcome history could not be read safely; repair it before relying on drain recovery.\n'
      return 0
    fi
    if ! fm_lock_acquire_wait_bounded "$lock" "$PRESENTATION_LOCK_TIMEOUT"; then
      printf 'STATUS OUTCOME BACKSTOP SKIPPED: branch outcome history is busy; retry on the next drain.\n'
      return 0
    fi
    ready="$STATE/.branch-outcome-index-ready"
    if ! outcome_index_ready_ok "$ready"; then
      if ! "$SCRIPT_DIR/fm-branch-outcome.sh" processed-init --held-lock >/dev/null 2>&1 \
        || ! outcome_index_ready_ok "$ready"; then
        fm_lock_release "$lock"
        printf 'STATUS OUTCOME BACKSTOP SKIPPED: bounded outcome indexes could not be rebuilt because the outcome store is unsafe; repair it before relying on drain recovery.\n'
        return 0
      fi
    fi
  fi

  STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
  while IFS=$'\t' read -r task ident event_endpoint event; do
    [ -n "$task" ] || continue
    load_branch_outcome_index "$task"
    if [ "$BRANCH_OUTCOME_INDEX_STATE" != ok ]; then
      rc=2
      break
    fi
    if [ -n "$BRANCH_OUTCOME_INDEX_ENDPOINT" ] \
      && [ "$BRANCH_OUTCOME_INDEX_IDENT" = "$ident" ] \
      && [ "$BRANCH_OUTCOME_INDEX_ENDPOINT" -ge "$event_endpoint" ]; then
      continue
    fi
    line="$task $event"
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED="$STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED$task$(printf '\t')$event_endpoint
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$candidates
EOF

  if [ -e "$store" ] || [ -L "$store" ]; then fm_lock_release "$lock"; fi
  if [ "$rc" -eq 2 ]; then
    printf 'STATUS OUTCOME BACKSTOP SKIPPED: a bounded task outcome index could not be read safely; repair it before relying on drain recovery.\n'
    STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
    return 0
  fi
  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'STATUS OUTCOME BACKSTOP (newest captain-facing task event has no covering branch outcome):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'STATUS OUTCOME BACKSTOP: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
}

print_unread_status_section() {
  local unread=$1 task line shown=0
  [ -n "$unread" ] || return 0

  while IFS=$'\t' read -r task line; do
    [ -n "$task" ] || continue
    [ -n "$line" ] || continue
    line="$task $line"
    if [ "$shown" -eq 0 ]; then
      printf 'UNREAD STATUS (new since last drain, not re-printed after this presentation):\n' || return 1
    fi
    printf '%s\n' "$line" || return 1
    shown=$((shown + 1))
  done <<EOF
$unread
EOF

  [ "$shown" -gt 0 ] || return 0
}

print_open_decisions_section() {
  local open=$1 task key verb note line item_bytes=220 global_bytes=4000
  local output='' used=0 shown=0 omitted=0 bytes
  [ -n "$open" ] || return 0

  while IFS=$'\t' read -r task key verb note; do
    [ -n "$task" ] || continue
    line="$task"
    [ "$key" = default ] || line="$line [key=$key]"
    line="$line $verb: $note"
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$open
EOF

  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'OPEN DECISIONS (still open, folded from the durable status logs - not just the latest line):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'OPEN DECISIONS: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
  printf "OPEN DECISIONS: close one by answering it: bin/fm-send.sh <task> --resolve-key <key> '<answer>'; a send that answers none of them passes --answers-none instead (rule: bin/fm-send.sh header)\n" || return 1
}

print_record_divergence_section() {
  local diverged task origin key title line shown=0 omitted=0 bound
  local output='' used=0 bytes item_bytes=220 global_bytes=2000

  bound=${FM_DIVERGENCE_TIMEOUT:-20}
  case "$bound" in ''|*[!0-9]*|0) bound=20 ;; esac

  diverged=$(fm_run_timed "$bound" "$SCRIPT_DIR/fm-captain-hold.sh" diverged 2>/dev/null) || return 0
  [ -n "$diverged" ] || return 0

  while IFS=$'\t' read -r task origin key title; do
    [ -n "$task" ] || continue
    line="$task [key=$key] reads resolved in $origin's status log but is still held for the captain"
    [ -z "$title" ] || line="$line: $title"
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$diverged
EOF

  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'RECORD DIVERGENCE (answered in the status log, still held in the backlog - nothing was closed automatically):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'RECORD DIVERGENCE: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
  printf 'RECORD DIVERGENCE: reconcile each one - record the captain'"'"'s own words with bin/fm-captain-hold.sh answer <task> --decision-file <path>, or re-open the status decision when that resolution was not the captain'"'"'s word.\n' || return 1
}

print_branch_outcomes_section() {
  local config rows through captain routine line seq task task_line target i
  local text='' used=0 shown=0 held=0 bytes item_bytes=600 captain_bytes=4000 routine_bytes=2000
  local routine_lines='' routine_count=0 routine_shown=0
  local -a captain_tasks=() captain_lines=() captain_line_bytes=()
  [ "$ACTOR" = main ] || return 0
  config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  fm_supervision_host_outcomes_drained "$config" || return 0
  [ -s "$STATE/branch-outcomes.jsonl" ] || return 0
  ! fm_afk_contract_away_present "$STATE" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    printf 'BRANCH OUTCOMES SKIPPED: jq is not installed, so the outcome store cannot be presented; nothing was marked read, and these outcomes are presented once jq is back.\n' >&2
    return 1
  fi
  if ! rows=$("$SCRIPT_DIR/fm-branch-outcome.sh" present 2>/dev/null); then
    printf 'BRANCH OUTCOMES SKIPPED: the outcome store could not be read safely; repair it before relying on this section.\n' >&2
    return 1
  fi
  [ -n "$rows" ] || return 0
  if ! through=$(printf '%s\n' "$rows" | jq -s 'map(select(.unread) | .seq) | max // 0' 2>/dev/null) \
    || ! captain=$(printf '%s\n' "$rows" | jq -rs '
      map(select(.verdict == "captain")) | sort_by(.seq)
      | reduce .[] as $r ({count: {}, lines: []};
          .count[$r.task] += 1
          | .lines += ["\($r.seq)\t\($r.task)\t[seq \($r.seq)\(if .count[$r.task] > 1 then ", newest of \(.count[$r.task]) for this task" else "" end), recorded \($r.recordedAgo) ago] \($r.task): \($r.summary | gsub("[\t\n\r]"; " "))"])
      | .lines[]' 2>/dev/null) \
    || ! routine=$(printf '%s\n' "$rows" | jq -rs 'map(select(.unread and .verdict == "routine" and .silent != true)) | sort_by(.seq) | reverse | .[]
      | "[seq \(.seq)] \(.task): \(.summary | gsub("[\t\n\r]"; " "))"' 2>/dev/null) \
    || case "$through" in ''|*[!0-9]*) true ;; *) false ;; esac; then
    printf 'BRANCH OUTCOMES SKIPPED: the outcome store could not be projected safely; nothing was marked read, so these outcomes are presented again on the next drain.\n' >&2
    return 1
  fi

  target=0
  while IFS=$'\t' read -r seq task task_line; do
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    if [ "$held" -gt 0 ]; then
      held=$((held + 1))
      continue
    fi
    cap_outcome_line "$task_line" $((item_bytes - 1))
    i=0
    while [ "$i" -lt "$shown" ] && [ "${captain_tasks[$i]}" != "$task" ]; do i=$((i + 1)); done
    bytes=$(( used + OUTCOME_LINE_BYTES + 1 ))
    [ "$i" -eq "$shown" ] || bytes=$(( bytes - captain_line_bytes[i] - 1 ))
    if [ "$bytes" -gt "$captain_bytes" ]; then
      held=1
      continue
    fi
    captain_tasks[i]=$task
    captain_lines[i]=$OUTCOME_LINE
    captain_line_bytes[i]=$OUTCOME_LINE_BYTES
    [ "$i" -lt "$shown" ] || shown=$((shown + 1))
    used=$bytes
    target=$seq
  done <<ROWS
$captain
ROWS
  if [ "$shown" -gt 0 ]; then
    text="BRANCH OUTCOMES (captain outcomes the supervision session recorded for you, one line per task, oldest first; each says what was true when it was recorded, so check the task's current state first, including its still-open decisions listed above under OPEN DECISIONS, and sort them into still open and already settled, such as a decision since answered, a PR since merged, or a task since finished - process the still-open ones as firstmate: tell the captain, land or merge what is ready, answer or escalate a decision, or act on a blocker; your reply to the captain covers only those, as if the settled ones had never been listed, and a settled one needs only the acknowledgement):
"
    for line in "${captain_lines[@]}"; do
      text="$text$line
"
    done
    [ "$held" -eq 0 ] || text="${text}BRANCH OUTCOMES: $held newer captain outcome(s) are held back (byte cap); they follow on the next drain once these are acknowledged
"
    text="${text}BRANCH OUTCOMES: after processing them run bin/fm-branch-outcome.sh mark-processed --through $target; until then every drain presents them again
"
  fi

  used=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    routine_count=$((routine_count + 1))
  done <<ROWS
$routine
ROWS
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    cap_outcome_line "$line" $((item_bytes - 1))
    bytes=$(( OUTCOME_LINE_BYTES + 1 ))
    [ $((used + bytes)) -le "$routine_bytes" ] || break
    routine_lines="$OUTCOME_LINE
$routine_lines"
    used=$((used + bytes))
    routine_shown=$((routine_shown + 1))
  done <<ROWS
$routine
ROWS
  if [ "$routine_count" -gt 0 ]; then
    text="${text}BRANCH OUTCOMES, ROUTINE (handled by the supervision session since your last drain; for your awareness, nothing to acknowledge):
"
    [ "$routine_shown" -eq "$routine_count" ] || text="${text}($((routine_count - routine_shown)) earlier routine outcome(s) not shown; bin/fm-branch-outcome.sh list keeps them)
"
    text="$text$routine_lines"
  fi
  if [ -n "$text" ]; then
    printf '%s' "$text" || return 1
  fi
  [ "$through" -gt 0 ] || return 0
  if ! "$SCRIPT_DIR/fm-branch-outcome.sh" mark-read --through "$through" >/dev/null 2>&1; then
    printf 'BRANCH OUTCOMES: the store could not record this presentation, so these outcomes are presented again on the next drain and an acknowledgement above is refused until then.\n' >&2
    return 1
  fi
}

cap_outcome_line() {  # <line> <max-bytes>
  local LC_ALL=C line=$1 max=$2 keep body tail rest need
  if [ "${#line}" -le "$max" ]; then
    OUTCOME_LINE=$line
    OUTCOME_LINE_BYTES=${#line}
    return 0
  fi
  keep=$((max - ${#FM_LINE_CAP_SUFFIX}))
  [ "$keep" -ge 0 ] || keep=0
  body=${line:0:keep}
  tail=${body##*[!$'\x80'-$'\xbf']}
  rest=${body%"$tail"}
  case "${rest: -1}" in
    [$'\xc0'-$'\xdf']) need=1 ;;
    [$'\xe0'-$'\xef']) need=2 ;;
    [$'\xf0'-$'\xf7']) need=3 ;;
    *) need=0 ;;
  esac
  [ "${#tail}" -ge "$need" ] || body=${rest%?}
  OUTCOME_LINE=$body$FM_LINE_CAP_SUFFIX
  OUTCOME_LINE_BYTES=${#OUTCOME_LINE}
}

print_status_presentation() {  # [<deduped-raw-rows>]
  local rows=${1:-} lock="$STATE/.status-presentation-lock" lock_rc holder_pid exclude_path="" rc=0
  local over_f over_b
  local PREP_STATUS="" HAS_SNAP="" ANN_TEXT="" SKIPPED_TEXT="" OVER_LIMIT_TSV="" UNREAD_TSV="" OPEN_DEC_TSV="" BACKSTOP_TSV=""

  if fm_lock_acquire_wait_bounded "$lock" "$PRESENTATION_LOCK_TIMEOUT"; then
    :
  else
    lock_rc=$?
    if [ "$lock_rc" -eq 124 ]; then
      holder_pid=${FM_LOCK_HELD_PID:-unknown}
      printf 'STATUS PRESENTATION SKIPPED: lock remains held by live pid %s after %ss; retry on the next drain.\n' \
        "$holder_pid" "$PRESENTATION_LOCK_TIMEOUT"
    else
      printf 'wake drain: status presentation lock could not be acquired safely\n' >&2
    fi
    return 1
  fi

  case "${FM_WAKE_ENRICH_TEST_DELAY:-0}" in
    0|''|*[!0-9]*) ;;
    *) sleep "$FM_WAKE_ENRICH_TEST_DELAY" ;;
  esac

  exclude_path=$(status_scan_parent_channel_exclude "$STATE" 2>/dev/null || true)
  PRESENTATION_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-status-prep.XXXXXX") || { fm_lock_release "$lock"; return 1; }
  if ! printf '%s\n' "$rows" | python3 -c '
import json, sys
raw = [ln for ln in sys.stdin.buffer.read().decode("utf-8", "surrogateescape").splitlines() if ln]
sys.stdout.write(json.dumps(raw))
' | _fm_wake_store status presentation-prepare --state "$STATE" --actor "$ACTOR" --exclude "$exclude_path" > "$PRESENTATION_TMP"; then
    rm -f -- "$PRESENTATION_TMP"
    PRESENTATION_TMP=
    printf 'STATUS PRESENTATION INCOMPLETE: status snapshot could not be read.\n'
    fm_lock_release "$lock"
    return 1
  fi

  eval "$(python3 - "$PRESENTATION_TMP" <<'PY'
import json, shlex, sys
data = json.load(open(sys.argv[1]))
ok = data.get("status") == "ok" and bool(data.get("snapshot"))
print("PREP_STATUS=" + shlex.quote(data.get("status", "")))
print("HAS_SNAP=" + ("1" if ok else ""))
print("ANN_TEXT=" + shlex.quote("\n".join(data.get("annotations", []))))
print("SKIPPED_TEXT=" + shlex.quote("\n".join(data.get("skipped", []))))
print("OVER_LIMIT_TSV=" + shlex.quote("\n".join(f"{o['file']}\t{o['bytes']}" for o in data.get("over_limit_annotations", []))))
print("UNREAD_TSV=" + shlex.quote("\n".join(f"{t}\t{ln}" for t, ln in data.get("unread", []))))
print("OPEN_DEC_TSV=" + shlex.quote("\n".join(f"{d['task']}\t{d['key']}\t{d['verb']}\t{d['note']}" for d in data.get("open_decisions", []))))
print("BACKSTOP_TSV=" + shlex.quote("\n".join(f"{b['task']}\t{b['ident']}\t{b['endpoint']}\t{b['event']}" for b in data.get("backstop_candidates", []))))
PY
)"

  if [ "${PREP_STATUS:-}" = span_read_failed ]; then
    rm -f -- "$PRESENTATION_TMP"
    PRESENTATION_TMP=
    fm_lock_release "$lock"
    return 1
  elif [ "${PREP_STATUS:-}" != ok ]; then
    rm -f -- "$PRESENTATION_TMP"
    PRESENTATION_TMP=
    printf 'STATUS PRESENTATION INCOMPLETE: status snapshot could not be read.\n'
    fm_lock_release "$lock"
    return 1
  fi

  while IFS=$'\t' read -r over_f over_b; do
    [ -n "$over_f" ] || continue
    fm_status_read_allowed "$STATE/$over_f" "$over_b" >/dev/null || true
  done <<EOF
$OVER_LIMIT_TSV
EOF

  if [ -n "$SKIPPED_TEXT" ]; then
    printf '%s\n' "$SKIPPED_TEXT" >&2
  fi

  PREPARED_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-status-out.XXXXXX") || {
    rm -f -- "$PRESENTATION_TMP"
    PRESENTATION_TMP=
    fm_lock_release "$lock"
    return 1
  }

  STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
  if ! {
    if [ -n "$ANN_TEXT" ]; then
      printf '%s\n' "$ANN_TEXT" || exit 1
    fi
    if [ -n "$HAS_SNAP" ]; then
      print_unread_status_section "$UNREAD_TSV" \
        && print_status_outcome_backstop_section "$BACKSTOP_TSV" \
        && print_open_decisions_section "$OPEN_DEC_TSV" \
        && print_record_divergence_section
    fi
  } > "$PREPARED_TMP"; then
    rm -f -- "$PREPARED_TMP" "$PRESENTATION_TMP"
    PREPARED_TMP=
    PRESENTATION_TMP=
    fm_lock_release "$lock"
    return 1
  fi

  if ! command cat "$PREPARED_TMP"; then
    rm -f -- "$PREPARED_TMP" "$PRESENTATION_TMP"
    PREPARED_TMP=
    PRESENTATION_TMP=
    fm_lock_release "$lock"
    return 1
  fi

  if ! python3 - "$PRESENTATION_TMP" 3<<<"$STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED" <<'PY' | _fm_wake_store status presentation-commit --state "$STATE"; then
import json, sys
prep = json.load(open(sys.argv[1]))
backstops = {}
for line in open(3, encoding="utf-8", errors="surrogateescape").read().splitlines():
    if not line:
        continue
    parts = line.split("\t")
    if len(parts) == 2 and parts[1].isdigit():
        task, ep = parts[0], int(parts[1])
        backstops[task] = max(backstops.get(task, 0), ep)
sys.stdout.write(json.dumps({
    "cursor_updates": prep.get("cursor_updates", {}),
    "backstops": backstops,
    "prune_tasks": prep.get("prune_tasks", []),
}))
PY
    rc=1
  fi

  rm -f -- "$PREPARED_TMP" "$PRESENTATION_TMP"
  PREPARED_TMP=
  PRESENTATION_TMP=
  fm_lock_release "$lock"
  return "$rc"
}

# shellcheck disable=SC2317,SC2329 # Invoked by trap handlers below.
cleanup() {
  local status=$?
  fm_lock_release "$STATE/.claude-autoarm.lock"
  [ -z "$PREPARED_TMP" ] || rm -f -- "$PREPARED_TMP" 2>/dev/null || true
  [ -z "$PRESENTATION_TMP" ] || rm -f -- "$PRESENTATION_TMP" 2>/dev/null || true
  if [ -n "$ACK_BATCH_ID" ]; then
    _fm_wake_store drain ack-abort --state "$STATE" --batch "$ACK_BATCH_ID" >/dev/null 2>&1 || true
  fi
  exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap - HUP TERM

# Verify inbox note acknowledgements against a newline-delimited list of "<seq>\t<id>" pairs.
# Sets HELD_NOTE_IDS_JSON and HELD_SEQS_STR on --keep-unacked-notes pass; returns 1 on refusal.
check_inbox_notes() { # <pairs-tsv>
  local pairs=$1 keep=false ids want states got held_ids id seq state
  HELD_NOTE_FLAGS=()
  HELD_SEQS_STR=
  if [ "$KEEP_UNACKED_NOTES" = true ] && [ "${FM_WAKE_ACK_AWAY_DAEMON:-}" = 1 ] && [ -e "$STATE/.afk" ]; then
    keep=true
  fi
  [ -n "$pairs" ] || return 0
  ids=$(printf '%s\n' "$pairs" | awk -F '\t' '!seen[$2]++ { print $2 }') || return 1
  want=$(printf '%s\n' "$ids" | awk 'END { print NR + 0 }')
  # shellcheck disable=SC2086
  states=$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-inbox.sh" pending $ids 2>/dev/null) || true
  got=$(printf '%s\n' "$states" | awk '$1 == "pending" || $1 == "unknown" || $1 == "handled" { n++ } END { print n + 0 }')
  if [ "$got" != "$want" ]; then
    echo "wake drain: captain inbox note state could not be read; acknowledgement refused" >&2
    return 1
  fi
  held_ids=$(printf '%s\n' "$states" | awk '$1 == "pending" || $1 == "unknown" { print $2 }') || return 1
  [ -n "$held_ids" ] || return 0
  if [ "$keep" = true ]; then
    while IFS=$'\t' read -r seq id; do
      [ -n "$seq" ] || continue
      case $'\n'"$held_ids"$'\n' in
        *$'\n'"$id"$'\n'*) HELD_SEQS_STR="$HELD_SEQS_STR $seq" ;;
      esac
    done <<EOF
$pairs
EOF
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      HELD_NOTE_FLAGS+=(--held-note "$id")
    done <<EOF
$held_ids
EOF
    return 0
  fi
  echo "error: captain inbox notes presented in this range are not acked; acknowledgement refused"
  while IFS= read -r state; do
    id=${state#* }
    case "$state" in
      unknown\ *)
        printf '  %s - its note state cannot be established; make the inbox readable, or run bin/fm-inbox.sh drain --ack %s\n' "$id" "$id"
        ;;
      *)
        printf '  %s - read it, then run bin/fm-inbox.sh drain --ack %s\n' "$id" "$id"
        ;;
    esac
  done <<EOF
$(printf '%s\n' "$states" | awk '$1 == "pending" || $1 == "unknown"')
EOF
  return 1
}

OVERDUE_SECTION=
present_open_work() {
  if [ -e "$STATE/open-loops.json" ] || [ -L "$STATE/open-loops.json" ]; then
    OVERDUE_SECTION=$("$SCRIPT_DIR/fm-open-loops.sh" --present-overdue "$@") || return 1
    [ -z "$OVERDUE_SECTION" ] || printf '%s\n' "$OVERDUE_SECTION"
  fi
  return 0
}

if [ -n "$ACK_THROUGH" ]; then
  if { [ -e "$STATE/open-loops.json" ] || [ -L "$STATE/open-loops.json" ]; }; then
    if [ "${FM_WAKE_ACK_AWAY_DAEMON:-}" != 1 ] || [ ! -e "$STATE/.afk" ]; then
      "$SCRIPT_DIR/fm-open-loops.sh" --check-actions || exit 1
    fi
  fi

  PREP_JSON=$(_fm_wake_store drain ack-prepare --state "$STATE" --actor "$ACTOR" --through "$ACK_THROUGH" --pid "$$" 2>/dev/null) || {
    if [ "$ACTOR" = branch ]; then
      require_branch_eligible_rows || exit 1
    else
      echo "wake drain: queue rows could not be read to check captain inbox notes; acknowledgement refused" >&2
    fi
    exit 1
  }

  eval "$(python3 - 3<<<"$PREP_JSON" <<'PY'
import json, shlex
d = json.loads(open(3, encoding="utf-8").read())
print("PREP_STATUS=" + shlex.quote(d.get("status", "")))
print("ACK_BATCH_ID=" + shlex.quote(d.get("batch_id", "")))
print("PRESENTED_MAX=" + shlex.quote(str(d.get("presented_max", 0))))
pairs = "\n".join(f"{s}\t{nid}" for s, nid in d.get("inbox_pairs", []))
print("INBOX_PAIRS=" + shlex.quote(pairs))
print("ACK_FINGERPRINTS=" + shlex.quote("\n".join(d.get("inactive_outcomes", []))))
print("ACK_NOTICE_FINGERPRINTS=" + shlex.quote("\n".join(d.get("inactive_notices", []))))
PY
)"

  if [ "${PREP_STATUS:-}" = missing_branch_grant ]; then
    require_branch_eligible_rows || exit 1
    exit 1
  fi
  if [ "${PREP_STATUS:-}" != ok ]; then
    echo "wake drain: queue rows could not be read to check captain inbox notes; acknowledgement refused" >&2
    exit 1
  fi
  if [ -z "$ACK_BATCH_ID" ]; then
    echo "wake drain: the acknowledged row set is missing; acknowledgement refused" >&2
    exit 1
  fi

  HELD_NOTE_FLAGS=()
  HELD_SEQS_STR=
  check_inbox_notes "$INBOX_PAIRS" || exit 1

  if ! acknowledge_inactive_outcomes acknowledge "$ACK_FINGERPRINTS" \
    || ! acknowledge_inactive_outcomes acknowledge-notice "$ACK_NOTICE_FINGERPRINTS"; then
    echo "wake drain: inactive outcome receipt could not be recorded safely" >&2
    exit 1
  fi

  # Re-verify inbox notes right before commit in case a note arrived while unlocked.
  check_inbox_notes "$INBOX_PAIRS" || exit 1

  KEEP_FLAGS=()
  [ "$KEEP_UNACKED_NOTES" = false ] || KEEP_FLAGS+=(--keep-unacked-notes)
  COMMIT_RC=0
  COMMIT_JSON=$(_fm_wake_store drain ack-commit --state "$STATE" \
    --batch "$ACK_BATCH_ID" --recovery-generation "$ACK_GENERATION" \
    ${KEEP_FLAGS[@]+"${KEEP_FLAGS[@]}"} \
    ${HELD_NOTE_FLAGS[@]+"${HELD_NOTE_FLAGS[@]}"} 2>/dev/null) || COMMIT_RC=$?
  ACK_BATCH_ID=

  if [ "$COMMIT_RC" -ne 0 ] || [ -z "$COMMIT_JSON" ]; then
    C_STATUS=$(printf '%s' "$COMMIT_JSON" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read() or "{}"); print(d.get("status",""))' 2>/dev/null || true)
    case "$C_STATUS" in
      batch_missing)
        echo "wake drain: the acknowledged row set vanished while the queue lock was released; acknowledgement refused" >&2
        ;;
      missing_branch_grant)
        require_branch_eligible_rows || true
        ;;
      *)
        echo "wake drain: acknowledged wakes could not be consumed safely" >&2
        ;;
    esac
    exit 1
  fi

  eval "$(python3 - "$COMMIT_JSON" <<'PY'
import json, shlex, sys
d = json.loads(sys.argv[1])
print("ACK_REMOVED=" + shlex.quote(str(d.get("removed", 0))))
print("RECOVERY_ACK_MOVED=" + ("true" if d.get("recovery_moved") else "false"))
print("RECOVERY_MARKER_TOKEN=" + shlex.quote(d.get("recovery_token", "")))
print("COMMIT_PRESENTED_MAX=" + shlex.quote(str(d.get("presented_max", 0))))
PY
)"
  PRESENTED_MAX=${COMMIT_PRESENTED_MAX:-$PRESENTED_MAX}

  if [ -n "$HELD_SEQS_STR" ]; then
    printf 'wake drain: kept queued row(s)%s: their captain inbox note is not acked, so the reader that opens the note must ack it\n' "$HELD_SEQS_STR" >&2
  fi

  if [ "$RECOVERY_ACK_MOVED" = false ] && [ "$PRESENTED_MAX" -le "$ACK_THROUGH" ] \
    && { [ -e "$STATE/open-loops.json" ] || [ -L "$STATE/open-loops.json" ]; }; then
    "$SCRIPT_DIR/fm-open-loops.sh" --complete-actions || exit 1
  fi

  if [ "$ACK_REMOVED" -eq 0 ] && [ "$PRESENTED_MAX" -gt "$ACK_THROUGH" ]; then
    case "$RECOVERY_MARKER_TOKEN" in
      pending:*|announced:*)
        printf 'wake drain: nothing was acknowledged through %s (none of your presented wake rows is at or below it); the current wake is row %s: run bin/fm-wake-drain.sh --ack-through %s --recovery-generation %s after handling it\n' \
          "$ACK_THROUGH" "$PRESENTED_MAX" "$PRESENTED_MAX" "${RECOVERY_MARKER_TOKEN##*:}" >&2
        ;;
      *)
        printf 'wake drain: nothing was acknowledged through %s (none of your presented wake rows is at or below it); the current wake is row %s: re-run bin/fm-wake-drain.sh and use the WAKE_ACK_REQUIRED command it prints\n' \
          "$ACK_THROUGH" "$PRESENTED_MAX" >&2
        ;;
    esac
  elif [ "$RECOVERY_ACK_MOVED" = true ]; then
    printf 'wake drain: acknowledged wakes through %s (%s row(s) consumed), but a newer recovery episode is pending; re-run bin/fm-wake-drain.sh and use the new WAKE_ACK_REQUIRED command\n' \
      "$ACK_THROUGH" "$ACK_REMOVED" >&2
  fi
  exit 0
fi

# Presentation & --reemit modes.
GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
if [ "$REEMIT" = true ]; then
  if ! fm_lock_try_acquire "$STATE/.claude-autoarm.lock"; then
    QLEN=$(_fm_wake_store wake count --readonly --state "$STATE" 2>/dev/null || printf '0')
    printf 'deferred (%s) - %s record(s) are queued and stay durable. The Stop hook starts the handling turn that drains them; do not run bin/fm-wake-drain.sh from this re-emit.\n' \
      'context re-emit while wake delivery ownership is being decided' "$QLEN"
    FM_GUARD_DELIVERY_DEFERRED=1 "$SCRIPT_DIR/fm-guard.sh" || true
    exit 0
  fi
  fm_lock_release "$STATE/.claude-autoarm.lock"
fi

REEMIT_FLAG=()
[ "$REEMIT" = false ] || REEMIT_FLAG+=(--reemit --grace "$GRACE")
PRESENT_JSON=$(_fm_wake_store drain present --state "$STATE" --actor "$ACTOR" ${REEMIT_FLAG[@]+"${REEMIT_FLAG[@]}"}) || {
  echo "wake drain: wake queue could not be presented safely" >&2
  exit 1
}

eval "$(python3 - 3<<<"$PRESENT_JSON" <<'PY'
import json, shlex
d = json.loads(open(3, encoding="utf-8").read())
print("DRAIN_STATUS=" + shlex.quote(d.get("status", "")))
print("DEFER_REASON=" + shlex.quote(d.get("defer_reason", "")))
print("QLEN=" + shlex.quote(str(d.get("qlen", 0))))
print("RAW_ROWS=" + shlex.quote("\n".join(d.get("raw_lines", []))))
print("ACK_THROUGH_SEQ=" + shlex.quote(str(d.get("ack_through", 0))))
print("RECOVERY_TOKEN=" + shlex.quote(d.get("recovery_token", "")))
print("RECOVERY_GEN=" + shlex.quote(d.get("recovery_generation", "")))
print("RECOVERY_ACK_REQ=" + ("true" if d.get("recovery_ack_required") else "false"))
print("LEDGER_RESURFACE=" + ("true" if d.get("ledger_resurface") else "false"))
print("BRANCH_HELD_COUNT=" + shlex.quote(str(d.get("branch_held_count", 0))))
seqs = [str(s) for s in d.get("branch_held_seqs", [])]
shown = ",".join(seqs[:20]) + (",..." if len(seqs) > 20 else "")
print("BRANCH_HELD_SEQS_STR=" + shlex.quote(shown))
retired = [str(r) for r in d.get("retired", [])]
print("RETIRED_COUNT=" + shlex.quote(str(len(retired))))
print("RETIRED_ROWS=" + shlex.quote("\n".join(retired)))
PY
)"

if [ "${RETIRED_COUNT:-0}" -gt 0 ]; then
  printf 'wake drain: retired %s unusable queue row(s):\n%s\n' "$RETIRED_COUNT" "$RETIRED_ROWS" >&2
fi

case "$DRAIN_STATUS" in
  deferred)
    printf 'deferred (%s) - %s record(s) are queued and stay durable. The Stop hook starts the handling turn that drains them; do not run bin/fm-wake-drain.sh from this re-emit.\n' \
      "$DEFER_REASON" "$QLEN"
    FM_GUARD_DELIVERY_DEFERRED=1 "$SCRIPT_DIR/fm-guard.sh" || true
    exit 0
    ;;
  missing_branch_grant)
    require_branch_eligible_rows || exit 1
    exit 1
    ;;
  empty)
    present_open_work || exit 1
    if [ -n "$OVERDUE_SECTION" ]; then
      case "$RECOVERY_TOKEN" in
        ''|acked:*|*:downtime:*)
          RECOVERY_TOKEN=$(_fm_wake_store drain begin-overdue-recovery --state "$STATE") || {
            echo "wake drain: decision recovery could not begin handling safely" >&2
            exit 1
          }
          RECOVERY_GEN=${RECOVERY_TOKEN##*:}
          RECOVERY_ACK_REQ=true
          ;;
      esac
    fi
    (print_status_presentation) || true
    print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
    if [ "$RECOVERY_ACK_REQ" = true ] && [ -n "$RECOVERY_GEN" ]; then
      printf 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-through 0 --recovery-generation %s\n' "$RECOVERY_GEN" >&2
    fi
    assert_watcher_liveness
    exit "$BRANCH_OUTCOMES_RC"
    ;;
  branch_held)
    present_open_work || exit 1
    if [ "${BRANCH_HELD_COUNT:-0}" -gt 0 ]; then
      printf 'WAKE ROWS HELD BY SUPERVISION BRANCH: %s queued row(s) (%s) are granted to the live supervision branch, which presents and acknowledges them.\n' \
        "$BRANCH_HELD_COUNT" "${BRANCH_HELD_SEQS_STR:-unknown}"
    fi
    (print_status_presentation) || true
    print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
    assert_watcher_liveness
    exit "$BRANCH_OUTCOMES_RC"
    ;;
  ok)
    if [ "$LEDGER_RESURFACE" = true ]; then
      present_open_work --include-standing || exit 1
    else
      present_open_work || exit 1
    fi
    case "${FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT:-0}" in
      0|''|*[!0-9]*) ;;
      *) sleep "$FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT" ;;
    esac
    if [ -n "$RAW_ROWS" ]; then
      printf '%s\n' "$RAW_ROWS" || exit "$?"
    fi
    if [ "$LEDGER_RESURFACE" = true ]; then
      "$SCRIPT_DIR/fm-open-loops.sh" --digest || exit 1
    fi
    case "$RECOVERY_TOKEN" in
      pending:*|announced:*|acked:*) ;;
      *) echo "wake drain: durable wakes have no recovery generation" >&2; exit 1 ;;
    esac
    printf 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-through %s --recovery-generation %s\n' \
      "$ACK_THROUGH_SEQ" "$RECOVERY_GEN" >&2
    (print_status_presentation "$RAW_ROWS") || true
    print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
    assert_watcher_liveness
    exit "$BRANCH_OUTCOMES_RC"
    ;;
  *)
    echo "wake drain: unexpected store drain state: ${DRAIN_STATUS:-unknown}" >&2
    exit 1
    ;;
esac
