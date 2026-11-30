#!/usr/bin/env bash
# Reuse the "after" fixture: while a mover loop acks (mv) every root record into
# handled/, resend one fire-and-forget id several times through real fm-send.
# Expect exactly one fire-and-forget record for that id across root+handled.
set -u
ROOT=$1 dir=$2
fb="$dir/fakebin"; home="$dir/home"; inbox="$dir/rhome/state/parent-route/rsm.inbox"
SEND_BIN="$ROOT/bin/fm-send.sh"
send() {
  env -u HERDR_ENV -u HERDR_SESSION -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HERDR_CLIENT_SESSION -u FM_HERDR_RUNTIME \
    -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u FM_SEND_REMOTE_BUDGET \
    PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$fb/fake-ssh" FM_REMOTE_CODE_ROOT="$ROOT" \
    FM_TEST_NO_HERDR_SOCK="$dir/no-herdr.sock" FM_TEST_HERDR_BIN="$fb/herdr" \
    "$SEND_BIN" "$@"
}
( while :; do for f in "$inbox"/*.msg; do [ -e "$f" ] && mv "$f" "$inbox/handled/" 2>/dev/null; done; done ) &
mover=$!
for i in 1 2 3 4 5; do
  send rsm --fire-and-forget 1111222233334444 'race body text' >/dev/null 2>"$dir/race-faf-$i.err"; echo "faf send $i rc=$?"
done
kill "$mover"; wait "$mover" 2>/dev/null
faf=0; for f in "$inbox"/*.msg "$inbox"/handled/*.msg; do
  [ -e "$f" ] || continue
  grep -q '^delivery=fire-and-forget$' "$f" && grep -q 'delivery=1111222233334444 race body text' "$f" && { faf=$((faf+1)); echo "  faf record: ${f#$inbox/}"; }
done
echo "fire-and-forget records for id 1111222233334444 across root+handled: $faf (want 1)"
echo "highest seq: $(ls "$inbox" "$inbox/handled" | grep -E '^[0-9]+\.msg$' | sort -n | tail -1)"
echo "leftover temp/lock files: $(find "$inbox" -maxdepth 1 \( -name '.dedup.*' -o -name '.staging.*' -o -name '.seq.lock*' \) | wc -l | tr -d ' ')"
