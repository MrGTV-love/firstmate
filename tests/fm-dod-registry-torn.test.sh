#!/usr/bin/env bash
# Recovery of a half-written last line in the DoD registry (dod-registry.jsonl).
#
# Contracts:
# - Invariant: a writer that died mid-append never blocks the registry. Reads skip the
#   unterminated last line and change nothing; the next write keeps every complete row byte for
#   byte, sets the fragment's exact bytes aside in a read-only torn file beside the registry, and
#   appends its own row. The fragment is bytes, not text: it need not decode. It leaves the
#   registry only once its copy would survive a crash, and stays there when other bytes already
#   hold that copy's name, or anything else takes the name before the cut. A complete line that is
#   invalid stops reads and every writer with REGISTRY_CORRUPT and is never moved, torn line or
#   not, and a registry that ends in a complete line is only appended to. Cleanup removes no
#   fixture while a half-written row, which may name it, is there or saved. The command whose writer
#   died can simply be run again. The review-record ledger keeps refusing a torn last line.
# - Authority: registered contract registry-torn-line-r3, cards T1 to T3.
# - Boundary: bin/fm-dod-registry.py public CLI, the registry bytes, the files beside it, and the
#   regression fixtures its rows name.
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
# run. A sync of a file holding the fragment is traced with the mode the file had when the sync was
# asked, so a case can ask that the copy was read-only by its last sync. Only the registry's own
# directory, which holds the saved copy's name, counts as "directory"; any other is "other directory".
# A fail-<kind> mode makes every sync of that kind fail: the fragment's file (file), the
# directory that holds its name (directory), or the registry itself (registry). Any write, cut,
# rename, link, removal or opening for rewrite of the registry is traced, through the interpreter's
# own audit events, so a rewrite through a path a case did not think of still shows.
# A flush-<fails|unsupported>-<errno> mode makes F_FULLFSYNC raise that error, and gives a platform
# without the flush one that does, so the case runs there too. After an unsupported flush fsync is
# the strongest sync there is, so what was synced counts as durable.
# A swap-<kind>-<n> mode acts as another user of the directory at the nth moment between the
# fragment's copy getting its name and the registry being cut: each opening of that name, each
# sync or flush once it is done, and the instant just before the cut. The moments are traced; swap-none-0 only counts them. The kinds put
# at the name a link to <home>/victim (symlink, hard-link), other bytes in a new file (other-file)
# or in the same one (rewritten), nothing (removed), or a link to the copy itself, moved away (moved).
# A die-linked mode kills the writer as soon as a file it wrote is linked to a second name.
# A die-append-<cut> mode kills it part-way through its row: the registry gets the row's bytes up to
# the cut, which is newline (all but the newline) or the first place that text ends in the row.
# usage: shim.py <registry> <fragment-file> <trace-file> <registry-cli> <mode> <cli args...>
# modes: trace, fail-<file|directory|registry>, flush-<fails|unsupported>-<errno>, swap-<kind>-<n>, die-linked, die-append-<cut>
cat > "$SHIM" <<'PY'
import contextlib, errno, fcntl, os, pathlib, runpy, stat, sys
ledger, fragment, trace_file, cli, mode = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).read_bytes(), sys.argv[3], sys.argv[4], sys.argv[5]
real_fsync, real_fcntl, real_ftruncate, real_write, real_pwrite, real_link = os.fsync, fcntl.fcntl, os.ftruncate, os.write, os.pwrite, os.link
def identity(st): return st.st_dev, st.st_ino
ledger_id, ledger_name, ledger_dir_id = identity(ledger.stat()), os.path.realpath(ledger), identity(ledger.parent.stat())
if mode.startswith("flush-") and not hasattr(fcntl, "F_FULLFSYNC"): fcntl.F_FULLFSYNC = 51
full_sync = getattr(fcntl, "F_FULLFSYNC", None)
cached, durable, trace, own_opens = {}, {}, [], []
def is_ledger(target):
    try: return identity(os.fstat(target)) == ledger_id if isinstance(target, int) else os.path.realpath(os.fsdecode(target)) == ledger_name
    except (OSError, TypeError, ValueError): return False
def beside():  # identity -> bytes, and name -> identity, of every file beside the registry
    own_opens.append(True)
    found = {e.name: (identity(e.stat()), e.read_bytes()) for e in ledger.parent.iterdir() if e.is_file()}
    own_opens.pop()
    return {i: data for i, data in found.values()}, {name: i for name, (i, _) in found.items()}
def moment():
    saved = next((e for e in ledger.parent.iterdir() if "torn" in e.name and not e.name.startswith(".")), None)
    if not mode.startswith("swap-") or saved is None or "cut registry" in trace or own_opens: return
    kind, at = mode[len("swap-"):].rsplit("-", 1)
    trace.append("moment")
    if trace.count("moment") != int(at): return
    trace.append("swap"); own_opens.append(True)
    victim = ledger.parents[2] / "victim"
    if kind == "rewritten": saved.chmod(0o644); saved.write_bytes(b"other bytes"); saved.chmod(0o444)
    elif kind == "moved": saved.rename(victim.with_name("moved")); saved.symlink_to(victim.with_name("moved"))
    else: saved.unlink()
    if kind == "symlink": saved.symlink_to(victim)
    elif kind == "hard-link": real_link(victim, saved)
    elif kind == "other-file": saved.write_bytes(b"other bytes")
    own_opens.pop()
def fsync(fd):
    st = os.fstat(fd)
    kind = ("directory" if identity(st) == ledger_dir_id else "other directory") if stat.S_ISDIR(st.st_mode) else "registry" if identity(st) == ledger_id else "file"
    if mode == f"fail-{kind}": raise OSError(errno.EIO, "injected sync failure")
    real_fsync(fd)
    contents, names = beside()
    if kind == "directory": cached["names"] = names
    elif identity(st) in contents: cached[identity(st)] = contents[identity(st)]
    trace.append(f"sync fragment at {stat.S_IMODE(st.st_mode):04o}" if kind == "file" and fragment and cached.get(identity(st)) == fragment else f"sync {kind}")
    if full_sync is None or mode.startswith("flush-unsupported-"): durable.update(cached)
    moment()
def full_fcntl(fd, command, *rest):
    if command == full_sync and mode.startswith("flush-"):
        trace.append("flush refused")
        raise OSError(getattr(errno, mode.rsplit("-", 1)[1]), "injected flush failure")
    result = real_fcntl(fd, command, *rest)
    if command == full_sync: durable.update(cached); trace.append("flush drive"); moment()
    return result
def link(*args, **kwargs):
    real_link(*args, **kwargs)
    if mode == "die-linked": os._exit(9)
def ftruncate(fd, size):
    if is_ledger(fd): moment()  # the last moment: after the final check of the copy, before the cut
    if is_ledger(fd) and not any("torn" in name and durable.get(i) == fragment for name, i in durable.get("names", {}).items()):
        raise SystemExit("the registry was cut before its fragment would survive a crash")
    real_ftruncate(fd, size)
def write(fd, data):
    if is_ledger(fd) and mode.startswith("die-append-"):
        cut = mode[len("die-append-"):].encode()
        real_write(fd, data[:-1] if cut == b"newline" else data[:data.index(cut) + len(cut)])
        os._exit(9)
    if is_ledger(fd): trace.append("append registry" if real_fcntl(fd, fcntl.F_GETFL) & os.O_APPEND else "overwrite registry")
    return real_write(fd, data)
def pwrite(fd, data, offset):
    if is_ledger(fd): trace.append("overwrite registry")
    return real_pwrite(fd, data, offset)
def audit(event, args):
    if event == "open" and is_ledger(args[0]) and isinstance(args[2], int) and (args[2] & os.O_TRUNC or (args[2] & os.O_ACCMODE != os.O_RDONLY and not args[2] & os.O_APPEND)):
        trace.append("open registry for rewrite")
    elif event == "open" and isinstance(args[0], (str, bytes, os.PathLike)) and "torn" in (name := os.path.basename(os.fsdecode(args[0]))) and not name.startswith("."): moment()
    elif event == "os.truncate" and is_ledger(args[0]): trace.append("cut registry")
    elif event in ("os.rename", "os.link") and (is_ledger(args[0]) or is_ledger(args[1])): trace.append(f"{event[3:]} registry")
    elif event == "os.remove" and is_ledger(args[0]): trace.append("remove registry")
    elif event == "shutil.copyfile" and is_ledger(args[1]): trace.append("copy onto registry")
os.fsync, fcntl.fcntl, os.ftruncate, os.write, os.pwrite, os.link = fsync, full_fcntl, ftruncate, write, pwrite, link
sys.addaudithook(audit)
sys.path.insert(0, os.path.dirname(cli)); sys.argv = [cli, *sys.argv[6:]]
try: runpy.run_path(cli, run_name="__main__")
finally:
    if not ledger.exists() or identity(ledger.stat()) != ledger_id: trace.append("replace registry")
    for fd in range(3, 256):
        with contextlib.suppress(OSError):
            if identity(os.fstat(fd)) == ledger_dir_id: trace.append("left directory open")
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

# new_torn_home <name> <fresh|reused> <fragment-file>: a fresh home whose registry is torn, with no
# saved copy yet or with the one an interrupted recovery left; the registry's bytes are in "before".
new_torn_home() {
  new_home "$1"
  cat "$CLEAN" "$3" > "$LEDGER"
  if [ "$2" = reused ]; then
    reg settle --dod-id DOD-A >/dev/null || fail "$1: first recovery failed"
    cat "$CLEAN" "$3" > "$LEDGER"
  fi
  cp "$LEDGER" "$HOME_DIR/before"
}

register() {  # <dod-id>
  reg register --dod-id "$1" --contract "$CONTRACT" --stage implementation --repo example/repo --json
}

# identity_of <path>: the file's device and inode, which a move or a rewrite into a new file changes.
identity_of() { python3 -c 'import os,sys; st = os.stat(sys.argv[1]); print(f"{st.st_dev}:{st.st_ino}")' "$1"; }

mode_of() { python3 -c 'import os,stat,sys; print(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode), "o"))' "$1"; }

# run_shim <trace-file> <fragment-file> <mode> <cli args...>: the registry CLI under the sync shim.
run_shim() {
  local trace=$1 fragment=$2 mode=$3
  shift 3
  env FM_HOME="$HOME_DIR" python3 "$SHIM" "$LEDGER" "$fragment" "$trace" "$REG" "$mode" "$@"
}

# The durable order of a recovery: the saved fragment's bytes, already read-only, then its name in
# the registry's directory, then (on macOS) the drive's own cache are synced before the registry is
# cut, and the cut is synced before the append.
DURABLE_ORDER=$'sync fragment at 0444\nsync directory'
if python3 -c 'import fcntl, sys; sys.exit(not hasattr(fcntl, "F_FULLFSYNC"))'; then DURABLE_ORDER+=$'\nflush drive'; fi
DURABLE_ORDER+=$'\ncut registry\nsync registry\nappend registry\nsync registry'

# recovery_order <trace-file>: the trace from the last fragment sync before the cut onward, at
# whatever mode that sync saw, so a copy still writable then shows in the diff.
recovery_order() {
  python3 - "$1" <<'PY'
import pathlib, sys
trace = pathlib.Path(sys.argv[1]).read_text().splitlines()
cut = trace.index("cut registry") if "cut registry" in trace else len(trace)
start = max((i for i, event in enumerate(trace[:cut]) if event.startswith("sync fragment at ")), default=0)
print("\n".join(trace[start:]))
PY
}

# registry_events <trace-file>: only the trace lines that act on the registry itself.
registry_events() { grep 'registry' "$1" || true; }

torn_files() { find "$DOD_DIR" -name '*torn*' | LC_ALL=C sort; }

# saved_name <fragment-file>: where a recovery saves that fragment: beside the registry, under the
# sha256 of the fragment's bytes.
saved_name() { printf '%s.torn-%s\n' "$LEDGER" "$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1")"; }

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
  assert_equals 444 "$(mode_of "$found")" "$2: torn file mode is not 0444"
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

# expect_refused <code[|code]> <message-part> <label> <command...>: the command fails and its own
# diagnostic carries that code and names that place, so an unrelated failure cannot pass.
expect_refused() {
  local code=$1 part=$2 label=$3 out
  shift 3
  if out=$("$@" 2>&1); then fail "$label: expected $code, but the command succeeded: $out"; fi
  python3 - "$code" "$part" "$out" <<'PY' || fail "$label: expected the $code diagnostic naming '$part', got: $out"
import json, sys
code, part, refusal = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
sys.exit(not (refusal["ok"] is False and refusal["code"] in code.split("|") and part in refusal["message"]))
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
# which leaves the torn file in place and the registry still torn. Dying the moment the fragment gets
# its name also leaves whatever name it was written under.
test_write_finishes_an_interrupted_recovery() {
  local fragment name out saved id rc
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
  new_home interrupted-linked
  fragment="$FRAGMENTS/nul-fill"
  cat "$CLEAN" "$fragment" > "$LEDGER"
  cp "$LEDGER" "$HOME_DIR/before"
  rc=0; run_shim "$HOME_DIR/trace" "$fragment" die-linked settle --dod-id DOD-A >/dev/null 2>&1 || rc=$?
  assert_equals 9 "$rc" "the recovery did not die right after naming the saved fragment"
  cmp "$HOME_DIR/before" "$LEDGER" || fail "the recovery that died had already changed the registry"
  out=$(register DOD-NEW 2>&1) || fail "register could not finish a recovery that died right after naming the saved fragment: $out"
  expect_appended "$CLEAN" registered "died after naming"
  expect_set_aside "$fragment" "died after naming"
  pass "register finishes a recovery that died after setting the fragment aside"
}

# A recovery that dies while writing its staging copy leaves a 0444 file under the staging name,
# holding only a prefix of the fragment, and no saved copy, or beside the identical one an earlier
# recovery saved. The next write must neither stop on it nor take it for the saved copy, and must
# clear it. The name is the one a recovery stages under: a dot, the saved copy's name, pid, hex.
# register runs on one fragment, and settle, traced for the durable order, on the other.
test_stale_staging_file_never_blocks_recovery() {
  local fragment name state prefix writer label out trace saved stale id event
  for fragment in "$FRAGMENTS/partial-row" "$FRAGMENTS/nul-fill"; do
    name=${fragment##*/}
    writer=settle; [ "$name" != partial-row ] || writer=register
    for state in fresh reused; do
      for prefix in empty short all-but-one; do
        label="$name, $state, stale staging file holding $prefix prefix, $writer"
        new_torn_home "stale-staging-$name-$state-$prefix-$writer" "$state" "$fragment"
        trace="$HOME_DIR/trace"
        saved="$LEDGER.torn-$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$fragment")"
        stale="$DOD_DIR/.${saved##*/}.99999.0123456789ab.tmp"
        id=""; [ "$state" != reused ] || id=$(identity_of "$saved")
        python3 - "$fragment" "$stale" "$prefix" <<'PY' || fail "$label: could not build the stale staging file"
import os, pathlib, sys
fragment, stale, prefix = pathlib.Path(sys.argv[1]).read_bytes(), sys.argv[2], sys.argv[3]
fd = os.open(stale, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o444)
os.write(fd, {"empty": b"", "short": fragment[:20], "all-but-one": fragment[:-1]}[prefix]); os.fchmod(fd, 0o444); os.close(fd)
PY
        if [ "$writer" = settle ]; then
          out=$(run_shim "$trace" "$fragment" trace settle --dod-id DOD-A --json 2>&1) || fail "$label: settle failed: $out"
          event=pr-settled
          if [ "$state" = reused ]; then
            assert_equals "$DURABLE_ORDER" "$(cat "$trace")" "$label: the recovery did more or less than the durable order"
          else
            assert_equals "$DURABLE_ORDER" "$(recovery_order "$trace")" "$label: the recovery did not keep the durable order"
          fi
        else
          out=$(register DOD-NEW 2>&1) || fail "$label: register failed: $out"
          event=registered
        fi
        expect_appended "$CLEAN" "$event" "$label"
        expect_set_aside "$fragment" "$label"
        assert_equals "$saved" "$(torn_files)" "$label: the saved fragment is not alone under its final name"
        assert_equals "" "$(find "$DOD_DIR" -name '.*.tmp')" "$label: a staging file remains"
        [ -z "$id" ] || assert_equals "$id" "$(identity_of "$saved")" "$label: the identical saved copy was replaced instead of reused"
      done
    done
  done
  pass "a stale staging file of the saved fragment never blocks recovery, is never taken for the saved copy, and is cleared"
}

# After a crash the registry's tail can come back other than the fragment an earlier recovery saved:
# shorter, or with NUL fill where its bytes were. That tail is a new fragment with its own digest and
# so its own name: the write saves it there and goes through, and the earlier copy, the only one of
# its bytes, keeps its file, bytes and mode. register runs on each tail, and settle, traced for the
# durable order, on each tail too.
test_a_different_torn_tail_is_saved_under_its_own_name() {
  local first="$FRAGMENTS/partial-row" tails="$TMP_ROOT/other-tails" tail name writer label out trace first_saved saved id event
  mkdir -p "$tails"
  python3 - "$first" "$tails" <<'PY' || fail "could not build the other tails"
import pathlib, sys
first, tails = pathlib.Path(sys.argv[1]).read_bytes(), pathlib.Path(sys.argv[2])
(tails / "shorter").write_bytes(first[:30])
(tails / "nul-filled").write_bytes(first[:20] + b"\x00" * (len(first) - 20))
assert all(t.read_bytes() != first for t in tails.iterdir()), "a tail must differ from the saved fragment"
PY
  for tail in "$tails/shorter" "$tails/nul-filled"; do
    name=${tail##*/}
    for writer in register settle; do
      label="saved partial-row, $name tail, $writer"
      new_home "other-tail-$name-$writer"
      trace="$HOME_DIR/trace"
      cat "$CLEAN" "$first" > "$LEDGER"
      reg settle --dod-id DOD-A >/dev/null || fail "$label: first recovery failed"
      first_saved=$(saved_name "$first")
      saved=$(saved_name "$tail")
      assert_equals "$first_saved" "$(torn_files)" "$label: the first recovery did not save the first fragment under its name"
      id=$(identity_of "$first_saved")
      cat "$CLEAN" "$tail" > "$LEDGER"
      if [ "$writer" = settle ]; then
        out=$(run_shim "$trace" "$tail" trace settle --dod-id DOD-A --json 2>&1) || fail "$label: settle refused: $out"
        event=pr-settled
        assert_equals "$DURABLE_ORDER" "$(recovery_order "$trace")" "$label: the recovery did not keep the durable order"
      else
        out=$(register DOD-NEW 2>&1) || fail "$label: register refused: $out"
        event=registered
      fi
      expect_appended "$CLEAN" "$event" "$label"
      assert_equals "$(printf '%s\n%s' "$first_saved" "$saved" | LC_ALL=C sort)" "$(torn_files)" "$label: expected the earlier copy and the new tail's copy, each under its own name"
      cmp "$tail" "$saved" || fail "$label: the new tail's copy does not hold its exact bytes"
      assert_equals 444 "$(mode_of "$saved")" "$label: the new tail's copy is not 0444"
      cmp "$first" "$first_saved" || fail "$label: the earlier copy's bytes changed"
      assert_equals "$id 444" "$(identity_of "$first_saved") $(mode_of "$first_saved")" "$label: the earlier copy was replaced or its mode changed"
      assert_equals "" "$(find "$DOD_DIR" -name '.*.tmp')" "$label: a staging file remains"
    done
  done
  pass "a torn tail that differs from a fragment already saved is saved under its own name, the earlier copy stays as it was, and the write goes through"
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
# or found it left by a recovery that died before syncing it, and must not leave the copy writable:
# its mode reaches disk only with a sync, so the last one must already see 0444. A copy reused while
# writable (reused-writable) is made read-only by this write, so that sync must come after it.
test_fragment_is_durable_before_the_registry_is_cut() {
  local fragment="$FRAGMENTS/invalid-utf8" state label out trace id
  for state in fresh reused reused-writable; do
    label="$state fragment"
    new_home "durable-$state"
    trace="$HOME_DIR/trace"
    cat "$CLEAN" "$fragment" > "$LEDGER"
    id=""
    if [ "$state" != fresh ]; then
      reg settle --dod-id DOD-A >/dev/null || fail "$label: first recovery failed"
      [ "$state" != reused-writable ] || chmod 644 "$(torn_files)"
      id=$(identity_of "$(torn_files)")
      cat "$CLEAN" "$fragment" > "$LEDGER"
    fi
    out=$(run_shim "$trace" "$fragment" trace settle --dod-id DOD-A --json 2>&1) || fail "$label: $out"
    expect_appended "$CLEAN" pr-settled "$label"
    expect_set_aside "$fragment" "$label"
    [ -z "$id" ] || assert_equals "$id" "$(identity_of "$(torn_files)")" "$label: the saved copy was replaced instead of reused"
    assert_equals "sync fragment at 0444" "$(grep '^sync fragment at ' "$trace" | tail -n 1)" "$label: the saved copy was not read-only by its last sync"
    recovery_order "$trace" | sed '/^cut registry$/,$d' | grep -qx 'sync directory' \
      || fail "$label: the registry's directory, which holds the saved name, was not synced between the copy's last sync and the cut"
    assert_equals "$DURABLE_ORDER" "$(recovery_order "$trace")" "$label: the recovery did not keep the durable order"
    [ "$state" = fresh ] || assert_equals "$DURABLE_ORDER" "$(cat "$trace")" "$label: the reused recovery did more or less than the durable order"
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
      assert_equals "" "$(grep 'left directory open' "$trace")" "$label: the failed write kept the registry's directory open"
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

# fsync hands the bytes to the drive and the flush makes the drive keep them, so a failed flush is a
# failed sync: the registry may not be cut on the strength of it.
test_a_failed_drive_flush_stops_the_write_before_the_cut() {
  local fragment="$FRAGMENTS/nul-fill" state error label out trace
  for state in fresh reused; do
    for error in EIO ENXIO ENOSPC; do
      label="$state fragment, drive flush failing with $error"
      new_torn_home "failed-flush-$state-$error" "$state" "$fragment"
      trace="$HOME_DIR/trace"
      expect_refused REGISTRY_UNAVAILABLE "injected flush failure" "$label" \
        run_shim "$trace" "$fragment" "flush-fails-$error" settle --dod-id DOD-A --json
      cmp "$HOME_DIR/before" "$LEDGER" || fail "$label: the registry changed although its fragment could not be made durable"
      assert_equals "" "$(registry_events "$trace")" "$label: the failed write acted on the registry"
      expect_recoverable "$fragment" "$label"
      out=$(run_shim "$trace" "$fragment" trace settle --dod-id DOD-A --json 2>&1) || fail "$label, retry: $out"
      assert_equals "$DURABLE_ORDER" "$(recovery_order "$trace")" "$label, retry: the retry did not keep the durable order"
      expect_appended "$CLEAN" pr-settled "$label, retry"
      expect_set_aside "$fragment" "$label, retry"
    done
  done
  pass "a failed drive flush stops the write before the registry is cut, and the next write goes through the whole recovery"
}

# The shim still stops a cut that comes before the fragment and its name are synced.
test_a_file_system_without_the_drive_flush_relies_on_fsync() {
  local fragment="$FRAGMENTS/nul-fill" state error label out trace
  for state in fresh reused; do
    for error in ENOTSUP EOPNOTSUPP ENOTTY; do
      label="$state fragment, drive flush refused with $error"
      new_torn_home "no-flush-$state-$error" "$state" "$fragment"
      trace="$HOME_DIR/trace"
      out=$(run_shim "$trace" "$fragment" "flush-unsupported-$error" settle --dod-id DOD-A --json 2>&1) || fail "$label: $out"
      grep -qx 'flush refused' "$trace" || fail "$label: the write never asked for the drive flush"
      expect_appended "$CLEAN" pr-settled "$label"
      expect_set_aside "$fragment" "$label"
    done
  done
  pass "a file system without the drive flush falls back to fsync and the write still recovers the line"
}

# The registry lock does not cover the directory, so another user who can write there can put
# something else at the saved fragment's name at any moment. Each kind is tried at every moment
# between the copy getting its name and the cut: a link to the writer's own file must not change that
# file, and the registry may lose the fragment only while the name still holds it. The victim has the
# fragment's exact bytes, so only refusing the link itself, not comparing bytes, can tell it apart.
# The last moment comes after the final check, so no check before the cut can see it: there the cut
# happens, the check after it finds the name changed, and the line goes straight back.
test_write_refuses_when_the_saved_fragment_is_swapped_before_the_cut() {
  local fragment="$FRAGMENTS/nul-fill" state kind at moments label out trace victim id acted
  for state in fresh reused; do
    new_torn_home "swap-$state-count" "$state" "$fragment"
    out=$(run_shim "$HOME_DIR/trace" "$fragment" swap-none-0 settle --dod-id DOD-A --json 2>&1) || fail "$state fragment, counting moments: $out"
    moments=$(grep -cx moment "$HOME_DIR/trace")
    [ "$moments" -ge 3 ] || fail "$state fragment: expected at least an opening, a file sync and a directory sync before the cut, got $moments moments"
    for kind in symlink hard-link other-file rewritten removed moved; do
      for ((at = 1; at <= moments; at++)); do
        label="$state fragment, $kind at moment $at of $moments"
        new_torn_home "swap-$state-$kind-$at" "$state" "$fragment"
        trace="$HOME_DIR/trace"
        victim="$HOME_DIR/victim"
        cp "$fragment" "$victim"
        chmod 640 "$victim"
        id=$(identity_of "$victim")
        expect_refused "REGISTRY_UNAVAILABLE|FILE_UNREADABLE|FILE_NOT_FOUND" "$LEDGER" "$label" \
          run_shim "$trace" "$fragment" "swap-$kind-$at" settle --dod-id DOD-A --json
        grep -qx swap "$trace" || fail "$label: nothing was swapped"
        cmp "$HOME_DIR/before" "$LEDGER" || fail "$label: the registry changed although its fragment was not at the saved name"
        acted=''; [ "$at" -lt "$moments" ] || acted=$'cut registry\nappend registry\nsync registry'
        assert_equals "$acted" "$(registry_events "$trace")" "$label: the refused write did more to the registry than putting the line back"
        cmp "$fragment" "$victim" || fail "$label: the refused write changed the bytes of a file it was pointed at"
        assert_equals "$id 640" "$(identity_of "$victim") $(mode_of "$victim")" "$label: the refused write changed a file it was pointed at"
      done
      find "$DOD_DIR" -name '*torn*' -exec rm -f {} +
      reg settle --dod-id DOD-A >/dev/null || fail "$state fragment, $kind: the write still fails once the name is free again"
      expect_appended "$CLEAN" pr-settled "$state fragment, $kind, name freed"
      expect_set_aside "$fragment" "$state fragment, $kind, name freed"
    done
  done
  pass "a write refuses, and changes neither the registry nor a file it is pointed at, when the saved fragment is swapped before the cut"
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
  # A fresh home's first write opens an empty registry: no last line, so nothing to set aside.
  new_home empty
  trace="$HOME_DIR/trace"
  : > "$LEDGER"
  id=$(identity_of "$LEDGER")
  out=$(run_shim "$trace" /dev/null trace register --dod-id DOD-NEW --contract "$CONTRACT" --stage implementation --repo example/repo --json 2>&1) \
    || fail "register on an empty registry: $out"
  expect_appended /dev/null registered "empty registry"
  assert_equals $'append registry\nsync registry' "$(registry_events "$trace")" "register did more to an empty registry than append"
  assert_equals "$id" "$(identity_of "$LEDGER")" "the empty registry file was replaced"
  assert_equals "" "$(torn_files)" "an empty registry left a torn or staging file"
  pass "a registry ending in a complete line is only appended to"
}

# The output names the registry path, so both versions are read at the same path and diffed whole.
# read_everything [<copy>]: with a copy, the registry is compared with it after every single read,
# so one read that changes the file cannot hide behind a later one that changes it back.
read_everything() {
  local rc id ref=${1:-}
  for id in DOD-A DOD-B DOD-LATE; do
    rc=0; reg resolve "$id" --json 2>&1 || rc=$?; printf 'exit %s\n' "$rc"; unchanged_since "$ref" "resolve $id --json"
    rc=0; reg resolve "$id" 2>&1 || rc=$?; printf 'exit %s\n' "$rc"; unchanged_since "$ref" "resolve $id"
  done
  rc=0; reg render --json 2>&1 || rc=$?; printf 'exit %s\n' "$rc"; unchanged_since "$ref" "render --json"
  rc=0; reg render 2>&1 || rc=$?; printf 'exit %s\n' "$rc"; unchanged_since "$ref" "render"
}

unchanged_since() {  # <copy or empty> <read>: the registry still holds the copy's exact bytes
  [ -z "$1" ] || cmp -s "$1" "$LEDGER" || fail "$2 changed the registry" >&2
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
    read_everything "$HOME_DIR/torn" > "$HOME_DIR/torn.out"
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

# grade <verdict> <digit> <command...>: the command, which runs the registry CLI, grades DOD-A on the
# commit made of that digit. A FAIL's fixture is the only record of what failed; REUSE names an
# earlier one for it to refer to instead of writing its own.
grade() {
  local verdict=$1 sha40 sha64
  sha40=$(printf "$2%.0s" {1..40})
  sha64=$(printf "$2%.0s" {1..64})
  shift 2
  "$@" record-outcome --dod-id DOD-A --verdict "$verdict" --repo example/repo --commit-sha "$sha40" --surface-tree-sha "$sha40" \
    --reader-model claude-sonnet-5-5 --author-families openai --skill-receipt-sha256 "$sha64" --no-isolated \
    --regression-fixture-path "${REUSE:-}" --json
}

# A FAIL's fixture is written before the row that names it, and cleanup removes fixtures no row
# names. So a writer that dies part-way through the row leaves a fixture that only the half-written
# line can vouch for, and the line may stop before the name. While such a line is still the
# registry's last, or saved beside it, no cleanup may remove a fixture as unnamed: not a plain
# prune-fixtures, which only reads the registry, nor one that writes, nor the cleanup inside the next
# FAIL's own recording. Once the saved line is moved away, and where there never was one, cleanup
# removes unnamed fixtures as before.
test_cleanup_keeps_fixtures_a_half_written_row_may_name() {
  local cut state label rc fixtures kept flag out stray
  for cut in newline regression-fixtures/ '"verdict"' '"event"'; do
    for state in as-cut nul-filled; do
      label="row cut at $cut, $state"
      new_home "cleanup-${cut//[^a-z]/}-$state"
      cp "$CLEAN" "$LEDGER"
      fixtures="$HOME_DIR/data/regression-fixtures"
      stray="$fixtures/stray.json"
      mkdir -p "$fixtures"
      printf '{"no":"row names this"}\n' > "$stray"
      out=$(reg prune-fixtures --json 2>&1) || fail "$label: cleanup failed on a complete registry: $out"
      [ ! -e "$stray" ] || fail "$label: cleanup kept an unnamed fixture although no line was half-written"
      rc=0; grade FAIL 1 run_shim "$HOME_DIR/trace" /dev/null "die-append-$cut" >/dev/null 2>&1 || rc=$?
      assert_equals 9 "$rc" "$label: the writer did not die part-way through its row"
      kept=$(find "$fixtures" -name '*.json')
      [ -f "$kept" ] || fail "$label: expected the one fixture the dead writer left, got: ${kept:-none}"
      cp "$kept" "$HOME_DIR/fixture"
      python3 - "$LEDGER" "$CLEAN" "$state" <<'PY' || fail "$label: the registry does not end in a half-written line"
import os, sys
start, size = os.path.getsize(sys.argv[2]), os.path.getsize(sys.argv[1])
with open(sys.argv[1], "r+b") as registry:
    registry.seek(start); assert size > start and not registry.read().endswith(b"\n")
    if sys.argv[3] == "nul-filled": registry.seek(start); registry.write(b"\x00" * (size - start))
PY
      for flag in --json --retire-settled --json; do
        out=$(reg prune-fixtures "$flag" 2>&1) || fail "$label: prune-fixtures $flag failed: $out"
        cmp "$HOME_DIR/fixture" "$kept" || fail "$label: prune-fixtures $flag removed or changed the fixture of a half-written FAIL"
        [ "$flag" != --json ] || assert_contains "$out" '"cleanup_paused_by_torn_line":true' "$label: the result does not say that cleanup is paused"
      done
      [ -f "$(torn_files)" ] || fail "$label: the half-written line was not saved beside the registry"
      out=$(grade FAIL 2 reg 2>&1) || fail "$label: the next FAIL was not recorded: $out"
      cmp "$HOME_DIR/fixture" "$kept" || fail "$label: recording the next FAIL removed the fixture of a half-written one"
      mv "$(torn_files)" "$HOME_DIR/"
      out=$(reg prune-fixtures --json 2>&1) || fail "$label: cleanup failed once the saved line was moved away: $out"
      [ ! -e "$kept" ] || fail "$label: cleanup still kept an unnamed fixture once the saved line was moved away"
      assert_equals 1 "$(find "$fixtures" -name '*.json' | wc -l | tr -d ' ')" "$label: cleanup did not keep exactly the fixture a complete row names"
    done
  done
  pass "cleanup keeps every fixture a half-written row may name, and removes unnamed ones again once that line is moved away"
}

# A FAIL can refer to the fixture an earlier FAIL wrote. Once a PASS came after that earlier FAIL its
# fixture may be retired, but a later FAIL that refers to it protects it again, and so must that
# FAIL's half-written row. Once the saved line is moved away, retiring works as before.
test_cleanup_keeps_a_settled_fixture_a_half_written_row_may_reuse() {
  local cut label rc kept out
  for cut in newline '"event"'; do
    label="reused fixture, row cut at $cut"
    new_home "reuse-${cut//[^a-z]/}"
    cp "$CLEAN" "$LEDGER"
    grade FAIL 1 reg >/dev/null || fail "$label: the first FAIL was not recorded"
    grade PASS 1 reg >/dev/null || fail "$label: the PASS after it was not recorded"
    kept=$(find "$HOME_DIR/data/regression-fixtures" -name '*.json')
    cp "$kept" "$HOME_DIR/fixture"
    rc=0; REUSE="$kept" grade FAIL 1 run_shim "$HOME_DIR/trace" /dev/null "die-append-$cut" >/dev/null 2>&1 || rc=$?
    assert_equals 9 "$rc" "$label: the writer did not die part-way through its row"
    out=$(reg prune-fixtures --retire-settled --json 2>&1) || fail "$label: prune-fixtures --retire-settled failed: $out"
    cmp "$HOME_DIR/fixture" "$kept" || fail "$label: retiring removed the fixture a half-written FAIL may refer to"
    assert_contains "$out" "$LEDGER.torn-" "$label: the refusal to clean up does not name the saved line to look at"
    mv "$(torn_files)" "$HOME_DIR/"
    out=$(reg prune-fixtures --retire-settled --json 2>&1) || fail "$label: retiring failed once the saved line was moved away: $out"
    [ ! -e "$kept" ] || fail "$label: a settled fixture was not retired once the saved line was moved away"
  done
  pass "cleanup keeps a settled fixture that a half-written row may refer to, and retires it once that line is moved away"
}

# write_as <writer> <command...>: the command, which runs the registry CLI, does that writer's write.
write_as() {
  local writer=$1
  shift
  case $writer in
    register) "$@" register --dod-id DOD-NEW --contract "${FROM:-$CONTRACT}" --stage implementation --repo example/repo --json ;;
    settle) "$@" settle --dod-id DOD-A --json ;;
    record-outcome) grade FAIL 1 "$@" ;;
  esac
}

# What a dead writer did before its row must not stop the same command from being run again. A dead
# register leaves its stored contract: the same contract goes through, another one is still refused.
test_the_command_whose_writer_died_can_be_run_again() {
  local cut writer label rc out id stored other="$TMP_ROOT/other-contract.md"
  sed 's/contains greeting/contains another greeting/' "$CONTRACT" > "$other"
  ! cmp -s "$CONTRACT" "$other" || fail "the other contract is not different"
  for cut in newline '"event"'; do
    for writer in register settle record-outcome; do
      label="$writer, row cut at $cut"
      new_home "again-$writer-${cut//[^a-z]/}"
      cp "$CLEAN" "$LEDGER"
      rc=0; write_as "$writer" run_shim "$HOME_DIR/trace" /dev/null "die-append-$cut" >/dev/null 2>&1 || rc=$?
      assert_equals 9 "$rc" "$label: the writer did not die part-way through its row"
      stored="$DOD_DIR/DOD-NEW.md"
      if [ "$writer" = register ]; then
        cmp "$CONTRACT" "$stored" || fail "$label: the dead register did not leave its stored contract"
        FROM="$other" expect_refused DOD_REVISION_IMMUTABLE "$stored" "$label, another contract" write_as register reg
        cmp "$CONTRACT" "$stored" || fail "$label: registering another contract changed the stored one"
        chmod 644 "$stored"
        id=$(identity_of "$stored")
      fi
      out=$(write_as "$writer" reg 2>&1) || fail "$label: running the same command again failed: $out"
      [ "$writer" = register ] || continue
      reg resolve DOD-NEW --json >/dev/null || fail "$label: the registration does not resolve"
      assert_equals "$id 644" "$(identity_of "$stored") $(mode_of "$stored")" "$label: the dead register's file was replaced or changed"
    done
  done
  pass "register, settle and record-outcome can be run again after their writer died, and a different contract is still refused"
}

torn_test_cases=(
  test_write_recovers_every_kind_of_torn_last_line
  test_write_recovers_when_the_fragment_is_the_whole_file
  test_writer_that_does_not_read_first_also_recovers
  test_write_finishes_an_interrupted_recovery
  test_stale_staging_file_never_blocks_recovery
  test_a_different_torn_tail_is_saved_under_its_own_name
  test_write_refuses_when_other_bytes_hold_the_torn_file_name
  test_saved_fragment_differing_only_in_nul_bytes_is_not_the_fragment
  test_fragment_is_durable_before_the_registry_is_cut
  test_a_failed_sync_stops_the_write_and_keeps_the_fragment
  test_a_failed_drive_flush_stops_the_write_before_the_cut
  test_a_file_system_without_the_drive_flush_relies_on_fsync
  test_write_refuses_when_the_saved_fragment_is_swapped_before_the_cut
  test_complete_invalid_line_still_stops_writes_and_is_never_moved
  test_registry_ending_in_a_complete_line_is_only_appended_to
  test_reads_skip_a_torn_last_line_and_change_nothing
  test_torn_review_ledger_still_stops_its_reader
  test_cleanup_keeps_fixtures_a_half_written_row_may_name
  test_cleanup_keeps_a_settled_fixture_a_half_written_row_may_reuse
  test_the_command_whose_writer_died_can_be_run_again
)
fm_test_run_cases "${torn_test_cases[@]}" -- "$@"
