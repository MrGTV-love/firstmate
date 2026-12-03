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
echo "== 1 hold guards =="
ch hold c1 --title "Rotate key" --reason "Rotate prod key?"
ch hold c1 --title "Rotate key" --reason "Rotate prod key?" --boundary whatever --if-no x
ch hold c1 --title "Rotate key" --reason $'Rotate prod key?\nsecond line (parens) --help' --boundary credential --if-no "keep old" --recommendation "yes, rotate"
echo "ledger mode: $(stat -f %Lp $L)  schema: $(jq -r .schema $L)"
jq -c '.entries.c1|{active,reason:.reason}' $L
ch open c1 --identity
ch open nope --distinguish-absent
tasks-axi show c1 --file data/backlog.md --full | head -20
tasks-axi list --file data/backlog.md --fields hold_kind,hold_reason
echo "== 2 answer: empty file refused, answer closes, replay ok, changed decision refused =="
: > empty; printf 'yes, rotate\n' > dec1; printf 'no never\n' > dec2
ch answer c1 --decision-file empty
ch answer c1 --decision-file dec1
ch answer c1 --decision-file dec1
ch answer c1 --decision-file dec2
ch open c1
jq -c '.entries.c1|{active,resolution}' $L
ch hold c1 --title x --reason y --boundary spend --if-no z
echo "== 3 release mode =="
ch hold w1 --title "Work call" --reason "Pause work?" --boundary spend --if-no stop
printf 'continue\n' > dec3
ch answer w1 --decision-file dec3 --release
ch open w1
tasks-axi show w1 --file data/backlog.md | head
echo "== 4 freeze =="
ch hold f1 --title "Freeze call" --reason "Delete repo?" --boundary destructive --if-no keep
ch freeze f1 --project demo
printf "project=/x/projects/demo\nkind=ship\n" > state/work1.meta; printf "project=/x/projects/other\nkind=ship\n" > state/work2.meta; ch frozen work1; ch frozen work2; printf "go\n" > fz; ch answer f1 --decision-file fz --release; ch frozen work1
ch frozen f1
echo "== 5 keyed answers via bound source =="
ch hold k1 --title K1 --reason "q1?" --boundary spend --if-no a
ch hold k4 --title K4 --reason "q4?" --boundary spend --if-no a
ch hold k2 --title K2 --reason "q2?" --boundary spend --if-no a
ch bind board-1
ch open-bound board-1 k1
ch open-bound board-1 missing-key
printf 'k1\tapprove\tApprove\nk2\treconcile\tRe-check\nk3\tgo\tGo\tbogus\nzz\tx\ty\nk4\tfine\tFine\trelease\n' | { echo '$ answers (stdin)'; $CH answers --any-origin --source "test board"; echo "  [exit $?]"; }
ch open k1; ch open k2; ch open k4
ch open-bound board-1 k1
echo "== 6 withdraw =="
ch hold moot --title "Moot call" --reason "Do thing?" --boundary spend --if-no x
printf 'evidence\n' > ev
ch hold rule-good --title "Ruling on moot" --reason "captain rules on moot?" --boundary spend --if-no x
printf 'captain: moot is moot\n' > rd; ch answer rule-good --decision-file rd
ch withdraw moot --evidence-file ev --ruling nonexist
ch withdraw moot --evidence-file ev --ruling rule-good
ch withdraw moot --evidence-file ev --ruling rule-good
ch open moot
echo "== 7 reconcile =="
ch hold r1 --title R1 --reason "r1?" --boundary spend --if-no x
printf 'no choice remains, resolved elsewhere\n' > rev
ch reconcile list
ch reconcile note r1 --note-file ev
ch reconcile close r1 --evidence-file rev
ch reconcile close r1 --verified-outcome moot --evidence-file rev
ch open r1
ch reconcile close r1 --verified-outcome moot --evidence-file ev
echo "== 8 origin attestation/complete/verify =="
ch complete scout-1 --none
ch verify scout-1
ch hold o1 --title O1 --reason "o?" --boundary spend --if-no x --origin scout-2
ch complete scout-2 --none
ch complete scout-2 o1
ch verify scout-2
ch answer o1 --decision-file dec3
ch verify scout-2
ch complete scout-2 o1
ch verify scout-2
echo "== 9 ledger corrupt fails closed =="
ch hold z1 --title Z --reason "z?" --boundary spend --if-no x
cp $L $L.bak
echo '{garbage' > $L
ch open z1
ch query --view holds
ch answer z1 --decision-file dec3
cp $L.bak $L
ch open z1
chmod 000 $L; ch open z1; chmod 600 $L
ch open z1
echo "== 10 concurrency: 12 parallel holds and answers =="
for i in $(seq 1 12); do ($CH hold p$i --title P$i --reason "p$i?" --boundary spend --if-no x >/dev/null 2>&1 &) ; done; sleep 12
echo "ledger entries: $(jq '.entries|length' $L) json valid: $(jq -e . $L >/dev/null && echo yes)"
for i in $(seq 1 12); do printf "p$i ok\n" > d$i; ($CH answer p$i --decision-file d$i >/dev/null 2>&1 &); done; sleep 12
echo "still active: $(jq '[.entries[]|select(.active)]|length' $L) ; open p1..p12 not-open count: $(for i in $(seq 1 12); do $CH open p$i >/dev/null 2>&1; echo $?; done | grep -c '^1$')"
tasks-axi list --file data/backlog.md --fields hold_kind | head -5
echo "== 11 delay log =="
ch hold d1 --title D --reason "d?" --boundary spend --if-no x --recommendation "ship it"
printf 'ship it\n' > dd; ch answer d1 --decision-file dd
cat data/error-log.jsonl
echo LAB=$H
$R/bin/fm-lab-home.sh teardown "$H" >/dev/null 2>&1; rm -rf "$H"
