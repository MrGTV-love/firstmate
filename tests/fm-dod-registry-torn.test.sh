#!/usr/bin/env bash
# Recovery of a half-written last line in the DoD registry (dod-registry.jsonl).
#
# Contracts:
# - Invariant: a writer that died mid-append never blocks the registry. Reads skip the
#   unterminated last line and change nothing; the next write keeps every complete row byte for
#   byte, sets the fragment's exact bytes aside in a read-only torn file beside the registry, and
#   appends its own row. The fragment is bytes, not text: it need not decode. It leaves the
#   registry only once its copy would survive a crash, and stays there when other bytes already
#   hold that copy's name. A complete line that is invalid stops reads and every writer with
#   REGISTRY_CORRUPT and is never moved, torn line or not, and a registry that ends in a complete
#   line is only appended to. The review-record ledger keeps refusing a torn last line.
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
INVALID_LINES="$TMP_ROOT/invalid-lines"
CRASH="$TMP_ROOT/crash.py"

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
# newline, text cut inside a multi-byte character, bytes that are no text at all, and the NUL
# fill a power loss can leave. Each invalid line is complete: its newline is there.
python3 - "$CONTRACT" "$CLEAN" "$FRAGMENTS" "$INVALID_LINES" <<'PY' || fail "could not build the registry fixtures"
import hashlib, json, pathlib, sys
contract, clean, fragments, invalid = map(pathlib.Path, sys.argv[1:])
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
(fragments / "invalid-utf8").write_bytes(late[:40] + b"\xff\xfe\x80\r" + late[40:50])
for name, text in (("cut-character", (fragments / "cut-character").read_bytes()), ("invalid-utf8", (fragments / "invalid-utf8").read_bytes())):
    try: text.decode("utf-8")
    except UnicodeDecodeError: continue
    raise SystemExit(f"{name} decodes, so it does not test raw bytes")
json.loads((fragments / "whole-row-no-newline").read_bytes())
invalid.mkdir()
(invalid / "broken-json").write_bytes(b'{"half":\n')
(invalid / "blank").write_bytes(b"\n")
(invalid / "invalid-utf8").write_bytes(b'{"schema_version":"fm-dod-registry.v1","dod_id":"\xff"}\n')
(invalid / "nul-fill").write_bytes(b"\x00" * 64 + b"\n")
(invalid / "other-schema").write_bytes(b'{"schema_version":"fm-dod-registry.v99"}\n')
(invalid / "not-an-object").write_bytes(b"[]\n")
PY

# Runs the public CLI with the calls that make bytes durable recorded, so a case can ask what a
# crash would leave at the moment the registry is cut. A synced file or directory counts only once
# it is past the drive's own cache, which on macOS takes F_FULLFSYNC as well as fsync.
# usage: crash.py <registry> <fragment-file> <registry-cli> <trace|fail-file|fail-dir> <cli args...>
cat > "$CRASH" <<'PY'
import errno, fcntl, os, pathlib, runpy, stat, sys
ledger, fragment, cli, mode = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).read_bytes(), sys.argv[3], sys.argv[4]
real_fsync, real_fcntl, real_ftruncate = os.fsync, fcntl.fcntl, os.ftruncate
ledger_inode = ledger.stat().st_ino
full_sync = getattr(fcntl, "F_FULLFSYNC", None)
cached, durable, cuts = {}, {}, []
def entries():
    return [e for e in ledger.parent.iterdir() if e.is_file()]
def fsync(fd):
    st = os.fstat(fd)
    is_dir = stat.S_ISDIR(st.st_mode)
    if st.st_ino != ledger_inode and mode == ("fail-dir" if is_dir else "fail-file"): raise OSError(errno.EIO, "injected sync failure")
    real_fsync(fd)
    if is_dir: cached["names"] = {e.name: e.stat().st_ino for e in entries()}
    else: cached.update({e.stat().st_ino: e.read_bytes() for e in entries() if e.stat().st_ino == st.st_ino})
    if full_sync is None: durable.update(cached)
def full_fcntl(fd, command, *rest):
    result = real_fcntl(fd, command, *rest)
    if command == full_sync: durable.update(cached)
    return result
def ftruncate(fd, size):
    survivors = [name for name, inode in durable.get("names", {}).items() if "torn" in name and durable.get(inode) == fragment]
    if not survivors: raise SystemExit("the registry was cut before its fragment would survive a crash")
    real_ftruncate(fd, size); cuts.append(fd)
os.fsync, fcntl.fcntl, os.ftruncate = fsync, full_fcntl, ftruncate
sys.path.insert(0, os.path.dirname(cli)); sys.argv = [cli, *sys.argv[5:]]
try: runpy.run_path(cli, run_name="__main__")
except SystemExit as done:
    if done.code: raise
if len(cuts) != (1 if fragment else 0): raise SystemExit(f"expected {1 if fragment else 0} cut, saw {len(cuts)}")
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

inode_of() { python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$1"; }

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

# expect_refused <code> <message-part> <label> <command...>: the command fails and its own
# diagnostic carries that code and names that place, so an unrelated failure cannot pass.
expect_refused() {
  local code=$1 part=$2 label=$3 out
  shift 3
  if out=$("$@" 2>&1); then fail "$label: expected $code, but the command succeeded: $out"; fi
  python3 - "$code" "$part" "$out" <<'PY' || fail "$label: expected the $code diagnostic naming '$part', got: $out"
import json, sys
code, part, refusal = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
sys.exit(not (refusal["ok"] is False and refusal["code"] == code and part in refusal["message"]))
PY
}

# settle appends without reading the registry, so only the shared write path can stop it.
expect_corrupt() {  # <line> <label>
  cp "$LEDGER" "$HOME_DIR/before"
  expect_refused REGISTRY_CORRUPT "$1" "settle, $2" reg settle --dod-id DOD-A --json
  expect_refused REGISTRY_CORRUPT "$1" "register, $2" register DOD-NEW
  expect_refused REGISTRY_CORRUPT "$1" "prune-fixtures, $2" reg prune-fixtures --retire-settled --json
  expect_refused REGISTRY_CORRUPT "$1" "resolve, $2" reg resolve DOD-A --json
  cmp "$HOME_DIR/before" "$LEDGER" || fail "$2: a refused command changed the registry"
  assert_equals "" "$(torn_files)" "$2: a refused command set something aside"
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
  local fragment name out saved inode
  for fragment in "$FRAGMENTS"/*; do
    name=${fragment##*/}
    new_home "interrupted-$name"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    register DOD-FIRST >/dev/null || fail "$name: first recovery failed"
    saved=$(torn_files)
    inode=$(inode_of "$saved")
    # A copy someone made writable is still the fragment, but it must not stay writable.
    [ "$name" != partial-row ] || chmod 644 "$saved"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    out=$(register DOD-NEW 2>&1) || fail "$name: register could not finish an interrupted recovery: $out"
    expect_appended "$CLEAN" registered "interrupted $name"
    expect_set_aside "$fragment" "interrupted $name"
    assert_equals "$inode" "$(inode_of "$(torn_files)")" "$name: the saved fragment was replaced instead of reused"
  done
  pass "register finishes a recovery that died after setting the fragment aside"
}

# Nothing should ever put other bytes at a name made from the fragment's own digest, so a file
# that holds some is damage or tampering: neither it nor the only good copy may be lost.
test_write_refuses_when_other_bytes_hold_the_torn_file_name() {
  local fragment name other saved label
  for fragment in "$FRAGMENTS/partial-row" "$FRAGMENTS/nul-fill"; do
    name=${fragment##*/}
    for other in cut-short longer empty; do
      label="$name, $other file in the way"
      new_home "conflict-$name-$other"
      cat "$CLEAN" "$fragment" > "$LEDGER"
      reg settle --dod-id DOD-A >/dev/null || fail "$label: first recovery failed"
      saved=$(torn_files)
      chmod 644 "$saved"
      case $other in
        cut-short) head -c 20 "$fragment" > "$saved" ;;
        longer) { cat "$fragment"; printf 'more'; } > "$saved" ;;
        empty) : > "$saved" ;;
      esac
      cp "$saved" "$HOME_DIR/saved-before"
      cat "$CLEAN" "$fragment" > "$LEDGER"
      cp "$LEDGER" "$HOME_DIR/before"
      expect_refused REGISTRY_UNAVAILABLE "$saved" "settle, $label" reg settle --dod-id DOD-A --json
      expect_refused REGISTRY_UNAVAILABLE "$saved" "register, $label" register DOD-NEW
      cmp "$HOME_DIR/before" "$LEDGER" || fail "$label: the refused write changed the registry"
      cmp "$HOME_DIR/saved-before" "$saved" || fail "$label: the refused write changed the file in the way"
      assert_equals "$saved" "$(torn_files)" "$label: the refused write left another torn file"
      [ ! -e "$DOD_DIR/DOD-NEW.md" ] || fail "$label: the refused register stored its contract"
    done
  done
  pass "a write refuses, and changes neither file, when other bytes already hold the torn file's name"
}

# A crash right after the registry is cut must not lose the fragment, whether this write saved it
# or found it left by a recovery that died before syncing it.
test_fragment_is_durable_before_the_registry_is_cut() {
  local fragment="$FRAGMENTS/invalid-utf8" state mode label out
  for state in fresh reused; do
    for mode in trace fail-file fail-dir; do
      label="$state fragment, $mode"
      new_home "durable-$state-$mode"
      cat "$CLEAN" "$fragment" > "$LEDGER"
      if [ "$state" = reused ]; then
        reg settle --dod-id DOD-A >/dev/null || fail "$label: first recovery failed"
        cat "$CLEAN" "$fragment" > "$LEDGER"
      fi
      cp "$LEDGER" "$HOME_DIR/before"
      if [ "$mode" = trace ]; then
        out=$(FM_HOME="$HOME_DIR" python3 "$CRASH" "$LEDGER" "$fragment" "$REG" trace settle --dod-id DOD-A --json 2>&1) || fail "$label: $out"
        expect_appended "$CLEAN" pr-settled "$label"
        expect_set_aside "$fragment" "$label"
      else
        expect_refused REGISTRY_UNAVAILABLE "injected sync failure" "$label" \
          env FM_HOME="$HOME_DIR" python3 "$CRASH" "$LEDGER" "$fragment" "$REG" "$mode" settle --dod-id DOD-A --json
        cmp "$HOME_DIR/before" "$LEDGER" || fail "$label: the registry was cut although its fragment could not be made durable"
      fi
    done
  done
  pass "the fragment and its directory entry are durable before the registry is cut"
}

test_complete_invalid_line_still_stops_writes_and_is_never_moved() {
  local place tail label kind line
  for place in first middle last; do
    case $place in first) line=1 ;; middle) line=2 ;; last) line=4 ;; esac
    for tail in none torn; do
      label="$place invalid line, $tail tail"
      new_home "corrupt-$place-$tail"
      {
        [ "$place" != first ] || cat "$INVALID_LINES/broken-json"
        head -n 1 "$CLEAN"
        [ "$place" != middle ] || cat "$INVALID_LINES/broken-json"
        tail -n +2 "$CLEAN"
        [ "$place" != last ] || cat "$INVALID_LINES/broken-json"
        [ "$tail" != torn ] || cat "$FRAGMENTS/partial-row"
      } > "$LEDGER"
      expect_corrupt "line $line" "$label"
    done
  done
  for kind in "$INVALID_LINES"/*; do
    for tail in none torn; do
      label="${kind##*/} line, $tail tail"
      new_home "corrupt-${kind##*/}-$tail"
      cat "$CLEAN" "$kind" > "$LEDGER"
      [ "$tail" != torn ] || cat "$FRAGMENTS/cut-character" >> "$LEDGER"
      expect_corrupt "line 4" "$label"
    done
  done
  pass "a complete invalid line anywhere stops every writer and reader with REGISTRY_CORRUPT and leaves the file unchanged"
}

test_registry_ending_in_a_complete_line_is_only_appended_to() {
  local inode out
  new_home complete
  cp "$CLEAN" "$LEDGER"
  inode=$(inode_of "$LEDGER")
  register DOD-NEW >/dev/null || fail "register failed on a complete registry"
  expect_appended "$CLEAN" registered "complete registry"
  cp "$LEDGER" "$HOME_DIR/registered"
  out=$(FM_HOME="$HOME_DIR" python3 "$CRASH" "$LEDGER" /dev/null "$REG" trace settle --dod-id DOD-A --json 2>&1) \
    || fail "settle on a complete registry: $out"
  expect_appended "$HOME_DIR/registered" pr-settled "complete registry"
  assert_equals "$inode" "$(inode_of "$LEDGER")" "the registry file was replaced"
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
  expect_refused REVIEW_LEDGER_CORRUPT "line 2" "torn review ledger" reg prune-fixtures --json
  expect_refused REVIEW_LEDGER_CORRUPT "line 2" "torn review ledger, writing" reg prune-fixtures --retire-settled --json
  cmp "$HOME_DIR/before" "$reviews" || fail "the refused command changed the review ledger"
  pass "a torn review-record ledger still stops its reader"
}

torn_test_cases=(
  test_write_recovers_every_kind_of_torn_last_line
  test_write_recovers_when_the_fragment_is_the_whole_file
  test_writer_that_does_not_read_first_also_recovers
  test_write_finishes_an_interrupted_recovery
  test_write_refuses_when_other_bytes_hold_the_torn_file_name
  test_fragment_is_durable_before_the_registry_is_cut
  test_complete_invalid_line_still_stops_writes_and_is_never_moved
  test_registry_ending_in_a_complete_line_is_only_appended_to
  test_reads_skip_a_torn_last_line_and_change_nothing
  test_torn_review_ledger_still_stops_its_reader
)
fm_test_run_cases "${torn_test_cases[@]}" -- "$@"
