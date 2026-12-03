. "$(dirname "$0")/lab-lib.sh"
rs(){ ch hold "$1" --title "T $1" --reason "q-$1?" --boundary spend --if-no wait; }
printf 'ok\n' > dec
echo "bin/fm-hold-reason-lib.sh present: $(test -e $R/bin/fm-hold-reason-lib.sh && echo YES || echo no); delegator lines: $(wc -l < $R/bin/fm-captain-hold.sh)"
echo "== corrupt / unreadable / symlinked ledger fails closed =="
rs z1; cp $L $L.bak
echo '{garbage' > $L
ch open z1; ch query --view holds; ch answer z1 --decision-file dec; rs z2
echo "-- snapshot with corrupt ledger"; FM_HOME=$H $R/bin/fm-fleet-snapshot.sh --contribution-input >/dev/null 2>$H/snap.err; echo "  [exit $?] $(head -c 200 $H/snap.err)"
cp $L.bak $L; ch open z1
chmod 000 $L; ch open z1; chmod 600 $L
mv $L $L.real; ln -s $L.real $L; ch open z1; ch answer z1 --decision-file dec; rm $L; mv $L.real $L
ch open z1
echo "== wrong schema version =="
cp $L $L.bak; jq '.schema="fm-hold-ledger.v99"' $L.bak > $L; chmod 600 $L; ch open z1; cp $L.bak $L
echo "== concurrency: 12 parallel holds then 12 parallel answers =="
for i in $(seq 1 12); do $CH hold p$i --title P$i --reason "p$i?" --boundary spend --if-no x >/dev/null 2>&1 & done; wait
echo "entries: $(jq '.entries|length' $L) (expect 13: z1+p1..p12 ; z2 refused? see above) valid-json: $(jq -e . $L >/dev/null && echo yes)  active: $(jq '[.entries[]|select(.active)]|length' $L)"
for i in $(seq 1 12); do printf "p$i ok\n" > d$i; $CH answer p$i --decision-file d$i >/dev/null 2>&1 & done; wait
echo "still active: $(jq '[.entries[]|select(.active)]|length' $L); answered p*: $(jq '[.entries|to_entries[]|select(.key|test("^p[0-9]+$"))|select(.value.resolutions|length==1)]|length' $L)"
ax list --state done --fields id 2>&1 | grep -c ' p[0-9]*,\|^  p' 
echo "== same-task concurrent answers: one resolution recorded =="
rs race; for i in 1 2 3 4; do $CH answer race --decision-file dec >/dev/null 2>&1 & done; wait
jq -c '.entries.race|{active,n:(.resolutions|length)}' $L
echo "== atomic write: no temp litter, lock files =="
ls -a data | grep -E 'hold-ledger|\.hold' ; ls -a state | grep control | head -3
