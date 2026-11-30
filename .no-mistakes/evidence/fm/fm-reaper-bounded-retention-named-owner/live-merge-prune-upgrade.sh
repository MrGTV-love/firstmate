#!/usr/bin/env bash
# Upgrade drive: BASE bin/fm-merge-prune.sh retains a dirty copy 12 times (the
# intent's state/intent-driven-lifecycle-20261102.merge-prune shape: state=retained,
# attempts=12, wake_sent=1). Then the HEAD script's watcher sweep runs once while
# that retry is NOT yet due. Usage: <head-repo> <base-src>
set -u
REPO=${1:?head}; BASE=${2:?base}; HEAD_CODE=$1; MODE=${3:-log-recent}  # log-recent | log-3-days-old | no-log
. "$(dirname "$0")/live-merge-prune-world.sh"
trap 'cleanup_workers; rm -rf "$TMP_ROOT"' EXIT
esc() { grep -c 'reap-retention:' "$W/main/state/.wake-queue" 2>/dev/null || printf 0; }
tcalls() { wc -l < "$W/stub.log" | tr -d ' '; }
make_e2e_world
mkdir -p "$W/main/state"
printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$W/main" > "$HOME_DIR/.fm-secondmate-parent"
printf 'local edit nobody landed\n' >> "$COPY/README.md"
ROOT=$BASE BIN_DIR=$BASE/bin
prune_real arm t1 >/dev/null 2>&1; prune_real run t1 --now >/dev/null 2>&1
for i in $(seq 2 12); do set_rec t1 next_at 0; prune_real sweep >/dev/null 2>&1; done
case "$MODE" in
  log-3-days-old) old=$(date -u -r $(( $(date +%s) - 3*86400 )) +%Y-%m-%dT%H:%M:%SZ); sed -i '' "s/^[0-9T:-]*Z /$old /" "$DATA/t1/merge-prune.log" ;;
  no-log) rm -f "$DATA/t1/merge-prune.log" ;;
esac
printf '### mode=%s; base merge-prune.log:\n' "$MODE"; cat "$DATA/t1/merge-prune.log" 2>/dev/null || echo '(no log)'
printf '### base left this legacy record (attempts=12, retained, wake_sent=1):\n'; cat "$STATE/t1.merge-prune"
printf 'retention records before upgrade: %s\n' "$(find "$STATE/reap-retention" -type f 2>/dev/null | wc -l | tr -d ' ')"
printf 'next_at-now=%ss (not due)\n' "$(( $(rec_field t1 next_at) - $(date +%s) ))"
ROOT=$HEAD_CODE BIN_DIR=$HEAD_CODE/bin
before=$(tcalls)
rc=0; prune_real sweep >/dev/null 2>&1 || rc=$?
printf '\n### first HEAD watcher sweep, retry not due: rc=%s teardown-calls %s -> %s root-escalations=%s\n' "$rc" "$before" "$(tcalls)" "$(esc)"
cat "$W/main/state/.wake-queue" 2>/dev/null
printf '\n### HEAD retention record:\n'; find "$STATE/reap-retention" -type f -exec cat {} \;
printf '\n### prune record now:\n'; cat "$STATE/t1.merge-prune"
for i in 1 2 3; do prune_real sweep >/dev/null 2>&1; done
printf '\n### three more not-due sweeps: teardown-calls=%s root-escalations=%s copy on disk=%s\n' "$(tcalls)" "$(esc)" "$([ -e "$COPY" ] && echo yes || echo no)"
set_rec t1 next_at 0; prune_real sweep >/dev/null 2>&1
printf '### one due sweep on unchanged inputs: teardown-calls=%s root-escalations=%s copy on disk=%s\n' "$(tcalls)" "$(esc)" "$([ -e "$COPY" ] && echo yes || echo no)"
