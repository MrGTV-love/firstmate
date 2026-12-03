set -u
. "$1/reenter.sh"
S=$(ls "$TREEHOUSE_ROOT"/.treehouse/*/treehouse-state.json); cp "$S" /tmp/r5-state.good
try() { mkbrief "$1" ; spawn "$1" 2>&1 | grep -v '^●' | tail -4; echo "spawn rc=${PIPESTATUS[0]}"; }
echo "## A1 truncated JSON state"; head -c 40 /tmp/r5-state.good > "$S"; try a1; echo "state now: $(head -c 60 "$S" | tr '\n' ' ')"
echo "meta a1 present? $(ls "$FM_HOME/state/a1.meta" 2>/dev/null || echo no)"
cp /tmp/r5-state.good "$S"
echo "## A2 state file replaced by a symlink"; mv "$S" "$S.real"; ln -s "$S.real" "$S"; try a2; ls -l "$S" | cut -c1-12; rm "$S"; mv "$S.real" "$S"
echo "## A3 lease_holder with wrong type"; jq '.worktrees[0].lease_holder=123' /tmp/r5-state.good > "$S"; try a3; cp /tmp/r5-state.good "$S"
echo "## A4 control: restored good state spawns"; try a4; poolstate
echo "validate-pool-state on corrupt:"; head -c 40 /tmp/r5-state.good > "$S"; custody validate-pool-state --help | head -3
