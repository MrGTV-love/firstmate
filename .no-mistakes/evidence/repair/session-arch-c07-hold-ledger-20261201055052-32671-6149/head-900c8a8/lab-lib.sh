# shared helpers: disposable lab home, real bin/fm-captain-hold.sh, real tasks-axi
R=/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WQD8Q81NNQTKGR12MCM4E5
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
eval "$($R/bin/fm-lab-home.sh env 2>/dev/null)"
H=$FM_HOME
trap '$R/bin/fm-lab-home.sh teardown "$H" >/dev/null 2>&1; rm -rf "$H"' EXIT
cd "$H"
printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\narchive = "data/done-archive.md"\n' > .tasks.toml
printf '## In flight\n\n## Queued\n\n## Done\n' > data/backlog.md
CH=$R/bin/fm-captain-hold.sh
L=data/hold-ledger.json
run(){ local s="$*"; echo "\$ ${s//$R\//}"; "$@" 2>&1; echo "  [exit $?]"; }
ch(){ run $CH "$@"; }
hold(){ ch hold "$1" --title "T $1" --reason "${2:-q-$1?}" --boundary spend --if-no "wait" "${@:3}"; }
ax(){ tasks-axi "$@" --file data/backlog.md; }
