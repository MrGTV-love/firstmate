#!/usr/bin/env bash
# Live A/B driver: real bin/fm-send.sh -> bin/fm-on.sh (FM_SSH_BIN local
# entrypoint fixture) -> bin/fm-remote-secondmate-control.sh, remote leg run
# from <code-root>. Seeds <n> handled/ records shaped like real remote steers.
# Usage: ab-remote-send-driver.sh <worktree-root> <remote-code-root> <scratch> <n> <label>
set -u
ROOT=$1 RCODE=$2 S=$3 N=$4 LABEL=$5
fb="$S/fakebin"; mkdir -p "$fb"
printf '#!/bin/sh\necho "error: herdr server is not running (fixture)" >&2\nexit 1\n' > "$fb/herdr"
cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
cat > /dev/null
while [ "$#" -gt 0 ]; do case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac; done
shift 2
remote_home=$(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$3")
rargs=()
while IFS= read -r -d '' a; do rargs+=("$a"); done < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$4")
exec env FM_HOME="$remote_home" FM_ROOT_OVERRIDE="$FM_REMOTE_CODE_ROOT" HERDR_SOCKET_PATH="$FM_TEST_NO_HERDR_SOCK" FM_BACKEND_HERDR_BIN="$FM_TEST_HERDR_BIN" "$FM_REMOTE_CODE_ROOT/bin/${rargs[0]}" "${rargs[@]:1}"
SH
chmod +x "$fb/herdr" "$fb/fake-ssh"
fm_write_meta() { local file=$1 kv; shift; : > "$file"; for kv in "$@"; do printf '%s\n' "$kv" >> "$file"; done; }
# Both homes are disposable lab homes (bin/fm-lab-home.sh) so the gate refusal allows them.
mkdir -p "$S/rhome" "$S/home"
rhome=$("$ROOT/bin/fm-lab-home.sh" create "$S/rhome") || exit 1
home=$("$ROOT/bin/fm-lab-home.sh" create "$S/home") || exit 1
mkdir -p "$rhome/state/parent-route" "$rhome/bin" "$home/state" "$home/data"
printf 'rsm\n' > "$rhome/.fm-secondmate-home"; printf '# fixture\n' > "$rhome/AGENTS.md"
fm_write_meta "$rhome/state/parent-route/rsm.meta" "window=fm-remote:p1" "worktree=-" "project=-" "backend=herdr" "endpoint_task_id=rsm" "harness=claude" "herdr_session=fm-remote" "herdr_workspace_id=w1" "herdr_tab_id=t1" "herdr_pane_id=p1"
fm_write_meta "$home/state/rsm.meta" "window=fm-remote:p1" "endpoint_task_id=rsm" "harness=claude" "kind=secondmate" "mode=secondmate" "yolo=off" "remote_host=remote-mac" "remote_root=/remote/root" "remote_backend=herdr" "remote_herdr_session=fm-remote" "remote_target=fm-remote:p1"
printf '%s\n' "- rsm - remote test domain (host: remote-mac; root: /remote/root; home: $rhome; scope: remote testing; projects: alpha; added 2026-08-02)" > "$home/data/secondmates.md"
inbox="$rhome/state/parent-route/rsm.inbox"; mkdir -p "$inbox/handled"
for ((i = 1; i <= N; i++)); do
  printf -v f '%s/handled/%04d.msg' "$inbox" "$i"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\n[fm-from-firstmate] corr=%016x old steer %d\nmore detail\n' "$((i * 7919))" "$i" > "$f"
done
send() {
  env -u HERDR_ENV -u HERDR_SESSION -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HERDR_CLIENT_SESSION -u FM_HERDR_RUNTIME \
    PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$fb/fake-ssh" FM_REMOTE_CODE_ROOT="$RCODE" \
    FM_TEST_NO_HERDR_SOCK="$S/no-herdr.sock" FM_TEST_HERDR_BIN="$fb/herdr" "$ROOT/bin/fm-send.sh" "$@"
}
echo "== [$LABEL] remote code root: $RCODE ; handled records: $N ; budget: default FM_SEND_REMOTE_BUDGET (30 s)"
t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
send rsm "please rename the metric" > "$S/o1" 2> "$S/e1"; rc=$?
t1=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
echo "steer: rc=$rc elapsed=$(perl -e "printf '%.2f', $t1-$t0")s new-record=$(ls "$inbox"/*.msg 2>/dev/null | sed 's#.*/##' | tr '\n' ' ')"
[ "$rc" -eq 0 ] || sed 's/^/  stderr: /' "$S/e1" | head -5
t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
send rsm --fire-and-forget abcdabcdabcd0001 $'deploy notice\nline two' > "$S/o2" 2> "$S/e2"; rc2=$?
send rsm --fire-and-forget abcdabcdabcd0001 $'deploy notice\nline two' > "$S/o3" 2> "$S/e3"; rc3=$?
t1=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
echo "fire-and-forget send+same-id resend: rc=$rc2/$rc3 elapsed=$(perl -e "printf '%.2f', $t1-$t0")s unhandled-records=$(ls "$inbox"/*.msg 2>/dev/null | sed 's#.*/##' | tr '\n' ' ')"
[ "$rc2" -eq 0 ] && [ "$rc3" -eq 0 ] || sed 's/^/  stderr: /' "$S/e2" "$S/e3" | head -6
echo "leftover temp/lock files: $(find "$inbox" -maxdepth 1 \( -name '.dedup.*' -o -name '.staging.*' -o -name '.seq.lock*' \) | wc -l | tr -d ' ')"
for m in "$inbox"/*.msg; do [ -e "$m" ] && { echo "--- ${m##*/}"; cat "$m"; echo; }; done
