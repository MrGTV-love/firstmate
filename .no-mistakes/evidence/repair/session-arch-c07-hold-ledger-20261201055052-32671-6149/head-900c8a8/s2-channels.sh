. "$(dirname "$0")/lab-lib.sh"
printf 'decided\n' > dec; printf 'no choice remains; verified elsewhere\n' > ev
echo "== A. keyed answers via bound source =="
hold k1; hold k2; hold k3; hold k4
ch bind board-1
ch binding board-1
ch open-bound board-1 k1
ch open-bound board-1 missing-key
printf 'k1\tapprove\tApprove\nk2\treconcile\tRe-check\nk3\tgo\tGo\tbogus\nzz\tx\ty\nk4\tfine\tFine\trelease\n' > keys
cat -v keys
echo '$ fm-captain-hold.sh answers --any-origin --source "test board" < keys'; $CH answers --any-origin --source "test board" < keys; echo "  [exit $?]"
ch open k1; ch open k2; ch open k3; ch open k4
ch open-bound board-1 k1
ch unbind board-1
ch binding board-1
echo "== B. board reconcile request -> note -> close =="
ch bind board-2
echo '$ reconcile-requests <<< k2'; echo k2 | $CH reconcile-requests --source-id board-2 --source "board two"; echo "  [exit $?]"
ch reconcile list
ch reconcile note k2 --note-file ev
ch reconcile list
echo '$ reconcile-requests <<< k2'; echo k2 | $CH reconcile-requests --source-id board-2 --source "board two"; echo "  [exit $?]"
ch reconcile close k3 --evidence-file ev
ch reconcile close k2 --evidence-file ev
ch reconcile list
ch reconcile close k2 --evidence-file ev
ch open k2
echo "-- invalid request record must not be hidden"
mkdir -p state/reconcile-requests; echo 'garbage' > state/reconcile-requests/k3.request
ls state/reconcile-requests
ch reconcile list
rm -f state/reconcile-requests/*
echo "== C. close-key =="
echo 'needs-decision [key=api-shape]: pick a shape' > state/own1.status
ch reconcile close-key own1 --key api-shape --verified-outcome moot --evidence-file ev
cat state/own1.status; ls state/reconcile-evidence/own1
echo "== D. withdraw --ruling =="
hold moot; hold rule-good "captain: rule on moot?"; hold unrelated
printf 'captain: moot is moot\n' > rd
ch answer unrelated --decision-file dec
ch answer rule-good --decision-file rd
ch withdraw moot --evidence-file ev --ruling nonexist
ch withdraw moot --evidence-file ev --ruling unrelated
ch withdraw moot --evidence-file ev --ruling rule-good
ch withdraw moot --evidence-file ev --ruling rule-good
ch open moot
jq -c '.entries.moot.resolutions' $L
echo "== E. origin attestation =="
meta(){ printf 'project=%s/projects/demo\nkind=scout\n' "$H" > state/$1.meta; mkdir -p data/$1; echo '# r' > data/$1/report.md; ax add $1 "Scout $1" --kind scout --repo demo >/dev/null; }
meta s1
ch verify s1
hold o1 "o?" --origin s1
ch complete s1 s1
ch complete s1 --none
ch complete s1 o1
ch verify s1
grep decision state/s1.meta
meta s2
echo 'needs-decision [key=choose-a]: pick A or B' > state/s2.status
ch complete s2 --none
hold o2 "o?" --origin s2
echo "-- close outside the wrapper must not attest"
ax done o2
ch complete s2 o2
ch complete s1 o2
ch answer o2 --decision-file dec
ch complete s2 o2
cat state/s2.status
ch verify s2
echo "-- archived answered call still attests"
for i in $(seq 1 12); do ax add fill$i F >/dev/null; ax done fill$i >/dev/null; done
grep -c . data/done-archive.md; grep -c ' o2 ' data/done-archive.md
ch verify s2
