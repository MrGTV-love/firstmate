#!/usr/bin/env bash
# tests/fm-supervision-fork-budget.test.sh - helper-level supervision budgets.
# The counter measures subshell-depth transitions, not all process starts;
# its bounds are helper-level budgets. For exact fork and spawn counts and
# host process-creation rates before/after, see:
# data/fm-supervision-fork-budget/evidence/R1-evidence.md
#
# User-supplied measurements from that evidence report compare main fd9b8b02
# with branch 400ec4b5, counting every fork and posix_spawn (not this counter):
#   quiet watcher poll cycle: 2,157 -> 366 process starts (-83%);
#   scan_signals quiet pass: 1,375 -> 83 starts;
#   owner-watchdog tick: 38 -> 13 starts;
#   crew-state pass over 44 live tasks: 12,203 -> 8,216 starts, with all 44
#     outputs byte-identical;
#   fleet snapshot on a frozen home: 13,756 -> 12,774 starts (summary),
#     14,404 -> 13,421 (json), byte-identical after dropping time fields.
# Host rates used the same sampler (host-rate.sh 240 5), the same 240-second
# window, and 8 lab watchers on a frozen copy of the same 38 tasks, in 3 paired
# rounds. Idle host rates ranged from 2,197 to 2,529 process starts/second;
# watchers added +221/second on main versus +37/second on the branch on average
# (-83%). Live homes have no after sample until rollout.
#
# These fixtures guard against per-row and per-task subshell growth in the hot
# helpers; they do not reproduce the whole-cycle measurements above.
#
# The optimized helpers must also answer exactly as the pipelines they replace
# did, because the same functions gate teardown and liveness decisions. The
# equivalence cases embed the replaced pipelines as references and compare both
# on the same inputs under the distinct Bash versions selected below, in C and
# an available UTF-8 locale.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-supervision-fork-budget)
fm_git_identity fmtest fmtest@example.invalid

# Every distinct Bash this host offers: the running one, stock /bin/bash, and
# whatever `bash` resolves to on PATH.
test_interpreters() {
  local seen='' candidate version
  for candidate in "${BASH:-bash}" /bin/bash "$(command -v bash 2>/dev/null || true)"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] || continue
    # shellcheck disable=SC2016 # Expanded by the candidate interpreter.
    version=$("$candidate" -c 'printf "%s" "$BASH_VERSION"' 2>/dev/null) || continue
    case " $seen " in *" $version "*) continue ;; esac
    seen="$seen $version"
    printf '%s\n' "$candidate"
  done
}

test_locales() {
  printf '%s\n' C
  if locale -a 2>/dev/null | grep -qx 'C.UTF-8'; then
    printf '%s\n' C.UTF-8
  elif locale -a 2>/dev/null | grep -qx 'en_US.UTF-8'; then
    printf '%s\n' en_US.UTF-8
  fi
}

# Run <script> under every interpreter and locale; any output is a mismatch
# report and fails the case.
run_everywhere() {  # <label> <script> [args...]
  local label=$1 script=$2 interpreter loc out
  shift 2
  while IFS= read -r interpreter; do
    while IFS= read -r loc; do
      out=$(LC_ALL=$loc "$interpreter" "$script" "$ROOT" "$@" 2>&1) \
        || fail "$label failed under $interpreter ($loc): $out"
      [ -z "$out" ] || fail "$label differs under $interpreter ($loc):"$'\n'"$out"
    done < <(test_locales)
  done < <(test_interpreters)
}

# The counter mechanism for the helper-level budgets described in the header.
# A measured script sources this after setup. The inherited DEBUG trap appends
# one byte to $FMB_LOG whenever BASH_SUBSHELL exceeds that shell's previous
# observed depth; the log length counts those transitions, not process starts.
COUNTER="$TMP_ROOT/counter.sh"
cat > "$COUNTER" <<'SH'
set -T
_FMB_PREV=0
trap '_fmb_d=$BASH_SUBSHELL; [ "$_fmb_d" -le "$_FMB_PREV" ] || printf x >> "$FMB_LOG"; _FMB_PREV=$_fmb_d' DEBUG
SH

# Run <script> once and print its measured subshell-depth transition count.
subshells_of() {  # <script> [args...]
  local script=$1 log="$TMP_ROOT/fmb.log" out
  shift
  : > "$log"
  out=$(FMB_LOG="$log" COUNTER="$COUNTER" "${BASH:-bash}" "$script" "$ROOT" "$@" 2>&1) \
    || fail "measured script failed: $out"
  [ -z "$out" ] || fail "measured script printed: $out"
  wc -c < "$log" | tr -d ' '
}

# --- the no-mistakes run ledger ----------------------------------------------

test_run_ledger_scan_starts_no_subshell_per_row() {
  local dir="$TMP_ROOT/ledger" script="$TMP_ROOT/ledger.sh" sha i count
  mkdir -p "$dir/wt"
  git -C "$dir/wt" init -q
  git -C "$dir/wt" commit -q --allow-empty -m init
  sha=$(git -C "$dir/wt" rev-parse --short=8 HEAD)
  : > "$dir/list"
  i=0
  while [ "$i" -lt 200 ]; do
    i=$((i + 1))
    printf 'failed other/branch-%s 0123456 2026-09-30 11:00\n' "$i" >> "$dir/list"
  done
  printf 'completed fm/task %s 2026-10-01 12:00\n' "$sha" >> "$dir/list"
  cat > "$script" <<'SH'
root=$1 dir=$2
. "$root/bin/fm-nm-run-lib.sh"
list=$(cat "$dir/list")
. "$COUNTER"
fm_nm_runs_status_for_worktree "$dir/wt" fm/task "$list" > "$dir/result"
trap - DEBUG
SH
  count=$(subshells_of "$script" "$dir")
  [ "$(cat "$dir/result")" = completed ] \
    || fail "the ledger read must still attribute the branch's run: $(cat "$dir/result")"
  # One git read for the worktree head and a few for the matching row. A subshell
  # per ledger row would be 200 or more.
  [ "$count" -le 20 ] \
    || fail "reading a 201-row run ledger entered $count subshells; the bound is 20 (one per row is the old cost)"
  pass "a 201-row run ledger is read in $count subshells (bound 20)"
}

# --- the shared TOON readers answer as the pipelines they replaced -----------

test_toon_readers_match_the_pipelines_they_replace() {
  local script="$TMP_ROOT/toon.sh" cases="$TMP_ROOT/toon-cases"
  # Each case is one TOON document; the separator line is three at-signs.
  cat > "$cases" <<'EOF'
status: running
outcome:
branch: fm/task
@@@
  status:   "completed"
outcome: "merged"
@@@
repo: /x/y
branch_sync:
  state: pipeline_owned
  next_action:
    code: wait
runs[1]{id,branch,status}:
  r1, fm/task, awaiting_approval, 0
@@@
status: fixing
gate: test
@@@
awaiting_agent: yes
status: running
@@@
x: 1

   state: ignored
branch_sync:
	state: "pipeline_owned"
other:
  state: late
@@@
branch_sync:
branch_sync:
  state: second
@@@
status:
@@@

status: a:b
status: second
@@@
branch_sync:
  nested:
    state: deep
  state: shallow
top: 1
  state: after-end
@@@
EOF
  cat > "$script" <<'SH'
root=$1 cases=$2
. "$root/bin/fm-nm-run-lib.sh"
IFS=$'\t\n'

# The replaced pipelines, verbatim.
ref_field() { printf '%s\n' "$1" | sed -n "s/^[[:space:]]*$2:[[:space:]]*\(.*\)/\1/p" | head -1; }
ref_trim() {
  local s=${1:-}
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}
ref_strip() {
  local s
  s=$(ref_trim "${1:-}")
  case "$s" in \"*\") s=${s#\"}; s=${s%\"} ;; esac
  ref_trim "$s"
}
ref_sync_state() {
  local s
  s=$(printf '%s\n' "$1" \
    | sed -n '/^[[:space:]]*branch_sync:[[:space:]]*$/,/^[^[:space:]][^:]*:/s/^[[:space:]]\{1,\}state:[[:space:]]*\(.*\)/\1/p' \
    | head -1)
  ref_strip "$s"
}
ref_parked() {
  printf '%s\n' "$1" | grep -Eq \
    "$FM_NM_GATE_LINE_RE|$FM_NM_AWAITING_AGENT_RE|$FM_NM_GATE_SCALAR_RE|$FM_NM_GATE_ROW_RE"
}
ref_active() {
  local status outcome
  status=$(ref_strip "$(ref_field "$1" status)")
  outcome=$(ref_strip "$(ref_field "$1" outcome)")
  [ -z "$outcome" ] || return 1
  case "$status" in completed|failed|cancelled) return 1 ;; esac
}
ref_executing() {
  ref_active "$1" || return 1
  ref_parked "$1" && return 1
  case "$(ref_strip "$(ref_field "$1" status)")" in
    pending|running|fixing|ci) return 0 ;;
  esac
  return 1
}

check() {  # <label> <want> <got>
  [ "$2" = "$3" ] || printf '%s: reference %q, helper %q\n' "$1" "$2" "$3"
}
rc() { "$@" >/dev/null 2>&1; printf '%s' "$?"; }

doc=
n=0
flush() {
  [ -n "$doc" ] || return 0
  doc=${doc%$'\n'}
  n=$((n + 1))
  local key
  for key in status outcome state id branch head nope; do
    check "case $n field $key" "$(ref_field "$doc" "$key")" "$(fm_nm_field "$doc" "$key")"
    check "case $n field printed form $key" "$(ref_field "$doc" "$key" | od -c)" "$(fm_nm_field "$doc" "$key" | od -c)"
  done
  check "case $n sync state" "$(ref_sync_state "$doc")" "$(fm_nm_branch_sync_state "$doc")"
  check "case $n parked" "$(rc ref_parked "$doc")" "$(rc fm_nm_run_is_parked "$doc")"
  check "case $n active" "$(rc ref_active "$doc")" "$(rc fm_nm_run_is_active "$doc")"
  check "case $n executing" "$(rc ref_executing "$doc")" "$(rc fm_nm_run_is_executing "$doc")"
  doc=
}
while IFS= read -r line; do
  if [ "$line" = '@@@' ]; then flush; else doc="$doc$line"$'\n'; fi
done < "$cases"
flush

for s in '' ' ' '  a  ' '"q"' ' "q" ' '""' '"' 'a"b' $'a\tb' ' "  spaced  " '; do
  check "trim [$s]" "$(ref_trim "$s")" "$(fm_nm_trim "$s")"
  check "strip [$s]" "$(ref_strip "$s")" "$(fm_nm_strip_quotes "$s")"
done
SH
  run_everywhere "TOON readers" "$script" "$cases"
  pass "the TOON field, sync-state and parked readers match the sed, grep and trim pipelines they replaced"
}

# --- the reported-state signature --------------------------------------------

test_status_signature_matches_the_od_pipeline() {
  local dir="$TMP_ROOT/sig" script="$TMP_ROOT/sig.sh"
  mkdir -p "$dir/dir"
  printf 'working [at=1]: hi\n' > "$dir/a.status"
  : > "$dir/empty.status"
  printf 'x' > "$dir/sp ace.status"
  ln -s "$dir/a.status" "$dir/link.status"
  ln -s "$dir/nowhere" "$dir/dangling.status"
  ln -s "$dir/caf"$'\303\251' "$dir/utf-link.status"
  ln -s "$dir/a"$'\t'"b" "$dir/ctl-link.status"
  cat > "$script" <<'SH'
root=$1 dir=$2
. "$root/bin/fm-wake-lib.sh"
. "$root/bin/fm-classify-lib.sh"
_fm_wake_require_status
# A runner can carry any IFS; the helpers must not depend on the default one.
IFS=$'\t\n'

# The replaced signature, verbatim: separate stats and an od pipeline.
ref_signature() {
  local f=$1 size=${2-} ident=${3-} path_state link_target=- access kind encoded
  path_state=$(_status_observed_path_state "$f") || path_state=stat-error
  if [ -L "$f" ]; then
    link_target=$(readlink "$f" 2>/dev/null) || link_target=readlink-error
    kind=symlink
  elif [ ! -e "$f" ]; then
    kind=absent
  elif [ ! -f "$f" ]; then
    kind=nonregular
  elif [ -r "$f" ]; then
    kind=readable
  else
    kind=unreadable
  fi
  if [ -z "$size" ]; then
    size=$(_fm_status_file_size "$f") || size='size-error'
    size=${size//[[:space:]]/}
    case "$size" in ''|*[!0-9]*) size='size-error' ;; esac
  fi
  if [ -z "$ident" ]; then
    ident=$(_fm_open_decisions_file_ident "$f") || ident=identity-error
    [ -n "$ident" ] || ident=identity-error
  fi
  if [ -r "$f" ]; then access=readable; else access=unreadable; fi
  encoded=$(printf '%s\0%s\0%s\0%s\0%s\0%s' \
    "$size" "$ident" "$path_state" "$link_target" "$access" "$kind" \
    | LC_ALL=C od -An -v -tx1 | tr -d ' \n') || return 1
  printf 'r1:%s' "$encoded"
}

for f in "$dir/a.status" "$dir/empty.status" "$dir/sp ace.status" "$dir/missing.status" "$dir/dir" \
  "$dir/link.status" "$dir/dangling.status" "$dir/utf-link.status" "$dir/ctl-link.status"; do
  want=$(ref_signature "$f"; echo " rc=$?")
  got=$(status_observed_signature "$f"; echo " rc=$?")
  [ "$want" = "$got" ] || printf 'signature of %s: reference %q, helper %q\n' "$f" "$want" "$got"
  want=$(ref_signature "$f" 12 weak:1:2; echo " rc=$?")
  got=$(status_observed_signature "$f" 12 weak:1:2; echo " rc=$?")
  [ "$want" = "$got" ] || printf 'signature of %s with size and identity: reference %q, helper %q\n' "$f" "$want" "$got"
done
SH
  run_everywhere "status signature" "$script" "$dir"
  pass "the reported-state signature is byte-identical to the od pipeline for every file kind"
}

# --- the watcher's per-cycle scans -------------------------------------------

test_quiet_signal_scan_costs_one_stat_per_log() {
  local dir="$TMP_ROOT/scan" script="$TMP_ROOT/scan.sh" i count
  mkdir -p "$dir/state" "$dir/home"
  i=0
  while [ "$i" -lt 12 ]; do
    i=$((i + 1))
    printf 'working [at=%s]: step\n' "$i" > "$dir/state/task-$i.status"
  done
  cat > "$script" <<'SH'
root=$1 dir=$2
export FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home"
# The watcher's source guard returns before its lock and loop: only functions load.
. "$root/bin/fm-watch.sh"
STATE="$dir/state"
for f in "$STATE"/*.status; do fm_wake_status_mark_current "$STATE" "$f" || echo "mark failed: $f"; done
out=$(scan_signals)
[ -z "$out" ] || echo "the scan was not quiet: $out"
. "$COUNTER"
scan_signals > /dev/null
trap - DEBUG
SH
  count=$(subshells_of "$script" "$dir")
  # One stat per log reads everything the signature needs; the old scan entered
  # about 19 subshells per log (233 for these 12). 12 logs plus a few constant reads.
  [ "$count" -le 40 ] \
    || fail "a quiet scan of 12 status logs entered $count subshells; the bound is 40 (the old cost was 233)"
  pass "a quiet scan of 12 status logs enters $count subshells (bound 40)"
}

# Twelve quiet status logs under <dir>/state, plus the helpers the marker
# budgets share. marker-setup.sh pins the constant identity held in
# <dir>/identity (strong by default), so a result does not depend on the host
# file system recording birth times, and offers mark_all, grow_logs and
# quiet_scan.
write_marker_fixture() {  # <dir>
  local dir=$1 i=0
  mkdir -p "$dir/state" "$dir/home"
  while [ "$i" -lt 12 ]; do
    i=$((i + 1))
    printf 'working [at=%s]: step\n' "$i" > "$dir/state/task-$i.status"
  done
  printf 'strong:16777232:123:2026-10-09 12:34:56' > "$dir/identity"
  cat > "$dir/identity-reader" <<SH
#!/bin/sh
cat "$dir/identity"
SH
  chmod +x "$dir/identity-reader"
  cat > "$TMP_ROOT/marker-setup.sh" <<'SH'
root=$1 dir=$2
export FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home"
export FM_STATUS_IDENTITY_READER="$dir/identity-reader"
. "$root/bin/fm-watch.sh"
STATE="$dir/state"
mark_all() {  # also commit each heartbeat marker when asked
  local f task hb size ident
  for f in "$STATE"/*.status; do
    fm_wake_status_mark_current "$STATE" "$f" || echo "mark failed: $f"
    [ "${1-}" = heartbeat ] || continue
    task=${f##*/}; task=${task%.status}
    status_heartbeat_seen_marker_path_to hb "$STATE" "$task"
    _fm_status_file_size "$f" size
    _fm_open_decisions_file_ident "$f" ident
    status_presentation_marker_commit "$hb" "$f" "$size" "$ident" || echo "heartbeat mark failed: $f"
  done
}
grow_logs() {  # every log gains a line; only the seen marker follows it
  local f
  for f in "$STATE"/*.status; do printf 'working [at=9]: more\n' >> "$f"; done
  mark_all
}
quiet_scan() {
  local out
  out=$(scan_signals)
  [ -z "$out" ] || echo "the scan was not quiet: $out"
}
SH
}

# The heartbeat marker lags its log between heartbeats (it is rewritten only
# then), so a quiet scan meets a lagging marker on nearly every log. A lagging
# marker that no device migration can apply to must cost a handful of commands,
# not the per-byte signature decode: on an unchanged strong device, on a host
# without birth times (a weak identity), and after a device shift has already
# migrated the classified position of a marker whose reported size is stale.
# Prints "<current-marker commands> <lagging-marker commands>" for one scan.
lagging_scan_commands() {  # <dir> strong|weak|shifted
  local dir=$1 mode=$2 script="$TMP_ROOT/lagging-$2.sh" log="$TMP_ROOT/lagging-$2.log" out
  write_marker_fixture "$dir"
  [ "$mode" != weak ] || printf 'weak:16777232:123' > "$dir/identity"
  cat > "$script" <<'SH'
mode=$3
. "${0%/*}/marker-setup.sh"
mark_all heartbeat
quiet_scan
_FMB_COMMANDS=0
set -T
trap '_FMB_COMMANDS=$((_FMB_COMMANDS + 1))' DEBUG
scan_signals > /dev/null
trap - DEBUG
quiet=$_FMB_COMMANDS
grow_logs
if [ "$mode" = shifted ]; then
  printf 'strong:16777233:123:2026-10-09 12:34:56' > "$dir/identity"
  quiet_scan
  case "$(cat "$STATE/.hb-surfaced-task-1")" in
    *@strong:16777233:*) ;;
    *) echo "the scan did not migrate the classified heartbeat position to the new device" ;;
  esac
fi
quiet_scan
hb_before=$(cat "$STATE/.hb-surfaced-task-1")
_FMB_COMMANDS=0
trap '_FMB_COMMANDS=$((_FMB_COMMANDS + 1))' DEBUG
scan_signals > /dev/null
trap - DEBUG
[ "$(cat "$STATE/.hb-surfaced-task-1")" = "$hb_before" ] || echo "the scan rewrote a lagging $mode heartbeat marker it could not migrate"
printf '%s %s' "$quiet" "$_FMB_COMMANDS" > "$FMB_LOG"
SH
  : > "$log"
  out=$(FMB_LOG="$log" "${BASH:-bash}" "$script" "$ROOT" "$dir" "$mode" 2>&1) || fail "measured $mode script failed: $out"
  [ -z "$out" ] || fail "measured $mode script printed: $out"
  cat "$log"
}

test_lagging_marker_scan_costs_no_signature_decode() {
  local dir="$TMP_ROOT/lagging" script="$TMP_ROOT/lagging.sh" mode measured quiet lagging count added=''
  # 12 logs: a bound of 150 commands per log over the current-marker scan. The
  # per-byte decode this guards against added about 1100 per log.
  for mode in strong weak shifted; do
    measured=$(lagging_scan_commands "$dir-$mode" "$mode")
    read -r quiet lagging <<< "$measured"
    [ "$((lagging - quiet))" -le $((12 * 150)) ] \
      || fail "lagging $mode heartbeat markers added $((lagging - quiet)) commands to a quiet scan of 12 logs; the bound is $((12 * 150))"
    added="$added $mode=$((lagging - quiet))"
  done
  write_marker_fixture "$dir"
  cat > "$script" <<'SH'
. "${0%/*}/marker-setup.sh"
unset FM_STATUS_IDENTITY_READER
mark_all heartbeat
grow_logs
quiet_scan
. "$COUNTER"
scan_signals > /dev/null
trap - DEBUG
SH
  count=$(subshells_of "$script" "$dir")
  [ "$count" -le 40 ] \
    || fail "a quiet scan of 12 logs with lagging heartbeat markers entered $count subshells; the bound is 40"
  pass "lagging heartbeat markers add commands$added (bound $((12 * 150)) each) and keep the scan at $count subshells (bound 40)"
}

# The heartbeat backstop walks every status log, so a log with nothing past its
# classified offset must be answered without the owned capture a real read
# gets: each capture creates its output file with mktemp and costs about 200 ms,
# so 38 quiet logs would block the poll shell for seconds every heartbeat. A
# mktemp on PATH records those starts; a log with unread bytes is the control
# that proves the capture still runs, and still finds nothing to wake for.
test_quiet_heartbeat_scan_starts_no_owned_capture() {
  local dir="$TMP_ROOT/hb-quiet" script="$TMP_ROOT/hb-quiet.sh" log="$TMP_ROOT/hb-quiet.log" out quiet unread
  write_marker_fixture "$dir"
  mkdir -p "$dir/shim"
  cat > "$dir/shim/mktemp" <<SH
#!/bin/sh
printf x >> "\$FMB_MKTEMP_LOG"
exec $(command -v mktemp) "\$@"
SH
  chmod +x "$dir/shim/mktemp"
  cat > "$script" <<'SH'
. "${0%/*}/marker-setup.sh"
unset FM_STATUS_IDENTITY_READER
mark_all heartbeat
PATH="$dir/shim:$PATH"
export FMB_MKTEMP_LOG="$dir/mktemp.log"
captures() { wc -c < "$FMB_MKTEMP_LOG" | tr -d ' '; }
: > "$FMB_MKTEMP_LOG"
heartbeat_scan_finds_actionable
rc=$?
[ "$rc" -eq 1 ] || echo "a quiet heartbeat scan found work (rc=$rc): $FM_HEARTBEAT_SURFACE_ENDPOINTS"
quiet=$(captures)
printf 'working [at=9]: more\n' >> "$STATE/task-1.status"
: > "$FMB_MKTEMP_LOG"
heartbeat_scan_finds_actionable
rc=$?
[ "$rc" -eq 1 ] || echo "a heartbeat scan of one routine append found work (rc=$rc): $FM_HEARTBEAT_SURFACE_ENDPOINTS"
printf '%s %s' "$quiet" "$(captures)" > "$FMB_LOG"
SH
  out=$(FMB_LOG="$log" "${BASH:-bash}" "$script" "$ROOT" "$dir" 2>&1) || fail "measured script failed: $out"
  [ -z "$out" ] || fail "measured script printed: $out"
  read -r quiet unread < "$log"
  [ "$quiet" = 0 ] || fail "a quiet heartbeat scan of 12 status logs started $quiet owned captures; it needs none"
  [ "$unread" = 1 ] || fail "a heartbeat scan with one unread log started $unread owned captures; it needs exactly one"
  pass "a quiet heartbeat scan of 12 status logs starts no owned capture; one unread log starts one"
}

test_heartbeat_marker_path_matches_the_tr_pipeline() {
  local script="$TMP_ROOT/hb-path.sh"
  cat > "$script" <<'SH'
root=$1
. "$root/bin/fm-classify-lib.sh"
for task in task a.b x:y/z.w 'with space' trailing. .lead 'back\slash' '*' '[x]' 'café.id' $'tab\there' ''; do
  want=$(printf '%s/.hb-surfaced-%s' /state "$(printf '%s' "$task" | tr ':/.' '___')")
  got=$(status_heartbeat_seen_marker_path /state "$task")
  [ "$want" = "$got" ] || printf 'marker path of %q: reference %q, helper %q\n' "$task" "$want" "$got"
  status_heartbeat_seen_marker_path_to direct /state "$task"
  [ "$want" = "$direct" ] || printf 'marker path _to of %q: reference %q, helper %q\n' "$task" "$want" "$direct"
done
SH
  run_everywhere "heartbeat marker path" "$script"
  pass "the heartbeat marker path is byte-identical to the tr pipeline for every task id shape"
}

test_recorded_windows_reads_each_task_without_a_subshell() {
  local dir="$TMP_ROOT/windows" script="$TMP_ROOT/windows.sh" i count
  mkdir -p "$dir/state" "$dir/home"
  i=0
  while [ "$i" -lt 20 ]; do
    i=$((i + 1))
    fm_write_meta "$dir/state/task-$i.meta" "window=firstmate:fm-task-$i" "kind=ship"
  done
  cat > "$script" <<'SH'
root=$1 dir=$2
export FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home"
. "$root/bin/fm-watch.sh"
STATE="$dir/state"
. "$COUNTER"
recorded_windows > "$dir/windows.out"
trap - DEBUG
SH
  count=$(subshells_of "$script" "$dir")
  [ "$(wc -l < "$dir/windows.out" | tr -d ' ')" -eq 20 ] \
    || fail "recorded_windows must still list every task's window: $(cat "$dir/windows.out")"
  [ "$count" -le 4 ] \
    || fail "listing 20 task windows entered $count subshells; the bound is 4 (the old cost was 80)"
  pass "listing 20 task windows enters $count subshells (bound 4)"
}

# --- the window index --------------------------------------------------------

# The window lookups as they stood before the index (commit 93f53b082): each one
# scans every task record. The cases below source this as their reference.
WINDOW_REFERENCE="$TMP_ROOT/window-reference.sh"
cat > "$WINDOW_REFERENCE" <<'SH'
ref_meta_get() {
  local line value=''
  if [ -f "$1" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$2="*) value=${line#*=} ;;
      esac
    done < "$1" 2>/dev/null || true
  fi
  printf '%s' "$value"
}
ref_meta_for_window() {
  local target=$1 state=$2 meta window terminal
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    window=$(ref_meta_get "$meta" window)
    terminal=$(ref_meta_get "$meta" terminal)
    { [ -n "$window" ] && [ "$window" = "$target" ]; } || { [ -n "$terminal" ] && [ "$terminal" = "$target" ]; } || continue
    printf '%s' "$meta"
    return 0
  done
  return 1
}
ref_window_to_task() {
  local w=$1 state=$2 meta mw mt t line
  if [ -n "$state" ]; then
    for meta in "$state"/*.meta; do
      [ -e "$meta" ] || continue
      mw=
      mt=
      {
        while IFS= read -r line || [ -n "$line" ]; do
          case "$line" in
            window=*) mw=${line#window=} ;;
            terminal=*) mt=${line#terminal=} ;;
          esac
        done < "$meta"
      } 2>/dev/null
      [ "$mw" = "$w" ] || [ "$mt" = "$w" ] || continue
      t=${meta##*/}
      t=${t%.meta}
      printf '%s' "$t"
      return 0
    done
  fi
  t="${w##*:}"; t="${t#fm-}"; printf '%s' "$t"
}
# window_kind, window_backend and window_harness of bin/fm-watch.sh, given the
# record ref_meta_for_window found for the window (empty when it found none).
ref_window_field() {  # <record> <key> <no-record-answer> <no-field-answer>
  local value
  [ -n "$1" ] || { [ -z "$3" ] || echo "$3"; return 0; }
  value=$(grep "^$2=" "$1" | cut -d= -f2- || true)
  [ -n "$value" ] || value=$4
  [ -z "$value" ] || echo "$value"
}
SH

# Task records whose windows are shared, missing, repeated, unterminated, or
# spelled with characters no variable name can hold.
write_window_fixture() {  # <state-dir>
  local state=$1
  mkdir -p "$state/o-dir.meta"
  printf 'window=sess:fm-dup\nkind=secondmate\nbackend=herdr\nharness=codex\n' > "$state/a-dup.meta"
  printf 'window=sess:fm-dup\nkind=ship\n' > "$state/b-dup.meta"
  printf 'backend=orca\nwindow=fm-orca\nterminal=term_1\nharness=claude\n' > "$state/c-orca.meta"
  printf 'terminal=sess:fm-dup\nwindow=sess:fm-other\n' > "$state/d-term.meta"
  printf 'kind=ship\nharness=pi\n' > "$state/e-nowindow.meta"
  : > "$state/f-empty.meta"
  printf 'window=old\nwindow=sess:fm-two\nkind=scout\nkind=ship\nbackend=\n' > "$state/g-two.meta"
  printf 'window=sess:fm-noeol' > "$state/h-noeol.meta"
  printf 'window=a=b=c\nharness=omp\n' > "$state/i-equals.meta"
  printf 'window=my session:fm odd\n' > "$state/j-space.meta"
  printf 'window=*:fm-[x]?\nbackend=cmux\n' > "$state/k-glob.meta"
  printf 'window=s\303\251ss:fm-\303\274n\303\257\nkind=secondmate\n' > "$state/l-utf.meta"
  printf 'window=sess:fm-a.b\nbackend=herdr\n' > "$state/m-collide.meta"
  printf 'window=sess:fm-a_b\nbackend=zellij\n' > "$state/n-collide.meta"
  # shellcheck disable=SC2016 # The window is spelled with a literal dollar sign.
  printf '%s\n' 'window=it'\''s "q" $HOME \ back' > "$state/p-quote.meta"
  printf 'window=\nterminal=t9\n' > "$state/q-emptywin.meta"
  printf 'window=___\n' > "$state/r-under.meta"
  printf 'window=sess:fm-cr\r\n' > "$state/s-cr.meta"
  printf 'window=-n\n' > "$state/t-dash.meta"
  {
    # shellcheck disable=SC2016 # The same literal dollar sign as the record above.
    printf '%s\n' sess:fm-dup fm-orca term_1 sess:fm-other old sess:fm-two sess:fm-noeol \
      a=b=c a 'my session:fm odd' '*:fm-[x]?' '*' sess:fm-a.b sess:fm-a_b sess:fm-a-b \
      'it'\''s "q" $HOME \ back' t9 ___ _ sess:fm-cr -n sess:fm-none unknown o-dir \
      sess:fm-new sess:fm-moved sess:fm-late
    printf 's\303\251ss:fm-\303\274n\303\257\nsess:fm-cr\r\n'
  } > "$state/targets"
  # Enough to show a lookup with no index still scans; the scan itself is the
  # code the reference copies.
  printf '%s\n' sess:fm-dup term_1 'my session:fm odd' sess:fm-none > "$state/targets-few"
}

test_window_index_answers_as_the_record_scans_do() {
  local script="$TMP_ROOT/window-index.sh" state mode
  cat > "$script" <<'SH'
root=$1 dir=$2 mode=$3
export FM_STATE_OVERRIDE="$dir" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home"
. "$root/bin/fm-watch.sh"
. "$4"
STATE=$dir
compare() {  # <label> <targets-file>: every lookup against its reference, read as the watcher reads them
  local label=$1 t got want record
  while IFS= read -r t || [ -n "$t" ]; do
    got=$(fm_backend_meta_for_window "$t" "$STATE"; printf ' rc=%s' "$?")
    want=$(ref_meta_for_window "$t" "$STATE"; printf ' rc=%s' "$?")
    record=${want% rc=*}
    [ "$got" = "$want" ] || printf '%s: record of %q: %q, reference %q\n' "$label" "$t" "$got" "$want"
    got=$(window_to_task "$t" "$STATE"; printf ' rc=%s' "$?")
    want=$(ref_window_to_task "$t" "$STATE"; printf ' rc=%s' "$?")
    [ "$got" = "$want" ] || printf '%s: task of %q: %q, reference %q\n' "$label" "$t" "$got" "$want"
    got=$(window_kind "$t"; printf ' rc=%s' "$?")
    want=$(ref_window_field "$record" kind unknown ship; printf ' rc=%s' "$?")
    [ "$got" = "$want" ] || printf '%s: kind of %q: %q, reference %q\n' "$label" "$t" "$got" "$want"
    got=$(window_backend "$t"; printf ' rc=%s' "$?")
    want=$(ref_window_field "$record" backend tmux tmux; printf ' rc=%s' "$?")
    [ "$got" = "$want" ] || printf '%s: backend of %q: %q, reference %q\n' "$label" "$t" "$got" "$want"
    got=$(window_harness "$t"; printf ' rc=%s' "$?")
    want=$(ref_window_field "$record" harness '' ''; printf ' rc=%s' "$?")
    [ "$got" = "$want" ] || printf '%s: harness of %q: %q, reference %q\n' "$label" "$t" "$got" "$want"
  done < "$2"
  # An empty target: window_to_task answers with the first record that lacks a
  # window or a terminal, which no index entry stands for.
  got=$(window_to_task '' "$STATE")
  want=$(ref_window_to_task '' "$STATE")
  [ "$got" = "$want" ] || printf '%s: task of the empty target: %q, reference %q\n' "$label" "$got" "$want"
  got=$(fm_backend_meta_for_window '' "$STATE"; printf ' rc=%s' "$?")
  [ "$got" = ' rc=1' ] || printf '%s: record of the empty target: %q\n' "$label" "$got"
}
case "$mode" in
  scan) ;;
  index) fm_window_index_build "$STATE" ;;
  elsewhere) fm_window_index_build "$dir/home" ;;
  changed)
    # Records removed, rewritten, and added after the build, as a spawn or a
    # teardown does during a pass.
    fm_window_index_build "$STATE"
    rm -f "$STATE/a-dup.meta" "$STATE/c-orca.meta"
    printf 'window=sess:fm-moved\n' > "$STATE/j-space.meta"
    printf 'window=sess:fm-new\nkind=scout\n' > "$STATE/u-new.meta"
    printf 'window=sess:fm-two\nkind=secondmate\n' > "$STATE/z-late.meta"
    ;;
  rebuilt)
    fm_window_index_build "$STATE"
    rm -f "$STATE/a-dup.meta"
    printf 'window=sess:fm-late\n' > "$STATE/a-early.meta"
    fm_window_index_build "$STATE"
    ;;
esac
case "$mode" in
  index|changed|rebuilt)
    # The comparison is empty of meaning unless the index really answers.
    fm_window_index_meta_to hit sess:fm-noeol "$STATE" && [ "$hit" = "$STATE/h-noeol.meta" ] \
      || printf '%s: the index did not answer for a recorded window\n' "$mode"
    compare "$mode" "$dir/targets"
    fm_window_index_clear
    ! fm_window_index_meta_to hit sess:fm-noeol "$STATE" || printf '%s: a cleared index still answered\n' "$mode"
    [ "$mode" != index ] || compare "$mode cleared" "$dir/targets-few"
    ;;
  *)
    ! fm_window_index_meta_to hit sess:fm-noeol "$STATE" \
      || printf '%s: an index answered where none was built for this state\n' "$mode"
    compare "$mode" "$dir/targets-few"
    ;;
esac
SH
  for mode in scan index elsewhere changed rebuilt; do
    state="$TMP_ROOT/window-index-$mode"
    mkdir -p "$state/home"
    write_window_fixture "$state"
    run_everywhere "window lookups ($mode)" "$script" "$state" "$mode" "$WINDOW_REFERENCE"
  done
  pass "the window lookups answer byte for byte as the record scans do, with no index, with one, and after records change under it"
}

# The lookups start no process when they read a record, so their cost is counted
# here as commands run: one byte per command, written by an inherited DEBUG trap
# so the count survives the $(...) each lookup runs in. Every window of N
# records is looked up once. Rescanning the records for each window makes the
# count grow with N squared, as the reference lookup still does.
test_window_lookups_cost_grows_with_the_record_count() {
  local script="$TMP_ROOT/window-work.sh" dir n i ref10 ref40 new10 new40
  cat > "$script" <<'SH'
root=$1 dir=$2 mode=$3
export FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home"
. "$root/bin/fm-watch.sh"
. "$4"
STATE="$dir/state"
set -T
trap 'printf x >> "$FMB_LOG"' DEBUG
[ "$mode" != index ] || fm_window_index_build "$STATE"
while IFS= read -r w; do
  if [ "$mode" = index ]; then
    task=$(window_to_task "$w" "$STATE")
    meta=$(fm_backend_meta_for_window "$w" "$STATE")
  else
    task=$(ref_window_to_task "$w" "$STATE")
    meta="$STATE/$task.meta"
  fi
  [ "$meta" = "$STATE/$task.meta" ] && [ -f "$meta" ] || { trap - DEBUG; echo "no record for $w"; exit 1; }
done < "$dir/windows"
trap - DEBUG
SH
  for n in 10 40; do
    dir="$TMP_ROOT/window-work-$n"
    mkdir -p "$dir/state" "$dir/home"
    : > "$dir/windows"
    i=0
    while [ "$i" -lt "$n" ]; do
      i=$((i + 1))
      fm_write_meta "$dir/state/task-$i.meta" "window=firstmate:fm-task-$i" kind=ship harness=claude backend=tmux
      printf 'firstmate:fm-task-%s\n' "$i" >> "$dir/windows"
    done
  done
  ref10=$(subshells_of "$script" "$TMP_ROOT/window-work-10" reference "$WINDOW_REFERENCE") || exit 1
  ref40=$(subshells_of "$script" "$TMP_ROOT/window-work-40" reference "$WINDOW_REFERENCE") || exit 1
  new10=$(subshells_of "$script" "$TMP_ROOT/window-work-10" index "$WINDOW_REFERENCE") || exit 1
  new40=$(subshells_of "$script" "$TMP_ROOT/window-work-40" index "$WINDOW_REFERENCE") || exit 1
  # Four times the records may cost four times the commands; 4.6 leaves the room
  # the whole-pass case leaves. The reference must exceed it, or this counter
  # could not see a rescan at all.
  [ "$((ref40 * 10))" -gt "$((ref10 * 46))" ] \
    || fail "the counter does not see a rescan: the scanning reference ran $ref10 commands for 10 records and $ref40 for 40"
  [ "$((new40 * 10))" -le "$((new10 * 46))" ] \
    || fail "looking up every window ran $new10 commands for 10 records and $new40 for 40, more than 4.6 times as many (the scanning reference: $ref10 and $ref40)"
  pass "looking up every window runs $new10 commands for 10 records and $new40 for 40 (the scanning reference: $ref10 and $ref40)"
}

# --- the process-event owner watchdog ----------------------------------------

test_owner_watchdog_tick_subshell_budget() {
  local dir="$TMP_ROOT/tick" script="$TMP_ROOT/tick.sh" count
  mkdir -p "$dir/state/procevent"
  chmod 700 "$dir/state"
  cat > "$script" <<'SH'
root=$1 dir=$2
STATE="$dir/state"
. "$root/bin/fm-wake-lib.sh"
. "$root/bin/fm-pr-lib.sh"
. "$root/bin/fm-procevent-lib.sh"
pid=$$
identity=$(fm_pid_identity "$pid") || { echo "no identity"; exit 0; }
fm_procevent_owner_lease_touch "$STATE" || { echo "no lease"; exit 0; }
state_identity=$(fm_procevent_claim_state_root_identity "$STATE") || { echo "no state identity"; exit 0; }
IFS=$'\t' read -r _ state_device state_inode _ _ <<< "$state_identity"
. "$COUNTER"
# The owner watchdog's per-tick checks, as bin/fm-procevent.sh cmd_owner_watchdog runs them.
for _ in 1 2 3 4 5; do
  fm_procevent_pid_state "$pid" "$identity" || echo "runner not live"
  state_identity=$(fm_procevent_claim_state_root_identity "$STATE" 2>/dev/null || true)
  IFS=$'\t' read -r _ current_device current_inode _ _ <<< "$state_identity"
  [ "$current_device" = "$state_device" ] && [ "$current_inode" = "$state_inode" ] || echo "state root identity moved"
  fm_procevent_owner_alive "$STATE" 600 || echo "lease not fresh"
done
trap - DEBUG
SH
  count=$(subshells_of "$script" "$dir")
  # The old tick entered about 23 subshells (38 processes), 115 for five. The
  # identity read, the state-root stat and the lease age are the only readers
  # left; the bound leaves room for the /proc form of the identity read on Linux.
  [ "$count" -le 80 ] \
    || fail "five owner-watchdog ticks entered $count subshells; the bound is 80 (the old cost was 115)"
  pass "five owner-watchdog ticks enter $count subshells (bound 80)"
}

# A detached runner is started with its own IFS. The state-root checks split one
# stat line into fields, and a split that trusted the default IFS read a
# one-field line, saw no owner, and refused every claim.
test_state_root_checks_do_not_depend_on_ifs() {
  local dir="$TMP_ROOT/ifs" script="$TMP_ROOT/ifs.sh"
  mkdir -p "$dir/state"
  chmod 700 "$dir/state"
  cat > "$script" <<'SH'
root=$1 dir=$2
. "$root/bin/fm-wake-lib.sh"
. "$root/bin/fm-pr-lib.sh"
. "$root/bin/fm-procevent-lib.sh"
IFS=$'\t\n'
fm_procevent_state_root_resolve "$dir/state" > /dev/null || echo "resolve refused the state root under a tab-and-newline IFS"
identity=$(fm_procevent_claim_state_root_identity "$dir/state") || echo "identity refused the state root under a tab-and-newline IFS"
case "$identity" in *"$dir/state"*) ;; *) echo "identity did not name the state root: $identity" ;; esac
SH
  run_everywhere "state root checks" "$script" "$dir"
  pass "the state-root checks work under a tab-and-newline IFS"
}

# --- process identity ---------------------------------------------------------

test_pid_identity_trim_matches_sed_for_multiline_commands() {
  local dir="$TMP_ROOT/ident" script="$TMP_ROOT/ident.sh" shim="$TMP_ROOT/ident-shim"
  mkdir -p "$dir" "$shim"
  # A ps whose command column holds newlines and leading blanks.
  cat > "$shim/ps" <<'SH'
#!/bin/sh
printf '  Thu Oct  8 12:00:00 2026 bash -c first\n   second line\n\n    third\n'
SH
  chmod +x "$shim/ps"
  cat > "$script" <<'SH'
root=$1 shim=$2
PATH="$shim:$PATH"
FM_PROC_ROOT_OVERRIDE="$shim/no-proc"
. "$root/bin/fm-wake-lib.sh"
got=$(fm_pid_identity "$$"; echo "|rc=$?")
want=$(printf '%s\n' "$(printf '  Thu Oct  8 12:00:00 2026 bash -c first\n   second line\n\n    third\n')" | sed 's/^[[:space:]]*//'; echo "|rc=0")
[ "$got" = "$want" ] || printf 'identity: reference %q, helper %q\n' "$want" "$got"
SH
  run_everywhere "pid identity" "$script" "$shim"
  pass "a multi-line ps command column is trimmed line by line, exactly as sed did"
}

fm_test_only

test_run_ledger_scan_starts_no_subshell_per_row
test_toon_readers_match_the_pipelines_they_replace
test_status_signature_matches_the_od_pipeline
test_quiet_signal_scan_costs_one_stat_per_log
test_lagging_marker_scan_costs_no_signature_decode
test_quiet_heartbeat_scan_starts_no_owned_capture
test_heartbeat_marker_path_matches_the_tr_pipeline
test_recorded_windows_reads_each_task_without_a_subshell
test_window_index_answers_as_the_record_scans_do
test_window_lookups_cost_grows_with_the_record_count
test_owner_watchdog_tick_subshell_budget
test_state_root_checks_do_not_depend_on_ifs
test_pid_identity_trim_matches_sed_for_multiline_commands
