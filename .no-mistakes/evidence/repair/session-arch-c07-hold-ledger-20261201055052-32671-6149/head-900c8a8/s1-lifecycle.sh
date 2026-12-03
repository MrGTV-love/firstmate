. "$(dirname "$0")/lab-lib.sh"
echo "== A. hold guards =="
ch hold c1 --title "Rotate key" --reason "Rotate prod key?"
ch hold c1 --title "Rotate key" --reason "Rotate?" --boundary whatever --if-no x
echo "ledger exists: $(test -e $L && echo yes || echo no)"
echo "== B. typed ledger + projection =="
long=$'Rotate prod key (all hosts); "now"?\nSecond line: blocked-by: ghost '"$(printf 'detail-%.0s' {1..30})"
ch hold c1 --title "Rotate key" --reason "$long" --boundary credential --if-no "keep old" --recommendation "yes, rotate"
echo "ledger mode: $(stat -f %Lp $L)  schema: $(jq -r .schema $L)"
jq -c '.entries.c1|{active,category,if_no,recommendation,reason}' $L
ax show c1 --full
run $R/bin/fm-tasks-axi.sh list --fields hold_kind,hold_reason
run $CH query --view holds
ch open c1 --identity
ch open nope --distinguish-absent
echo "== C. answer: empty refused, closes, exact replay, changed refused, closed task not re-held =="
: > empty; printf 'yes, rotate\n' > dec; printf 'no never\n' > other
ch answer c1 --decision-file empty
ch answer c1 --decision-file dec
ch answer c1 --decision-file dec
ch answer c1 --decision-file other
ch open c1
jq -c '.entries.c1|{active,resolutions}' $L
echo "-- delay log"; cat data/error-log.jsonl; echo
hold c1
echo "== D. release keeps work, authored body preserved with indentation =="
ax add w1 "Work item" --kind ship --repo demo --body $'    indented code block\nplain note'
hold w1
printf 'continue\n' > dec3
ch answer w1 --decision-file dec3 --release
ch open w1
ax show w1 --full
echo "== E. freeze =="
hold f1 "Delete repo?"
ch freeze f1 --project demo
printf 'project=/x/projects/demo\nkind=ship\n' > state/work1.meta
printf 'project=/x/projects/other\nkind=ship\n' > state/work2.meta
ch frozen work1; ch frozen work2
ch answer f1 --decision-file dec3
ch frozen work1
echo "== F. live worker: auto answer releases, reconcile close refuses =="
ax add live1 "Live work" --kind ship --repo demo
hold live1
echo 'kind=ship' > state/live1.meta
printf 'evidence: resolved\n' > ev
ch reconcile close live1 --verified-outcome moot --evidence-file ev
printf 'live1\tgo ahead\tGo\n' > k; echo '$ answers < live1 line'; $CH answers --any-origin --source chat < k; echo "  [exit $?]"
ax show live1
