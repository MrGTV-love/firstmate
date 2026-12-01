# shellcheck shell=bash
# fm-control.sh <id> rerecord-slot: re-record a governed task's renewed slot identity.
#
# Every case runs the real entry point, bin/fm-control.sh, in a hermetic fixture home: a governed ship task admitted by
# the fixture provisioner (tests/fm-control-relaunch-slot-helpers.sh), whose project main then moves forward, whose
# branch merges it and adds work, and whose durable slot record is then renewed (fixture F below). Each observation is
# read independently of the verb's exit code and message: the record's slot lines, the audit records and archives
# under data/<id>/slot-rerecord/, an inventory of the record and the verb's temporaries, the manifest directory, the
# provisioner sentinel, and the stub endpoint's send-keys log.
# Faults and sensitivity controls run a copy of bin/ with one override appended to the copied library that defines the
# function (the shim), so shipped code carries no seam and no bypass. A control passes only when the harm it names is
# positively observed.
# Each case and control appends one "<ID><TAB><result><TAB><observation>" line to $FM_RR_RESULTS when that is set.
# Shim overrides are single-quoted on purpose (they expand in the verb's shell), most runs pass no arguments to the run
# helpers, and an observation chain may fail on either side, so these hold for the whole file:
# shellcheck disable=SC2016,SC2119,SC2015,SC2031

# shellcheck source=tests/fm-control-relaunch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-relaunch-helpers.sh"
# shellcheck source=tests/fm-control-relaunch-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-relaunch-slot-helpers.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"

FM_REAL_MV=$(command -v mv)
RR_NOTE='Main 2345 ruling: re-record the renewed slot after the authorized forward merge'
RR_RESULTS=${FM_RR_RESULTS:-}
RR_CONTROL=
RR_TASK_ID=
RR_ACTOR=

rr_record() { # <id> <result> <observation>
  [ -z "$RR_RESULTS" ] || printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$RR_RESULTS"
}

rr_once_ok() { # <id>: fails the case when a run in it named one outcome more than once
  [ ! -s "$TMP_ROOT/rr-once-violations" ] ||
    fail "$1: a run named one outcome more than once"$'\n'"$(cat "$TMP_ROOT/rr-once-violations")"
}
rr_pass() { rr_once_ok "$1"; pass "$2"; } # <id> <message>: every passing case ends here or in rr_ok

rr_ok() { # <id> <observation>
  rr_once_ok "$1"
  rr_record "$1" pass "$2"
  pass "$1: $2"
}

# Every run of the verb names each outcome at most once; rr_run records any output that repeats one, and rr_pass fails
# the case that produced it. A failed restore publish prints its own error ("task <id>'s prior record could not be
# restored (...)") before the run's outcome line, so each of the two is counted on its own.
RR_ONCE_PHRASES=('this run stopped' 'reconciled earlier interrupted runs' 'the prior record could not be restored'
  "'s prior record could not be restored (")
rr_once_check() { # <output>
  local phrase n
  for phrase in "${RR_ONCE_PHRASES[@]}"; do
    n=$(printf '%s\n' "$1" | grep -c -- "$phrase" || true)
    [ "$n" -le 1 ] || printf '%s: "%s" printed %s times:\n%s\n' "${RR_DIR##*/}" "$phrase" "$n" "$1" >> "$TMP_ROOT/rr-once-violations"
  done
}
fm_test_before_case() { rm -f "$TMP_ROOT/rr-once-violations"; }

rr_commit() { # <dir> <message>
  git -C "$1" add -A
  git -C "$1" -c user.name=Tests -c user.email=tests@example.invalid commit -qm "$2"
}

# The bash on PATH runs the EXIT trap at once when TERM reaches a shell whose foreground child is still running (bash
# 3.2.57 does). Cases whose observation depends on that order branch on this probe (review note N6).
RR_TERM_IMMEDIATE=
rr_term_runs_trap_with_child() {
  local d
  if [ -z "$RR_TERM_IMMEDIATE" ]; then
    d="$TMP_ROOT/sigprobe-$RANDOM"
    mkdir -p "$d"
    printf '%s\n' 'trap '"'"'echo trap >> "$1/log"'"'"' EXIT' '/bin/sleep 3' 'echo after >> "$1/log"' > "$d/p.sh"
    bash "$d/p.sh" "$d" &
    local pid=$! start=$SECONDS
    /bin/sleep 0.5
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    if [ "$((SECONDS - start))" -lt 2 ] && grep -qx trap "$d/log" 2>/dev/null; then
      RR_TERM_IMMEDIATE=1
    else
      RR_TERM_IMMEDIATE=0
    fi
  fi
  [ "$RR_TERM_IMMEDIATE" = 1 ]
}

# --- stubs ---------------------------------------------------------------------------------------

rr_start_spawn_lock_holder() {
  start_spawn_lock_holder "$RR_DIR/home/state" "$RR_ID" "$RR_DIR/holder-ready.$RANDOM"
  RR_HOLDER_PID=$SPAWN_LOCK_HOLDER_PID
}

rr_stop_spawn_lock_holder() {
  kill "$RR_HOLDER_PID" 2>/dev/null
  wait "$RR_HOLDER_PID" 2>/dev/null
  return 0
}

# --- fixture F ----------------------------------------------------------------------------------

# rr_renew [--owner-id <id>] [--base-sha <sha>] [--worktree-path <path>] [--owned-path <path>]...: the live renewal:
# move the current manifest aside, then run the fixture provisioner again. Defaults: this task, M1, the copy, and
# src, lib, tools/x.sh.
rr_renew() {
  local owner=$RR_ID base=$RR_M1 wt="$RR_DIR/wt"
  local -a paths=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --owner-id) owner=$2; shift 2 ;;
      --base-sha) base=$2; shift 2 ;;
      --worktree-path) wt=$2; shift 2 ;;
      --owned-path) paths+=(--owned-path "$2"); shift 2 ;;
      *) fail "rr_renew: unknown argument $1" ;;
    esac
  done
  [ "${#paths[@]}" -gt 0 ] || paths=(--owned-path src --owned-path lib --owned-path tools/x.sh)
  mv "$RR_MANIFEST" "$RR_DIR/manifests/moved-aside.$RANDOM.json"
  FM_TEST_PROVISION_CALLED=$ADOPT_SENTINEL FM_TEST_SLOT_RECORD=$RR_MANIFEST \
    python3 "$RR_DIR/proj/scripts/git-stability/provision_existing_slot.py" \
    --repo-root "$RR_DIR/proj" --worktree-path "$wt" --owner-id "$owner" --branch "fm/$RR_ID" \
    --base-sha "$base" "${paths[@]}" >/dev/null || fail "fixture renewal failed"
  : > "$ADOPT_SENTINEL"
}

# rr_main_commit <message> <file=content>...: a commit on the project's main, pushed and seen by the copy as origin/main.
rr_main_commit() {
  local msg=$1 pair
  shift
  for pair in "$@"; do
    mkdir -p "$(dirname "$RR_DIR/proj/${pair%%=*}")"
    printf '%s\n' "${pair#*=}" > "$RR_DIR/proj/${pair%%=*}"
  done
  rr_commit "$RR_DIR/proj" "$msg"
  git -C "$RR_DIR/proj" push -q origin HEAD:main
  git -C "$RR_DIR/wt" update-ref refs/remotes/origin/main "$(git -C "$RR_DIR/proj" rev-parse HEAD)"
  git -C "$RR_DIR/proj" rev-parse HEAD
}

rr_branch_commit() { # <message> <file=content>...
  local msg=$1 pair
  shift
  for pair in "$@"; do
    mkdir -p "$(dirname "$RR_DIR/wt/${pair%%=*}")"
    printf '%s\n' "${pair#*=}" > "$RR_DIR/wt/${pair%%=*}"
  done
  rr_commit "$RR_DIR/wt" "$msg"
}

rr_branch_merge_main() {
  git -C "$RR_DIR/wt" -c user.name=Tests -c user.email=tests@example.invalid merge -q --no-edit refs/remotes/origin/main
}

# rr_make_f <name> [--no-renew]: fixture F. Sets RR_DIR, RR_ID, RR_META, RR_MANIFEST, RR_M0, RR_M1, RR_H.
rr_make_f() {
  local name=$1 renew=1
  [ "${2:-}" != --no-renew ] || renew=0
  RR_ID=rrt
  make_adopt_case "rr-$name" "$RR_ID" src
  RR_DIR=$ADOPT_DIR
  RR_META=$ADOPT_META
  RR_MANIFEST=$ADOPT_MANIFEST
  RR_CONTROL=
  RR_TASK_ID=
  RR_ACTOR=
  make_mv_failure_stub "$RR_DIR"
  fm_fake_crash_injector "$RR_DIR/fakebin"
  RR_M0=$(git -C "$RR_DIR/proj" rev-parse HEAD)
  RR_M1=$(rr_main_commit 'main M1' docs.txt=docs-at-m1 lib/a.py=a tools/x.sh=x tools/y.sh=y tools/sub/z.sh=z src/other.txt=other)
  git -C "$RR_DIR/wt" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  rr_branch_commit 'own change K' src/owned.txt=owned-by-k
  rr_branch_merge_main
  rr_branch_commit 'new lib file and tools change' lib/new.py=new tools/x.sh=x-changed
  RR_H=$(git -C "$RR_DIR/wt" rev-parse HEAD)
  [ "$renew" = 0 ] || rr_renew
  stage_gone "$RR_DIR" "$RR_ID" server-dead
  make_continuation_owner_fixture "$RR_DIR"
}

rr_alive() { rm -f "$RR_DIR/fake/server-dead"; printf 'claude' > "$RR_DIR/fake/command"; }
rr_dead_pane() { rm -f "$RR_DIR/fake/server-dead"; printf 'zsh' > "$RR_DIR/fake/command"; }

rr_manifest_set() { # <field> <json-value>
  python3 - "$RR_MANIFEST" "$1" "$2" <<'PY'
import json, sys
path, field, value = sys.argv[1:4]
record = json.load(open(path, encoding="utf-8"))
record[field] = json.loads(value)
open(path, "w", encoding="utf-8").write(json.dumps(record, sort_keys=True))
PY
}

# rr_record_slots <base> <entry>...: rewrite the record's slot lines in place (a hand edit).
rr_record_slots() {
  python3 - "$RR_META" "$@" <<'PY'
import sys
path, base = sys.argv[1:3]
scope = sys.argv[3:]
lines = open(path, "rb").read().splitlines(keepends=True)
block = ("slot_base_sha=%s\n" % base + "".join("slot_owned_path=%s\n" % e for e in scope)).encode()
out, done = [], False
for line in lines:
    if line.startswith(b"slot_base_sha=") or line.startswith(b"slot_owned_path="):
        if not done:
            out.append(block)
            done = True
        continue
    out.append(line)
open(path, "wb").write(b"".join(out))
PY
}

rr_journal() { # <phase-line-or-empty> [extra-line]...: state/<id>.control-relaunch, write_relaunch_journal's shape
  local phase=$1 line
  shift
  {
    printf 'v1\ntask=%s\n' "$RR_ID"
    [ -z "$phase" ] || printf '%s\n' "$phase"
    printf 'ts=2026-01-01T00:00:00Z\nbackend=tmux\nendpoint=fmses:fm-%s\nworktree=%s\nkind=ship\n' "$RR_ID" "$RR_DIR/wt"
    for line in "$@"; do printf '%s\n' "$line"; done
  } > "$RR_DIR/home/state/$RR_ID.control-relaunch"
}

# --- runs ----------------------------------------------------------------------------------------

rr_msha() { shasum -a 256 "$RR_MANIFEST" | awk '{print $1}'; }

rr_run() { # <args...>: the verb, through the shim when RR_CONTROL is set; its output is judged by rr_once_check
  local out rc
  out=$(
    unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    [ -z "$RR_TASK_ID" ] || export FM_TASK_ID="$RR_TASK_ID"
    [ -z "$RR_ACTOR" ] || export FM_SUPERVISION_ACTOR="$RR_ACTOR"
    if [ -n "$RR_CONTROL" ]; then
      export FM_ROOT_OVERRIDE=$ROOT
      CONTROL=$RR_CONTROL
    fi
    run_control "$RR_DIR" "$RR_ID" rerecord-slot "$@"
  ); rc=$?
  # A sensitivity control (rr_once_control) plants one outcome line twice, as a run that repeated it would print.
  [ -z "${RR_PLANT_DUPLICATE:-}" ] || out=$(printf '%s\n%s\n%s' "$out" "$RR_PLANT_DUPLICATE" "$RR_PLANT_DUPLICATE")
  [ -z "$out" ] || printf '%s\n' "$out"
  rr_once_check "$out"
  return "$rc"
}

# shellcheck disable=SC2120 # most cases pass no extra arguments
rr_write() { rr_run --manifest-sha "$(rr_msha)" --note "$RR_NOTE" "$@"; }

rr_relaunch() {
  (
    unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    FM_TEST_PROVISION_CALLED=$ADOPT_SENTINEL FM_TEST_SLOT_RECORD=$RR_MANIFEST \
      run_control "$RR_DIR" "$RR_ID" relaunch --note 'resume after the slot renewal'
  )
}

# --- observations --------------------------------------------------------------------------------

rr_sha() { shasum -a 256 "$1" | awk '{print $1}'; }
rr_slot_lines() { grep -E '^(slot_base_sha|slot_owned_path)=' "$RR_META"; }
rr_other_lines() { grep -vE '^(slot_base_sha|slot_owned_path)=' "$1"; }
rr_audit_dir() { printf '%s\n' "$RR_DIR/home/data/$RR_ID/slot-rerecord"; }
rr_audits() { ls "$(rr_audit_dir)"/*.record 2>/dev/null; }
rr_archives() { ls "$(rr_audit_dir)"/prior-meta.* 2>/dev/null; }
rr_count() { if [ -z "$1" ]; then echo 0; else printf '%s\n' "$1" | wc -l | tr -d ' '; fi; }
rr_field() { sed -n "s/^$2=//p" "$1" | head -n 1; }
rr_audit_for() { # <prior-sha>: the audit record of the run that started from that record
  local a
  for a in $(rr_audits); do
    [ "$(rr_field "$a" prior_sha256)" != "$1" ] || { printf '%s\n' "$a"; return 0; }
  done
  return 1
}
rr_results() { local a; for a in $(rr_audits); do rr_field "$a" result; done | sort | tr '\n' ' ' | sed 's/ $//'; }
rr_leftovers() {
  local entry
  for entry in "$RR_DIR/home/state/.$RR_ID.meta.rerecord"*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    printf '%s\n' "${entry##*/}"
  done
}
rr_block_sha() { { grep -E '^(slot_base_sha|slot_owned_path)=' "$1" || true; } | shasum -a 256 | awk '{print $1}'; }

# rr_agrees <audit>: the audit record's result agrees with the record's current bytes.
rr_agrees() {
  local a=$1 result
  result=$(rr_field "$a" result)
  case "$result" in
    published|published-recovered) [ "$(rr_block_sha "$RR_META")" = "$(rr_field "$a" staged_block_sha256)" ] ;;
    refused|abandoned|rolled-back) [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" prior_sha256)" ] ;;
    superseded-new) [ "$(rr_block_sha "$RR_META")" = "$(rr_field "$a" staged_block_sha256)" ] ;;
    superseded-prior) [ "$(rr_block_sha "$RR_META")" = "$(rr_field "$a" prior_block_sha256)" ] ;;
    superseded-other)
      [ "$(rr_block_sha "$RR_META")" != "$(rr_field "$a" staged_block_sha256)" ] &&
        [ "$(rr_block_sha "$RR_META")" != "$(rr_field "$a" prior_block_sha256)" ] ;;
    *) return 1 ;;
  esac
}

# rec_inventory: the record's identity (inode, mode, size, sha256, mtime_ns, ctime_ns), the audit directory listing
# (absent counts as one) and this task's temporaries under state/; "unchanged" means identical, so a same-byte rewrite
# of the record or a created-then-deleted entry changes it.
rec_inventory() {
  python3 - "$RR_META" "$(rr_audit_dir)" "$RR_DIR/home/state" ".$RR_ID.meta.rerecord" <<'PY'
import hashlib, os, sys
meta, audit, state, prefix = sys.argv[1:5]
def row(path):
    info = os.lstat(path)
    digest = "-"
    if os.path.isfile(path) and not os.path.islink(path):
        digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
    return "%s ino=%d mode=%o size=%d sha=%s mtime=%d ctime=%d" % (path, info.st_ino, info.st_mode, info.st_size, digest, info.st_mtime_ns, info.st_ctime_ns)
print(row(meta))
if os.path.lexists(audit):
    print(row(audit))
    for name in sorted(os.listdir(audit)):
        print(row(os.path.join(audit, name)))
else:
    print("audit-dir absent")
for name in sorted(os.listdir(state)):
    if name.startswith(prefix):
        print(row(os.path.join(state, name)))
PY
}

rr_manifest_inventory() {
  python3 - "$(dirname "$RR_MANIFEST")" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
def row(path):
    info = os.lstat(path)
    digest = "-"
    if os.path.isfile(path) and not os.path.islink(path):
        digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
    return "%s ino=%d mode=%o size=%d sha=%s mtime=%d ctime=%d" % (path, info.st_ino, info.st_mode, info.st_size, digest, info.st_mtime_ns, info.st_ctime_ns)
print(row(root))
for name in sorted(os.listdir(root)):
    print(row(os.path.join(root, name)))
PY
}

rr_sendkeys() { cat "$RR_DIR/fake/literal" "$RR_DIR/fake/keys" 2>/dev/null; }

# rr_expect_refusal <id> <reason> [run args...]: a write run (or the given args) refuses by name and writes nothing.
rr_expect_refusal() {
  local id=$1 reason=$2 before mbefore out rc
  shift 2
  before=$(rec_inventory)
  mbefore=$(rr_manifest_inventory)
  if [ "$#" -gt 0 ]; then out=$(rr_run "$@"); rc=$?; else out=$(rr_write); rc=$?; fi
  [ "$rc" != 0 ] || fail "$id: the run was expected to refuse $reason"$'\n'"$out"
  assert_contains "$out" "error: slot rerecord refused: $reason" "$id: the refusal must name $reason"
  assert_not_contains "$out" "slot adoption refused" "$id: the verb must not print an adoption refusal"
  assert_not_contains "$out" "slot provisioning refused" "$id: the verb must not print a provisioning refusal"
  [ "$before" = "$(rec_inventory)" ] || fail "$id: a refused run changed the record, wrote an archive or audit record, or left a temporary"$'\n'"$before"$'\n---\n'"$(rec_inventory)"
  [ "$mbefore" = "$(rr_manifest_inventory)" ] || fail "$id: a refused run changed the manifest directory"
  [ ! -s "$ADOPT_SENTINEL" ] || fail "$id: the provisioner ran"
  [ -z "$(rr_sendkeys)" ] || fail "$id: lifecycle input was sent"
  RR_OUT=$out
  rr_ok "$id" "refuses $reason; rec_inventory, manifest inventory, sentinel and send-keys log unchanged"
}

# rr_expect_published <id> <base> <entry>...: a write that published exactly these slot lines.
rr_assert_published() {
  local id=$1 base=$2 expected
  shift 2
  expected=$(printf 'slot_base_sha=%s\n' "$base"; printf 'slot_owned_path=%s\n' "$@")
  [ "$(rr_slot_lines)" = "$expected" ] || fail "$id: slot lines are not the renewal's"$'\n'"$(rr_slot_lines)"
}

# rr_control_harm <control> <case>: the shimmed run published (the harm), so slot_lines differ from before.
rr_control_published() { # <control> <case> <before-slot-lines> <out> <rc>
  local control=$1 case_id=$2 before=$3 out=$4 rc=$5
  [ "$rc" = 0 ] || fail "$control/$case_id: the shimmed run did not publish (rc $rc), so the control has no result"$'\n'"$out"
  [ "$before" != "$(rr_slot_lines)" ] || fail "$control/$case_id: slot_lines unchanged under the control"
  [ "$(rr_results)" = published ] || fail "$control/$case_id: audit_result is '$(rr_results)', not published"
  assert_not_contains "$out" "slot rerecord refused" "$control/$case_id: the shimmed run refused"
}

# --- the oracle ---------------------------------------------------------------------------------

# --- the shared journal classifier (supplement) ---------------------------------------------------

# --- legitimate cases -----------------------------------------------------------------------------

rr_assert_l1() { # <id> <out> <prior-record-copy>
  local id=$1 out=$2 prior=$3 a
  rr_assert_published "$id" "$RR_M1" src lib tools/x.sh
  [ "$(rr_other_lines "$prior")" = "$(rr_other_lines "$RR_META")" ] || fail "$id: a line other than the slot lines changed"
  [ "$(rr_count "$(rr_archives)")" = 1 ] || fail "$id: expected one archive"
  [ "$(rr_sha "$(rr_archives)")" = "$(rr_sha "$prior")" ] || fail "$id: the archive is not the prior record"
  a=$(rr_audits)
  [ "$(rr_results)" = published ] || fail "$id: audit_result is '$(rr_results)'"
  rr_agrees "$a" || fail "$id: the audit record disagrees with the record"
  assert_contains "$out" 'added_scope=lib rule=c' "$id"
  assert_contains "$out" 'added_scope=tools/x.sh rule=b' "$id"
  assert_contains "$out" 'rule_c_entry=lib added=1 tracked_newly_covered=1 untouched=1 uncommitted_newly_covered=0' "$id"
  assert_contains "$out" 'added_uncommitted_newly_covered=0' "$id"
  assert_not_contains "$out" 'side_branch_' "$id"
  [ ! -s "$ADOPT_SENTINEL" ] || fail "$id: the provisioner ran"
  [ -z "$(rr_sendkeys)" ] || fail "$id: lifecycle input was sent"
  [ -z "$(rr_leftovers)" ] || fail "$id: temporaries left: $(rr_leftovers)"
}

rr_setup_L5() { rr_make_f "$1"; rr_renew --owned-path src/owned.txt --owned-path lib --owned-path tools/x.sh; }

rr_setup_L6() {
  local peer
  rr_make_f "$1" --no-renew
  git -C "$RR_DIR/wt" branch -q peer "$RR_M1"
  peer="$RR_DIR/peer"
  git -C "$RR_DIR/proj" worktree add -q "$peer" peer
  printf 'y-peer\n' > "$peer/tools/y.sh"
  printf 'peer\n' > "$peer/lib/peer.py"
  rr_commit "$peer" 'peer work'
  git -C "$RR_DIR/wt" -c user.name=Tests -c user.email=tests@example.invalid merge -q --no-ff --no-edit peer
  RR_H=$(git -C "$RR_DIR/wt" rev-parse HEAD)
  rr_renew --owned-path src --owned-path lib --owned-path tools/x.sh --owned-path tools/y.sh
}

rr_setup_L7() {
  rr_make_f "$1" --no-renew
  rr_branch_commit 'nested new file' tools/sub/new.sh=new
  rr_renew --owned-path src --owned-path lib --owned-path tools/x.sh --owned-path "${2:-tools/sub}"
}

rr_setup_L8() { rr_make_f "$1"; rr_record_slots "$RR_M1" src lib tools/x.sh; }

rr_setup_L10() {
  rr_make_f "$1"
  rr_journal phase=failed:launching rollback=none-new-record-kept
  { grep -vE '^(slot_base_sha|slot_owned_path)=' "$RR_META"; printf 'slot_base_sha=%s\nslot_owned_path=src\n' "$RR_M0"; } \
    > "$RR_DIR/home/state/$RR_ID.control-relaunch.meta-prior"
}

# rr_setup_crashed <name>: leave the published staged record under a pending audit record (as if a write crashed
# immediately after atomic publish before closing its audit record). Sets RR_L13_AUDIT.
rr_setup_crashed() {
  local p out rc
  rr_make_f "$1"
  p=$(rr_sha "$RR_META")
  out=$(rr_write); rc=$?
  [ "$rc" = 0 ] || fail "$1: initial write failed ($rc)"$'\n'"$out"
  RR_L13_AUDIT=$(rr_audit_for "$p") || fail "$1: no audit record after initial write"
  sed 's/^result=published$/result=pending/' "$RR_L13_AUDIT" > "$RR_L13_AUDIT.tmp" && mv "$RR_L13_AUDIT.tmp" "$RR_L13_AUDIT"
  [ "$(rr_field "$RR_L13_AUDIT" result)" = pending ] && [ "$(rr_sha "$RR_META")" = "$(rr_field "$RR_L13_AUDIT" staged_sha256)" ] \
    || fail "$1: the pending audit fixture did not leave staged bytes under a pending audit record"
}

# rr_replay: run rerecord-slot --check on the live manifest against the pre-write record.
rr_replay() {
  local out rc reason
  out=$(rr_run --check); rc=$?
  if [ "$rc" != 0 ]; then
    if printf '%s\n' "$out" | grep -q 'slot rerecord refused: '; then
      reason=$(printf '%s\n' "$out" | sed -n 's/^.*slot rerecord refused: \([^:]*\): \(.*\); no .*$/\1\t\2/p' | head -n 1)
      RR_REPLAY=${reason:-$out}
      RR_REPLAY_RC=0
    else
      RR_REPLAY=$out
      RR_REPLAY_RC=$rc
    fi
    return 0
  fi
  RR_REPLAY=$(printf 'ok\n'; printf '%s\n' "$out" | grep -E '^(added_scope=|released_scope=|side_branch_|rule_c_entry=|added_uncommitted_newly_covered=|scope_split=)' || true)
  RR_REPLAY_RC=0
}

rr_replay_before_write() { # <id>: rr_replay of the shipped bin/, which must run
  rr_replay "$ROOT"
  [ "$RR_REPLAY_RC" = 0 ] || fail "$1: the replay could not run (exit $RR_REPLAY_RC): $RR_REPLAY"
}

# rr_setup_L13 <name>: rr_setup_crashed, then the copy's HEAD moves inside the scope, so the write's reconciliation must
# roll the staged record back.
rr_setup_L13() {
  rr_setup_crashed "$1"
  rr_branch_commit 'own change after the crash' src/owned.txt=owned-after-the-crash
}

# rr_expect_write_rolls_back_the_crash <id>: the write the --check reports on: it rolls the crashed write back, then
# publishes its own.
rr_expect_write_rolls_back_the_crash() {
  local id=$1 out rc
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "$id write"$'\n'"$out"
  assert_not_contains "$out" 'already recorded' "$id write"
  [ "$(rr_field "$RR_L13_AUDIT" result)" = rolled-back ] || fail "$id: the crashed write's audit is '$(rr_field "$RR_L13_AUDIT" result)'"
  [ "$(rr_results)" = 'published rolled-back' ] || fail "$id: audit results are '$(rr_results)'"
}

# rr_check_pending <id> <state>: --check with the agent alive and the one pending audit record RR_L13_AUDIT in <state>:
# exit 0, the pre-reconcile proof and basis lines, the digest and the command, and nothing written. Sets RR_OUT.
rr_check_pending() {
  local id=$1 state=$2 out rc before
  before=$(rec_inventory)
  out=$(rr_run --check); rc=$?
  expect_code 0 "$rc" "$id"$'\n'"$out"
  assert_contains "$out" "pending_audit=$RR_L13_AUDIT result=pending state=$state" "$id"
  assert_contains "$out" 'stopped_proof=agent_not_proven_stopped' "$id"
  assert_contains "$out" 'verdict_basis=pre-reconcile' "$id"
  assert_contains "$out" "manifest_sha256=$(rr_msha)" "$id"
  assert_contains "$out" "command: bin/fm-control.sh $RR_ID rerecord-slot --manifest-sha $(rr_msha) --note" "$id"
  assert_not_contains "$out" 'already recorded' "$id"
  [ "$before" = "$(rec_inventory)" ] || fail "$id: --check wrote something"
  RR_OUT=$out
}

rr_expect_bare_pending_verdict() { # <id>
  printf '%s\n' "$RR_OUT" | grep -qxF "write_would=reconcile-pending:${RR_L13_AUDIT##*/}" \
    || fail "$1: expected write_would=reconcile-pending:${RR_L13_AUDIT##*/} with nothing after it"$'\n'"$RR_OUT"
}

# rr_expect_write_keeps_the_crash <id> <audit-result>: the write reconciles the crashed write by keeping its slot lines,
# then stops at the no-op without judging the live agent.
rr_expect_write_keeps_the_crash() {
  local id=$1 out rc
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "$id write"$'\n'"$out"
  assert_contains "$out" "rerecord-slot $RR_ID: already recorded" "$id write"
  [ "$(rr_field "$RR_L13_AUDIT" result)" = "$2" ] || fail "$id: the crashed write's audit is '$(rr_field "$RR_L13_AUDIT" result)', not $2"
}

# rr_expect_rollback_tail <id> <output> <audit>: a refusal after step 3 rolled <audit> back names that audit and the
# restored record, and does not claim that no record was changed.
rr_expect_rollback_tail() {
  assert_contains "$2" "audit $3 rolled-back (the task record was restored to the prior record's bytes)" "$1: the refusal tail must name the rolled-back audit and the restored record"
  assert_contains "$2" "; no manifest, copy or journal was changed" "$1: the refusal tail must say what was not changed"
  assert_not_contains "$2" "no record, manifest, copy or journal was changed" "$1: the refusal tail must not claim the record was unchanged"
}

# rr_fail_mktemp <pattern>: the verb's mktemp fails for every argument list the case pattern <pattern> matches.
rr_fail_mktemp() {
  printf '#!/usr/bin/env bash\ncase "$*" in %s) exit 1 ;; esac\nexec %s "$@"\n' "$1" "$(command -v mktemp)" > "$RR_DIR/fakebin/mktemp"
  chmod +x "$RR_DIR/fakebin/mktemp"
}

# --- end to end -----------------------------------------------------------------------------------

# rr_copy_journal_fp: the copy's HEAD, status and every working file's bytes, and the relaunch journal's bytes (or its
# absence), so a run that changes either changes the fingerprint.
rr_copy_journal_fp() {
  local journal="$RR_DIR/home/state/$RR_ID.control-relaunch"
  git -C "$RR_DIR/wt" rev-parse HEAD
  git -C "$RR_DIR/wt" status --porcelain --untracked-files=all
  (cd "$RR_DIR/wt" && find . -path ./.git -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256)
  if [ -e "$journal" ]; then shasum -a 256 "$journal"; else echo 'journal absent'; fi
}

# --- harmful cases (H) and their setups -------------------------------------------------------------
# Each rr_setup_<ID> builds F and changes its decisive fact; the sensitivity controls reuse the same setups.

rr_setup_H1() { rr_make_f "$1"; rr_renew --owner-id other-task; }
rr_setup_H2() {
  rr_make_f "$1" --no-renew
  git -C "$RR_DIR/proj" worktree add -q "$RR_DIR/wt2" -b other-copy "$RR_M1"
  rr_renew --worktree-path "$RR_DIR/wt2"
}
rr_setup_H3() {
  local side
  rr_make_f "$1"
  side=$(git -C "$RR_DIR/proj" -c user.name=Tests -c user.email=tests@example.invalid commit-tree -p "$RR_M0" -m side "$RR_M0^{tree}")
  git -C "$RR_DIR/proj" update-ref refs/heads/side "$side"
  rr_record_slots "$side" src
}
rr_setup_H4() { rr_make_f "$1"; rr_renew --base-sha "$RR_H" --owned-path src; }
rr_setup_H5() {
  rr_make_f "$1"
  RR_M2=$(rr_main_commit 'main M2' lib/a.py=a-at-m2)
  rr_branch_merge_main
}
rr_setup_H6() { rr_make_f "$1"; rr_renew --owned-path src --owned-path lib --owned-path tools/x.sh --owned-path docs.txt; }
rr_setup_H7() { rr_make_f "$1"; rr_renew --owned-path src --owned-path lib --owned-path tools; }
rr_setup_H8() { rr_make_f "$1"; rr_renew --owned-path src --owned-path lib; }
rr_setup_H9() { rr_setup_L5 "$1"; printf 'uncommitted edit\n' > "$RR_DIR/wt/src/other.txt"; }
rr_setup_H9b() {
  rr_setup_L5 "$1"
  git -C "$RR_DIR/wt" update-index --assume-unchanged src/other.txt
  printf 'hidden edit\n' > "$RR_DIR/wt/src/other.txt"
}
# SF2: a recorded entry with a trailing slash is normalized before the coverage and strand tests.
rr_setup_H9c() {
  rr_setup_L5 "$1"
  rr_record_slots "$RR_M0" src/
  printf 'uncommitted edit\n' > "$RR_DIR/wt/src/other.txt"
}
rr_setup_H10() {
  local durable
  rr_make_f "$1"
  durable=$(python3 -I - "$ROOT/bin" "$RR_DIR/proj" "$RR_DIR/wt" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import fm_copy_custody as cc
d, _ = cc.VernantGovernanceAdapter.slot_record_paths(Path(sys.argv[2]), Path(sys.argv[3]))
print(d)
PY
)
  mkdir -p "$(dirname "$durable")"
  cp "$RR_MANIFEST" "$durable"
}
rr_setup_H11() { rr_make_f "$1"; rr_alive; }
rr_setup_H12() { rr_setup_L10 "$1"; rr_journal phase=launching rollback=none-new-record-kept; }
rr_setup_H12b() { rr_setup_L10 "$1"; rr_journal '' rollback=none-new-record-kept; }
rr_setup_H13a() { rr_make_f "$1"; RR_TASK_ID=some-worker; }
rr_setup_H13b() { rr_make_f "$1"; printf '%s\n' 999999 > "$RR_DIR/home/state/.lock"; }
rr_setup_H13c() { rr_make_f "$1"; }
rr_setup_H14() {
  rr_make_f "$1"
# shellcheck disable=SC2034
  RR_STALE_SHA=$(rr_msha)
  rr_manifest_set created_at_iso '"2099-01-01T00:00:00+00:00"'
}
rr_setup_H15() { rr_make_f "$1"; printf 'slot_source_ref=refs/heads/main\n' >> "$RR_META"; }
rr_setup_H17() { rr_setup_L7 "$1" tools; }
rr_setup_H18() {
  rr_setup_L8 "$1"
  RR_M2=$(rr_main_commit 'main M2' lib/a.py=a-at-m2)
  rr_branch_merge_main
}
rr_setup_H19() { rr_setup_L10 "$1"; rr_alive; }
rr_setup_H19b() { rr_make_f "$1"; rr_journal phase=failed:launching rollback=none-new-agent-confirmed; rr_alive; }
rr_setup_H20() { rr_setup_L10 "$1"; rr_start_spawn_lock_holder; }
rr_setup_H21() {
  local j
  rr_make_f "$1"
  rr_journal phase=complete
  j="$RR_DIR/home/state/$RR_ID.control-relaunch"
  mv "$j" "$RR_DIR/closed-journal"
  ln -s "$RR_DIR/closed-journal" "$j"
}
rr_setup_H22() { rr_make_f "$1"; : > "$RR_DIR/home/state/$RR_ID.backlog-close"; }

rr_h() { # <id> <reason> [run args...]
  local id=$1
  shift
  "rr_setup_$id" "$id"
  rr_expect_refusal "$id" "$@"
}

# A flagged path that the flag read lists but the one index read omits cannot be compared, so it counts as changed: the
# narrowing that releases it refuses. The copy's git answers ls-files -s -z without src/other.txt's entry.
rr_setup_H9d() {
  local real
  rr_setup_L5 "$1"
  git -C "$RR_DIR/wt" update-index --assume-unchanged src/other.txt
  real=$(command -v git)
  cat > "$RR_DIR/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" ls-files -s -z "*)
    '$real' "\$@" | python3 -I -c 'import sys; rows = sys.stdin.buffer.read().split(b"\\0"); sys.stdout.buffer.write(b"\\0".join(r for r in rows if not r.endswith(b"\\tsrc/other.txt")))'
    exit "\${PIPESTATUS[0]}" ;;
esac
exec '$real' "\$@"
SH
  chmod +x "$RR_DIR/fakebin/git"
}
# A hidden edit under a name holding a space strands like any other.
rr_setup_H9e() {
  rr_make_f "$1" --no-renew
  RR_M2=$(rr_main_commit 'main M2' 'src/sp ace.txt=spaced')
  rr_branch_merge_main
  rr_renew --base-sha "$RR_M2" --owned-path src/owned.txt --owned-path lib --owned-path tools/x.sh
  git -C "$RR_DIR/wt" update-index --assume-unchanged 'src/sp ace.txt'
  printf 'hidden edit\n' > "$RR_DIR/wt/src/sp ace.txt"
}
# --- named refusals (N) -----------------------------------------------------------------------------

rr_setup_N1() { rr_make_f "$1"; printf 'kind=ship\n' >> "$RR_META"; }
rr_setup_N2() { rr_make_f "$1"; grep -v '^slot_base_sha=' "$RR_META" > "$RR_META.tmp" && cat "$RR_META.tmp" > "$RR_META" && rm -f "$RR_META.tmp"; }
rr_setup_N3() { rr_make_f "$1"; printf 'recovery=slot-provision-refused\n' >> "$RR_META"; }
rr_setup_N4() {
  rr_make_f "$1"
  ln -s "$RR_MANIFEST" "$RR_DIR/manifests/link.json"
  sed "s#^slot_manifest=.*#slot_manifest=$RR_DIR/manifests/link.json#" "$RR_META" > "$RR_META.tmp" && cat "$RR_META.tmp" > "$RR_META" && rm -f "$RR_META.tmp"
}
rr_setup_N5() { rr_make_f "$1"; rr_manifest_set lifecycle_state '"worktree_released"'; }
rr_setup_N6() { rr_make_f "$1"; rr_manifest_set branch '"fm/other"'; }
rr_setup_N7() {
  rr_make_f "$1"
  fm_git_init_commit "$RR_DIR/unrelated"
  rr_manifest_set repo_root "\"$RR_DIR/unrelated\""
}
rr_setup_N8() {
  rr_make_f "$1"
  sed "s#^worktree=.*#worktree=$RR_DIR/proj#" "$RR_META" > "$RR_META.tmp" && cat "$RR_META.tmp" > "$RR_META" && rm -f "$RR_META.tmp"
  rr_manifest_set worktree_path "\"$(cd "$RR_DIR/proj" && pwd -P)\""
}
rr_setup_N9() { rr_make_f "$1"; git -C "$RR_DIR/wt" rev-parse HEAD > "$(git -C "$RR_DIR/wt" rev-parse --path-format=absolute --git-path MERGE_HEAD)"; }
rr_setup_N10() {
  rr_make_f "$1"
  git -C "$RR_DIR/wt" symbolic-ref --delete refs/remotes/origin/HEAD
  git -C "$RR_DIR/wt" update-ref -d refs/remotes/origin/main
  git -C "$RR_DIR/proj" show-ref --verify --quiet refs/heads/main || fail "N10: the project has no local main"
}
rr_setup_N11() { rr_make_f "$1"; rr_manifest_set base_ref '"origin/develop"'; }
rr_setup_N12() { rr_make_f "$1"; rr_manifest_set base_sha "\"${RR_M1:0:12}\""; }
rr_setup_N13() {
  rr_make_f "$1"
  RR_M2=$(rr_main_commit 'main M2' lib/a.py=a-at-m2)
  rr_renew --base-sha "$RR_M2"
}
rr_setup_N14() { rr_make_f "$1"; rr_manifest_set owned_paths '["src", "lib", "tools/x.sh", "../outside"]'; }
rr_setup_N15() { rr_make_f "$1"; rr_manifest_set owned_paths '["src", "lib/", "tools/x.sh"]'; }
rr_setup_N16() { rr_make_f "$1"; rr_manifest_set owned_paths '["src", "lib", "tools/x.sh", "newdir"]'; }
rr_setup_N17() { rr_make_f "$1"; RR_ACTOR=branch; }
rr_setup_N18() { rr_make_f "$1"; printf '{not json' > "$RR_MANIFEST"; }
#__REGISTRY__
