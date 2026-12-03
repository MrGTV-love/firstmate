#!/usr/bin/env bash
# End-to-end integration test for captain-hold ledger, teardown, snapshot, merge, and Seatbelt confinement.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$SCRIPT_DIR/lib.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-hold-e2e.XXXXXX")
cleanup() { rm -rf -- "$TMP"; }
trap cleanup EXIT

HOME_DIR="$TMP/home"
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/projects"
cat > "$HOME_DIR/.tasks.toml" <<'TOML'
backend = "markdown"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
TOML
cat > "$HOME_DIR/data/backlog.md" <<'MD'
## In flight

## Queued

## Done
MD
export FM_HOME="$HOME_DIR"
export FM_ROOT_OVERRIDE="$ROOT"
export FM_DATA_OVERRIDE="$HOME_DIR/data"
export FM_STATE_OVERRIDE="$HOME_DIR/state"
export FM_CONFIG_OVERRIDE="$HOME_DIR/config"
export FM_PROJECTS_OVERRIDE="$HOME_DIR/projects"
export FM_DURATION_FILE=off
mkdir -p "$TMP/tmux"
export TMUX_TMPDIR="$TMP/tmux"
unset TMUX TMUX_PANE
mkdir -p "$TMP/fakebin"
cat > "$TMP/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$TMP/fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$TMP/fakebin/treehouse" "$TMP/fakebin/no-mistakes"
fm_fake_docker "$TMP/fakebin"
export PATH="$TMP/fakebin:$PATH"

# 1. Real tasks-axi hold with long multiline/parenthesized reason -> mode 0600 ledger + <=160 char sanitized projection
long_reason="Should we ship (phase A) across all hosts now? $(printf 'detail-%.0s' {1..30})"$'\n'"Second line with (parens)."
"$ROOT/bin/fm-captain-hold.sh" hold e2e-ship \
  --title "Approve phase A rollout" \
  --reason "$long_reason" \
  --boundary irreversible \
  --if-no "Pause deployment" \
  --recommendation "proceed" \
  --owner captain >/dev/null

[ -f "$HOME_DIR/data/hold-ledger.json" ] || fail "hold-ledger.json was not created"
perm=$(stat -c %a "$HOME_DIR/data/hold-ledger.json" 2>/dev/null || stat -f %Lp "$HOME_DIR/data/hold-ledger.json")
assert_equals "600" "$perm" "hold-ledger.json must have mode 0600"

axi_list=$(tasks-axi list --file "$HOME_DIR/data/backlog.md" --fields hold_kind,hold_reason)
assert_not_contains "$axi_list" "fm-hold-v1:" "tasks-axi holds should not use base64 encoding"

# Snapshot & query expose full verbatim hold_reason and live hold_bucket
snap=$(FM_HOME="$HOME_DIR" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_STATE_OVERRIDE="$HOME_DIR/state" \
  "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input)
got_reason=$(printf '%s' "$snap" | jq -r '.backlog.records[] | select(.id == "e2e-ship") | .hold_reason')
got_bucket=$(printf '%s' "$snap" | jq -r '.backlog.records[] | select(.id == "e2e-ship") | .hold_bucket')
assert_equals "$long_reason" "$got_reason" "snapshot did not recover full hold reason from hold-ledger.json"
assert_equals "live" "$got_bucket" "snapshot bucket must be live"

# 2. Bundle long-reason lookup through query --view bundle-call
bundle_path="$TMP/very-long-bundle-directory-path/artifact-e2e.bundle"
tip1="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
tip2="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
bundle_reason="Land or drop unlanded commits, tips $tip1 $tip2: preserved in bundle $bundle_path whose record lists $tip1 $tip2"
"$ROOT/bin/fm-captain-hold.sh" hold bundle-call-1 \
  --title "Land or drop bundle" \
  --reason "$bundle_reason" \
  --boundary destructive \
  --if-no "Keep bundle" >/dev/null
q_bundle=$("$ROOT/bin/fm-captain-hold.sh" query --view bundle-call --bundle "$bundle_path" --tips "$tip1 $tip2")
assert_equals "bundle-call-1" "$(printf '%s' "$q_bundle" | jq -r '.task_id')" "bundle-call lookup failed across truncated tasks-axi reason"
"$ROOT/bin/fm-captain-hold.sh" hold bundle-call-1 --reason "$bundle_reason" --until 2026-01-01 >/dev/null
q_expired=$("$ROOT/bin/fm-captain-hold.sh" query --view bundle-call --bundle "$bundle_path" --tips "$tip1 $tip2")
assert_equals "null" "$(printf '%s' "$q_expired" | jq -r '.task_id')" \
  "a hold whose until date has passed must not satisfy the bundle land-or-drop call"
"$ROOT/bin/fm-captain-hold.sh" hold bundle-call-1 --reason "$bundle_reason" >/dev/null

# Hold-reason prose never becomes row metadata, and a dangling blocked-by edge keeps a call blocked
"$ROOT/bin/fm-captain-hold.sh" hold prose-call \
  --title "Prose call" \
  --reason "Is it blocked-by: ghost-task, kind: scout or free?" \
  --boundary spend \
  --if-no "Wait" >/dev/null
prose=$(FM_HOME="$HOME_DIR" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_STATE_OVERRIDE="$HOME_DIR/state" \
  "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
  | jq -c '.backlog.records[] | select(.id == "prose-call") | [.hold_bucket, .kind, .blocked_by_ids]')
assert_equals '["live","captain",[]]' "$prose" "snapshot read hold-reason prose as row metadata"
tasks-axi add prose-dep "Dependency" --file "$HOME_DIR/data/backlog.md" >/dev/null
tasks-axi block prose-call --by prose-dep --file "$HOME_DIR/data/backlog.md" >/dev/null
grep -v '^- \[ \] prose-dep - ' "$HOME_DIR/data/backlog.md" > "$TMP/backlog.next"
cat "$TMP/backlog.next" > "$HOME_DIR/data/backlog.md"
dangling=$("$ROOT/bin/fm-captain-hold.sh" query --view holds \
  | jq -c '.holds[] | select(.task_id == "prose-call") | [.hold_bucket, .unresolved_blocker_ids]')
assert_equals '["blocked",["prose-dep"]]' "$dangling" "holds query must keep a missing blocker unresolved"

# 3. Scout teardown completion gate (guard: scout-captain-call-gate)
git init -q --bare "$TMP/origin.git"
git init -q "$HOME_DIR/projects/demo"
git -C "$HOME_DIR/projects/demo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init"
git -C "$HOME_DIR/projects/demo" remote add origin "$TMP/origin.git"
git -C "$HOME_DIR/projects/demo" push -q origin HEAD:main
git -C "$HOME_DIR/projects/demo" worktree add -q -b fm/scout-e2e "$HOME_DIR/wt-scout" HEAD
touch "$HOME_DIR/state/.last-watcher-beat"
cat > "$HOME_DIR/state/scout-e2e.meta" <<META
window=firstmate:fm-scout-e2e
endpoint_task_id=scout-e2e
worktree=$HOME_DIR/wt-scout
project=$HOME_DIR/projects/demo
kind=scout
mode=no-mistakes
spawn_gen=e2e-gen-1
META
mkdir -p "$HOME_DIR/data/scout-e2e"
printf '# Report\nAll checked.\n' > "$HOME_DIR/data/scout-e2e/report.md"
tasks-axi add scout-e2e "Scout e2e check" --kind scout --repo demo --file "$HOME_DIR/data/backlog.md" >/dev/null
tasks-axi start scout-e2e --file "$HOME_DIR/data/backlog.md" >/dev/null
set +e
FM_HOME="$HOME_DIR" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_STATE_OVERRIDE="$HOME_DIR/state" \
  FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
  "$ROOT/bin/fm-teardown.sh" scout-e2e >"$TMP/td.out" 2>"$TMP/td.err"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "scout teardown succeeded without captain-call completion gate"
assert_contains "$(cat "$TMP/td.err")" "captain-call completion gate" "missing gate refusal message"

"$ROOT/bin/fm-captain-hold.sh" complete scout-e2e --none >/dev/null
"$ROOT/bin/fm-captain-hold.sh" verify scout-e2e >/dev/null
if ! td_after=$(FM_HOME="$HOME_DIR" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_STATE_OVERRIDE="$HOME_DIR/state" \
  FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
  "$ROOT/bin/fm-teardown.sh" scout-e2e 2>&1); then
  fail "scout teardown failed after verify: $td_after"
fi

# 4. pr-merge refuses held task before touching forge or git
git -C "$HOME_DIR/projects/demo" worktree add -q -b fm/e2e-ship "$HOME_DIR/wt-ship" HEAD
cat > "$HOME_DIR/state/e2e-ship.meta" <<META
kind=ship
project=$HOME_DIR/projects/demo
worktree=$HOME_DIR/wt-ship
mode=yolo
spawn_gen=e2e-ship-gen-1
pr_url=https://github.com/org/repo/pull/1
META
set +e
"$ROOT/bin/fm-pr-merge.sh" e2e-ship "https://github.com/org/repo/pull/1" >"$TMP/pm.out" 2>"$TMP/pm.err"
pm_rc=$?
set -e
[ "$pm_rc" -ne 0 ] || fail "pr-merge did not refuse held task"
assert_contains "$(cat "$TMP/pm.err")" "held" "pr-merge error must name the hold"
rm -f "$HOME_DIR/state/e2e-ship.meta"

# 5. Retain deliverable across teardown, then close with answer
mkdir -p "$HOME_DIR/data/e2e-ship"
printf '# Report\nShipped.\n' > "$HOME_DIR/data/e2e-ship/report.md"
printf 'proceed\n' > "$TMP/decision.txt"
"$ROOT/bin/fm-captain-hold.sh" retain-deliverable e2e-ship --report data/e2e-ship/report.md
"$ROOT/bin/fm-captain-hold.sh" answer e2e-ship --decision-file "$TMP/decision.txt" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" open e2e-ship && fail "answered hold stayed open"

# A retention that teardown recorded but never applied is consumed by the close, not lost
B="$HOME_DIR/data/backlog.md"
pending_pr="https://github.com/example/repo/pull/7"
tasks-axi add pend-ship "Ship pending" --kind ship --repo demo --file "$B" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold pend-ship --reason "Merge pending?" --boundary irreversible --if-no "Leave" >/dev/null
bash -c '. "$1/bin/fm-backlog-transition-lib.sh"
  fm_backlog_close_marker_stage "$2/pend-ship.backlog-close" pend-ship "$3" gen-pend "$2" 0 --retain --pr "$4"' \
  _ "$ROOT" "$HOME_DIR/state" "$HOME_DIR/data" "$pending_pr" || fail "could not stage the pending retention"
FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-captain-hold.sh" answer pend-ship --decision-file "$TMP/decision.txt" >/dev/null \
  || fail "a captain answer was refused by the supervision role guard"
assert_equals "$pending_pr" "$(jq -r '.entries["pend-ship"].retained_deliverable.value' "$HOME_DIR/data/hold-ledger.json")" \
  "the close lost the delivery link of a pending retention"
assert_contains "$(tasks-axi show pend-ship --full --file "$B")" "$pending_pr" "the closed row lost the pending delivery link"

# A released call keeps no gate on its queued row, and a typed reason is shown verbatim
snap_row() { "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input | jq -c --arg id "$1" '.backlog.records[] | select(.id == $id)'; }
literal_reason="fm-hold-v1:SGVsbG8="
tasks-axi add rel-work "Release work" --kind ship --repo demo --file "$B" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold rel-work --reason "$literal_reason" --boundary spend --if-no "Leave" >/dev/null
assert_equals "$literal_reason" "$(snap_row rel-work | jq -r '.hold_reason')" "a typed reason that looks like a legacy marker was decoded"
"$ROOT/bin/fm-captain-hold.sh" answer rel-work --decision-file "$TMP/decision.txt" --release >/dev/null
assert_equals "null null" "$(snap_row rel-work | jq -r '"\(.hold_reason) \(.hold_bucket)"')" \
  "a released call still showed its answered question as a gate"

# A freeform note with a Unicode line separator stays one record
sep_note=$(printf 'checked\342\200\250e2e-ship')
tasks-axi add sep-call "Separator call" --kind captain --repo demo --file "$B" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold sep-call --reason "Framing?" --boundary spend --if-no "Wait" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" bind sep-src >/dev/null
sep_out=$(printf 'sep-call\t%s\n' "$sep_note" | "$ROOT/bin/fm-captain-hold.sh" reconcile-requests --source-id sep-src --source "e2e board")
assert_contains "$sep_out" "reconcile-requests: created=1 skipped=0" "a line separator inside a note was read as a record boundary: $sep_out"

# Without the backend, a hold read is an error, never a closed or empty answer
mkdir -p "$TMP/no-axi"
for tool in bash dirname ps; do ln -sf "$(command -v "$tool")" "$TMP/no-axi/$tool"; done
ln -sf "$(python3 -c 'import sys; print(sys.executable)')" "$TMP/no-axi/python3"
set +e
PATH="$TMP/no-axi" "$ROOT/bin/fm-captain-hold.sh" open sep-call --identity >/dev/null 2>&1
no_axi_open=$?
PATH="$TMP/no-axi" "$ROOT/bin/fm-captain-hold.sh" query --view holds >/dev/null 2>&1
no_axi_holds=$?
set -e
assert_equals "2 2" "$no_axi_open $no_axi_holds" "a missing tasks-axi must report an unreadable backlog"

# 7. User-authored body lines survive every ledger projection: freeze, reconcile note, repaired answer, new work
user_note="User note: keep me verbatim."
body_of() { tasks-axi show "$1" --full --file "$B"; }
tasks-axi add keep-notes "Keep the notes" --kind captain --repo firstmate --body "$user_note" --file "$B" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold keep-notes --reason "Pick a vendor" --boundary spend --if-no "Wait" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" freeze keep-notes --project demo >/dev/null
assert_contains "$(body_of keep-notes)" "$user_note" "freeze replaced the user-authored body"
"$ROOT/bin/fm-captain-hold.sh" bind e2e-src >/dev/null
printf 'keep-notes\n' | "$ROOT/bin/fm-captain-hold.sh" reconcile-requests --source-id e2e-src --source "e2e board" >/dev/null
printf 'Checked: the vendor call is still open.\n' > "$TMP/note.txt"
"$ROOT/bin/fm-captain-hold.sh" reconcile note keep-notes --note-file "$TMP/note.txt" >/dev/null
assert_contains "$(body_of keep-notes)" "$user_note" "reconcile note replaced the user-authored body"
tasks-axi "done" keep-notes --file "$B" >/dev/null
assert_contains "$("$ROOT/bin/fm-captain-hold.sh" answer keep-notes --decision-file "$TMP/decision.txt")" "repaired: keep-notes" \
  "an answer on a task closed outside the ledger must record a repaired resolution"
assert_contains "$(body_of keep-notes)" "$user_note" "repaired answer replaced the user-authored body"

# Checklist lines identical to hold reason or metadata also survive hold, re-hold, freeze, and answer
collide_reason="Approve phase B vendor?"
printf '%s\n%s\n%s\n' "Decision owner: captain" "$collide_reason" "- [ ] Manual note stays" > "$TMP/collide-body.txt"
tasks-axi add collide-call "Collide check" --kind captain --repo demo --file "$B" >/dev/null
tasks-axi update collide-call --body-file "$TMP/collide-body.txt" --file "$B" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold collide-call --reason "$collide_reason" --boundary spend --if-no "Pause" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" freeze collide-call --project demo >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold collide-call --reason "Updated question?" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" answer collide-call --decision-file "$TMP/decision.txt" >/dev/null
collide_after=$(body_of collide-call)
assert_contains "$collide_after" "- [ ] Manual note stays" "re-hold dropped trailing checklist line"
python3 - "$collide_after" "$collide_reason" <<'PY'
import sys
body, reason = sys.argv[1], sys.argv[2]
tail = body.split("<!-- fm-hold-ledger:end -->", 1)[1]
assert "Decision owner: captain" in tail, f"colliding metadata user line lost: {tail!r}"
assert reason in tail, f"colliding reason user line lost: {tail!r}"
assert "- [ ] Manual note stays" in tail, f"trailing checklist line lost: {tail!r}"
PY

# Ledger-answered hold pruned into done-archive.md still passes complete and verify;
# reconciled archived call is still refused.
cat > "$HOME_DIR/state/scout-arch.meta" <<META
project=$HOME_DIR/projects/demo
kind=scout
META
mkdir -p "$HOME_DIR/data/scout-arch"
printf '# Report\nArchived gate.\n' > "$HOME_DIR/data/scout-arch/report.md"
tasks-axi add scout-arch "Scout archive check" --kind scout --repo demo --file "$B" >/dev/null
tasks-axi add arch-ans "Archived answered call" --kind captain --repo demo --file "$B" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold arch-ans --origin scout-arch --reason "Ship archived?" --boundary spend --if-no "Hold" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" answer arch-ans --decision-file "$TMP/decision.txt" >/dev/null
tasks-axi add arch-rec "Archived reconciled call" --kind captain --repo demo --file "$B" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold arch-rec --origin scout-arch --reason "Moot?" --boundary spend --if-no "Hold" >/dev/null
printf 'Verified moot.\n' > "$TMP/reconcile-ev.txt"
printf '%s\n' "captain-held [key=captain-hold-arch-rec-1]: pending" > "$HOME_DIR/state/scout-arch.status"
printf 'arch-rec\n' | "$ROOT/bin/fm-captain-hold.sh" reconcile-requests --source-id e2e-src --source "e2e board" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" reconcile close arch-rec --evidence-file "$TMP/reconcile-ev.txt" --verified-outcome moot >/dev/null
"$ROOT/bin/fm-tasks-axi.sh" prune --keep 0 >/dev/null
[ -f "$HOME_DIR/data/done-archive.md" ] || fail "prune did not write $HOME_DIR/data/done-archive.md"
set +e
tasks-axi show arch-ans --file "$B" >/dev/null 2>&1
arch_show_rc=$?
set -e
[ "$arch_show_rc" -ne 0 ] || fail "arch-ans stayed in live backlog after prune --keep 0"
comp_arch=$("$ROOT/bin/fm-captain-hold.sh" complete scout-arch arch-ans)
assert_contains "$comp_arch" "[answered and archived: arch-ans]" "complete missed archived ledger answer: $comp_arch"
"$ROOT/bin/fm-captain-hold.sh" verify scout-arch >/dev/null
set +e
"$ROOT/bin/fm-captain-hold.sh" complete scout-arch arch-rec >"$TMP/rec-arch.out" 2>"$TMP/rec-arch.err"
rec_arch_rc=$?
set -e
[ "$rec_arch_rc" -ne 0 ] || fail "reconciled archived ledger call passed complete gate"
assert_contains "$(cat "$TMP/rec-arch.err")" "reconciliation evidence" "reconciled archive refusal missed reason"

tasks-axi add keep-work "Keep the work notes" --kind ship --repo firstmate --body "$user_note" --file "$B" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold keep-work --reason "Ship it?" --boundary irreversible --if-no "Hold" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" retain-deliverable keep-work --note "preserved notes"
"$ROOT/bin/fm-captain-hold.sh" prepare-new-work keep-work --snapshot-out "$TMP/keep-work.snap"
kept_body=$(body_of keep-work)
assert_contains "$kept_body" "$user_note" "new-work preparation replaced the user-authored body"
assert_contains "$kept_body" "Historical deliverable of the finished work: preserved notes" "new-work preparation must retire the deliverable"

# 8. A pre-ledger hold reason encoded as fm-hold-v1: is decoded by every reader
legacy_reason=$'Legacy question (pick A or B)\nsecond line'
legacy_enc="fm-hold-v1:$(python3 -c 'import base64, sys; print(base64.b64encode(sys.argv[1].encode()).decode())' "$legacy_reason")"
python3 - "$B" "$legacy_enc" <<'PY'
import sys
path, enc = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8").read()
row = f"- [ ] legacy-q - Legacy call (kind: captain) (since 2026-01-01) (hold: {enc}) (hold-kind: captain)\n"
open(path, "w", encoding="utf-8").write(text.replace("## Queued\n", "## Queued\n" + row, 1))
PY
legacy_show=$("$ROOT/bin/fm-tasks-axi.sh" show legacy-q)
assert_contains "$legacy_show" "Legacy question (pick A or B)" "fm-tasks-axi.sh show must decode a pre-ledger hold reason"
assert_not_contains "$legacy_show" "fm-hold-v1:" "fm-tasks-axi.sh show leaked the encoded reason"
legacy_snap=$("$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input)
assert_equals "$legacy_reason" "$(printf '%s' "$legacy_snap" | jq -r '.backlog.records[] | select(.id == "legacy-q") | .hold_reason')" \
  "fleet snapshot must decode a pre-ledger hold reason"

corrupt_home="$TMP/corrupt-legacy-home"
mkdir -p "$corrupt_home/data" "$corrupt_home/state" "$corrupt_home/config"
cat > "$corrupt_home/data/backlog.md" <<MD
# Backlog

## In flight

## Queued
- [ ] legacy-q - Legacy call (kind: captain) (since 2026-01-01) (hold: $legacy_enc) (hold-kind: captain)

## Done
MD
printf '{corrupt\n' > "$corrupt_home/data/hold-ledger.json"
chmod 600 "$corrupt_home/data/hold-ledger.json"
for read_case in show list; do
  set +e
  if [ "$read_case" = show ]; then
    FM_HOME="$corrupt_home" FM_DATA_OVERRIDE="$corrupt_home/data" FM_STATE_OVERRIDE="$corrupt_home/state" \
      FM_CONFIG_OVERRIDE="$corrupt_home/config" "$ROOT/bin/fm-tasks-axi.sh" show legacy-q \
      >"$TMP/corrupt-$read_case.out" 2>"$TMP/corrupt-$read_case.err"
  else
    FM_HOME="$corrupt_home" FM_DATA_OVERRIDE="$corrupt_home/data" FM_STATE_OVERRIDE="$corrupt_home/state" \
      FM_CONFIG_OVERRIDE="$corrupt_home/config" "$ROOT/bin/fm-tasks-axi.sh" list --fields hold_reason \
      >"$TMP/corrupt-$read_case.out" 2>"$TMP/corrupt-$read_case.err"
  fi
  corrupt_rc=$?
  set -e
  assert_equals 2 "$corrupt_rc" "fm-tasks-axi.sh $read_case must propagate decoder exit status when hold-ledger.json is corrupt"
  assert_equals "" "$(cat "$TMP/corrupt-$read_case.out")" "fm-tasks-axi.sh $read_case must not print an undecoded reason on corrupt ledger"
  assert_contains "$(cat "$TMP/corrupt-$read_case.err")" "hold ledger" "fm-tasks-axi.sh $read_case must report the corrupt ledger diagnostic"
done
if [ "$(id -u)" -ne 0 ]; then
  chmod 000 "$corrupt_home/data/hold-ledger.json"
  set +e
  FM_HOME="$corrupt_home" FM_DATA_OVERRIDE="$corrupt_home/data" FM_STATE_OVERRIDE="$corrupt_home/state" \
    FM_CONFIG_OVERRIDE="$corrupt_home/config" "$ROOT/bin/fm-tasks-axi.sh" show legacy-q \
    >"$TMP/unreadable-show.out" 2>"$TMP/unreadable-show.err"
  unreadable_rc=$?
  set -e
  chmod 600 "$corrupt_home/data/hold-ledger.json"
  assert_equals 2 "$unreadable_rc" "fm-tasks-axi.sh show must propagate decoder exit status when hold-ledger.json is unreadable"
  assert_equals "" "$(cat "$TMP/unreadable-show.out")" "fm-tasks-axi.sh show must not print an undecoded reason on unreadable ledger"
  assert_contains "$(cat "$TMP/unreadable-show.err")" "hold ledger" "fm-tasks-axi.sh show must report the unreadable ledger diagnostic"
fi

set +e
FM_HOME="$corrupt_home" FM_DATA_OVERRIDE="$corrupt_home/data" FM_STATE_OVERRIDE="$corrupt_home/state" \
  FM_CONFIG_OVERRIDE="$corrupt_home/config" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
  >"$TMP/corrupt-snapshot.out" 2>"$TMP/corrupt-snapshot.err"
corrupt_snapshot_rc=$?
set -e
[ "$corrupt_snapshot_rc" -ne 0 ] || fail "fleet snapshot must fail when hold-ledger.json exists but cannot be validated"
assert_contains "$(cat "$TMP/corrupt-snapshot.err")" "hold ledger" "fleet snapshot must report the invalid hold ledger"

# A schema-matching ledger with a corrupt entry (missing required fields) must also fail snapshot closed
cat > "$corrupt_home/data/hold-ledger.json" <<'JSON'
{"schema": "fm-hold-ledger.v1", "entries": {"legacy-q": {"active": false}}}
JSON
chmod 600 "$corrupt_home/data/hold-ledger.json"
set +e
FM_HOME="$corrupt_home" FM_DATA_OVERRIDE="$corrupt_home/data" FM_STATE_OVERRIDE="$corrupt_home/state" \
  FM_CONFIG_OVERRIDE="$corrupt_home/config" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
  >"$TMP/corrupt-entry-snapshot.out" 2>"$TMP/corrupt-entry-snapshot.err"
corrupt_entry_rc=$?
set -e
[ "$corrupt_entry_rc" -ne 0 ] || fail "fleet snapshot must fail when a hold-ledger entry fails schema validation"
assert_contains "$(cat "$TMP/corrupt-entry-snapshot.err")" "hold ledger" "fleet snapshot must report the invalid hold-ledger entry"

# A typed reason is shown in full whether or not another row in the listing carries a legacy reason
"$ROOT/bin/fm-captain-hold.sh" hold typed-only --title "Typed only" --reason "$long_reason" \
  --boundary spend --if-no "Wait" >/dev/null
typed_only=$("$ROOT/bin/fm-tasks-axi.sh" show typed-only)
assert_not_contains "$typed_only" "fm-hold-v1:" "the typed-only read must not depend on a legacy row"
assert_contains "$typed_only" "Second line with (parens)." "fm-tasks-axi.sh show must display the full typed reason without a legacy row in the output"

# 6. Darwin Seatbelt confinement denies worker writes to hold-ledger.json and state/<origin>.meta
if [ "$(uname)" = Darwin ] && command -v /usr/bin/sandbox-exec >/dev/null 2>&1; then
  wt="$HOME_DIR/wt-ship"
  cat > "$HOME_DIR/state/worker-e2e.meta" <<META
kind=ship
project=$HOME_DIR/projects/demo
worktree=$wt
META
  profile="$TMP/worker.sb"
  python3 "$ROOT/bin/fm-write-confinement.py" \
    --worktree "$wt" \
    --home "$HOME_DIR" \
    --config "$HOME_DIR/config" \
    --projects "$HOME_DIR/projects" \
    --data "$HOME_DIR/data/worker-e2e" \
    --state "$HOME_DIR/state" \
    --task worker-e2e \
    --harness omp \
    --profile "$profile"
  set +e
  /usr/bin/sandbox-exec -f "$profile" python3 -c "open('$HOME_DIR/data/hold-ledger.json', 'a')" 2>/dev/null
  sb_ledger_rc=$?
  /usr/bin/sandbox-exec -f "$profile" python3 -c "open('$HOME_DIR/state/worker-e2e.meta', 'a')" 2>/dev/null
  sb_meta_rc=$?
  set -e
  [ "$sb_ledger_rc" -ne 0 ] || fail "confined worker was allowed to write hold-ledger.json"
  [ "$sb_meta_rc" -ne 0 ] || fail "confined worker was allowed to write worker-e2e.meta"
  /usr/bin/sandbox-exec -f "$profile" python3 -c "open('$wt/allowed.txt', 'w').write('ok')" \
    || fail "confined worker could not write its own worktree"
fi

# 7. Snapshot active typed null until is authoritative over stale dated backlog row
mixed_home="$TMP/mixed-home"
mkdir -p "$mixed_home/data" "$mixed_home/state" "$mixed_home/config"
cat > "$mixed_home/data/backlog.md" <<'MD'
# Backlog

## In flight

## Queued
- [ ] mixed-q - Mixed opening (kind: captain) (since 2026-01-01) (hold: Old dated call) (hold-kind: captain) (hold-until: 2099-01-01)

## Done
MD
cat > "$mixed_home/data/hold-ledger.json" <<'JSON'
{
  "schema": "fm-hold-ledger.v1",
  "entries": {
    "mixed-q": {
      "task_id": "mixed-q",
      "title": "Mixed opening",
      "repo": "firstmate",
      "kind": "captain",
      "active": true,
      "hold_set": "2026-12-01T00:00:00Z",
      "until": null,
      "reason": "New undated call",
      "owner": "captain",
      "origin": null,
      "category": "spend",
      "if_no": "Stay at current tier",
      "recommendation": null,
      "frozen_project": null,
      "resolutions": [],
      "reconcile_notes": [],
      "retained_deliverable": null,
      "historical_deliverables": []
    }
  }
}
JSON
chmod 600 "$mixed_home/data/hold-ledger.json"
mixed_snap=$(FM_HOME="$mixed_home" FM_DATA_OVERRIDE="$mixed_home/data" FM_STATE_OVERRIDE="$mixed_home/state" \
  FM_CONFIG_OVERRIDE="$mixed_home/config" FM_SNAPSHOT_NOW=2026-12-01T12:00:00Z \
  "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input)
assert_equals "null" "$(printf '%s' "$mixed_snap" | jq -r '.backlog.records[] | select(.id == "mixed-q") | .hold_until')" \
  "snapshot must treat active ledger until=null as authoritative over a stale backlog hold-until"
assert_equals "live" "$(printf '%s' "$mixed_snap" | jq -r '.backlog.records[] | select(.id == "mixed-q") | .hold_bucket')" \
  "snapshot must classify a new undated active opening as live, not dated"

# 8. fm-tasks-axi.sh canonicalizes bare task id before taking restart custody lock
canon_home="$TMP/canon-home"
mkdir -p "$canon_home/data" "$canon_home/state" "$canon_home/config" "$TMP/canon-bin"
cat > "$canon_home/.tasks.toml" <<'TOML'
backend = "beads"
TOML
cat > "$TMP/canon-bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "tasks-axi 0.2.6"; exit 0 ;;
  update|mv) echo "usage: --archive-body [<id>...]"; exit 0 ;;
  show)
    printf 'task:\n  id: fm-bare\n  title: Bare alias task\n  state: queued\n  kind: ship\n  held: no\n  hold_kind: "-"\n  blocked: no\n'
    exit 0
    ;;
  start)
    [ -L "$CANON_STATE/.control-fm-bare.lock" ] || { echo "missing canonical lock" >&2; exit 9; }
    [ ! -e "$CANON_STATE/.control-bare.lock" ] || { echo "held bare lock instead of canonical lock" >&2; exit 8; }
    exit 0
    ;;
esac
exit 0
SH
chmod +x "$TMP/canon-bin/tasks-axi"
CANON_STATE="$canon_home/state" FM_HOME="$canon_home" FM_DATA_OVERRIDE="$canon_home/data" \
  FM_STATE_OVERRIDE="$canon_home/state" FM_CONFIG_OVERRIDE="$canon_home/config" PATH="$TMP/canon-bin:$PATH" \
  "$ROOT/bin/fm-tasks-axi.sh" start bare >/dev/null \
  || fail "fm-tasks-axi.sh start bare must hold canonical .control-fm-bare.lock across transition"

# 9. The read no-progress bound reaps a wedged tasks-axi child in its separate session
wedge_home="$TMP/wedge-home"
mkdir -p "$wedge_home/data" "$wedge_home/state" "$wedge_home/config" "$TMP/wedge-bin"
cat > "$wedge_home/data/backlog.md" <<'MD'
# Backlog

## In flight

## Queued
- [ ] wedge-1 - Wedged show (kind: ship) (since 2026-01-01)

## Done
MD
wedge_pid_file="$TMP/wedge.pid"
cat > "$TMP/wedge-bin/tasks-axi" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  --version) echo "tasks-axi 0.2.6"; exit 0 ;;
  update|mv) echo "usage: --archive-body [<id>...]"; exit 0 ;;
  show)
    echo "\$\$" > "$wedge_pid_file"
    exec sleep 60
    ;;
esac
exit 0
SH
chmod +x "$TMP/wedge-bin/tasks-axi"
set +e
FM_HOME="$wedge_home" FM_DATA_OVERRIDE="$wedge_home/data" FM_STATE_OVERRIDE="$wedge_home/state" \
  FM_CONFIG_OVERRIDE="$wedge_home/config" FM_BACKLOG_ROW_TIMEOUT_SECS=5 FM_TASKS_AXI_COMPATIBLE=1 PATH="$TMP/wedge-bin:$PATH" \
  bash -c 'set -u; . "$1/bin/fm-tasks-axi-lib.sh"; . "$1/bin/fm-backlog-transition-lib.sh"; fm_backlog_retain "$2" wedge-1 --note "local main"' \
  _ "$ROOT" "$wedge_home/data" >/dev/null 2>&1
wedge_rc=$?
set -e
[ "$wedge_rc" -ne 0 ] || fail "fm_backlog_retain must fail when the read no-progress bound expires"
[ -s "$wedge_pid_file" ] || fail "wedged tasks-axi show did not start"
wedge_pid=$(cat "$wedge_pid_file")
wedge_alive=1
i=0
while [ "$i" -lt 40 ]; do
  if ! kill -0 "$wedge_pid" 2>/dev/null; then
    wedge_alive=0
    break
  fi
  sleep 0.05
  i=$((i + 1))
done
[ "$wedge_alive" -eq 0 ] || { kill -9 "$wedge_pid" 2>/dev/null || true; fail "the read bound left wedged tasks-axi show PID $wedge_pid orphaned"; }

# 10. retain-deliverable with an invalid PR URL fails without polluting hold-ledger.json and allows a valid retry
tasks-axi add bad-pr-task "Invalid PR retention test" --repo demo --kind ship --file "$HOME_DIR/data/backlog.md" >/dev/null
tasks-axi start bad-pr-task --file "$HOME_DIR/data/backlog.md" >/dev/null
"$ROOT/bin/fm-captain-hold.sh" hold bad-pr-task \
  --reason "Confirm PR retention" --boundary spend --if-no "Keep open" >/dev/null
set +e
"$ROOT/bin/fm-captain-hold.sh" retain-deliverable bad-pr-task --pr "not-a-valid-pr-url" >"$TMP/bad-pr.out" 2>"$TMP/bad-pr.err"
bad_pr_rc=$?
set -e
[ "$bad_pr_rc" -ne 0 ] || fail "retain-deliverable with an invalid PR URL must be refused"
assert_equals "null" "$(jq -r '.entries["bad-pr-task"].retained_deliverable | tojson' "$HOME_DIR/data/hold-ledger.json")" \
  "a refused retain-deliverable must not leave the invalid PR URL in hold-ledger.json"
"$ROOT/bin/fm-captain-hold.sh" retain-deliverable bad-pr-task --pr "https://github.com/example/repo/pull/99" \
  || fail "a valid retain-deliverable retry after an invalid PR URL must succeed"
assert_equals "https://github.com/example/repo/pull/99" \
  "$(jq -r '.entries["bad-pr-task"].retained_deliverable.value // ""' "$HOME_DIR/data/hold-ledger.json")" \
  "valid retry after refused retain-deliverable did not record the PR URL"

# 11. A value spelled like a help request is stored as a value and the transition really happens
"$ROOT/bin/fm-captain-hold.sh" hold help-valued --title "--help" --repo "demo" \
  --reason "--help" --boundary spend --if-no "Keep open" >/dev/null
help_shown=$(tasks-axi show help-valued --full --file "$HOME_DIR/data/backlog.md")
assert_contains "$help_shown" 'title: "--help"' "a --help title did not create the row"
assert_contains "$help_shown" 'held: yes' "a --help reason left the row unheld"
"$ROOT/bin/fm-captain-hold.sh" retain-deliverable help-valued --note "--help" >/dev/null \
  || fail "a --help retained note was refused"

echo "ok: fm-captain-hold-e2e"
