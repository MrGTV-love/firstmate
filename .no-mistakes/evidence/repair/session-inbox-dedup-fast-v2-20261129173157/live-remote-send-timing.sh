#!/usr/bin/env bash
# Live driver: real bin/fm-send.sh remote delivery (FM_SSH_BIN local entrypoint
# shim, same pattern as tests/fm-send-remote-delivery.test.sh) into a disposable
# remote secondmate home whose inbox holds N handled records that all share the
# steer's first line. Times each send. Usage: <code-root> <scratch-dir> <N>
set -u
CODE=$(cd "$1" && pwd -P) N=${3:-1600}
mkdir -p "$2"; DIR=$(cd "$2" && pwd -P)
SEND="$CODE/bin/fm-send.sh"
fb="$DIR/fakebin"; mkdir -p "$fb"
cat > "$fb/herdr" <<'SH'
#!/bin/sh
echo 'error: herdr server is not running (test fixture)' >&2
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
rhome="$DIR/rhome"; home="$DIR/home"
# Both homes are marked disposable lab homes (bin/fm-lab-home.sh create) so the
# gate-agent containment refusal permits fleet entrypoints against them.
mkdir -p "$rhome" "$home"
"$CODE/bin/fm-lab-home.sh" create "$home" >/dev/null || { echo "lab-home create failed: $home"; exit 1; }
"$CODE/bin/fm-lab-home.sh" create "$rhome" >/dev/null || { echo "lab-home create failed: $rhome"; exit 1; }
mkdir -p "$rhome/state/parent-route" "$rhome/bin" "$home/state" "$home/data"
for h in "$home" "$rhome"; do mkdir -p "$h/state" "$h/data" "$h/config" "$h/projects"; done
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
    -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$CODE" FM_HOME="$home" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$fb/fake-ssh" FM_REMOTE_CODE_ROOT="$CODE" \
    FM_TEST_NO_HERDR_SOCK="$DIR/no-herdr.sock" FM_TEST_HERDR_BIN="$fb/herdr" \
    "$SEND" "$@"
}
timed() {  # <label> <send args...>
  local label=$1 t0 t1 rc=0; shift
  t0=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
  send "$@" > "$DIR/$label.out" 2> "$DIR/$label.err" || rc=$?
  t1=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
  printf '%-22s rc=%-3s elapsed=%6.2fs  stderr: %s\n' "$label" "$rc" "$(echo "$t1 - $t0" | bc)" "$(tr '\n' ' ' < "$DIR/$label.err" | cut -c1-160)"
}

inbox="$rhome/state/parent-route/rsm.inbox"
delivery=ddddeeeeffff0000
timed probe rsm --fire-and-forget "$delivery" $'shared first line\nnew tail'
first=$(sed -n '/^--$/{n;p;q;}' "$inbox/001.msg")
rm -f "$inbox/001.msg"; mkdir -p "$inbox/handled"
for ((i = 1; i <= N; i++)); do
  printf -v f '%s/handled/%04d.msg' "$inbox" "$i"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\ndelivery=fire-and-forget\n--\n%s\nold tail %d\n' "$first" "$i" > "$f"
done
echo "seeded $N handled records sharing first line: $first"
timed plain-steer rsm "please rename the metric"
timed faf-first rsm --fire-and-forget "$delivery" $'shared first line\nnew tail'
timed faf-resend rsm --fire-and-forget "$delivery" $'shared first line\nnew tail'
echo "unhandled records in inbox root after 3 sends:"; ls "$inbox" | grep '\.msg$' | sed 's/^/  /'
echo "leftover temp/lock files: $(find "$inbox" -maxdepth 1 \( -name '.dedup.*' -o -name '.staging.*' -o -name '.seq.lock*' \) | wc -l | tr -d ' ')"
