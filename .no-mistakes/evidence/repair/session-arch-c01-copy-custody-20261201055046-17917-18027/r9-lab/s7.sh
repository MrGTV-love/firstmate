set -u
. "$1/lab.sh"
trap 'lab_down; echo "lab removed"' EXIT
echo "## HEAD $(git -C "$ROOT" rev-parse --short HEAD)"
echo "## compat: the retained libraries load and the shared pool-slot predicate resolves"
bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-task-copy-compat-lib.sh"; . "$1/bin/fm-slot-provision-lib.sh"; . "$1/bin/fm-teardown-nested-lib.sh"; type fm_treehouse_pool_slot | head -1; echo "libs sourced rc=$?"' _ "$ROOT" 2>&1 | tail -3
python3 "$ROOT/bin/fm-slot-manifest-retire.py" --help 2>&1 | head -3
echo "## sweep-nested honors a copy-sweep retained record"
N="$PROJ/.claude/worktrees/stray"; mkdir -p "$PROJ/.claude/worktrees"
git -C "$PROJ" worktree add -q --detach "$N" HEAD
echo "-- before receipt: report"; custody sweep-nested --home "$FM_HOME" --mode report 2>&1 | cut -c1-240
R="$FM_HOME/data/copy-sweep/retained"; mkdir -p "$R"; H=$(printf '%s' "$(cd "$N" && pwd -P)" | shasum -a 256 | cut -d' ' -f1)
printf 'v1\nretained\ncopy-sweep\ncopy=%s\n' "$(cd "$N" && pwd -P)" > "$R/$H"
echo "-- with receipt: apply"; custody sweep-nested --home "$FM_HOME" --mode apply 2>&1 | cut -c1-240; echo "copy still present: $([ -d "$N" ] && echo yes || echo NO)"
