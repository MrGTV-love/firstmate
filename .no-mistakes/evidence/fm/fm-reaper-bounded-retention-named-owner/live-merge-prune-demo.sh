#!/usr/bin/env bash
# Hand-driven live demo of bin/fm-merge-prune.sh bounded retention.
# Runs the real merge-prune and real retention library against a throwaway
# FM_HOME, Treehouse root and git origin built under mktemp -d. Only the
# destructive/backend edges are replaced: teardown prints the real teardown's
# "parked: paused" refusal text, and tmux/herdr/treehouse/control are inert.
# Usage: live-merge-prune-demo.sh <repo-root>
set -u
REPO=$1
BIN="$REPO/bin"
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-mp-live.XXXXXX")
trap 'rm -rf "$W"' EXIT
HOME_DIR="$W/home" STATE="$W/home/state" DATA="$W/home/data" POOL="$W/th" MAIN="$W/main"
COPY="$POOL/pool1/1/repo"
mkdir -p "$STATE" "$DATA" "$HOME_DIR/config" "$POOL/pool1/1" "$W/bin" "$W/fakehome" "$MAIN/state"
printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$MAIN" > "$HOME_DIR/.fm-secondmate-parent"
printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$HOME_DIR/.tasks.toml"

git init -q --bare "$W/origin.git"; git -C "$W/origin.git" symbolic-ref HEAD refs/heads/main
git clone -q "$W/origin.git" "$W/seed" 2>/dev/null; git -C "$W/seed" checkout -q -b main
printf 'readme\n' > "$W/seed/README.md"; git -C "$W/seed" add -A; git -C "$W/seed" commit -q -m base; git -C "$W/seed" push -q origin main
git clone -q "$W/origin.git" "$W/project" 2>/dev/null
git -C "$W/project" worktree add -q -b fm/t1 "$COPY" origin/main
printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"t1"}]}\n' "$COPY" > "$POOL/pool1/treehouse-state.json"
printf 'work\n' > "$COPY/work.txt"; git -C "$COPY" add work.txt; git -C "$COPY" commit -q -m "task work"; git -C "$COPY" push -q origin fm/t1
sq=$(git -C "$COPY" commit-tree 'HEAD^{tree}' -p "$(git -C "$COPY" rev-parse origin/main)" -m "task work (#7)")
git -C "$COPY" push -q origin "$sq:refs/heads/main"; git -C "$COPY" fetch -q origin

# Inert edges: no live backend, no real removal.
for b in tmux herdr treehouse; do printf '#!/usr/bin/env bash\necho "%s $*" >> %q\nexit 1\n' "$b" "$W/inert.log" > "$W/bin/$b"; done
printf '#!/usr/bin/env bash\nexit 0\n' > "$W/bin/control-stub"
cat > "$W/bin/teardown-stub" <<SH
#!/usr/bin/env bash
echo "teardown \$*" >> "$W/teardown.log"
echo "REFUSED: automatic reap ineligible: parked: paused: owner paused the task" >&2
exit 1
SH
chmod +x "$W"/bin/*

OLD=$(( $(date +%s) - 7200 ))
printf '%s\n' "window=w:t1" "kind=ship" "harness=claude" "backend=tmux" "worktree=$COPY" "project=$W/project" "pr=https://github.com/acme/widget/pull/7" > "$STATE/t1.meta"
printf 'done [at=%s]: PR 7 checks green\n' "$OLD" > "$STATE/t1.status"
printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\nacme/widget\n7\n' > "$STATE/t1.pr-poll-merge-notified"; chmod 0600 "$STATE/t1.pr-poll-merge-notified"
touch -t "$(date -r "$OLD" +%Y%m%d%H%M.%S)" "$STATE/t1.pr-poll-merge-notified"

mp() {
  HOME="$W/fakehome" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    TREEHOUSE_ROOT="$POOL" PATH="$W/bin:$PATH" FM_MERGE_PRUNE_EXIT_WAIT=0 \
    FM_MERGE_PRUNE_TEARDOWN_BIN="$W/bin/teardown-stub" FM_MERGE_PRUNE_CONTROL_BIN="$W/bin/control-stub" \
    "$BIN/fm-merge-prune.sh" "$@"
}
field() { sed -n "s/^$1=//p" "$STATE/t1.merge-prune" | sed -n 1p; }
setf() { sed "s/^$1=.*/$1=$2/" "$STATE/t1.merge-prune" > "$STATE/.r" && mv -f "$STATE/.r" "$STATE/t1.merge-prune"; }
esc() { grep -c 'reap-retention:' "$MAIN/state/.wake-queue" 2>/dev/null || echo 0; }
tdc() { wc -l < "$W/teardown.log" 2>/dev/null | tr -d ' ' || echo 0; }

echo "== Scenario A: same parked/paused refusal, scheduled retries until the bound"
mp arm t1; echo "arm rc=$? record_state=$(field state)"
: > "$W/teardown.log"
for i in $(seq 1 27); do
  setf next_at 0
  mp run t1 >/dev/null 2>&1; rc=$?
  printf 'run %2d rc=%s state=%s attempts=%s teardown_calls=%s root_escalations=%s\n' "$i" "$rc" "$(field state)" "$(field attempts)" "$(tdc)" "$(esc)"
done
echo "-- root Main wake-queue escalation entry:"
grep 'reap-retention:' "$MAIN/state/.wake-queue" | cut -f4- | sed 's/^/   /'
echo "-- copy still present: $([ -d "$COPY" ] && echo yes || echo NO)"
echo "-- inert backend calls (should be none): $(cat "$W/inert.log" 2>/dev/null | wc -l | tr -d ' ')"

echo "== Scenario B: a changed input restarts the count"
before=$(tdc)
printf 'changed\n' >> "$COPY/README.md"
setf next_at 0
mp run t1 >/dev/null 2>&1; rc=$?
printf 'after change: rc=%s state=%s attempts=%s teardown_calls %s->%s root_escalations=%s copy_present=%s\n' "$rc" "$(field state)" "$(field attempts)" "$before" "$(tdc)" "$(esc)" "$([ -d "$COPY" ] && echo yes || echo NO)"

legacy() {  # <label> <log-mode: old-history|no-history>
  echo "== Scenario C ($1): legacy incident record state=retained attempts=12 wake_sent=1, no retention clock"
  rm -rf "$STATE/reap-retention" "$MAIN/state" 2>/dev/null; mkdir -p "$MAIN/state"
  git -C "$COPY" checkout -q -- README.md
  setf attempts 12; setf state retained; setf wake_sent 1
  grep -q '^retention_clock=' "$STATE/t1.merge-prune" && setf retention_clock 0
  setf reason 'REFUSED: automatic reap ineligible: parked: paused'
  setf next_at $(( $(date +%s) + 21600 ))
  rm -f "$DATA/t1/merge-prune.log"
  if [ "$2" = old-history ]; then
    # Shape of the reported incident: hourly retained retries for three days.
    t0=$(( $(date +%s) - 3*86400 ))
    for k in $(seq 0 11); do
      printf '%s retained REFUSED: automatic reap ineligible: parked: paused (attempt %s)\n' "$(date -u -r $(( t0 + k*3600 )) +%Y-%m-%dT%H:%M:%SZ)" "$((k+1))"
    done > "$DATA/t1/merge-prune.log"
    echo "-- merge-prune.log first line: $(head -1 "$DATA/t1/merge-prune.log")"
  else
    echo "-- merge-prune.log: absent (no refusal history)"
  fi
  echo "-- record before:"; grep -E '^(state|attempts|wake_sent|retention_clock|reason)=' "$STATE/t1.merge-prune" | sed 's/^/   /'
  before=$(tdc)
  for tick in 1 2 3; do
    mp sweep >/dev/null 2>&1; rc=$?
    printf 'sweep tick %s rc=%s state=%s root_escalations=%s teardown_calls_added=%s\n' "$tick" "$rc" "$(field state)" "$(esc)" "$(( $(tdc) - before ))"
  done
  echo "-- root Main wake-queue escalation entry:"
  grep 'reap-retention:' "$MAIN/state/.wake-queue" 2>/dev/null | cut -f4- | sed 's/^/   /'
  echo "-- copy still present: $([ -d "$COPY" ] && echo yes || echo NO)"
}
legacy "real incident, first refusal 3 days ago" old-history
legacy "missing refusal history" no-history
echo "-- inert backend calls logged by the stubs (none reached a real backend):"; sort "$W/inert.log" 2>/dev/null | uniq -c | sed 's/^/   /'
