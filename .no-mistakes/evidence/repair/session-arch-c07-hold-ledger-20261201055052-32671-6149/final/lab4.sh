R=/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WQD8Q81NNQTKGR12MCM4E5
BASE=/tmp/nmx/base/bin/fm-captain-hold.sh
eval "$($R/bin/fm-lab-home.sh env 2>/dev/null)"; H=$FM_HOME; export FM_HOME; cd $H
printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\narchive = "data/done-archive.md"\n' > .tasks.toml
printf '## In flight\n\n## Queued\n\n## Done\n' > data/backlog.md
run(){ echo "\$ ${*//$R\//}"; "$@"; echo "  [exit $?]"; }
echo "== upgrade: state written by BASE (e7d7dbe39) script, read/driven by TARGET =="
export FM_ROOT_OVERRIDE=/tmp/nmx/base
run $BASE hold leg-open --title "Legacy open" --reason $'Ship v1?\nsecond line' --boundary irreversible --if-no Pause
run $BASE hold leg-ans --title "Legacy answered" --reason "Ans?" --boundary spend --if-no x
printf 'ship it\n' > d; run $BASE answer leg-ans --decision-file d
run $BASE hold leg-rel --title "Legacy released" --reason "Rel?" --boundary spend --if-no x
run $BASE answer leg-rel --decision-file d --release
ls data | tr '\n' ' '; echo; ls data/hold-ledger.json 2>&1 | tail -1
unset FM_ROOT_OVERRIDE
CH=$R/bin/fm-captain-hold.sh
run $CH open leg-open --identity
run $CH open leg-ans
run $CH open leg-rel
$CH query --view holds | jq -c '.holds[]|{task_id,active,reason,resolutions:(.resolutions|length)}'
echo "ledger present after read-only queries? $(test -e data/hold-ledger.json && echo yes || echo no)"
run $CH answer leg-open --decision-file d
run $CH open leg-open
echo "-- legacy answered row is attestable via origin"
printf 'project=%s\nkind=scout\n' "$H" > state/scout-L.meta
run $CH verify scout-L
echo "-- base script still reading target-written state is not required; target legacy-reasons filter decodes fm-hold-v1:"
enc="fm-hold-v1:$(printf 'Old (q)\nline2' | base64)"
printf -- "- [ ] lq - Legacy (kind: captain) (since 2026-01-01) (hold: %s) (hold-kind: captain)\n" "$enc" > q; sed -i '' "/^## Queued/r q" data/backlog.md
echo '$ fm-tasks-axi.sh show lq'; $R/bin/fm-tasks-axi.sh show lq | grep hold_reason
$R/bin/fm-lab-home.sh teardown "$H" >/dev/null 2>&1; rm -rf "$H"
