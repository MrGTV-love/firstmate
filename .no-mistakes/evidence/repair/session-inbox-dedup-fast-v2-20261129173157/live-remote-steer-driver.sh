#!/usr/bin/env bash
# Live driver: real bin/fm-send.sh remote steer to a secondmate whose inbox
# holds N handled records, via an FM_SSH_BIN local-entrypoint shim.
# Usage: drive.sh <code-root> <work-dir> <n-handled> [budget]
set -u
ROOT=$1 W=$2 N=$3 BUDGET=${4:-30}
rm -rf "$W"; mkdir -p "$W/fb"
fb="$W/fb"
cat > "$fb/herdr" <<'SH'
#!/bin/sh
echo 'error: herdr server is not running (live fixture)' >&2
exit 1
SH
cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
cat > /dev/null
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
shift 2
remote_home=$(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$3")
rargs=()
while IFS= read -r -d '' a; do rargs+=("$a"); done \
  < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$4")
exec env FM_HOME="$remote_home" FM_ROOT_OVERRIDE="$FM_REMOTE_CODE_ROOT" \
  HERDR_SOCKET_PATH="$FM_TEST_NO_HERDR_SOCK" FM_BACKEND_HERDR_BIN="$FM_TEST_HERDR_BIN" \
  "$FM_REMOTE_CODE_ROOT/bin/${rargs[0]}" "${rargs[@]:1}"
SH
chmod +x "$fb/herdr" "$fb/fake-ssh"
rhome="$W/rhome"; home="$W/home"
mkdir -p "$rhome/state/parent-route" "$rhome/bin" "$home/state" "$home/data"
printf 'rsm\n' > "$rhome/.fm-secondmate-home"
printf '# remote secondmate home fixture\n' > "$rhome/AGENTS.md"
printf '%s\n' "window=fm-remote:p1" "worktree=-" "project=-" "backend=herdr" \
  "endpoint_task_id=rsm" "harness=claude" "herdr_session=fm-remote" \
  "herdr_workspace_id=w1" "herdr_tab_id=t1" "herdr_pane_id=p1" > "$rhome/state/parent-route/rsm.meta"
printf '%s\n' "window=fm-remote:p1" "endpoint_task_id=rsm" "harness=claude" \
  "kind=secondmate" "mode=secondmate" "yolo=off" "remote_host=remote-mac" \
  "remote_root=/remote/root" "remote_backend=herdr" \
  "remote_herdr_session=fm-remote" "remote_target=fm-remote:p1" > "$home/state/rsm.meta"
printf '%s\n' "- rsm - remote test domain (host: remote-mac; root: /remote/root; home: $rhome; scope: remote testing; projects: alpha; added 2026-08-02)" \
  > "$home/data/secondmates.md"

send() {
  env -u HERDR_ENV -u HERDR_SESSION -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HERDR_CLIENT_SESSION -u FM_HERDR_RUNTIME \
    -u NO_MISTAKES_GATE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 FM_SEND_REMOTE_BUDGET="$BUDGET" \
    FM_SSH_BIN="$fb/fake-ssh" FM_REMOTE_CODE_ROOT="$ROOT" \
    FM_TEST_NO_HERDR_SOCK="$W/no-herdr.sock" FM_TEST_HERDR_BIN="$fb/herdr" \
    "$ROOT/bin/fm-send.sh" "$@"
}
timed() {  # <label> <send args...>
  local label=$1 t0 t1 rc=0; shift
  t0=$(perl -MTime::HiRes=time -e "printf q(%.3f), time")
  send "$@" > "$W/$label.out" 2> "$W/$label.err" || rc=$?
  t1=$(perl -MTime::HiRes=time -e "printf q(%.3f), time")
  printf '%-28s rc=%-3s secs=%s\n' "$label" "$rc" "$(perl -e "printf '%.2f', $t1 - $t0")"
  [ "$rc" -eq 0 ] || sed 's/^/    stderr: /' "$W/$label.err" | tail -3
}

inbox="$rhome/state/parent-route/rsm.inbox"
delivery=ddddeeeeffff0000
send rsm --fire-and-forget "$delivery" $'shared first line\nnew tail' > /dev/null 2> "$W/probe.err" \
  || { echo "probe failed: $(cat "$W/probe.err")"; exit 1; }
first=$(sed -n '/^--$/,$p' "$inbox/001.msg" | sed -n 2p)
rm -f "$inbox/001.msg"; mkdir -p "$inbox/handled"
for ((i = 1; i <= N; i++)); do
  printf -v f '%s/handled/%04d.msg' "$inbox" "$i"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\ndelivery=fire-and-forget\n--\n%s\nold tail %d\n' "$first" "$i" > "$f"
done
echo "code-root=$ROOT handled-records=$N budget=${BUDGET}s"
timed ordinary-steer rsm "please rename the metric"
timed faf-first-send rsm --fire-and-forget "$delivery" $'shared first line\nnew tail'
timed faf-same-id-resend rsm --fire-and-forget "$delivery" $'shared first line\nnew tail'
echo "unhandled records now in inbox root:"
ls "$inbox" | grep '\.msg$' | sed 's/^/  /'
echo "leftover temp/lock files: $(find "$inbox" -maxdepth 1 \( -name '.dedup.*' -o -name '.staging.*' -o -name '.seq.lock*' \) | wc -l | tr -d ' ')"
