#!/usr/bin/env bash
# fm-idle-session-reap.sh - clean up finished worker sessions whose work has landed.
#
# Usage:
#   fm-idle-session-reap.sh scan                 Print one row per task metadata record in this home; never run teardown or publish the report.
#   fm-idle-session-reap.sh reap [--only <id>...] Scan, then run bin/fm-teardown.sh on reap-ready tasks (all, or matching --only IDs), and reconcile pool wakes.
#   fm-idle-session-reap.sh report               Print the stored reap report and read-only pool evidence without mutating state.
#
# A finished worker keeps its agent process until bin/fm-teardown.sh runs.
# This sweep makes cleanup of the unambiguous cases independent of the
# supervising model. It decides nothing about landing: bin/fm-teardown.sh is
# the sole authority, and this script only picks which tasks are worth asking
# it about. It never passes --force or bypasses teardown's safety gates.
# Its automatic admission marker excludes the attended recorded-bundle exception
# owned by bin/fm-teardown.sh's header: bundle-only preservation still refuses.
#
# A task is reap-ready only when ALL of these hold:
#   - it is an ordinary ship or scout (never a secondmate, never a remote task);
#   - its harness reports a semantic busy state of idle (unknown is never idle:
#     bin/fm-busy-lib.sh);
#   - no steering message is waiting unhandled in state/<id>.inbox/;
#   - no declared wait stands according to bin/fm-status-event-lib.sh's
#     canonical status_declared_wait_line reader and predicates;
#   - its newest status event is `done` and the keyed decision fold has nothing
#     open;
#   - the durable captain-hold `open` predicate confirms no open captain call
#     (an open call or an inconclusive read is parked, not reaped);
#   - no open captain hold in this home, or in any local home above a
#     secondmate home, declares the task's project frozen
#     (`fm-captain-hold.sh frozen`, asked last, once every other gate here
#     passes; a freeze or an inconclusive read is parked with its reason, never
#     offered to teardown, and needs no refusal memo because the next sweep
#     after the hold is answered finds it eligible);
#   - landing evidence exists locally, without any forge call: a scout needs a
#     nonempty regular data/<id>/report.md, and a ship needs the merge poll's
#     state/<id>.pr-poll-merge-notified marker for the PR recorded in its meta;
#   - both the `done` timestamp and the evidence mtime are known and at least
#     30 minutes old; an unknown or future age remains ineligible;
#   - no refusal from a recent teardown attempt still stands (see below).
# A ship that is done but has no merge marker is awaiting its pipeline or its
# merge and is reported, not reaped.
# An ordinary ship or scout whose earlier admitted teardown began closing its
# slot and was then interrupted (derived via `bin/fm_copy_custody.py owes-slot`:
# `<meta, custody-close/backlog-close, treehouse-state.json>`) is reap-ready on
# that debt unless its worker reads busy again or a refusal still stands:
# that teardown may already have retired the busy state and status the gates
# above read.
# Standing declared waits are PARKED with their reason before busy-state and
# steering-inbox classification, including busy, unknown, and idle workers.
# bin/fm-status-event-lib.sh owns configured wait verbs and wait retraction.
# Other latest-event parked states (blocked, needs-decision, failed) also retain
# their reasons; reporting never authorizes cleanup.
# Automatic teardown admission uses this same classifier from
# bin/fm-idle-reap-lib.sh under the task control and metadata locks, before
# destructive cleanup, so a scan verdict cannot authorize stale eligibility.
# The sweep sets the internal FM_IDLE_REAP_ADMISSION=1 marker for that check.
#
# A teardown refusal is reported, not bypassed.
# The refusal reason is recorded in state/.idle-reap/<id>.refused together with
# the status line it was made against, and the task is not offered to teardown
# again until its newest status line changes or six hours pass.
# A refusal because the other supervision actor holds the task's lease
# (FM_LEASE_REFUSE_EXIT) is transient and records nothing. So is the
# teardown's project-lock contention (FM_PROJECT_LOCK_BUSY_EXIT): before it
# closes anything, the reaper's teardown never waits in the project-lock queue,
# so that exit has closed nothing and the next sweep retries it. After closure
# its short return stage, and every admission of a retry that still owes a
# pool slot return, waits in that queue with the same measured stall bound as
# every other waiter. A stalled wait exits FM_PROJECT_LOCK_BUSY_EXIT with the
# durable owed-slot state preserved, reported by the open-work ledger, and the
# next sweep selects the task by that state and retries it. So does a teardown
# that goes silent for the stall interval below while that slot remains owed: the wait has no total bound of its own, the
# stall interval is what ends it, and the stop records no refusal memo for it.
# A lock error is recorded as a refusal (bin/fm-teardown.sh's header owns the
# mechanics).
#
# `scan` rows are tab-separated: <class> <task-id> <kind> <age-secs> <detail>.
# Classes: reap, wait-grace, refused, parked, awaiting-pipeline, awaiting-merge,
# scout-noreport, idle-unreported, steer-pending, active, secondmate, remote.
# `reap` adds the result rows reaped, teardown-refused, teardown-timeout,
# lease-skipped, and lock-skipped, and publishes the complete row set atomically to
# state/idle-sessions.report so the parked sessions and their pause reasons
# can be read without rerunning the scan.
#
# At most 3 teardowns start per `reap` run. A teardown is stopped only when it
# prints nothing and its process tree burns no CPU for FM_IDLE_REAP_TEARDOWN_STALL_SECS
# (default: the repo-wide quiet interval of fm_progress_quiet_secs), never for taking
# long: a teardown that waits its turn in the project-lock queue or returns a pool slot
# on a loaded host has run for hours (bin/fm-duration.py recorded 6884 s), and a
# wall-clock cap would kill that healthy work and park its task behind a refusal memo.
# A home-local single-flight lock keeps overlapping sweeps from queuing.
# bin/fm-watch.sh starts `reap` detached; docs/configuration.md owns the
# FM_IDLE_REAP_INTERVAL setting and deadline behavior.
#
# Test seam: FM_IDLE_REAP_TEARDOWN_BIN replaces bin/fm-teardown.sh.
# Regression coverage: tests/fm-idle-session-reap.test.sh.
set -u
LC_ALL=C
export LC_ALL

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
REAP_DIR="$STATE/.idle-reap"
REPORT="$STATE/idle-sessions.report"
LOCK="$STATE/.idle-reap.lock"

# shellcheck source=bin/fm-idle-reap-lib.sh
. "$SCRIPT_DIR/fm-idle-reap-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-project-lock-lib.sh
. "$SCRIPT_DIR/fm-project-lock-lib.sh"

TEARDOWN_BIN="${FM_IDLE_REAP_TEARDOWN_BIN:-$SCRIPT_DIR/fm-teardown.sh}"
TEARDOWN_STALL_SECS=${FM_IDLE_REAP_TEARDOWN_STALL_SECS:-}
case "$TEARDOWN_STALL_SECS" in ''|*[!0-9]*|0*) TEARDOWN_STALL_SECS=$(fm_progress_quiet_secs) ;; esac

usage() {
  sed -n '2,/^set -u$/s/^# \{0,1\}//p' "$0" | sed '$d'
}

die() {
  printf 'fm-idle-session-reap: %s\n' "$*" >&2
  exit 2
}

NOW=0
case "${FM_CUSTODY_NOW_OVERRIDE:-}" in
  ''|*[!0-9]*) fm_epoch_seconds_to NOW ;;
  *) NOW=$((10#$FM_CUSTODY_NOW_OVERRIDE)) ;;
esac

# Tab and newline would break the row format; a detail is also capped so one
# very long status line cannot flood the report.
clean_detail() {  # <text> -> single-line text on stdout
  local text=$1
  text=${text//$'\t'/ }
  text=${text//$'\n'/ }
  [ "${#text}" -le 240 ] || text="${text:0:240}..."
  printf '%s' "$text"
}

record_refusal() {  # <task-id> <status-line> <reason>
  local tmp
  mkdir -p "$REAP_DIR" 2>/dev/null || return 0
  tmp=$(mktemp "$REAP_DIR/.refused.XXXXXX" 2>/dev/null) || return 0
  if printf 'fm-idle-reap-refused-v1\n%s\n%s\n%s\n' "$NOW" "$2" "$(clean_detail "$3")" > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$REAP_DIR/$1.refused"; then
    :
  else
    rm -f -- "$tmp"
  fi
}

# A memo for a task whose record is gone describes nothing; drop it.
prune_refusals() {
  local memo id
  [ -d "$REAP_DIR" ] || return 0
  for memo in "$REAP_DIR"/*.refused; do
    [ -e "$memo" ] || continue
    id=${memo##*/}
    id=${id%.refused}
    [ -e "$STATE/$id.meta" ] || rm -f -- "$memo"
  done
}

ROWS=()
add_row() {  # <class> <task-id> <kind> <age> <detail>
  ROWS+=("$1"$'\t'"$2"$'\t'"$3"$'\t'"$4"$'\t'"$(clean_detail "$5")")
}

# A reap-ready row is superseded by the row for what teardown then did.
replace_reap_row() {  # <task-id>
  local row kept=()
  for row in "${ROWS[@]}"; do
    case "$row" in reap$'\t'"$1"$'\t'*) continue ;; esac
    kept+=("$row")
  done
  ROWS=()
  [ "${#kept[@]}" -eq 0 ] || ROWS=("${kept[@]}")
}

REAP_READY=()
REAP_READY_LINES=()

classify_task() {
  fm_idle_reap_classify "$FM_HOME" "$STATE" "$DATA" "$1"
  add_row "$IDLE_REAP_CLASS" "$1" "$IDLE_REAP_KIND" "$IDLE_REAP_AGE" "$IDLE_REAP_DETAIL"
  if [ "$IDLE_REAP_CLASS" = reap ]; then
    REAP_READY+=("$1")
    REAP_READY_LINES+=("$IDLE_REAP_LAST")
  fi
}

scan_all() {
  local meta id
  ROWS=()
  REAP_READY=()
  REAP_READY_LINES=()
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in
      ''|.*|*[!A-Za-z0-9._-]*) continue ;;
    esac
    classify_task "$id"
  done
}

print_rows() {
  local row
  [ "${#ROWS[@]}" -gt 0 ] || return 0
  for row in "${ROWS[@]}"; do
    printf '%s\n' "$row"
  done
}

publish_report() {
  local tmp
  mkdir -p "$REAP_DIR" 2>/dev/null || return 0
  tmp=$(mktemp "$REAP_DIR/.report.XXXXXX" 2>/dev/null) || return 0
  if { printf '# fm-idle-session-reap %s\n' "$NOW"; print_rows; } > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$REPORT"; then
    :
  else
    rm -f -- "$tmp"
  fi
}

# The first output line that names a refusal, or nothing.
first_refusal_line() {  # <teardown-output>
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      REFUSED*|error:*|refused*)
        printf '%s' "$line"
        return 0
        ;;
    esac
  done <<EOF
$1
EOF
}

REAP_FAILED_IDS=()

reap_one() {  # <task-id> <status-line>
  local id=$1 last=$2 out rc=0 reason
  replace_reap_row "$id"
  out=$(FM_HOME="$FM_HOME" FM_IDLE_REAP_ADMISSION=1 \
    fm_run_progress "$TEARDOWN_STALL_SECS" "$TEARDOWN_BIN" "$id" </dev/null 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    rm -f -- "$REAP_DIR/$id.refused"
    add_row reaped "$id" - - "teardown completed"
    return 0
  fi
  if [ "$rc" -eq "$FM_LEASE_REFUSE_EXIT" ]; then
    add_row lease-skipped "$id" - - "another supervision actor holds the task lease"
    return 0
  fi
  if [ "$rc" -eq "$FM_PROJECT_LOCK_BUSY_EXIT" ]; then
    add_row lock-skipped "$id" - - "teardown asked to be retried: another operation holds or is queued for the task's project lock, or a no-mistakes read it needs went silent"
    return 0
  fi
  # The first line that names a refusal is the reason; fall back to the last
  # output line, then to the exit status.
  reason=$(first_refusal_line "$out")
  [ -n "$reason" ] || reason=${out##*$'\n'}
  [ -n "$reason" ] || reason="exit status $rc"
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    if fm_idle_reap_owes_slot_return "$FM_HOME" "$STATE" "$id"; then
      add_row teardown-timeout "$id" - - "teardown made no output or CPU progress for ${TEARDOWN_STALL_SECS}s; its pool slot return is pending and the next sweep retries it"
      REAP_FAILED_IDS+=("$id")
      return 0
    fi
    add_row teardown-timeout "$id" - - "teardown made no output or CPU progress for ${TEARDOWN_STALL_SECS}s"
  else
    add_row teardown-refused "$id" - - "$reason"
  fi
  REAP_FAILED_IDS+=("$id")
  record_refusal "$id" "$last" "$reason"
}

emit_pool_wakes() {
  local wakes_file emit_list wake_dir row key msg tid cls blk delivered_str=''
  local -a only_ids=("$@")
  wakes_file="$REAP_DIR/pool-wakes.json"
  mkdir -p "$REAP_DIR" 2>/dev/null || return 0
  wake_dir=$(mktemp -d "$REAP_DIR/.wake.XXXXXX" 2>/dev/null) || return 0
  python3 -I "$SCRIPT_DIR/fm_copy_custody.py" classify-pool \
      --home "$FM_HOME" --state-dir "$STATE" --data-dir "$DATA" --config-dir "$CONFIG" \
      --format json > "$wake_dir/pool.json" 2>/dev/null || { rm -rf -- "$wake_dir"; return 0; }
  : > "$wake_dir/failed"
  : > "$wake_dir/only"
  : > "$wake_dir/refused"
  : > "$wake_dir/eligible"
  [ "${#REAP_FAILED_IDS[@]}" -eq 0 ] || printf '%s\n' "${REAP_FAILED_IDS[@]}" > "$wake_dir/failed"
  [ "${#only_ids[@]}" -eq 0 ] || printf '%s\n' "${only_ids[@]}" > "$wake_dir/only"
  [ "${#REAP_READY[@]}" -eq 0 ] || printf '%s\n' "${REAP_READY[@]}" > "$wake_dir/eligible"
  for row in ${ROWS[@]+"${ROWS[@]}"}; do
    case "$row" in refused$'\t'*) tid=${row#*$'\t'}; printf '%s\n' "${tid%%$'\t'*}" >> "$wake_dir/refused" ;; esac
  done
  emit_list=$(WAKES_FILE="$wakes_file" REAP_DIR="$REAP_DIR" WAKE_DIR="$wake_dir" NOW_EPOCH="$NOW" \
    python3 -I - <<'PY'
import json, os, pathlib, re

wake_dir = pathlib.Path(os.environ["WAKE_DIR"])


def id_set(name):
    return {x.strip() for x in (wake_dir / name).read_text(encoding="utf-8").splitlines() if x.strip()}


data = json.loads((wake_dir / "pool.json").read_text(encoding="utf-8") or "{}")
slots = data.get("slots") or []
wakes_path = pathlib.Path(os.environ["WAKES_FILE"])
reap_dir = pathlib.Path(os.environ["REAP_DIR"])
now = int(os.environ["NOW_EPOCH"])
t_rewake = int(data.get("t_rewake") or 1800)
failed_ids = id_set("failed")
only_ids = id_set("only")
refused_ids = id_set("refused")
eligible_ids = id_set("eligible")

prior = {}
if wakes_path.is_file() and not wakes_path.is_symlink():
    try:
        raw = json.loads(wakes_path.read_text(encoding="utf-8"))
        if isinstance(raw, dict):
            prior = raw
    except Exception:
        prior = {}

if not slots and not failed_ids and not prior:
    raise SystemExit(0)

incidents = []
for sr in slots:
    cls = str(sr.get("slot_class") or "")
    tid = sr.get("task_id") or f"slot:{sr.get('slot_name') or 'unknown'}"
    blocker = str(sr.get("blocker") or "none")
    detail = str(sr.get("detail") or "")
    emit = False
    if cls in ("FAILED", "HELD", "HELD-UNVERIFIED", "ORPHAN", "DEAD"):
        emit = True
    elif cls == "FINISHED":
        if tid in failed_ids or tid in refused_ids:
            blocker = "return-declined"
            emit = True
        elif only_ids and tid in only_ids and tid not in eligible_ids:
            blocker = "not-eligible"
            emit = True
    elif cls in ("LIVE", "QUIET") and only_ids and tid in only_ids:
        blocker = "not-eligible"
        emit = True
    if not emit:
        continue
    incidents.append((tid, cls, blocker, detail))

# Dedupe keyed strictly by (id, class, blocker), persisting across queue acks and re-raising at T_rewake.
# Do NOT record newly due wakes as sent until fm_wake_append succeeds.
for tid, cls, blocker, detail in incidents:
    k_str = f"{tid}\t{cls}\t{blocker}"
    prev = prior.get(k_str)
    last_at = int(prev.get("last_wake_epoch", 0)) if isinstance(prev, dict) else 0
    if not prev or (now - last_at >= t_rewake):
        safe_id = re.sub(r"[^A-Za-z0-9._:-]+", "_", tid)
        safe_cls = re.sub(r"[^A-Za-z0-9._:-]+", "_", cls)
        safe_blk = re.sub(r"[^A-Za-z0-9._:-]+", "_", blocker)
        wkey = f"pool:{safe_id}:{safe_cls}:{safe_blk}"
        msg = f"check: {wkey} - {detail}".replace("\t", " ").replace("\n", " ")[:220]
        clean_tid = tid.replace("\t", " ").replace("\n", " ")
        clean_cls = cls.replace("\t", " ").replace("\n", " ")
        clean_blk = blocker.replace("\t", " ").replace("\n", " ")
        print(f"{clean_tid}\t{clean_cls}\t{clean_blk}\t{wkey}\t{msg}")
PY
  ) || { rm -rf -- "$wake_dir"; return 0; }
  if [ -n "$emit_list" ]; then
    while IFS=$'\t' read -r tid cls blk key msg; do
      [ -n "$key" ] || continue
      if fm_wake_append check "$key" "$msg" >/dev/null 2>&1; then
        delivered_str="${delivered_str}${tid}"$'\t'"${cls}"$'\t'"${blk}"$'\n'
      fi
    done <<EOF
$emit_list
EOF
  fi
  WAKES_FILE="$wakes_file" REAP_DIR="$REAP_DIR" WAKE_DIR="$wake_dir" NOW_EPOCH="$NOW" \
    DELIVERED_KEYS="$delivered_str" \
    python3 -I - <<'PY' >/dev/null 2>&1 || true
import json, os, pathlib

wake_dir = pathlib.Path(os.environ["WAKE_DIR"])


def id_set(name):
    return {x.strip() for x in (wake_dir / name).read_text(encoding="utf-8").splitlines() if x.strip()}


data = json.loads((wake_dir / "pool.json").read_text(encoding="utf-8") or "{}")
slots = data.get("slots") or []
wakes_path = pathlib.Path(os.environ["WAKES_FILE"])
reap_dir = pathlib.Path(os.environ["REAP_DIR"])
now = int(os.environ["NOW_EPOCH"])
failed_ids = id_set("failed")
only_ids = id_set("only")
refused_ids = id_set("refused")
eligible_ids = id_set("eligible")
delivered = {ln for ln in os.environ.get("DELIVERED_KEYS", "").splitlines() if ln}

prior = {}
if wakes_path.is_file() and not wakes_path.is_symlink():
    try:
        raw = json.loads(wakes_path.read_text(encoding="utf-8"))
        if isinstance(raw, dict):
            prior = raw
    except Exception:
        prior = {}

if not slots and not failed_ids and not prior:
    raise SystemExit(0)

active_incidents = []
for sr in slots:
    cls = str(sr.get("slot_class") or "")
    tid = sr.get("task_id") or f"slot:{sr.get('slot_name') or 'unknown'}"
    blocker = str(sr.get("blocker") or "none")
    emit = False
    if cls in ("FAILED", "HELD", "HELD-UNVERIFIED", "ORPHAN", "DEAD"):
        emit = True
    elif cls == "FINISHED":
        if tid in failed_ids or tid in refused_ids:
            blocker = "return-declined"
            emit = True
        elif only_ids and tid in only_ids and tid not in eligible_ids:
            blocker = "not-eligible"
            emit = True
    elif cls in ("LIVE", "QUIET") and only_ids and tid in only_ids:
        blocker = "not-eligible"
        emit = True
    if emit:
        active_incidents.append((tid, cls, blocker))

next_map = {}
for tid, cls, blocker in active_incidents:
    clean_tid = tid.replace("\t", " ").replace("\n", " ")
    clean_cls = cls.replace("\t", " ").replace("\n", " ")
    clean_blk = blocker.replace("\t", " ").replace("\n", " ")
    k_str = f"{clean_tid}\t{clean_cls}\t{clean_blk}"
    if k_str in delivered:
        next_map[k_str] = {"id": tid, "class": cls, "blocker": blocker, "last_wake_epoch": now}
    elif k_str in prior:
        next_map[k_str] = prior[k_str]

unready = {
    (sr.get("task_id") or f"slot:{sr.get('slot_name') or 'unknown'}", str(sr.get("slot_class") or ""))
    for sr in slots
    if sr.get("slot_class") in ("LIVE", "QUIET")
    or (sr.get("slot_class") == "FINISHED" and (sr.get("task_id") or f"slot:{sr.get('slot_name') or 'unknown'}") not in eligible_ids)
}
for k_str, ent in prior.items():
    if isinstance(ent, dict) and ent.get("blocker") == "not-eligible" and (ent.get("id"), ent.get("class")) in unready:
        next_map.setdefault(k_str, ent)

if next_map or wakes_path.exists():
    reap_dir.mkdir(parents=True, exist_ok=True)
    tmp = reap_dir / f".pool-wakes.{os.getpid()}.json"
    tmp.write_text(json.dumps(next_map, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, wakes_path)
PY
  rm -rf -- "$wake_dir"
}

cmd_scan() {
  [ -d "$STATE" ] || die "state directory not found: $STATE"
  scan_all
  print_rows
}

cmd_report() {
  [ -d "$STATE" ] || die "state directory not found: $STATE"
  if [ -r "$REPORT" ] && [ ! -L "$REPORT" ]; then
    cat "$REPORT"
  fi
  python3 -I "$SCRIPT_DIR/fm_copy_custody.py" classify-pool \
    --home "$FM_HOME" --state-dir "$STATE" --data-dir "$DATA" --config-dir "$CONFIG" --format table 2>/dev/null || true
  python3 -I "$SCRIPT_DIR/fm_copy_custody.py" classify-pool \
    --home "$FM_HOME" --state-dir "$STATE" --data-dir "$DATA" --config-dir "$CONFIG" --format heartbeat 2>/dev/null || true
}

cmd_reap() {
  local i started=0 tid match oid
  local -a only_ids=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --only)
        shift
        [ "$#" -gt 0 ] || die "--only requires at least one task id"
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --only) break ;;
            -*) die "unexpected option in reap: $1" ;;
            *) only_ids+=("$1"); shift ;;
          esac
        done
        ;;
      *) die "usage: fm-idle-session-reap.sh reap [--only <id>...]" ;;
    esac
  done
  [ -d "$STATE" ] || die "state directory not found: $STATE"
  fm_lock_try_acquire "$LOCK" || exit 0
  trap 'fm_lock_release "$LOCK"' EXIT
  REAP_FAILED_IDS=()
  prune_refusals
  scan_all
  if [ "${#REAP_READY[@]}" -gt 0 ]; then
    for i in "${!REAP_READY[@]}"; do
      tid="${REAP_READY[$i]}"
      if [ "${#only_ids[@]}" -gt 0 ]; then
        match=0
        for oid in "${only_ids[@]}"; do
          [ "$oid" = "$tid" ] && { match=1; break; }
        done
        [ "$match" -eq 1 ] || continue
      else
        [ "$started" -lt 3 ] || break
      fi
      started=$((started + 1))
      reap_one "$tid" "${REAP_READY_LINES[$i]}"
    done
  fi
  emit_pool_wakes ${only_ids[@]+"${only_ids[@]}"}
  publish_report
  print_rows
}

case "${1:-}" in
  scan) [ "$#" -eq 1 ] || die "usage: fm-idle-session-reap.sh scan|reap [--only <id>...]|report"; cmd_scan ;;
  reap) shift; cmd_reap "$@" ;;
  report) [ "$#" -eq 1 ] || die "usage: fm-idle-session-reap.sh scan|reap [--only <id>...]|report"; cmd_report ;;
  -h|--help) usage ;;
  *) die "usage: fm-idle-session-reap.sh scan|reap [--only <id>...]|report" ;;
esac
