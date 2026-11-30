#!/usr/bin/env bash
# A/B live driver: real bin/fm-send.sh remote delivery (FM_SSH_BIN local
# entrypoint shim, same shape as tests/fm-send-remote-delivery.test.sh) into a
# disposable remote secondmate home seeded with N handled/ records.
# Usage: ab-remote-send.sh <code-root> <work-dir> <N>
set -u
ROOT=$1; W=$2; N=$3
rm -rf "$W"; mkdir -p "$W/fakebin"
fb="$W/fakebin"
printf '#!/bin/sh\necho "error: herdr server is not running (fixture)" >&2\nexit 1\n' > "$fb/herdr"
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
fm_write_meta() { local file=$1 kv; shift; : > "$file"; for kv in "$@"; do printf '%s\n' "$kv" >> "$file"; done; }
# Both homes are marked disposable lab homes (bin/fm-lab-home.sh create), so the
# real gate refusal guard admits them; no FM_GATE_REFUSE_BYPASS is used.
LAB=${LAB_HELPER:-$ROOT/bin/fm-lab-home.sh}
home=$("$LAB" create "$W/home") || exit 1
rhome=$("$LAB" create "$W/rhome") || exit 1
mkdir -p "$rhome/state/parent-route" "$rhome/bin" "$home/state" "$home/data"
printf 'rsm\n' > "$rhome/.fm-secondmate-home"
printf '# remote secondmate home fixture\n' > "$rhome/AGENTS.md"
fm_write_meta "$rhome/state/parent-route/rsm.meta" "window=fm-remote:p1" "worktree=-" "project=-" "backend=herdr" \
  "endpoint_task_id=rsm" "harness=claude" "herdr_session=fm-remote" "herdr_workspace_id=w1" "herdr_tab_id=t1" "herdr_pane_id=p1"
fm_write_meta "$home/state/rsm.meta" "window=fm-remote:p1" "endpoint_task_id=rsm" "harness=claude" \
  "kind=secondmate" "mode=secondmate" "yolo=off" "remote_host=remote-mac" "remote_root=/remote/root" \
  "remote_backend=herdr" "remote_herdr_session=fm-remote" "remote_target=fm-remote:p1"
printf '%s\n' "- rsm - remote test domain (host: remote-mac; root: /remote/root; home: $rhome; scope: remote testing; projects: alpha; added 2026-08-02)" > "$home/data/secondmates.md"
send() {
  env -u HERDR_ENV -u HERDR_SESSION -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HERDR_CLIENT_SESSION -u FM_HERDR_RUNTIME \
    -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$fb/fake-ssh" FM_REMOTE_CODE_ROOT="$ROOT" \
    FM_TEST_NO_HERDR_SOCK="$W/no-herdr.sock" FM_TEST_HERDR_BIN="$fb/herdr" \
    "$ROOT/bin/fm-send.sh" "$@"
}
timed() {  # <label> <args...>
  local label=$1 s e rc=0; shift
  s=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  send "$@" > "$W/$label.out" 2> "$W/$label.err" || rc=$?
  e=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  printf '%-28s rc=%-3s secs=%s\n' "$label" "$rc" "$(perl -e "printf '%.2f', $e - $s")"
  [ "$rc" -eq 0 ] || sed 's/^/    stderr: /' "$W/$label.err" | tail -3
}
inbox="$rhome/state/parent-route/rsm.inbox"
mkdir -p "$inbox/handled"
# Realistic long-lived history: N acknowledged records, mix of ordinary marked
# steers and fire-and-forget records, each with its own corr token first line.
for ((i = 1; i <= N; i++)); do
  printf -v f '%s/handled/%04d.msg' "$inbox" "$i"
  if [ $((i % 3)) -eq 0 ]; then
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\ndelivery=fire-and-forget\n--\n[fm-from-firstmate] old notice %d\nbody\n' "$i" > "$f"
  else
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\n[fm-from-firstmate] corr=%016x old steer %d\nsecond line\n' "$((i*7919))" "$i" > "$f"
  fi
done
echo "== root=$ROOT  handled records=$N"
timed "1 ordinary steer" rsm "please rename the metric"
timed "2 faf first send" rsm --fire-and-forget aaaabbbbccccdddd $'status ping\nline two'
timed "3 faf same-id resend" rsm --fire-and-forget aaaabbbbccccdddd $'status ping\nline two'
# Worker acknowledges the faf record (mv into handled/), then sender retries.
faf=$(grep -l 'delivery=fire-and-forget' "$inbox"/*.msg 2>/dev/null | head -1)
[ -n "$faf" ] && mv "$faf" "$inbox/handled/"
timed "4 faf resend after ack" rsm --fire-and-forget aaaabbbbccccdddd $'status ping\nline two'
echo "-- unhandled records in inbox root:"
for f in "$inbox"/*.msg; do [ -e "$f" ] && printf '   %s  delivery=%s  first-body-line=%s\n' "${f##*/}" \
  "$(grep -q '^delivery=fire-and-forget$' "$f" && echo faf || echo ordinary)" "$(sed -n '/^--$/{n;p;q;}' "$f")"; done
echo "-- newest handled: $(ls "$inbox/handled" | tail -2 | tr '\n' ' ')"
echo "-- leftover temp/lock files: $(find "$inbox" -maxdepth 1 \( -name '.dedup.*' -o -name '.staging.*' -o -name '.seq.lock*' \) | wc -l | tr -d ' ')"
