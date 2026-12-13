#!/usr/bin/env bash
# Recovery of a half-written last line in the DoD registry (dod-registry.jsonl).
#
# Contracts:
# - Invariant: a writer that died mid-append never blocks the registry. Reads skip the
#   unterminated last line and change nothing; the next write keeps every complete row byte for
#   byte, sets the fragment's exact bytes aside in a read-only torn file beside the registry, and
#   appends its own row. A complete line that is invalid still stops reads and writes with
#   REGISTRY_CORRUPT and is never moved, and a registry that ends in a complete line is only
#   appended to. The review-record ledger keeps refusing a torn last line.
# - Authority: registered contract registry-torn-line-r1, cards T1 and T2.
# - Boundary: bin/fm-dod-registry.py public CLI, the registry bytes, and the files beside it.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_DOD_REGISTRY

REG="$ROOT/bin/fm-dod-registry.py"
TMP_ROOT=$(fm_test_tmproot fm-dod-registry-torn)
CONTRACT="$TMP_ROOT/contract.md"
CLEAN="$TMP_ROOT/clean.jsonl"
FRAGMENTS="$TMP_ROOT/fragments"

cat > "$CONTRACT" <<'MD'
# Acceptance Contract

## Definition Of Done

### User Outcome Achieved

- Problem: Sample deliverable requires verifiable behavior.
- Required change: Add sample output file and test.
- Scope: Limited to sample.txt.

- **D1** Sample output file exists and contains greeting *(mandatory)*
  - Basis: Operator request [inferred: A1].
  - Expected: `sample.txt` contains `hello`.
  - Verify: `grep -q hello sample.txt`
  - Edge/negative: Empty file fails grep with exit 1.
  - Evidence: `sample.txt`
  - Authority: gate

## Assumptions

- **A1** [inferred] Sample greeting is lowercase ASCII. Source: Operator request. Invalidated if: Caller requires localized greeting.

## How You're Graded

Every mandatory criterion must pass; supporting criteria never offset a mandatory failure.

## Contract Review

- Revision: r1
- Reviewer: openai-codex/gpt-6.1-terra
- Exit and basis: pass - reviewed by openai-codex/gpt-6.1-terra
- Budget: 1 round
MD

# Rows written here, not by the tool, with spacing and key order the tool never emits, so a
# recovery that re-serialized the rows instead of keeping their bytes would show.
# Each fragment is what a dead writer can leave: part of a row, a whole row missing only its
# newline, text cut inside a multi-byte character, and the NUL fill a power loss can leave.
python3 - "$CONTRACT" "$CLEAN" "$FRAGMENTS" <<'PY' || fail "could not build the registry fixtures"
import hashlib, json, pathlib, sys
contract, clean, fragments = map(pathlib.Path, sys.argv[1:])
sha = hashlib.sha256(contract.read_bytes()).hexdigest()
def registered(dod_id):
    return {"event": "registered", "dod_id": dod_id, "schema_version": "fm-dod-registry.v1", "stage": "implementation",
            "contract_path": str(contract), "contract_sha256": sha, "criteria_manifest": [], "assumptions": [],
            "work_ref": {"repo": "example/repo"}, "adoption": {"approved_by": "Zoë"}}
assessed = {"schema_version": "fm-dod-registry.v1", "event": "assessed", "dod_id": "DOD-A", "contract_sha256": sha, "verdict": "PASS",
            "target_binding": {"surface_tree_sha": "1" * 40}, "reviewer_receipt": {"reader_model": "claude-sonnet-5-5"}}
rows = [json.dumps(registered("DOD-A"), ensure_ascii=False), json.dumps(assessed, separators=(" , ", " : ")), json.dumps(registered("DOD-B"), separators=(",", ":"))]
clean.write_bytes("".join(r + "\n" for r in rows).encode("utf-8"))
late = json.dumps({**registered("DOD-LATE"), "verdict": "FAIL"}, ensure_ascii=False).encode("utf-8")
fragments.mkdir()
(fragments / "partial-row").write_bytes(late[:60])
(fragments / "whole-row-no-newline").write_bytes(late)
(fragments / "cut-character").write_bytes(late[: late.index("ë".encode("utf-8")) + 1])
(fragments / "nul-fill").write_bytes(late[:40] + b"\x00" * 64)
PY

# new_home <name>: a fresh home; sets HOME_DIR, DOD_DIR and LEDGER.
new_home() {
  HOME_DIR="$TMP_ROOT/homes/$1"
  DOD_DIR="$HOME_DIR/data/dod"
  LEDGER="$DOD_DIR/dod-registry.jsonl"
  mkdir -p "$DOD_DIR" "$HOME_DIR/state"
}

reg() { FM_HOME="$HOME_DIR" python3 "$REG" "$@"; }

register() {  # <dod-id>
  reg register --dod-id "$1" --contract "$CONTRACT" --stage implementation --repo example/repo --json
}

torn_files() { find "$DOD_DIR" -name '*torn*' | LC_ALL=C sort; }

# expect_appended <prefix-file> <event> <label>: the registry is the prefix's exact bytes plus one
# complete row of that event.
expect_appended() {
  python3 - "$LEDGER" "$1" "$2" <<'PY' || fail "$3: registry is not the earlier rows plus one $2 row"
import json, pathlib, sys
data, prefix = pathlib.Path(sys.argv[1]).read_bytes(), pathlib.Path(sys.argv[2]).read_bytes()
assert data.startswith(prefix), "earlier rows changed"
added = data[len(prefix):]
assert added.endswith(b"\n") and added.count(b"\n") == 1, f"expected one complete new row, got {added!r}"
assert json.loads(added)["event"] == sys.argv[3], added
PY
}

# expect_set_aside <fragment-file> <label>: exactly one torn file, read-only, with those bytes.
expect_set_aside() {
  local found
  found=$(torn_files)
  [ -f "$found" ] || fail "$2: expected exactly one torn file beside the registry, got: ${found:-none}"
  cmp "$1" "$found" || fail "$2: torn file does not hold the fragment's exact bytes"
  python3 -c 'import os,sys; sys.exit(os.stat(sys.argv[1]).st_mode & 0o222 != 0)' "$found" \
    || fail "$2: torn file is writable"
}

expect_refused() {  # <code> <label> <command...>
  local code=$1 label=$2 out
  shift 2
  if out=$("$@" 2>&1); then fail "$label: expected $code, but the command succeeded: $out"; fi
  assert_contains "$out" "\"code\":\"$code\"" "$label: wrong refusal"
}

test_write_recovers_every_kind_of_torn_last_line() {
  local fragment name out
  for fragment in "$FRAGMENTS"/*; do
    name=${fragment##*/}
    new_home "register-$name"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    out=$(register DOD-NEW 2>&1) || fail "$name: register failed on a torn registry: $out"
    expect_appended "$CLEAN" registered "$name"
    expect_set_aside "$fragment" "$name"
    reg resolve DOD-NEW >/dev/null || fail "$name: the new row does not resolve"
    reg resolve DOD-A >/dev/null || fail "$name: an earlier row no longer resolves"
  done
  pass "register recovers a torn last line, keeps earlier rows byte for byte, and sets the fragment aside"
}

test_write_recovers_when_the_fragment_is_the_whole_file() {
  new_home only-fragment
  cp "$FRAGMENTS/partial-row" "$LEDGER"
  register DOD-NEW >/dev/null || fail "register failed when the registry held only a fragment"
  expect_appended /dev/null registered "only-fragment"
  expect_set_aside "$FRAGMENTS/partial-row" "only-fragment"
  pass "register recovers a registry that holds only a fragment"
}

test_writer_that_does_not_read_first_also_recovers() {
  new_home settle
  cat "$CLEAN" "$FRAGMENTS/partial-row" > "$LEDGER"
  reg settle --dod-id DOD-A --json >/dev/null || fail "settle failed on a torn registry"
  expect_appended "$CLEAN" pr-settled "settle"
  expect_set_aside "$FRAGMENTS/partial-row" "settle"
  pass "settle recovers the torn line instead of appending onto it"
}

# A recovery can itself die after the fragment is set aside and before the registry is cut back,
# which leaves the torn file in place and the registry still torn.
test_write_finishes_an_interrupted_recovery() {
  local fragment name out
  for fragment in "$FRAGMENTS"/*; do
    name=${fragment##*/}
    new_home "interrupted-$name"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    register DOD-FIRST >/dev/null || fail "$name: first recovery failed"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    out=$(register DOD-NEW 2>&1) || fail "$name: register could not finish an interrupted recovery: $out"
    expect_appended "$CLEAN" registered "interrupted $name"
    expect_set_aside "$fragment" "interrupted $name"
  done
  pass "register finishes a recovery that died after setting the fragment aside"
}

test_complete_invalid_line_still_stops_writes_and_is_never_moved() {
  local place tail label
  for place in first middle last; do
    for tail in none torn; do
      label="$place invalid line, $tail tail"
      new_home "corrupt-$place-$tail"
      {
        [ "$place" != first ] || printf '{"half":\n'
        head -n 1 "$CLEAN"
        [ "$place" != middle ] || printf '{"half":\n'
        tail -n +2 "$CLEAN"
        [ "$place" != last ] || printf '{"half":\n'
        [ "$tail" != torn ] || cat "$FRAGMENTS/partial-row"
      } > "$LEDGER"
      cp "$LEDGER" "$HOME_DIR/before"
      expect_refused REGISTRY_CORRUPT "register, $label" register DOD-NEW
      expect_refused REGISTRY_CORRUPT "resolve, $label" reg resolve DOD-A --json
      cmp "$HOME_DIR/before" "$LEDGER" || fail "$label: the refused command changed the registry"
      assert_equals "" "$(torn_files)" "$label: the refused command set something aside"
    done
  done
  pass "a complete invalid line anywhere still stops with REGISTRY_CORRUPT and leaves the file unchanged"
}

test_registry_ending_in_a_complete_line_is_only_appended_to() {
  local inode
  new_home complete
  cp "$CLEAN" "$LEDGER"
  inode=$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$LEDGER")
  register DOD-NEW >/dev/null || fail "register failed on a complete registry"
  expect_appended "$CLEAN" registered "complete registry"
  assert_equals "$inode" "$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$LEDGER")" "the registry file was replaced"
  assert_equals "" "$(torn_files)" "a complete last line was set aside"
  pass "a registry ending in a complete line is only appended to"
}

# The output names the registry path, so both versions are read at the same path and diffed whole.
read_everything() {
  local rc id
  for id in DOD-A DOD-B DOD-LATE; do
    rc=0; reg resolve "$id" --json 2>&1 || rc=$?; printf 'exit %s\n' "$rc"
    rc=0; reg resolve "$id" 2>&1 || rc=$?; printf 'exit %s\n' "$rc"
  done
  rc=0; reg render --json 2>&1 || rc=$?; printf 'exit %s\n' "$rc"
  rc=0; reg render 2>&1 || rc=$?; printf 'exit %s\n' "$rc"
}

test_reads_skip_a_torn_last_line_and_change_nothing() {
  local fragment name
  for fragment in "$FRAGMENTS"/*; do
    name=${fragment##*/}
    new_home "read-$name"
    cp "$CLEAN" "$LEDGER"
    read_everything > "$HOME_DIR/clean.out"
    assert_contains "$(cat "$HOME_DIR/clean.out")" '"assessment_count":1' "$name: the clean read is not a real read"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    cp "$LEDGER" "$HOME_DIR/torn"
    read_everything > "$HOME_DIR/torn.out"
    diff "$HOME_DIR/clean.out" "$HOME_DIR/torn.out" || fail "$name: resolve or render differs on the torn registry"
    cmp "$HOME_DIR/torn" "$LEDGER" || fail "$name: a read changed the registry"
    assert_equals "" "$(torn_files)" "$name: a read set something aside"
  done
  pass "resolve and render skip a torn last line and leave the file alone"
}

test_torn_review_ledger_still_stops_its_reader() {
  local reviews
  new_home review-ledger
  reviews="$HOME_DIR/state/review-records.jsonl"
  cat "$CLEAN" "$FRAGMENTS/partial-row" > "$LEDGER"
  printf '{"schema":"fm-review-record.v1"}\n' > "$reviews"
  reg prune-fixtures --json >/dev/null || fail "a complete review ledger did not read"
  printf '{"schema":"fm-review-record.v1"' >> "$reviews"
  cp "$reviews" "$HOME_DIR/before"
  expect_refused REVIEW_LEDGER_CORRUPT "torn review ledger" reg prune-fixtures --json
  expect_refused REVIEW_LEDGER_CORRUPT "torn review ledger, writing" reg prune-fixtures --retire-settled --json
  cmp "$HOME_DIR/before" "$reviews" || fail "the refused command changed the review ledger"
  pass "a torn review-record ledger still stops its reader"
}

torn_test_cases=(
  test_write_recovers_every_kind_of_torn_last_line
  test_write_recovers_when_the_fragment_is_the_whole_file
  test_writer_that_does_not_read_first_also_recovers
  test_write_finishes_an_interrupted_recovery
  test_complete_invalid_line_still_stops_writes_and_is_never_moved
  test_registry_ending_in_a_complete_line_is_only_appended_to
  test_reads_skip_a_torn_last_line_and_change_nothing
  test_torn_review_ledger_still_stops_its_reader
)
fm_test_run_cases "${torn_test_cases[@]}" -- "$@"
