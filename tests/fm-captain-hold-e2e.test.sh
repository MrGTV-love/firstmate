#!/usr/bin/env bash
# End-to-end integration test for captain-hold ledger, teardown, snapshot, merge, and Seatbelt confinement.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$SCRIPT_DIR/lib.sh"

command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi is required"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-hold-e2e.XXXXXX")
cleanup() { rm -rf -- "$TMP"; }
trap cleanup EXIT

HOME_DIR="$TMP/home"
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/projects"
cat > "$HOME_DIR/.tasks.toml" <<'TOML'
backend = "markdown"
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
perm=$(/usr/bin/stat -f %Lp "$HOME_DIR/data/hold-ledger.json" 2>/dev/null || stat -c %a "$HOME_DIR/data/hold-ledger.json")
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

echo "ok: fm-captain-hold-e2e"
