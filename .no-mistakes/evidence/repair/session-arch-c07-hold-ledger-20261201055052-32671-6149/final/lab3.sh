#!/usr/bin/env bash
# live drive of bin/fm-captain-hold.sh in a disposable lab home
R=/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WQD8Q81NNQTKGR12MCM4E5
eval "$($R/bin/fm-lab-home.sh env 2>/dev/null)"
H=$FM_HOME; export FM_HOME
cd "$H"
cat > .tasks.toml <<T
backend = "markdown"
[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
T
printf '## In flight\n\n## Queued\n\n## Done\n' > data/backlog.md
CH=$R/bin/fm-captain-hold.sh
run(){ echo "\$ ${*//$R\//}"; "$@"; echo "  [exit $?]"; }
ch(){ run $CH "$@"; }
L=data/hold-ledger.json

git init -q "$H/projects/demo"; git -C "$H/projects/demo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m i
meta(){ printf 'project=%s/projects/demo\nkind=scout\n' "$H" > state/$1.meta; mkdir -p data/$1; echo '# r' > data/$1/report.md; }
printf 'decided\n' > dec
echo "== A origin attestation / complete / verify =="
meta scout-2; tasks-axi add scout-2 "Scout two" --kind scout --repo demo --file data/backlog.md >/dev/null
ch verify scout-2
ch hold o1 --title O1 --reason "o?" --boundary spend --if-no x --origin scout-2
ch complete scout-2 o1
ch verify scout-2
ch answer o1 --decision-file dec
ch verify scout-2
meta scout-3; tasks-axi add scout-3 "Scout three" --kind scout --repo demo --file data/backlog.md >/dev/null
echo 'needs-decision [key=choose-a]: pick A or B' > state/scout-3.status
ch complete scout-3 --none
ch hold o2 --title O2 --reason "o?" --boundary spend --if-no x --origin scout-3
echo "-- close outside the wrapper must not attest"
tasks-axi done o2 --file data/backlog.md >/dev/null
ch complete scout-3 o2
ch answer o2 --decision-file dec
ch complete scout-3 o2
ch verify scout-3
echo "== B board reconcile requests =="
ch hold r1 --title R1 --reason "r1?" --boundary spend --if-no x
ch bind board-9
printf 'r1\tplease re-check\nnope\n' | { echo '$ reconcile-requests (stdin r1, nope)'; $CH reconcile-requests --source-id board-9 --source "test board"; echo "  [exit $?]"; }
ch reconcile list
printf 'still open per logs\n' > note; ch reconcile note r1 --note-file note
ch open r1
ch reconcile list
printf 'r1\n' | $CH reconcile-requests --source-id board-9 --source "test board"
echo 'verified: moot' > rev
ch reconcile close r1 --evidence-file rev
ch reconcile close r1 --evidence-file rev --verified-outcome moot
ch open r1
ch reconcile list
echo "-- old evidence never closes a reopened hold"
tasks-axi reopen r1 --file data/backlog.md >/dev/null
ch hold r1 --reason "r1 again?" --boundary spend --if-no x
ch reconcile close r1 --evidence-file rev --verified-outcome moot
ch open r1
ch unbind board-9
ch binding board-9
echo "== C a reason that is literally --help still applies the hold (head commit fix) =="
ch hold hh --title HH --reason "--help" --boundary spend --if-no x
tasks-axi show hh --file data/backlog.md | grep -E 'held|hold_reason|hold_kind'
ch open hh
echo "== D malformed historical byte / bare CR in delay log (head commit fix) =="
printf '\xff\xfe junk\r' >> data/error-log.jsonl
ch hold dl --title DL --reason "d?" --boundary spend --if-no x --recommendation go
echo go > go; ch answer dl --decision-file go
python3 - <<'P'
b=open('data/error-log.jsonl','rb').read(); print(b)
P
echo "== E old interpreter cannot read predicate as 'not held' =="
mkdir -p oldpy; PY=$(python3 -c 'import sys;print(sys.executable)')
cat > oldpy/python3 <<W
#!/bin/bash
# real interpreter, but tomllib import fails exactly as on Python 3.10
shift; exec $PY -I -c 'import sys,runpy; sys.modules["tomllib"]=None; sys.argv=sys.argv[1:]; runpy.run_path(sys.argv[0],run_name="__main__")' "\$@"
W
chmod +x oldpy/python3
ch hold py1 --title P --reason "p?" --boundary spend --if-no x
echo '$ PATH=<no-tomllib python> fm-captain-hold.sh open py1'; PATH="$H/oldpy:$PATH" $CH open py1; echo "  [exit $?]"
echo "== F retention refuses when the row has vanished (head commit fix) =="
ch retain-deliverable ghost-row --report data/ghost/report.md
echo "== G consumers =="
LONG="Should we ship (phase A) now? $(printf 'detail-%.0s' {1..30})"
ch hold long1 --title Long --reason "$LONG" --boundary irreversible --if-no Pause
echo '$ fm-tasks-axi.sh show long1 (hold_reason)'; $R/bin/fm-tasks-axi.sh show long1 | grep hold_reason | cut -c1-400
echo '$ tasks-axi show long1 (backend projection)'; tasks-axi show long1 --file data/backlog.md | grep hold_reason
echo '$ fleet snapshot'; $R/bin/fm-fleet-snapshot.sh --contribution-input | jq -c '.backlog.records[]|select(.id=="long1")|{hold_bucket,len:(.hold_reason|length)}'
echo '$ fm-open-loops.py'; python3 $R/bin/fm_open_loops.py --help 2>&1 | head -5
ch diverged
echo "-- corrupt ledger entry: snapshot must not silently show truncated reason"
cp data/hold-ledger.json hl.bak
jq '.entries.long1={"active":false}' hl.bak > data/hold-ledger.json
$R/bin/fm-fleet-snapshot.sh --contribution-input >/dev/null 2>snaperr; echo "  [snapshot exit $?]"; head -3 snaperr
$R/bin/fm-tasks-axi.sh show long1 >/dev/null 2>snaperr; echo "  [tasks-axi wrapper exit $?]"; head -3 snaperr
cp hl.bak data/hold-ledger.json
echo "== H wedged backend reports 124 =="
mkdir -p wedge; REAL=$(command -v tasks-axi)
printf '#!/bin/bash\ncase "$1" in show|list) sleep 30;; *) exec %s "$@";; esac\n' "$REAL" > wedge/tasks-axi; chmod +x wedge/tasks-axi
echo '$ PATH=<wedged tasks-axi> fm-captain-hold.sh open long1 (row timeout 3s)'
( time (PATH="$H/wedge:$PATH" FM_BACKLOG_ROW_TIMEOUT_SECS=3 timeout 60 $CH open long1; echo "  [exit $?]") ) 2>&1 | grep -v '^$\|user\|sys'
$R/bin/fm-lab-home.sh teardown "$H" >/dev/null 2>&1; rm -rf "$H"
