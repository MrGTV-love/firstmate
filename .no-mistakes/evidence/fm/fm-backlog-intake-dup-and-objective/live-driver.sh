#!/usr/bin/env bash
# Live driver: real bin/fm-tasks-axi.sh + real tasks-axi in a throwaway home.
# Usage: live-driver.sh <worktree> <section...>
set -u
ROOT=$1; shift
W="$ROOT/bin/fm-tasks-axi.sh"
S=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-XXXXXX")
trap 'rm -rf "$S"' EXIT
unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS
newhome() {  # <dir>
  mkdir -p "$1/data" "$1/state" "$1/config"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1/data/backlog.md"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\narchive = "data/done-archive.md"\ndone_keep = 10\n' > "$1/.tasks.toml"
}
H="$S/home"; newhome "$H"; : > "$H/config/fleet-ledger"; mkdir -p "$S/cwd"
fm() { (cd "$S/cwd" && FM_HOME="$H" "$W" "$@"); }
run() { echo; echo "\$ fm-tasks-axi.sh $*"; fm "$@" 2>&1; echo "[exit $?]"; }
hdr() { echo; echo "=================== $* ==================="; }
state() { grep -E "^- \[.\] $1 " "$H/data/backlog.md" | cut -c1-5; }
showrow() { echo "--- backlog row $1:"; grep -E -A3 "^- \[.\] $1 " "$H/data/backlog.md"; }

for sec in "$@"; do case $sec in
objective)
  hdr "S1 objective rule"
  run add o-a "Drain the wake queue before peeking"
  run add o-a "Drain the wake queue before peeking" --objective O9
  run add o-a "Drain the wake queue before peeking" --objective none
  run create o-a "Drain the wake queue before peeking" --json
  run add o-a "Drain the wake queue before peeking" --objective O7
  run add o-b "Repaint the harbour signal mast" --objective none --objective-reason "fixture: no objective covers it"
  echo "--- data/backlog-review.tsv:"; cat -t "$H/data/backlog-review.tsv"
  ;;
dup)
  hdr "S2 duplicate check against open items"
  run add d-base "Lock holder crash" --objective O7 --kind ship
  run add d-fly "Rotate mirror credentials weekly" --objective O7 --kind ship
  fm start d-fly >/dev/null 2>&1
  run add d-unrel "Paint the porch lantern green" --objective O7
  run add d-new "Lock holder crash recovery" --objective O7
  run add d-new2 "Rotate stale mirror credentials" --objective O7
  echo "--- d-new present? $(grep -c ' d-new ' "$H/data/backlog.md")"
  run add d-new "Lock holder crash recovery" --objective O7 --body "extra detail" --dup-of d-base
  run show d-base --full
  echo "--- d-new filed? $(grep -c ' d-new ' "$H/data/backlog.md")"
  run add d-new3 "Lock holder crash recovery" --objective O7 --not-dup d-unrel
  run add d-new3 "Lock holder crash recovery" --objective O7 --not-dup d-base
  echo "--- d-new3 state: $(state d-new3)"
  run add d-env "Lock holder crash recovery path" --objective O7 --override
  ( cd "$S/cwd" && FM_INTAKE_SKIP=1 FM_TASKS_AXI_NO_INTAKE=1 FM_HOME="$H" "$W" add d-env "Lock holder crash recovery path" --objective O7 2>&1; echo "[exit $? with junk bypass env vars]" ) | tail -3
  ;;
window)
  hdr "S3 Done window (50 newest, archived included)"
  rows=''
  for i in $(seq 1 55); do
    t="Fixture row number $i qq${i}aa qq${i}bb"
    case $i in 3|50|52) t="Pager rotation handoff gap" ;; esac
    rows="$rows- [x] done-$i - $t (done 2026-11-01)"$'\n'
  done
  printf '## In flight\n\n## Queued\n\n## Done\n%s' "$rows" > "$H/data/backlog.md"
  run prune --keep 10
  echo "--- archived rows of interest:"; grep -E "done-(3|50|52) " "$H/data/done-archive.md" "$H/data/backlog.md"
  run add w-new "Pager rotation handoff gap review" --objective O7
  # drop the hits at positions 3 and 50 -> only 52 (older than newest 50) matches
  sed -i.bak -E 's/^(- \[x\] done-(3|50) - ).*( \(done)/\1Unrelated renamed zz\3/' "$H/data/done-archive.md" "$H/data/backlog.md"
  grep -E "done-(3|50|52) " "$H/data/done-archive.md" "$H/data/backlog.md"
  run add w-new "Pager rotation handoff gap review" --objective O7
  ;;
dupclose)
  hdr "S4 done --duplicate-of"
  run add k-kept "Normalize the archive header spacing" --objective O7 --kind ship
  run add k-dup "Align heading gaps inside done ledger" --objective O7 --kind ship --body "DUP-BODY line"
  run done k-dup --duplicate-of k-kept
  echo "--- k-dup: $(state k-dup)"; showrow k-dup
  run show k-kept --full
  grep -c 'fm-add:' "$H/data/backlog.md" | sed 's/^/--- fm-add tokens left in kept item block (count lines with token in whole file): /'
  grep -B1 -A6 ' k-kept ' "$H/data/backlog.md"
  echo "--- ledger task.closed:"; grep '"task.closed"' "$H/state/fleet-ledger.jsonl" | grep k-dup
  hdr "S5 done --duplicate-of refusals"
  run add r-own "Mend the porch lantern wiring" --objective O7 --kind docs --body "Captain 2027-01-06 asked to keep this"
  run done r-own --duplicate-of k-kept
  run add r-own2 "Survey pending release notes" --objective O7 --kind docs --body "Owner 2026-11-01: this stays mine"
  run done r-own2 --duplicate-of k-kept
  run add r-hold "Retire the spent fixture cache" --objective O7 --kind ship
  echo "\$ fm-captain-hold.sh hold r-hold ..."; (cd "$S/cwd" && FM_HOME="$H" "$ROOT/bin/fm-captain-hold.sh" hold r-hold --reason "which name?" --boundary owner-rule-change --if-no "Keep the existing owner rule" 2>&1 | tail -2; echo "[exit $?]")
  run done r-hold --duplicate-of k-kept
  run add r-live "Compact the notes folder layout" --objective O7 --kind docs
  printf 'kind=docs\n' > "$H/state/r-live.meta"
  run done r-live --duplicate-of k-kept
  run add r-x "Sweep orphaned lab sockets" --objective O7 --kind docs
  run add k-closed "Tidy the gauge calibration table" --objective O7 --kind docs
  fm done k-closed >/dev/null 2>&1; echo "--- k-closed: $(state k-closed)"
  run done r-x --duplicate-of k-closed
  run done r-x --duplicate-of k-missing
  run done r-x --duplicate-of r-x
  run add r-dep "Rewire the anchor winch relay" --objective O7 --kind docs --blocked-by r-x
  run done r-x --duplicate-of k-kept
  echo "--- states: r-own=$(state r-own) r-own2=$(state r-own2) r-hold=$(state r-hold) r-live=$(state r-live) r-x=$(state r-x)"
  ;;
boundary)
  hdr "S2b the 0.25 threshold and the three-neighbour cap"
  run add b-base "Lock holder crash" --objective O7
  run add b-at "Lock timeout" --objective O7
  run add b-below "Lock timeout retry loop" --objective O7
  echo "--- b-at filed? $(grep -c ' b-at ' "$H/data/backlog.md")   b-below filed? $(grep -c ' b-below ' "$H/data/backlog.md")"
  # Four overlapping open rows written straight into the backlog (as an operator's hand edit would).
  python3 - "$H/data/backlog.md" <<'PYX'
import sys
p = sys.argv[1]; s = open(p).read()
rows = ''.join('- [ ] c-%d - %s (since 2026-11-01)\n' % (i, t) for i, t in enumerate([
  'Harbour crane brake inspection weekly schedule', 'Harbour crane brake inspection', 'Harbour crane brake', 'Harbour crane'], 1))
s = s.replace('## Queued\n', '## Queued\n' + rows, 1)
open(p, 'w').write(s)
PYX
  run add c-new "Harbour crane brake inspection weekly" --objective O7
  ;;
moveclose)
  hdr "S6 done --moved-to (local homes)"
  P="$S/peer"; newhome "$P"
  tasks-axi add p-open "Peer open item zz" --file "$P/data/backlog.md" >/dev/null
  tasks-axi add p-gone "Peer gone item yy" --file "$P/data/backlog.md" >/dev/null
  tasks-axi done p-gone --file "$P/data/backlog.md" >/dev/null
  ln -s "$H" "$S/home-link"
  {
    printf -- '- sm-one - peer (home: %s; scope: s; projects: p; added 2026-11-01)\n' "$P"
    printf -- '- sm-self - self (home: %s; scope: s; projects: p; added 2026-11-01)\n' "$H"
    printf -- '- sm-link - self link (home: %s; scope: s; projects: p; added 2026-11-01)\n' "$S/home-link"
    printf -- '- sm-twice - a (home: %s; scope: s; projects: p; added 2026-11-01)\n' "$P"
    printf -- '- sm-twice - b (home: %s; scope: s; projects: p; added 2026-11-01)\n' "$P"
  } > "$H/data/secondmates.md"
  run add m-a "Quench the boiler pressure alarm" --objective O7 --kind ship
  run add m-b "Index the cargo manifest scans" --objective O7 --kind ship
  cp "$P/data/backlog.md" "$S/peer-before.md"
  run done m-a --moved-to sm-none p-open
  run done m-a --moved-to sm-twice p-open
  run done m-a --moved-to sm-one p-absent
  run done m-a --moved-to sm-one p-gone
  run done m-a --moved-to sm-self m-b
  run done m-a --moved-to sm-link m-b
  run add m-own "Calibrate the deck compass" --objective O7 --kind docs --body "Captain: keep this one"
  run done m-own --moved-to sm-one p-open
  run add m-hold "Splice the mooring line spares" --objective O7 --kind ship
  echo "\$ fm-captain-hold.sh hold m-hold ..."; (cd "$S/cwd" && FM_HOME="$H" "$ROOT/bin/fm-captain-hold.sh" hold m-hold --reason "which spares?" --boundary owner-rule-change --if-no "Keep the spares" 2>&1 | tail -1; echo "[exit $?]")
  run done m-hold --moved-to sm-one p-open
  run add m-live "Grease the capstan bearings" --objective O7 --kind docs
  printf 'kind=docs\n' > "$H/state/m-live.meta"
  run done m-live --moved-to sm-one p-open
  run add m-dep "Varnish the tiller handle" --objective O7 --kind docs --blocked-by m-a
  run done m-a --moved-to sm-one p-open
  run unblock m-dep --by m-a
  run done m-a --moved-to sm-one p-open --note moved
  run done m-a --moved-to sm-one p-open --duplicate-of m-b
  run add m-shut "Polish the brass binnacle" --objective O7 --kind docs
  fm done m-shut >/dev/null 2>&1; echo "--- m-shut: $(state m-shut)"
  run done m-shut --moved-to sm-one p-open
  echo "--- states before the accepted close: m-hold=$(state m-hold) m-live=$(state m-live) m-a=$(state m-a)"
  run done m-a --moved-to sm-one p-open
  echo "--- m-a: $(state m-a)"; showrow m-a
  echo "--- peer backlog unchanged: $(cmp -s "$S/peer-before.md" "$P/data/backlog.md" && echo yes || echo NO)"; grep p-open "$P/data/backlog.md"
  ;;
existing)
  hdr "S7 existing proofs --report, --drop-file, --pr"
  run add e-scout "Scout the tide table feed" --objective O7 --kind scout
  run done e-scout
  mkdir -p "$S/cwd/rep"; printf '# report\nfindings\n' > "$S/cwd/rep/report.md"
  run done e-scout --report rep/report.md
  mkdir -p "$H/data/e-scout"; printf '# report\nfindings\n' > "$H/data/e-scout/report.md"
  run done e-scout --report data/e-scout/report.md
  echo "--- e-scout: $(state e-scout)"
  run add e-ship "Ship the buoy telemetry fix" --objective O7 --kind ship
  run done e-ship
  printf 'Captain 2026-11-30: drop it\n' > "$S/cwd/words.txt"
  run done e-ship --drop-file words.txt
  echo "--- e-ship: $(state e-ship)"; ls "$H/data/e-ship/"; cat "$H/data/e-ship/captain-drop.md"
  run add e-ship2 "Ship the hull sensor patch" --objective O7 --kind ship
  ( cd "$S/cwd" && PATH="/usr/bin:/bin:$(dirname "$(command -v tasks-axi)"):$(dirname "$(command -v node)"):$(dirname "$(command -v jq)"):$(dirname "$(command -v python3)")" FM_HOME="$H" "$W" done e-ship2 --pr https://github.com/example/none/pull/1 2>&1; echo "[exit $? : --pr with no gh on PATH]" )
  echo "--- e-ship2: $(state e-ship2)"
  run done e-ship2 --pr https://github.com/MrGTV-love/firstmate/pull/487
  echo "--- e-ship2: $(state e-ship2)"; showrow e-ship2
  ;;
hold)
  hdr "S8 fm-captain-hold.sh hold creating a new row"
  ch() { echo; echo "\$ fm-captain-hold.sh $*"; (cd "$S/cwd" && FM_HOME="$H" "$ROOT/bin/fm-captain-hold.sh" "$@" 2>&1; echo "[exit $?]"); }
  run add h-work "Choose the first route" --objective O7
  ch hold h-new --title "Decide the harbour pilot roster" --reason "which pilot?" --boundary owner-rule-change --if-no "Keep the roster"
  echo "--- review row:"; grep h-new "$H/data/backlog-review.tsv" | cat -t
  ch hold h-new2 --title "Choose the second route" --reason "which?" --boundary owner-rule-change --if-no "Keep it"
  echo "--- h-new2 filed? $(grep -c ' h-new2 ' "$H/data/backlog.md")"
  ;;
esac; done
