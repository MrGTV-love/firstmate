#!/usr/bin/env bash
# Live drive of bin/fm-merge-prune.sh (watcher `sweep` entry and `run`) with the
# REAL bin/fm-teardown.sh against a scratch pool, lane home and root Main home.
# Usage: live-merge-prune.sh <fixture-repo> [<code-under-test-repo>] [max-ticks]
# Fixtures come from <fixture-repo>'s suite; the scripts run from <code-under-test-repo>.
set -u
REPO=${1:?fixture repo}; CODE=${2:-$1}; MAXT=${3:-40}
. "$(dirname "$0")/live-merge-prune-world.sh"
ROOT=$CODE BIN_DIR=$CODE/bin
trap 'cleanup_workers; rm -rf "$TMP_ROOT"' EXIT
say() { printf '\n### %s\n' "$*"; }
esc() { grep -c 'reap-retention:' "$W/main/state/.wake-queue" 2>/dev/null || printf 0; }
lane_wakes() { grep -c 'merge-prune:t1' "$STATE/.wake-queue" 2>/dev/null || printf 0; }
rrec() { find "$STATE/reap-retention/merge-prune" -type f 2>/dev/null | head -1; }
rfield() { local r; r=$(rrec); [ -n "$r" ] && sed -n "s/^$1=//p" "$r" | head -1; }
tcalls() { wc -l < "$W/stub.log" | tr -d ' '; }

make_e2e_world
mkdir -p "$W/main/state"
printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$W/main" > "$HOME_DIR/.fm-secondmate-parent"
printf 'local edit nobody landed\n' >> "$COPY/README.md"
printf 'code under test: %s (HEAD %s)\n' "$CODE" "$(git -C "$CODE" rev-parse --short HEAD 2>/dev/null || cat "$CODE/.commit" 2>/dev/null)"

say "1. merge verified: arm, first attempt; the real teardown refuses the dirty copy"
prune_real arm t1 >/dev/null 2>&1; rc=0; prune_real run t1 --now >/dev/null 2>&1 || rc=$?
printf 'rc=%s state=%s attempts=%s next_at-now=%ss teardown-calls=%s lane-wakes=%s root-escalations=%s\n' "$rc" "$(rec_field t1 state)" "$(rec_field t1 attempts)" "$(( $(rec_field t1 next_at) - $(date +%s) ))" "$(tcalls)" "$(lane_wakes)" "$(esc)"
printf 'reason: %s\n' "$(rec_field t1 reason)"

say "2. watcher sweeps each time the retry is due (next_at forced to 0 = due)"
tick=1
while [ "$(esc)" = 0 ] && [ "$tick" -lt "$MAXT" ]; do
  tick=$((tick + 1)); set_rec t1 next_at 0; rc=0; prune_real sweep >/dev/null 2>&1 || rc=$?
  printf 'tick %2s: rc=%s state=%s prune-attempts=%s retention-attempts=%s teardown-calls=%s root-escalations=%s\n' "$tick" "$rc" "$(rec_field t1 state)" "$(rec_field t1 attempts)" "$(rfield attempts)" "$(tcalls)" "$(esc)"
done
say "root Main wake-queue after the bound:"
cat "$W/main/state/.wake-queue" 2>/dev/null || echo '(none)'

say "3. five more due sweeps on unchanged inputs: no teardown retry, no second escalation"
before=$(tcalls)
for i in 1 2 3 4 5; do set_rec t1 next_at 0; prune_real sweep >/dev/null 2>&1; done
printf 'teardown-calls %s -> %s, root-escalations=%s, copy on disk=%s\n' "$before" "$(tcalls)" "$(esc)" "$([ -e "$COPY" ] && echo yes || echo no)"

say "4. a changed input (another local edit) restarts the count"
printf 'second edit\n' >> "$COPY/README.md"
set_rec t1 next_at 0; rc=0; prune_real sweep >/dev/null 2>&1 || rc=$?
printf 'rc=%s retention-attempts=%s teardown-calls=%s root-escalations=%s copy on disk=%s\n' "$rc" "$(rfield attempts)" "$(tcalls)" "$(esc)" "$([ -e "$COPY" ] && echo yes || echo no)"

say "5. age bound: the episode's first refusal is now 24 h old (record rewound by 86400 s)"
r=$(rrec)
if [ -n "$r" ]; then
  fr=$(rfield first_refused_at); sed "s/^first_refused_at=.*/first_refused_at=$((fr - 86400))/" "$r" > "$W/ep" && mv "$W/ep" "$r"
  set_rec t1 next_at 0; rc=0; prune_real sweep >/dev/null 2>&1 || rc=$?
  printf 'rc=%s retention-attempts=%s root-escalations=%s\n' "$rc" "$(rfield attempts)" "$(esc)"
  tail -1 "$W/main/state/.wake-queue" 2>/dev/null
fi

say "6. the owner clears the failed proof and asks for a retry: the proven copy is reaped by the real teardown"
git -C "$COPY" checkout -q -- README.md
rc=0; prune_real run t1 --now >/dev/null 2>&1 || rc=$?
printf 'rc=%s copy on disk=%s prune record=%s task record=%s\n' "$rc" "$([ -e "$COPY" ] && echo yes || echo no)" "$([ -e "$STATE/t1.merge-prune" ] && echo yes || echo no)" "$([ -e "$STATE/t1.meta" ] && echo yes || echo no)"
say "treehouse calls (no force flags):"; cat "$W/th.log"
say "merge-prune.log"; cat "$DATA/t1/merge-prune.log"
