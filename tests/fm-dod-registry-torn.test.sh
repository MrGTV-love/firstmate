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
SHIM="$TMP_ROOT/shim.py"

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

# Runs the public CLI and writes one line per event that touches durability or the registry to the
# trace file, so a case can ask what a crash would leave at the moment the registry is cut. A synced
# file or directory counts only once it is past the drive's own cache, which on macOS takes
# F_FULLFSYNC as well as fsync; cutting the registry before its fragment survives a crash stops the
# run. A fail-<kind> mode makes every sync of that kind fail: the fragment's file (file), the
# directory that holds its name (directory), or the registry itself (registry). Any write, cut,
# rename, link, removal or opening for rewrite of the registry is traced, through the interpreter's
# own audit events, so a rewrite through a path a case did not think of still shows.
# usage: shim.py <registry> <fragment-file> <trace-file> <registry-cli> <trace|fail-file|fail-directory|fail-registry> <cli args...>
cat > "$SHIM" <<'PY'
import errno, fcntl, os, pathlib, runpy, stat, sys
ledger, fragment, trace_file, cli, mode = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).read_bytes(), sys.argv[3], sys.argv[4], sys.argv[5]
real_fsync, real_fcntl, real_ftruncate, real_write, real_pwrite = os.fsync, fcntl.fcntl, os.ftruncate, os.write, os.pwrite
def identity(st): return st.st_dev, st.st_ino
ledger_id, ledger_name = identity(ledger.stat()), os.path.realpath(ledger)
full_sync = getattr(fcntl, "F_FULLFSYNC", None)
cached, durable, trace = {}, {}, []
def is_ledger(target):
    try: return identity(os.fstat(target)) == ledger_id if isinstance(target, int) else os.path.realpath(os.fsdecode(target)) == ledger_name
    except (OSError, TypeError, ValueError): return False
def beside():  # identity -> bytes, and name -> identity, of every file beside the registry
    found = {e.name: (identity(e.stat()), e.read_bytes()) for e in ledger.parent.iterdir() if e.is_file()}
    return {i: data for i, data in found.values()}, {name: i for name, (i, _) in found.items()}
def fsync(fd):
    st = os.fstat(fd)
    kind = "directory" if stat.S_ISDIR(st.st_mode) else "registry" if identity(st) == ledger_id else "file"
    if mode == f"fail-{kind}": raise OSError(errno.EIO, "injected sync failure")
    real_fsync(fd)
    contents, names = beside()
    if kind == "directory": cached["names"] = names
    elif identity(st) in contents: cached[identity(st)] = contents[identity(st)]
    trace.append(f"sync {'fragment' if kind == 'file' and fragment and cached.get(identity(st)) == fragment else kind}")
    if full_sync is None: durable.update(cached)
def full_fcntl(fd, command, *rest):
    result = real_fcntl(fd, command, *rest)
    if command == full_sync: durable.update(cached); trace.append("flush drive")
    return result
def ftruncate(fd, size):
    if is_ledger(fd) and not any("torn" in name and durable.get(i) == fragment for name, i in durable.get("names", {}).items()):
        raise SystemExit("the registry was cut before its fragment would survive a crash")
    real_ftruncate(fd, size)
def write(fd, data):
    if is_ledger(fd): trace.append("append registry" if real_fcntl(fd, fcntl.F_GETFL) & os.O_APPEND else "overwrite registry")
    return real_write(fd, data)
def pwrite(fd, data, offset):
    if is_ledger(fd): trace.append("overwrite registry")
    return real_pwrite(fd, data, offset)
def audit(event, args):
    if event == "open" and is_ledger(args[0]) and isinstance(args[2], int) and (args[2] & os.O_TRUNC or (args[2] & os.O_ACCMODE != os.O_RDONLY and not args[2] & os.O_APPEND)):
        trace.append("open registry for rewrite")
    elif event == "os.truncate" and is_ledger(args[0]): trace.append("cut registry")
    elif event in ("os.rename", "os.link") and (is_ledger(args[0]) or is_ledger(args[1])): trace.append(f"{event[3:]} registry")
    elif event == "os.remove" and is_ledger(args[0]): trace.append("remove registry")
    elif event == "shutil.copyfile" and is_ledger(args[1]): trace.append("copy onto registry")
os.fsync, fcntl.fcntl, os.ftruncate, os.write, os.pwrite = fsync, full_fcntl, ftruncate, write, pwrite
sys.addaudithook(audit)
sys.path.insert(0, os.path.dirname(cli)); sys.argv = [cli, *sys.argv[6:]]
try: runpy.run_path(cli, run_name="__main__")
finally:
    if not ledger.exists() or identity(ledger.stat()) != ledger_id: trace.append("replace registry")
    pathlib.Path(trace_file).write_text("".join(f"{event}\n" for event in trace))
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

# identity_of <path>: the file's device and inode, which a move or a rewrite into a new file changes.
identity_of() { python3 -c 'import os,sys; st = os.stat(sys.argv[1]); print(f"{st.st_dev}:{st.st_ino}")' "$1"; }

# run_shim <trace-file> <fragment-file> <mode> <cli args...>: the registry CLI under the sync shim.
run_shim() {
  local trace=$1 fragment=$2 mode=$3
  shift 3
  env FM_HOME="$HOME_DIR" python3 "$SHIM" "$LEDGER" "$fragment" "$trace" "$REG" "$mode" "$@"
}

# The durable order of a recovery: the saved fragment's bytes, then its name, then (on macOS) the
# drive's own cache are synced before the registry is cut, and the cut is synced before the append.
DURABLE_ORDER=$'sync fragment\nsync directory'
if python3 -c 'import fcntl, sys; sys.exit(not hasattr(fcntl, "F_FULLFSYNC"))'; then DURABLE_ORDER+=$'\nflush drive'; fi
DURABLE_ORDER+=$'\ncut registry\nsync registry\nappend registry\nsync registry'

# recovery_order <trace-file>: the trace from the last fragment sync before the cut onward.
recovery_order() {
  python3 - "$1" <<'PY'
import pathlib, sys
trace = pathlib.Path(sys.argv[1]).read_text().splitlines()
cut = trace.index("cut registry") if "cut registry" in trace else len(trace)
start = max((i for i, event in enumerate(trace[:cut]) if event == "sync fragment"), default=0)
print("\n".join(trace[start:]))
PY
}

# registry_events <trace-file>: only the trace lines that act on the registry itself.
registry_events() { grep 'registry' "$1" || true; }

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

# expect_set_aside <fragment-file> <label>: exactly one torn file, mode 0444, with those bytes.
expect_set_aside() {
  local found
  found=$(torn_files)
  [ -f "$found" ] || fail "$2: expected exactly one torn file beside the registry, got: ${found:-none}"
  cmp "$1" "$found" || fail "$2: torn file does not hold the fragment's exact bytes"
  assert_equals 444 "$(python3 -c 'import os,stat,sys; print(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode), "o"))' "$found")" \
    "$2: torn file mode is not 0444"
}

# expect_recoverable <fragment-file> <label>: after a refused write the fragment is still whole
# somewhere a later write finds it: still the registry's tail, or the only torn file (then exact
# and 0444). The registry holds the earlier rows and nothing appended.
expect_recoverable() {
  python3 - "$LEDGER" "$CLEAN" "$1" "$DOD_DIR" <<'PY' || fail "$2: the fragment is not recoverable, or something was appended"
import os, pathlib, stat, sys
data, clean, fragment = (pathlib.Path(p).read_bytes() for p in sys.argv[1:4])
torn = [e for e in pathlib.Path(sys.argv[4]).iterdir() if "torn" in e.name]
assert data in (clean, clean + fragment), f"registry is not the earlier rows, with or without the fragment: {data[len(clean):]!r}"
assert len(torn) <= 1, f"more than one torn file: {torn}"
for saved in torn:
    assert saved.read_bytes() == fragment and stat.S_IMODE(saved.stat().st_mode) == 0o444, f"{saved} is not the exact fragment at 0444"
assert data.endswith(fragment) or torn, "the fragment was cut from the registry without a saved copy"
PY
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

# expect_corrupt <line-number> <label>: every writer and reader refuses with REGISTRY_CORRUPT
# naming exactly that registry line, and the registry stays the same file with the same bytes and
# nothing set aside. The parser's own text can say "line 2" too, so the match is the registry's
# "invalid at line N (" and cannot be met by another line or a longer number.
# settle appends without reading the registry, so only the shared write path can stop it.
expect_corrupt() {
  local at="invalid at line $1 (" id
  cp "$LEDGER" "$HOME_DIR/before"
  id=$(identity_of "$LEDGER")
  expect_refused REGISTRY_CORRUPT "$at" "settle, $2" reg settle --dod-id DOD-A --json
  expect_refused REGISTRY_CORRUPT "$at" "register, $2" register DOD-NEW
  expect_refused REGISTRY_CORRUPT "$at" "prune-fixtures, $2" reg prune-fixtures --retire-settled --json
  expect_refused REGISTRY_CORRUPT "$at" "resolve, $2" reg resolve DOD-A --json
  expect_refused REGISTRY_CORRUPT "$at" "render, $2" reg render --json
  cmp "$HOME_DIR/before" "$LEDGER" || fail "$2: a refused command changed the registry"
  assert_equals "$id" "$(identity_of "$LEDGER")" "$2: a refused command replaced the registry file"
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
  local fragment name out saved id
  for fragment in "$FRAGMENTS"/*; do
    name=${fragment##*/}
    new_home "interrupted-$name"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    register DOD-FIRST >/dev/null || fail "$name: first recovery failed"
    saved=$(torn_files)
    id=$(identity_of "$saved")
    # A copy someone made writable is still the fragment, but it must not stay writable.
    [ "$name" != partial-row ] || chmod 644 "$saved"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    out=$(register DOD-NEW 2>&1) || fail "$name: register could not finish an interrupted recovery: $out"
    expect_appended "$CLEAN" registered "interrupted $name"
    expect_set_aside "$fragment" "interrupted $name"
    assert_equals "$id" "$(identity_of "$(torn_files)")" "$name: the saved fragment was replaced instead of reused"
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

# A comparison that stopped at a NUL, or trimmed NUL fill, would take these for the fragment and
# then cut the only good copy from the registry.
test_saved_fragment_differing_only_in_nul_bytes_is_not_the_fragment() {
  local fragment name other saved label
  for fragment in "$FRAGMENTS/nul-fill" "$FRAGMENTS/partial-row"; do
    name=${fragment##*/}
    for other in one-nul-more one-nul-fewer byte-turned-nul; do
      [ "$name.$other" != partial-row.one-nul-fewer ] || continue
      label="$name, saved copy with $other"
      new_home "nul-$name-$other"
      cat "$CLEAN" "$fragment" > "$LEDGER"
      reg settle --dod-id DOD-A >/dev/null || fail "$label: first recovery failed"
      saved=$(torn_files)
      chmod 644 "$saved"
      python3 - "$fragment" "$saved" "$other" <<'PY' || fail "$label: could not build the saved copy"
import pathlib, sys
fragment, saved, other = pathlib.Path(sys.argv[1]).read_bytes(), pathlib.Path(sys.argv[2]), sys.argv[3]
at = fragment.find(b"\x00") if b"\x00" in fragment else len(fragment)  # the byte before the NUL fill, or the last byte
changed = {"one-nul-more": fragment + b"\x00", "one-nul-fewer": fragment[:-1],
           "byte-turned-nul": fragment[:at - 1] + b"\x00" + fragment[at:]}[other]
differ = [i for i in range(max(len(changed), len(fragment))) if changed[i:i + 1] != fragment[i:i + 1]]
assert differ and all(b"\x00" in changed[i:i + 1] + fragment[i:i + 1] for i in differ), "the copy must differ only in NUL bytes"
saved.write_bytes(changed)
PY
      chmod 444 "$saved"
      cp "$saved" "$HOME_DIR/saved-before"
      cat "$CLEAN" "$fragment" > "$LEDGER"
      cp "$LEDGER" "$HOME_DIR/before"
      expect_refused REGISTRY_UNAVAILABLE "$saved" "settle, $label" reg settle --dod-id DOD-A --json
      expect_refused REGISTRY_UNAVAILABLE "$saved" "register, $label" register DOD-NEW
      cmp "$HOME_DIR/before" "$LEDGER" || fail "$label: the refused write changed the registry"
      cmp "$HOME_DIR/saved-before" "$saved" || fail "$label: the refused write changed the saved copy"
      assert_equals "$saved" "$(torn_files)" "$label: the refused write left another torn file"
    done
  done
  pass "a saved fragment that differs only in NUL bytes is not taken for the fragment"
}

# A crash right after the registry is cut must not lose the fragment, whether this write saved it
# or found it left by a recovery that died before syncing it.
test_fragment_is_durable_before_the_registry_is_cut() {
  local fragment="$FRAGMENTS/invalid-utf8" state label out trace
  for state in fresh reused; do
    label="$state fragment"
    new_home "durable-$state"
    trace="$HOME_DIR/trace"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    if [ "$state" = reused ]; then
      reg settle --dod-id DOD-A >/dev/null || fail "$label: first recovery failed"
      cat "$CLEAN" "$fragment" > "$LEDGER"
    fi
    out=$(run_shim "$trace" "$fragment" trace settle --dod-id DOD-A --json 2>&1) || fail "$label: $out"
    expect_appended "$CLEAN" pr-settled "$label"
    expect_set_aside "$fragment" "$label"
    assert_equals "$DURABLE_ORDER" "$(recovery_order "$trace")" "$label: the recovery did not keep the durable order"
    [ "$state" != reused ] || assert_equals "$DURABLE_ORDER" "$(cat "$trace")" "$label: the reused recovery did more or less than the durable order"
  done
  pass "the fragment and its directory entry are durable before the registry is cut"
}

# Each sync the recovery depends on fails in turn: the fragment's own file, the directory that holds
# its name, and the registry after the cut. The write must fail with nothing appended and the
# fragment still whole somewhere, and the next write, finding what the failed one left (an
# interrupted recovery, with the identical saved copy when it got that far), must go through the
# whole durable order again rather than trust the copy it finds.
test_a_failed_sync_stops_the_write_and_keeps_the_fragment() {
  local fragment="$FRAGMENTS/nul-fill" state kind label out trace
  for state in fresh reused; do
    for kind in file directory registry; do
      label="$state fragment, failed $kind sync"
      new_home "failed-sync-$state-$kind"
      trace="$HOME_DIR/trace"
      cat "$CLEAN" "$fragment" > "$LEDGER"
      if [ "$state" = reused ]; then
        reg settle --dod-id DOD-A >/dev/null || fail "$label: first recovery failed"
        cat "$CLEAN" "$fragment" > "$LEDGER"
      fi
      cp "$LEDGER" "$HOME_DIR/before"
      expect_refused REGISTRY_UNAVAILABLE "injected sync failure" "$label" \
        run_shim "$trace" "$fragment" "fail-$kind" settle --dod-id DOD-A --json
      if [ "$kind" = registry ]; then
        cmp "$CLEAN" "$LEDGER" || fail "$label: the registry is not just its earlier rows after the cut"
      else
        cmp "$HOME_DIR/before" "$LEDGER" || fail "$label: the registry changed although its fragment could not be made durable"
      fi
      expect_recoverable "$fragment" "$label"
      assert_equals "" "$(grep -E 'append|overwrite|rewrite' "$trace")" "$label: the failed write wrote to the registry"
      if cmp -s "$HOME_DIR/before" "$LEDGER"; then
        out=$(run_shim "$trace" "$fragment" trace settle --dod-id DOD-A --json 2>&1) || fail "$label, retry: $out"
        assert_equals "$DURABLE_ORDER" "$(recovery_order "$trace")" "$label, retry: the retry did not keep the durable order"
      else
        out=$(run_shim "$trace" /dev/null trace settle --dod-id DOD-A --json 2>&1) || fail "$label, retry: $out"
        assert_equals $'append registry\nsync registry' "$(registry_events "$trace")" "$label, retry: the retry did more than append"
      fi
      expect_appended "$CLEAN" pr-settled "$label, retry"
      expect_set_aside "$fragment" "$label, retry"
    done
  done
  pass "a failed sync of the fragment, its directory entry or the registry stops the write, appends nothing and keeps the fragment recoverable"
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
      expect_corrupt "$line" "$label"
    done
  done
  for kind in "$INVALID_LINES"/*; do
    for tail in none torn; do
      label="${kind##*/} line, $tail tail"
      new_home "corrupt-${kind##*/}-$tail"
      cat "$CLEAN" "$kind" > "$LEDGER"
      [ "$tail" != torn ] || cat "$FRAGMENTS/cut-character" >> "$LEDGER"
      expect_corrupt 4 "$label"
    done
  done
  pass "a complete invalid line anywhere stops every writer and reader with REGISTRY_CORRUPT and leaves the file unchanged"
}

# The trace sees every write, cut, rename, link, removal and rewriting open of the registry, so a
# recovery that rewrote the same bytes, or moved a copy into place, before appending would show.
test_registry_ending_in_a_complete_line_is_only_appended_to() {
  local id out trace
  new_home complete
  trace="$HOME_DIR/trace"
  cp "$CLEAN" "$LEDGER"
  id=$(identity_of "$LEDGER")
  out=$(run_shim "$trace" /dev/null trace register --dod-id DOD-NEW --contract "$CONTRACT" --stage implementation --repo example/repo --json 2>&1) \
    || fail "register on a complete registry: $out"
  expect_appended "$CLEAN" registered "complete registry"
  assert_equals $'append registry\nsync registry' "$(registry_events "$trace")" "register did more to a complete registry than append"
  cp "$LEDGER" "$HOME_DIR/registered"
  out=$(run_shim "$trace" /dev/null trace settle --dod-id DOD-A --json 2>&1) || fail "settle on a complete registry: $out"
  expect_appended "$HOME_DIR/registered" pr-settled "complete registry"
  assert_equals $'append registry\nsync registry' "$(registry_events "$trace")" "settle did more to a complete registry than append"
  assert_equals "$id" "$(identity_of "$LEDGER")" "the registry file was replaced"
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
  test_saved_fragment_differing_only_in_nul_bytes_is_not_the_fragment
  test_fragment_is_durable_before_the_registry_is_cut
  test_a_failed_sync_stops_the_write_and_keeps_the_fragment
  test_complete_invalid_line_still_stops_writes_and_is_never_moved
  test_registry_ending_in_a_complete_line_is_only_appended_to
  test_reads_skip_a_torn_last_line_and_change_nothing
  test_torn_review_ledger_still_stops_its_reader
)
fm_test_run_cases "${torn_test_cases[@]}" -- "$@"
