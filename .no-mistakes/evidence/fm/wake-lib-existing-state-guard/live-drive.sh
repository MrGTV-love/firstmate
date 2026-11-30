#!/usr/bin/env bash
# Live driver: real bin/fm-wake-lib.sh and bin/fm-home-summary-refresh.sh against disposable homes.
set -u
ROOT=$1
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-wake-guard-lab.XXXXXX")
trap 'rm -rf "$LAB"' EXIT
FAKEBIN="$LAB/fakebin"; mkdir -p "$FAKEBIN"; printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/tmux"; chmod +x "$FAKEBIN/tmux"
mkhome() { local h="$LAB/$1"; mkdir -p "$h"/{state,data,config,projects}; printf '## In flight\n\n## Queued\n\n## Done\n' > "$h/data/backlog.md"; echo "$h"; }
envfor() { local h=$1; echo env -u NO_MISTAKES_GATE PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" FM_CONFIG_OVERRIDE="$h/config" FM_PROJECTS_OVERRIDE="$h/projects" FM_HOME_SUMMARY_TIMEOUT=30; }
show() { if [ -e "$1" ]; then echo "  -> path EXISTS: $1 ($( [ -d "$1" ] && echo dir || echo non-dir))"; else echo "  -> path ABSENT: $1"; fi; }
src() { # $1 state dir, $2 guard value or "unset"
  if [ "$2" = unset ]; then env -u FM_WAKE_REQUIRE_EXISTING_STATE FM_ROOT_OVERRIDE="$ROOT" FM_HOME="${1%/*}" FM_STATE_OVERRIDE="$1" bash -c '. "$1" && declare -F fm_lock_try_acquire >/dev/null && echo "  sourced OK"' _ "$ROOT/bin/fm-wake-lib.sh"
  else FM_WAKE_REQUIRE_EXISTING_STATE=$2 FM_ROOT_OVERRIDE="$ROOT" FM_HOME="${1%/*}" FM_STATE_OVERRIDE="$1" bash -c '. "$1" && declare -F fm_lock_try_acquire >/dev/null && echo "  sourced OK"' _ "$ROOT/bin/fm-wake-lib.sh"; fi
  echo "  rc=$?"
}
echo "== S1 guard=1, sourced, missing home+state =="; src "$LAB/gone/state" 1; show "$LAB/gone/state"; show "$LAB/gone"
echo "== S2 guard=1, executed directly, missing state =="; FM_WAKE_REQUIRE_EXISTING_STATE=1 FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$LAB/gone2/state" bash "$ROOT/bin/fm-wake-lib.sh"; echo "  rc=$?"; show "$LAB/gone2/state"
echo "== S3 guard=1, state path is a regular file =="; printf 'file\n' > "$LAB/filestate"; src "$LAB/filestate" 1; show "$LAB/filestate"; echo "  content: $(cat "$LAB/filestate")"
echo "== S4 guard unset (default), missing state =="; src "$LAB/u/state" unset; show "$LAB/u/state"
echo "== S5 guard=0, missing state =="; src "$LAB/z/state" 0; show "$LAB/z/state"
echo "== S6 guard=1, existing state (legit caller) =="; H=$(mkhome legit); src "$H/state" 1
echo "== S7 transitive child inherits exported guard =="; FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$LAB/tgone/state" bash -c 'export FM_WAKE_REQUIRE_EXISTING_STATE=1; bash -c ". \"\$1\" && echo grandchild-sourced-OK" _ "$1"; echo "  grandchild rc=$?"' _ "$ROOT/bin/fm-wake-lib.sh"; show "$LAB/tgone/state"
echo "== S8 refresh --_worker on removed home =="; H=$(mkhome wgone); rm -rf "$H"; $(envfor "$H") "$ROOT/bin/fm-home-summary-refresh.sh" --_worker; echo "  rc=$?"; show "$H/state"; show "$H"
echo "== S9 refresh --_release-lock / --_log-failure / --_note-failure on removed state =="; H=$(mkhome mgone); rm -rf "$H/state"
for m in --_release-lock --_log-failure --_note-failure; do $(envfor "$H") "$ROOT/bin/fm-home-summary-refresh.sh" $m </dev/null; echo "  $m rc=$?"; show "$H/state"; done
echo "== S10 refresh --detach on removed state (wait for detached worker) =="; H=$(mkhome dgone); rm -rf "$H/state"
$(envfor "$H") "$ROOT/bin/fm-home-summary-refresh.sh" --detach; echo "  foreground rc=$?"
for i in $(seq 1 40); do sleep 0.25; done; show "$H/state"
echo "== S11 refresh foreground (default) on live home still publishes =="; H=$(mkhome live)
$(envfor "$H") FM_HOME_SUMMARY_IF_IDLE=0 "$ROOT/bin/fm-home-summary-refresh.sh"; echo "  rc=$?"; ls -1 "$H/state" | sed 's/^/  state: /'
jq -c '{generated, keys: (keys|length)}' "$H/state/home-summary.json" | sed 's/^/  ledger: /'
echo "== S12 refresh --detach on live home publishes =="; H=$(mkhome dlive)
$(envfor "$H") "$ROOT/bin/fm-home-summary-refresh.sh" --detach; echo "  foreground rc=$?"
for i in $(seq 1 80); do [ -s "$H/state/home-summary.json" ] && [ ! -e "$H/state/.home-summary-refresh.lock" ] && break; sleep 0.25; done
[ -s "$H/state/home-summary.json" ] && echo "  detached worker published ledger" || echo "  NO LEDGER"
