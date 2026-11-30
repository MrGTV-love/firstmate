#!/usr/bin/env bash
# Live drive of bin/fm-copy-sweep.sh --apply against a disposable scratch world:
# a scratch Firstmate home (a secondmate lane whose root Main is a scratch home),
# a scratch Treehouse root with one pool slot (a real git clone with a local bare
# origin), and real nested `git worktree add` copies. Real git, lsof, du, uptime.
# Time advances only through FM_COPY_SWEEP_NOW. Nothing outside $S is touched.
set -u
REPO=${1:?repo}; HOMEMODE=${2:-lane}  # lane: secondmate lane with a root Main parent; root: the home is itself root Main
S=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-copy-sweep.XXXXXX")
S=$(cd "$S" && pwd -P)
trap 'rm -rf "$S"' EXIT
export GIT_AUTHOR_NAME=live GIT_AUTHOR_EMAIL=live@example.invalid GIT_COMMITTER_NAME=live GIT_COMMITTER_EMAIL=live@example.invalid
HOMED=$S/lane; MAIN=$S/main; TH=$S/th; SLOT=$TH/pool1/1/repo
mkdir -p "$HOMED/state" "$HOMED/data" "$HOMED/config" "$MAIN/state" "$TH/pool1/1" "$S/fakehome"
if [ "$HOMEMODE" = root ]; then MAIN=$HOMED; else printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$MAIN" > "$HOMED/.fm-secondmate-parent"; fi
printf 'home mode: %s (escalations expected in %s/state/.wake-queue)\n' "$HOMEMODE" "$MAIN"
git init -q --bare "$S/origin.git"; git -C "$S/origin.git" symbolic-ref HEAD refs/heads/main
git init -q -b main "$SLOT"; printf 'readme\n' > "$SLOT/README.md"; printf '.claude/\n' > "$SLOT/.gitignore"
git -C "$SLOT" add -A; git -C "$SLOT" commit -qm base; git -C "$SLOT" remote add origin "$S/origin.git"; git -C "$SLOT" push -q origin main; git -C "$SLOT" fetch -q origin
printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$SLOT" > "$TH/pool1/treehouse-state.json"
add_copy() { local c=$SLOT/.claude/worktrees/$1; git -C "$SLOT" worktree add -q -b "fm/$1" "$c"; printf '%s\n' "$1" > "$c/$1.txt"; git -C "$c" add "$1.txt"; git -C "$c" commit -qm "$1"; git -C "$c" push -q origin "fm/$1"; }
printf "code under test: %s (%s)\n" "$REPO" "$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || cat "$REPO/.commit")"
add_copy reap; add_copy dirty
DIRTY=$SLOT/.claude/worktrees/dirty; REAP=$SLOT/.claude/worktrees/reap
printf 'not landed\n' >> "$DIRTY/README.md"
NOW=$(date +%s)
sweep() {  # <now> [args]
  local now=$1; shift
  env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u NO_MISTAKES_GATE \
    HOME="$S/fakehome" FM_HOME="$HOMED" FM_COPY_SWEEP_TREEHOUSE_ROOT="$TH" FM_COPY_SWEEP_NOW="$now" \
    "$REPO/bin/fm-copy-sweep.sh" "$@"
}
rec() { find "$HOMED/state/reap-retention/copy-sweep" -type f 2>/dev/null | head -1; }
field() { sed -n "s/^$1=//p" "$(rec)" 2>/dev/null | head -1; }
esc() { grep -c 'reap-retention:' "$MAIN/state/.wake-queue" 2>/dev/null || printf 0; }
say() { printf '\n### %s\n' "$*"; }
cls() { printf '%s\n' "$OUT" | awk -F '\t' -v p="$1" '$3 == p { print $1 }' | head -1; }
run() { local now=$1; shift; RC=0; OUT=$(sweep "$now" "$@" 2>&1) || RC=$?; }

say "1. first --apply: the clean landed copy is reaped, the dirty copy is held and its episode starts"
run "$NOW" --apply
printf 'rc=%s reap-class=%s dirty-class=%s\n' "$RC" "$(cls "$REAP")" "$(cls "$DIRTY")"
printf 'sweep line for the reap copy: %s\n' "$(printf '%s\n' "$OUT" | grep -F "$REAP" | head -2 | tr '\n' ' ')"
printf 'reap copy on disk: %s\n' "$([ -e "$REAP" ] && echo yes || echo no)"
printf 'dirty episode: attempts=%s first_refused_at=%s reason=%s\n' "$(field attempts)" "$(field first_refused_at)" "$(field reason)"

say "2. hourly retries on the same failed proof: count grows, no escalation yet"
t=$NOW
for i in 2 3 4 5; do t=$((t + 3600)); run "$t" --apply; printf 'tick %s (+%sh): rc=%s attempts=%s escalations=%s class=%s\n' "$i" "$(( (t-NOW)/3600 ))" "$RC" "$(field attempts)" "$(esc)" "$(cls "$DIRTY")"; done

say "3. hourly retries until the bound (24 attempts or 24 h after the first refusal)"
while [ "$(esc)" = 0 ] && [ "$t" -lt $((NOW + 40*3600)) ]; do t=$((t + 3600)); run "$t" --apply; done
printf 'stopped at +%sh: rc=%s attempts=%s escalations=%s class=%s\n' "$(( (t-NOW)/3600 ))" "$RC" "$(field attempts)" "$(esc)" "$(cls "$DIRTY")"
say "root Main wake-queue (the one escalation):"
cat "$MAIN/state/.wake-queue"
say "lane wake-queue lines naming reap-retention (0 expected in lane mode):"
[ "$HOMEMODE" = root ] && echo "(root mode: lane is root Main)" || grep -c 'reap-retention:' "$HOMED/state/.wake-queue" 2>/dev/null || echo 0

say "4. ten more hourly --apply runs on unchanged inputs: no retry, no second escalation"
before=$(field attempts)
for i in 1 2 3 4 5 6 7 8 9 10; do t=$((t + 3600)); run "$t" --apply; done
printf 'after 10 more ticks: attempts=%s (was %s) escalations=%s class=%s dirty on disk=%s\n' "$(field attempts)" "$before" "$(esc)" "$(cls "$DIRTY")" "$([ -e "$DIRTY" ] && echo yes || echo no)"
printf 'line for the copy: %s\n' "$(printf '%s\n' "$OUT" | grep -F "$DIRTY" | head -1)"

say "5. a changed input restarts the count (copy still dirty, so still held)"
printf 'changed again\n' >> "$DIRTY/README.md"
t=$((t + 3600)); run "$t" --apply
printf 'rc=%s attempts=%s escalations=%s class=%s dirty on disk=%s\n' "$RC" "$(field attempts)" "$(esc)" "$(cls "$DIRTY")" "$([ -e "$DIRTY" ] && echo yes || echo no)"

say "6. the owner clears the failed proof: the copy is now proven and reaped"
git -C "$DIRTY" checkout -q -- README.md
t=$((t + 3600)); run "$t" --apply
printf 'rc=%s class=%s dirty on disk=%s\n' "$RC" "$(cls "$DIRTY")" "$([ -e "$DIRTY" ] && echo yes || echo no)"
