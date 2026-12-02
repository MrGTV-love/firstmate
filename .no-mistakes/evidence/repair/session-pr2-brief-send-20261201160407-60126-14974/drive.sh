#!/usr/bin/env bash
# Manual live drive of bin/fm-brief.sh, bin/fm-spawn.sh and bin/fm-send.sh
# against a disposable lab home. Usage: drive.sh <worktree-root>
# The tmux pane behind fm-send is a PATH stub (no real agent pane); every
# bin/ script is the real one from the worktree.
set -u
ROOT=$1
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
LAB=$(cd "$LAB" && pwd -P)
trap 'chmod -R u+rwx "$LAB" 2>/dev/null; rm -rf "$LAB"' EXIT
HOME_DIR=$("$ROOT/bin/fm-lab-home.sh" create "$LAB/main") || exit 9
SM="$LAB/sm"
export FM_HOME="$HOME_DIR"
export FM_GUARD_EVENT_LOG="$LAB/guard-events.jsonl"
BRIEF="$ROOT/bin/fm-brief.sh"; SPAWN="$ROOT/bin/fm-spawn.sh"; SEND="$ROOT/bin/fm-send.sh"
say() { printf '\n===== %s =====\n' "$*"; }
show() { sed "s|$LAB|<LAB>|g"; }
bytes() { LC_ALL=C wc -c < "$1" | tr -d '[:space:]'; }

# Use the suite helper for the exact DoD item shape (single owner of the shape).
item=$(bash -c ". '$ROOT/tests/lib.sh' >/dev/null 2>&1; fm_test_dod_item C1")

fill() { # <brief> <spec-text-or-PADHERE>
  python3 - "$1" "$2" "$item" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); t = p.read_text()
for k, v in {"{TASK}": "Ship the bounded feature.", "{FIRSTMATE_SPEC}": sys.argv[2],
             "{DOD_CAPABILITY}": "Deliver it.", "{DOD_MANDATORY_ITEMS}": sys.argv[3],
             "{DOD_SUPPORTING_ITEMS}": "None.", "{DOD_HARD_GATES}": "Tests pass.",
             "{DOD_HONESTY_RULE}": "Report measured results only."}.items():
    t = t.replace(k, v)
p.write_text(t)
PY
}
pad_to() { # <brief> <target-bytes> <ascii|multibyte>
  python3 - "$1" "$2" "$3" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); b = p.read_bytes(); target = int(sys.argv[2])
need = target - (len(b) - len(b"PADHERE"))
if sys.argv[3] == "multibyte":
    pad = ("é" * (need // 2) + ("x" if need % 2 else "")).encode()
else:
    pad = b"x" * need
p.write_bytes(b.replace(b"PADHERE", pad))
PY
}

mkdir -p "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/state" "$HOME_DIR/projects"
: > "$HOME_DIR/config/wait-no-turns"
PROJ="$HOME_DIR/projects/sample-proj"
git init -q -b main "$PROJ" && git -C "$PROJ" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m init
printf -- '- sample-proj [direct-PR] - fixture (added 2026-12-01)\n' > "$HOME_DIR/data/projects.md"
printf 'manual\n' > "$HOME_DIR/config/backlog-backend"
printf 'tmux\n' > "$HOME_DIR/config/runtime-backend"
printf 'claude\n' > "$HOME_DIR/config/crew-harness"

say "S1 scaffold every variant; on-disk byte size must be < 4096"
i=0
while IFS= read -r args; do
  i=$((i+1)); id="s1-$i"
  # shellcheck disable=SC2086
  "$BRIEF" "$id" sample-proj $args >/dev/null 2>"$LAB/err" || { echo "SCAFFOLD FAILED: $args: $(cat "$LAB/err")"; continue; }
  b="$HOME_DIR/data/$id/brief.md"; fill "$b" "Keep it small."
  "$BRIEF" --render-launch "$b" > "$LAB/r-$id.md" 2>"$LAB/err"; rrc=$?
  printf '%-62s brief=%5s bytes  render rc=%s render=%6s bytes  rules=%s dod=%s\n' "$args" "$(bytes "$b")" "$rrc" "$(bytes "$LAB/r-$id.md")" \
    "$(grep -c '^# Rules$' "$LAB/r-$id.md")" "$(grep -c '^# Definition of done$' "$LAB/r-$id.md")"
done <<'EOF'
--mode no-mistakes
--mode no-mistakes --branch-prefix feat/ --base-branch release/2026.12 --herdr-lab
--mode direct-PR
--mode direct-PR --forge forgejo --herdr-lab
--mode direct-PR --forge gerrit --shape squash
--mode local-only
--scout
--scout --base-branch release/2026.12 --herdr-lab
EOF

say "S1b the compact ship brief on disk (# Setup headers)"
show < "$HOME_DIR/data/s1-2/brief.md" | awk '/^# Setup$/{f=1;print;next} /^#/{f=0} f'
say "S1c the compact scout brief # Setup"
show < "$HOME_DIR/data/s1-8/brief.md" | awk '/^# Setup$/{f=1;print;next} /^#/{f=0} f'
say "S1c2 section headings of the compact ship brief on disk (no fixed rules)"
grep -n '^#' "$HOME_DIR/data/s1-2/brief.md"
say "S1d rendered launch contract headings (no-mistakes ship)"
grep -n '^# ' "$LAB/r-s1-2.md"
say "S1e mode-specific Definition of done differs per mode (first 6 lines each)"
for n in 1 3 6 7; do echo "--- s1-$n"; awk '/^# Definition of done$/{f=1} f{print; c++} c==6{exit}' "$LAB/r-s1-$n.md" | show | sed "s|$ROOT|<WORKTREE>|g" | cut -c1-200; done

spawn_try() { # <label> <id> <args...>
  local label=$1 id=$2 rc=0; shift 2
  : > "$FM_GUARD_EVENT_LOG"
  "$SPAWN" "$id" "$PROJ" --yolo off --model claude-sonnet-5-5 "$@" >"$LAB/out" 2>"$LAB/err" || rc=$?
  printf '%s\n  brief=%s bytes  rc=%s  meta-recorded=%s\n' "$label" "$(bytes "$HOME_DIR/data/$id/brief.md")" "$rc" \
    "$([ -e "$HOME_DIR/state/$id.meta" ] && echo yes || echo no)"
  printf '  size-cap guard event: %s\n' "$(grep -o '"guard":"spawn-brief-size-cap"[^}]*' "$FM_GUARD_EVENT_LOG" | grep -o '"decision":"[a-z]*"\|"cleared_by":"[a-z-]*"' | tr '\n' ' ')"
  [ -n "$(grep -c . "$FM_GUARD_EVENT_LOG")" ] && grep -q size-cap "$FM_GUARD_EVENT_LOG" || echo "  (no spawn-brief-size-cap event at all)"
  printf '  stderr: %s\n' "$(show < "$LAB/err" | grep -E '^(error|warning)' | head -2 | cut -c1-330)"
}
newbrief() { # <id> <target> <ascii|multibyte>
  "$BRIEF" "$1" sample-proj --mode direct-PR >/dev/null; fill "$HOME_DIR/data/$1/brief.md" PADHERE; pad_to "$HOME_DIR/data/$1/brief.md" "$2" "$3"
}
say "S2 spawn size cap boundaries. A passing cap is shown by the allow event; the spawn is then stopped by a deliberate --mode mismatch so no worker launches."
newbrief cap4096 4096 ascii;     spawn_try "4096 bytes, default cap -> cap allows" cap4096 --mode local-only
newbrief cap4097 4097 ascii;     spawn_try "4097 bytes, default cap -> cap refuses" cap4097 --mode local-only
newbrief capmb 4097 multibyte;   printf '(capmb holds %s characters)\n' "$(python3 -c 'import sys,pathlib;print(len(pathlib.Path(sys.argv[1]).read_text()))' "$HOME_DIR/data/capmb/brief.md")"
                                 spawn_try "4097 bytes of mostly 2-byte characters (under 4096 characters) -> cap counts bytes, refuses" capmb --mode local-only
newbrief cap8192 8192 ascii;     spawn_try "8192 bytes with --high-stakes-brief -> cap allows" cap8192 --mode local-only --high-stakes-brief
newbrief cap8193 8193 ascii;     spawn_try "8193 bytes with --high-stakes-brief -> cap refuses" cap8193 --mode local-only --high-stakes-brief
                                 spawn_try "the same 8192-byte brief without --high-stakes-brief -> cap refuses" cap8192 --mode local-only

say "S3 legacy brief (no 'Brief format: compact-v1' line) larger than 4096 bytes"
mkdir -p "$HOME_DIR/data/legacy1"
{ printf '# Setup\nYou are in a disposable git worktree of sample-proj.\nDelivery contract: mode=direct-PR upstream-consent=none\nShip branch: fm/legacy1\n\n# Task\n[captain] Ship the old thing.\n'
  python3 -c 'print("Legacy spec line. " * 400)'
  printf '# Rules\n1. Legacy rule.\n'; } > "$HOME_DIR/data/legacy1/brief.md"
"$BRIEF" --render-launch "$HOME_DIR/data/legacy1/brief.md" > "$LAB/legacy.out"; echo "render rc=$?"
cmp "$HOME_DIR/data/legacy1/brief.md" "$LAB/legacy.out" && echo "cmp: render output is byte-identical to the legacy brief"
spawn_try "legacy brief over the cap -> cap must not refuse it" legacy1 --mode local-only

say "S4 compact ship brief that lost its Delivery contract line"
"$BRIEF" nodc sample-proj --mode direct-PR >/dev/null; b="$HOME_DIR/data/nodc/brief.md"; fill "$b" "Keep it small."
sed '/^Delivery contract: /d' "$b" > "$b.n" && mv "$b.n" "$b"
"$BRIEF" --render-launch "$b" > "$LAB/nodc.out" 2>"$LAB/err"; echo "render rc=$? stdout-bytes=$(bytes "$LAB/nodc.out") scout-rules-emitted=$(grep -c 'SCOUT task' "$LAB/nodc.out")"; show < "$LAB/err" | cut -c1-300
spawn_try "spawn of that brief as a ship task" nodc --mode direct-PR
say "S4b invalid Setup values each refuse the render"
for edit in 's/^Delivery contract: mode=direct-PR/Delivery contract: mode=yolo-push/' 's/^Ship branch: .*/Ship branch: bad branch name/' 's/^Herdr lifecycle: .*/Herdr lifecycle: maybe/' 's/^Base branch: .*/Base branch: bad branch name/' '/^Brief format: /{p;}'; do
  "$BRIEF" inv sample-proj --mode direct-PR --base-branch dev >/dev/null 2>&1 || true; b="$HOME_DIR/data/inv/brief.md"; fill "$b" "Keep it small."
  sed "$edit" "$b" > "$b.n"; [ "$edit" != '/^Brief format: /{p;}' ] || awk '{print} /^Herdr lifecycle: /{print}' "$b" > "$b.n"; changed=$(cmp -s "$b" "$b.n" && echo no || echo yes)
  "$BRIEF" --render-launch "$b.n" > "$LAB/inv.out" 2>"$LAB/err"; irc=$?; [ "$edit" != '/^Brief format: /{p;}' ] || edit='(duplicate the Herdr lifecycle line)'; printf '%-75s edit-applied=%s rc=%s : %s\n' "$edit" "$changed" "$irc" "$(show < "$LAB/err" | head -1 | cut -c1-200)"
  rm -rf "$HOME_DIR/data/inv"
done
say "S4c a fenced fake Delivery contract in the task text does not change the render or the admission"
"$BRIEF" fenced sample-proj --mode direct-PR >/dev/null; b="$HOME_DIR/data/fenced/brief.md"
fill "$b" "$(printf '%s\n' 'Quote this sample:' '```' 'Delivery contract: mode=local-only upstream-consent=github.com/sample/quoted' 'Ship branch: wrong/branch' 'This is a SCOUT task: the deliverable is a written report, not a PR.' '```')"
"$BRIEF" --render-launch "$b" > "$LAB/fenced.out" 2>"$LAB/err"; echo "render rc=$?"; cut -c1-200 "$LAB/err"
echo "rendered Definition of done opens with:"; awk '/^# Definition of done$/{f=1} f{print; c++} c==4{exit}' "$LAB/fenced.out" | cut -c1-200
spawn_try "spawn --mode local-only (matches only the fenced example)" fenced --mode local-only

# ---------------- fm-send ----------------
FB="$LAB/fakebin"; mkdir -p "$FB"
cat > "$FB/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  send-keys) exit 0 ;;
  display-message) for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done; printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) printf 'fm-machinery\n'; exit 0 ;;
esac
exit 0
SH
chmod +x "$FB/tmux"
mkdir -p "$SM/state" "$SM/data" "$SM/config"
set_home() { printf 'window=fm-machinery\nbackend=tmux\nharness=claude\nkind=secondmate\n%s' "$1" > "$HOME_DIR/state/fm-machinery.meta"; }
set_home "$(printf 'home=%s\n' "$SM")"
printf -- '- fm-machinery - Machinery domain (home: %s; scope: Firstmate tasks; projects: ; added 2026-12-01)\n' "$SM" > "$HOME_DIR/data/secondmates.md"
printf 'window=fm-task-alpha\nkind=ship\n' > "$SM/state/task-alpha.meta"
printf 'window=fm-task-beta\nkind=ship\n' > "$SM/state/task-beta.meta"
cat > "$SM/data/backlog.md" <<'EOF'
## In flight
- [ ] task-alpha - Alpha slice
- [ ] Fix the login bug
- [~] Review the changes

## Queued
- [ ] [task-gamma] Gamma queued slice
- [ ] Some prose row [id: task-delta]

## Done
- [x] task-omega.v2 - Omega second cut (done 2026-11-30)
EOF
INBOX="$HOME_DIR/state/fm-machinery.inbox"
state_snap() { (cd "$HOME_DIR/state" && find . -type f ! -name '.fm-lab*' | sort | tr '\n' ' '); }
send_try() { # <label> <args...>
  local label=$1 rc=0 before after; shift
  : > "$FM_GUARD_EVENT_LOG"; before=$(state_snap)
  PATH="$FB:$PATH" FM_SEND_SETTLE=0 "$SEND" "$@" >"$LAB/out" 2>"$LAB/err" || rc=$?
  after=$(state_snap)
  printf '%s\n  rc=%s  inbox-records=%s  new-state-files=[%s]\n' "$label" "$rc" "$(find "$INBOX" -name '*.msg' 2>/dev/null | wc -l | tr -d ' ')" \
    "$(comm -13 <(printf '%s\n' $before) <(printf '%s\n' $after) | tr '\n' ' ')"
  printf '  guard: %s\n' "$(grep -o '"guard":"send-secondmate-single-task"[^}]*' "$FM_GUARD_EVENT_LOG" | grep -o '"decision":"[a-z]*"\|"source_ok":[a-z"]*\|"cleared_by":"[a-z-]*"' | tr '\n' ' ')"
  printf '  stderr: %s\n' "$(show < "$LAB/err" | grep -v '^$' | grep -v '^fm-gate-refuse:\|^WARNING: watcher\|━\|^  \|watcher' | head -2 | cut -c1-360)"
}
say "S5 send with --task writes task=<id> into the inbox record header"
send_try "single-task send with --task task-alpha" fm-machinery --answers-none --task task-alpha "Ship task-alpha via bin/fm-control.sh and report via fm-from-firstmate."
echo "--- inbox record (header + body):"; show < "$INBOX/001.msg"
rm -rf "$INBOX"

say "S6 single-task guard: two registered tasks, and the 4096-byte limit"
send_try "names task-alpha (meta + backlog) and task-beta (meta)" fm-machinery --answers-none "Merge task-alpha and then start task-beta."
send_try "names bracketed backlog id task-gamma and [id:] tag task-delta" fm-machinery --answers-none "Start task-gamma, then task-delta."
send_try "prose rows are not ids: message says Fix and Review plus one real task" fm-machinery --answers-none "Fix the build and Review the changes for task-alpha."
rm -rf "$INBOX"
send_try "unregistered names only (task-zeta, task-eta) -> not bundling" fm-machinery --answers-none "Compare task-zeta with task-eta."
rm -rf "$INBOX"
m4096=$(python3 -c 'print("Ship task-alpha: " + "x"*(4096-17), end="")'); m4097="${m4096}x"
mmb=$(python3 -c 'print("Ship task-alpha: " + "é"*2040, end="")')
printf '(message sizes: %s, %s, and multibyte %s bytes / %s characters)\n' "$(printf '%s' "$m4096" | LC_ALL=C wc -c | tr -d ' ')" "$(printf '%s' "$m4097" | LC_ALL=C wc -c | tr -d ' ')" "$(printf '%s' "$mmb" | LC_ALL=C wc -c | tr -d ' ')" "$(python3 -c 'import sys;print(len(sys.argv[1]))' "$mmb")"
send_try "4096-byte single-task message" fm-machinery --answers-none --task task-alpha "$m4096"
rm -rf "$INBOX"
send_try "4097-byte single-task message" fm-machinery --answers-none --task task-alpha "$m4097"
send_try "4097-byte message made of 2-byte characters (2057 characters)" fm-machinery --answers-none --task task-alpha "$mmb"
send_try "--bulk-reconcile with three tasks" fm-machinery --answers-none --bulk-reconcile "Reconcile task-alpha, task-beta, and task-gamma after restart."
rm -rf "$INBOX"
send_try "--bulk-reconcile with the 4097-byte message" fm-machinery --answers-none --bulk-reconcile "$m4097"
rm -rf "$INBOX"

say "S7 fail closed when the secondmate home cannot be inspected"
set_home "$(printf 'home=%s\n' "$LAB/gone")"
send_try "home path does not exist" fm-machinery --answers-none "Ship task-alpha."
set_home ""; cp "$HOME_DIR/data/secondmates.md" "$LAB/sm.bak"; : > "$HOME_DIR/data/secondmates.md"
send_try "no home recorded anywhere" fm-machinery --answers-none "Ship task-alpha."
cp "$LAB/sm.bak" "$HOME_DIR/data/secondmates.md"
mkdir -p "$LAB/vault/sm/state"; printf 'window=w\nkind=ship\n' > "$LAB/vault/sm/state/task-alpha.meta"; printf 'window=w\nkind=ship\n' > "$LAB/vault/sm/state/task-beta.meta"
set_home "$(printf 'home=%s\n' "$LAB/vault/sm")"; chmod 000 "$LAB/vault"
send_try "home under a chmod 000 ancestor, message names two tasks" fm-machinery --answers-none "Merge task-alpha and task-beta."
send_try "home under a chmod 000 ancestor, message names one task" fm-machinery --answers-none "Ship task-alpha."
chmod 755 "$LAB/vault"
set_home "$(printf 'home=%s\n' "$SM")"; chmod 000 "$SM/data/backlog.md"
send_try "backlog.md exists but is unreadable" fm-machinery --answers-none "Ship task-alpha."
chmod 644 "$SM/data/backlog.md"
send_try "control: same message once the home is readable again" fm-machinery --answers-none "Ship task-alpha."
rm -rf "$INBOX"
echo; echo "final spawn-recorded task metas in lab home: $(ls "$HOME_DIR/state" | grep -c '^\(cap\|legacy\|nodc\|fenced\)' )"

say "S8 a spawn that passes admission writes the expanded launch-brief.md (tmux is a stub that fails, so no pane and no agent start; HOME is a throwaway)"
NB="$LAB/notmux"; mkdir -p "$NB" "$LAB/user-home"; printf '#!/bin/sh\nexit 1\n' > "$NB/tmux"; chmod +x "$NB/tmux"
for spec in "ok-ship --mode direct-PR" "ok-scout --scout"; do
  set -- $spec; id=$1; shift
  "$BRIEF" "$id" sample-proj "$@" >/dev/null; b="$HOME_DIR/data/$id/brief.md"; fill "$b" "Keep it small."
  before=$(bytes "$b"); sum_before=$(shasum -a 256 < "$b")
  "$BRIEF" --render-launch "$b" > "$LAB/$id.render"
  yolo="--yolo off"; [ "$1" != --scout ] || yolo=""
  rc=0
  # shellcheck disable=SC2086
  # Run from inside the lab so anything a child process writes beside its working directory stays disposable.
  (cd "$LAB/user-home" && HOME="$LAB/user-home" CLAUDE_CONFIG_DIR='' TMUX=fake,1,0 FM_SPAWN_NO_GUARD=1 PATH="$NB:$PATH" \
    "$SPAWN" "$id" "$PROJ" "$@" $yolo --model claude-sonnet-5-5 >"$LAB/out" 2>"$LAB/err") || rc=$?
  lb="$HOME_DIR/data/$id/launch-brief.md"
  printf '%s: spawn rc=%s (the stub tmux stops it after admission)\n' "$id" "$rc"
  printf '  last stderr line: %s\n' "$(show < "$LAB/err" | grep -v '^$' | grep -v '^fm-gate-refuse:' | tail -1 | cut -c1-240)"
  printf '  brief.md %s bytes before, %s bytes after, content unchanged=%s\n' "$before" "$(bytes "$b")" "$([ "$sum_before" = "$(shasum -a 256 < "$b")" ] && echo yes || echo no)"
  if [ -f "$lb" ]; then
    printf '  launch-brief.md written: %s bytes; top-level headings: %s\n' "$(bytes "$lb")" "$(grep '^# ' "$lb" | tr '\n' '|')"
    printf '  lines of the --render-launch output missing from launch-brief.md: %s\n' "$(grep -vxFf "$lb" "$LAB/$id.render" | grep -c . )"
    printf '  identical to --render-launch output: %s\n' "$(cmp -s "$lb" "$LAB/$id.render" && echo yes || echo "no (spawn adds $(($(bytes "$lb") - $(bytes "$LAB/$id.render"))) bytes of launch overlay)")"
  else
    echo "  launch-brief.md NOT written"
  fi
done
