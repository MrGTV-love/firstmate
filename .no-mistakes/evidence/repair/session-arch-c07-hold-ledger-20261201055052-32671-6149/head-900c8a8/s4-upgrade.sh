# holds written by the BASE commit's scripts, then operated by HEAD
. "$(dirname "$0")/lab-lib.sh"
B=$R/.lab-base; OLD=$B/bin/fm-captain-hold.sh
old(){ echo "\$ [base e7d7dbe] fm-captain-hold.sh $*"; $OLD "$@" 2>&1; echo "  [exit $?]"; }
printf 'yes, go\n' > dec; printf 'old words\n' > olddec; printf 'resolved elsewhere\n' > ev
old hold u1 --title "Legacy open" --reason 'Ship (phase A)?; "quoted"' --boundary spend --if-no stop --recommendation "yes, go"
old hold u2 --title "Legacy answered" --reason "q2?" --boundary spend --if-no stop --origin sc1
old answer u2 --decision-file olddec
old hold u3 --title "Legacy frozen" --reason "freeze?" --boundary destructive --if-no keep
old freeze u3 --project demo
old hold u4 --title "Legacy archived" --reason "q4?" --boundary spend --if-no stop --origin sc2
old answer u4 --decision-file olddec
for i in $(seq 1 12); do ax add fill$i F >/dev/null; ax done fill$i >/dev/null; done
echo "u4 rows in done-archive: $(grep -c ' u4 ' data/done-archive.md)"
echo "ledger before upgrade: $(test -e $L && echo present || echo absent)"
echo "== HEAD =="
run $R/bin/fm-tasks-axi.sh list --fields hold_kind,hold_reason --state queued
ch open u1
ch query --view holds
printf 'project=/x/projects/demo\nkind=ship\n' > state/work1.meta
ch frozen work1
ch open u2
printf 'project=%s/projects/demo\nkind=scout\n' "$H" > state/sc1.meta; printf 'project=%s/projects/demo\nkind=scout\n' "$H" > state/sc2.meta
ch complete sc1 u2
ch complete sc2 u4
ch answer u2 --decision-file olddec
ch answer u2 --decision-file dec
ch answer u1 --decision-file dec
ch open u1
ch answer u3 --decision-file dec
ch frozen work1
echo "ledger: mode $(stat -f %Lp $L)"; jq -c '.entries|to_entries[]|{id:.key,active:.value.active,origin:.value.origin,reason:.value.reason,modes:[.value.resolutions[].mode]}' $L
cat data/error-log.jsonl
