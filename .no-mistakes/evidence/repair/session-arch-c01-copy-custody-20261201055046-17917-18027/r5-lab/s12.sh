set -u
. "$1/reenter.sh"
echo $$ > "$FM_HOME/state/.lock"
W=$(ls -d "$TREEHOUSE_ROOT"/.treehouse/*/2/proj)
echo "## approved id is the slot name (2). classify:"; custody classify-pool --home "$FM_HOME" | cut -c1-200
ret() { custody return-orphan-slot --home "$FM_HOME" --slot "$W" --approved-id "$1" 2>&1 | head -4; echo "rc=${PIPESTATUS[0]}"; }
echo "## wrong approved id"; ret 1
echo "## dirty orphan"; echo x >> "$W/README.md"; ret 2; git -C "$W" checkout -q README.md
echo "## primary lock absent"; mv "$FM_HOME/state/.lock" /tmp/r5-lock; ret 2; mv /tmp/r5-lock "$FM_HOME/state/.lock"
echo "pool: $(poolstate | tr '\n' ' ')"
echo "## exact id, clean, primary"; ret 2; echo "pool: $(poolstate | tr '\n' ' ')"
echo "## HELD slot 1 (preserved prior copy) cannot be returned as orphan"; W=$(ls -d "$TREEHOUSE_ROOT"/.treehouse/*/1/proj); ret 1
