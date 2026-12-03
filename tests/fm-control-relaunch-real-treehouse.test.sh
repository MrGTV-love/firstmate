#!/usr/bin/env bash
# Real-Treehouse Herdr spawn custody cases: programmatic `treehouse get --lease`
# resolves pool allocation BEFORE any Herdr tab/pane is opened, leaves foreign
# leases untouched without creating panes or retired acquisition-pane.tsv files,
# and skips dirty slots via skipped-copies.tsv into the next clean leased slot.
# Shared fixtures: tests/fm-control-relaunch-helpers.sh.

# shellcheck source=tests/fm-control-relaunch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-relaunch-helpers.sh"
fm_test_require_real_treehouse get-lease lease-path

# Install a PATH treehouse wrapper that pins TREEHOUSE_ROOT to <case>/th-root.
install_pinned_real_treehouse() {  # <case-dir> <real-treehouse-bin>
  local dir=$1 real=$2
  cat > "$dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
export TREEHOUSE_ROOT='$dir/th-root'
printf '%s\\n' "\$*" >> '$dir/treehouse.calls'
exec '$real' "\$@"
SH
  chmod +x "$dir/fakebin/treehouse"
}

test_herdr_foreign_leased_pool_refuses_before_opening_pane() {
  local dir out rc real a_copy state holder
  real=$(command -v treehouse 2>/dev/null || true)
  dir=$(new_case herdr-foreign-leased hp1)
  make_herdr_stub "$dir"
  install_pinned_real_treehouse "$dir" "$real"
  fm_git_init_commit "$dir/proj"
  printf 'max_trees = 1\n' > "$dir/proj/treehouse.toml"
  git -C "$dir/proj" add treehouse.toml
  git -C "$dir/proj" commit -q -m "cap treehouse pool at 1 slot"
  fm_git_add_origin "$dir/proj" "$dir/origin.git"
  a_copy=$(cd "$dir/proj" && TREEHOUSE_ROOT="$dir/th-root" "$real" get --lease --lease-holder other-holder 2>/dev/null </dev/null | tail -n 1)
  a_copy=$(CDPATH='' cd -- "$a_copy" 2>/dev/null && pwd -P) || fail "herdr real-treehouse: could not create slot A"
  state="$(dirname "$(dirname "$a_copy")")/treehouse-state.json"
  cp "$state" "$dir/state.before"
  fm_test_spawn_brief "$dir/home" hp1
  mkdir -p "$dir/home/projects"
  out=$(run_spawn "$dir" hp1 "$dir/proj" claude --backend herdr --mode no-mistakes --yolo off); rc=$?
  [ "$rc" -ne 0 ] || fail "herdr real-treehouse: spawn unexpectedly succeeded with pool slots exhausted"$'\n'"$out"
  grep -qE '^get --lease --lease-holder .*:hp1( |$)' "$dir/treehouse.calls" 2>/dev/null \
    || fail "herdr real-treehouse: spawn refused without a real lease attempt on the exhausted pool"$'\n'"$(cat "$dir/treehouse.calls" 2>/dev/null)"$'\n'"$out"
  [ ! -e "$dir/fake/herdr-log" ] || ! grep -qE '^(tab create|pane run|pane send)' "$dir/fake/herdr-log" \
    || fail "herdr real-treehouse: spawn opened or typed into a Herdr tab/pane before pool acquisition"$'\n'"$(cat "$dir/fake/herdr-log")"
  assert_absent "$dir/home/data/hp1/acquisition-pane.tsv" "herdr real-treehouse: wrote retired acquisition-pane.tsv"
  cmp -s "$state" "$dir/state.before" || fail "herdr real-treehouse: pool state changed when all slots were held"
  holder=$(jq -r --arg p "$a_copy" '[.worktrees[] | select(.path == $p) | .lease_holder] | join(",")' "$state")
  [ "$holder" = other-holder ] || fail "herdr real-treehouse: slot A lost other-holder lease ($holder)"
  pass "herdr spawn refuses before opening any pane when all real pool slots carry another holder's lease"
}

test_herdr_dirty_slot_skips_into_clean_leased_slot_without_pane_get() {
  local dir out rc real slot_a slot_b state holder_a holder_b home_canon
  real=$(command -v treehouse 2>/dev/null || true)
  dir=$(new_case herdr-dirty-skip hp2)
  make_herdr_stub "$dir"
  install_pinned_real_treehouse "$dir" "$real"
  fm_git_init_commit "$dir/proj"
  printf 'max_trees = 2\n' > "$dir/proj/treehouse.toml"
  git -C "$dir/proj" add treehouse.toml
  git -C "$dir/proj" commit -q -m "cap treehouse pool at 2 slots"
  fm_git_add_origin "$dir/proj" "$dir/origin.git"
  slot_a=$(cd "$dir/proj" && TREEHOUSE_ROOT="$dir/th-root" "$real" get --lease --lease-holder prep-a 2>/dev/null </dev/null | tail -n 1)
  slot_b=$(cd "$dir/proj" && TREEHOUSE_ROOT="$dir/th-root" "$real" get --lease --lease-holder prep-b 2>/dev/null </dev/null | tail -n 1)
  slot_a=$(CDPATH='' cd -- "$slot_a" 2>/dev/null && pwd -P)
  slot_b=$(CDPATH='' cd -- "$slot_b" 2>/dev/null && pwd -P)
  (cd "$dir/proj" && TREEHOUSE_ROOT="$dir/th-root" "$real" return "$slot_a" </dev/null >/dev/null 2>&1) || fail "return slot A"
  (cd "$dir/proj" && TREEHOUSE_ROOT="$dir/th-root" "$real" return "$slot_b" </dev/null >/dev/null 2>&1) || fail "return slot B"
  # Lock slot A with git worktree lock so real `treehouse get --lease` returns it
  # with hp2's lease and `fm_copy_custody` detects the worktree lock, records
  # `skipped-copies.tsv`, keeps the durable lease, and rotates to clean slot B.
  git -C "$dir/proj" worktree lock "$slot_a" --reason "held for real-treehouse skip test" \
    || fail "could not lock slot A"
  state="$(dirname "$(dirname "$slot_a")")/treehouse-state.json"
  fm_test_spawn_brief "$dir/home" hp2
  mkdir -p "$dir/home/projects"
  printf '%s' '%9' > "$dir/fake/herdr-pane"
  printf '%s' "$slot_b" > "$dir/fake/cwd"
  out=$(run_spawn "$dir" hp2 "$dir/proj" claude --backend herdr --mode no-mistakes --yolo off); rc=$?
  expect_code 0 "$rc" "herdr real-treehouse: dirty-slot skip should acquire clean slot B"$'\n'"$out"
  home_canon=$(CDPATH='' cd -- "$dir/home" && pwd -P)
  holder_a=$(jq -r --arg p "$slot_a" '[.worktrees[] | select(.path == $p) | .lease_holder // ""] | join(",")' "$state")
  holder_b=$(jq -r --arg p "$slot_b" '[.worktrees[] | select(.path == $p) | .lease_holder // ""] | join(",")' "$state")
  [ "$holder_a" = "$home_canon:hp2" ] || fail "slot A lost durable skipped lease ($holder_a)"
  [ "$holder_b" = "$home_canon:hp2" ] || fail "slot B not leased to $home_canon:hp2 ($holder_b)"
  [ ! -e "$dir/home/data/hp2/acquisition-pane.tsv" ] || fail "herdr real-treehouse: wrote retired acquisition-pane.tsv"
  [ ! -e "$(dirname "$slot_b")/.fm-slot-owner" ] || fail "herdr real-treehouse: wrote retired .fm-slot-owner"
  assert_grep "$slot_a" "$dir/home/data/hp2/skipped-copies.tsv" "slot A missing from skipped-copies.tsv"
  # shellcheck disable=SC2031 # Parent PATH is unaffected by subshell exports in helpers.
  PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir/fake" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" classify-pool --home "$dir/home" --pool-root "$dir/th-root/.treehouse" --json > "$dir/pool-class.json" \
    || fail "classify-pool failed after skipped-slot spawn"
  python3 -I - "$dir/pool-class.json" "$slot_a" "$slot_b" <<'PY' || fail "classify-pool did not classify skipped slot A as HELD/skipped-preservation and slot B as active"
import json, os, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
sa, sb = os.path.realpath(sys.argv[2]), os.path.realpath(sys.argv[3])
by_path = {os.path.realpath(s["slot_path"]): s for s in doc["slots"]}
assert by_path[sa]["slot_class"] == "HELD" and by_path[sa]["blocker"] == "skipped-preservation", by_path[sa]
assert by_path[sb]["slot_class"] in ("LIVE", "QUIET", "HELD") and by_path[sb]["task_id"] == "hp2", by_path[sb]
PY
  if grep -q 'treehouse get' "$dir/fake/herdr-log" 2>/dev/null; then
    fail "herdr real-treehouse: pane run typed 'treehouse get' into a Herdr pane"
  fi
  pass "herdr spawn programmatically skips a dirty real pool slot into a clean leased slot without pane-typed treehouse get"
}

control_relaunch_test_cases=(
  test_herdr_foreign_leased_pool_refuses_before_opening_pane
  test_herdr_dirty_slot_skips_into_clean_leased_slot_without_pane_get
)

control_relaunch_run "$@"
