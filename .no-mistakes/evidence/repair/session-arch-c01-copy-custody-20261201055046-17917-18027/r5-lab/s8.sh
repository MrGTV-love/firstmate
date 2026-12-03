set -u
. "$1/reenter.sh"
N="$(metaget nest worktree)"
# Variant: the recorded branch is landed, but the copy's HEAD is detached with one more, unlanded commit.
( cd "$N" && git checkout -q fm/nest-v2 && git push -qf origin fm/nest-v2:main && git fetch -q origin && git -C "$PROJ" merge -q --ff-only origin/main && git checkout -q --detach && echo more > more.txt && git add more.txt && git commit -qm "detached later work" )
H=$(git -C "$N" rev-parse HEAD)
echo "branch fm/nest-v2=$(git -C "$N" rev-parse --short fm/nest-v2) origin/main=$(git -C "$N" rev-parse --short origin/main) detached HEAD=$(git -C "$N" rev-parse --short HEAD)"
echo "HEAD on origin/main? $(git -C "$N" merge-base --is-ancestor $H origin/main && echo yes || echo NO)"
echo "refs containing HEAD: $(git -C "$PROJ" for-each-ref --contains $H --format='%(refname)' | grep . || echo none)"
echo "## teardown nest (detached unlanded commit; must refuse)"
"$ROOT/bin/fm-teardown.sh" nest > /tmp/r5-td4.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r5-td4.log | tail -9
echo "nest record present? $(ls "$FM_HOME/state/nest.meta" 2>/dev/null || echo NO-RETIRED)"
echo "nest copy present? $(ls -d "$N" 2>/dev/null || echo gone)"; echo "pool: $(poolstate | tr '\n' ' ')"
echo "refs containing HEAD after: $(git -C "$PROJ" for-each-ref --contains $H --format='%(refname)' | grep . || echo none)"
