. "$(dirname "$0")/lab-lib.sh"
rs(){ ch hold "$1" --reason "q-$1?" --boundary spend --if-no wait; }
printf 'continue\n' > dec; printf 'evidence: resolved elsewhere\n' > ev
echo "== D. release keeps the work item; authored body indentation survives =="
ax add w1 "Work item" --kind ship --repo demo --body $'    indented code block\nplain note' >/dev/null
rs w1
ch answer w1 --decision-file dec --release
ch open w1
ax show w1 --full
echo "== F. live worker: reconcile close refuses, keyed auto answer releases =="
ax add live1 "Live work" --kind ship --repo demo >/dev/null
rs live1
echo 'kind=ship' > state/live1.meta
ch reconcile close live1 --verified-outcome moot --evidence-file ev
printf 'live1\tgo ahead\tGo\n' > k; echo '$ fm-captain-hold.sh answers --any-origin --source chat < "live1<TAB>go ahead"'; $CH answers --any-origin --source chat < k; echo "  [exit $?]"
ax show live1 | grep -E 'state|held'
echo "== G. dependents unblocked on answer =="
rs0(){ ch hold "$1" --title "T $1" --reason "q?" --boundary spend --if-no wait; }
rs0 gate1; ax add dep1 Dep >/dev/null; ax block dep1 --by gate1 >/dev/null
ch answer gate1 --decision-file dec
ax show dep1 | grep -E 'blocked'
