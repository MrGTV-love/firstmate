#!/usr/bin/env bash
# Drive real bin/fm-send.sh remote delivery (FM_SSH_BIN local entrypoint
# fixture) against a disposable remote secondmate home seeded with N handled
# records, and report elapsed time and outcome. Usage: <code-root> <N> <workdir>
set -u
ROOT=$1 N=$2 dir=$3 LAB=${FM_LAB_HOME_BIN:?set FM_LAB_HOME_BIN to bin/fm-lab-home.sh}
rm -rf "$dir"; mkdir -p "$dir/fakebin"
fb="$dir/fakebin"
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
rhome=$("$LAB" create "$dir/rhome") || exit 1; home=$("$LAB" create "$dir/home") || exit 1
mkdir -p "$rhome/bin" "$rhome/state/parent-route" "$home/state" "$home/data"
printf 'rsm\n' > "$rhome/.fm-secondmate-home"
printf '# fixture\n' > "$rhome/AGENTS.md"
printf '%s\n' window=fm-remote:p1 worktree=- project=- backend=herdr endpoint_task_id=rsm harness=claude \
  herdr_session=fm-remote herdr_workspace_id=w1 herdr_tab_id=t1 herdr_pane_id=p1 > "$rhome/state/parent-route/rsm.meta"
printf '%s\n' window=fm-remote:p1 endpoint_task_id=rsm harness=claude kind=secondmate mode=secondmate yolo=off \
  remote_host=remote-mac remote_root=/remote/root remote_backend=herdr remote_herdr_session=fm-remote \
  remote_target=fm-remote:p1 > "$home/state/rsm.meta"
printf '%s\n' "- rsm - remote test domain (host: remote-mac; root: /remote/root; home: $rhome; scope: remote testing; projects: alpha; added 2026-08-02)" > "$home/data/secondmates.md"
inbox="$rhome/state/parent-route/rsm.inbox"; mkdir -p "$inbox/handled"
for ((i = 1; i <= N; i++)); do
  printf -v f '%s/handled/%04d.msg' "$inbox" "$i"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\n[fm-from-firstmate] corr=%016x historical steer %d\nsecond line\n' "$((i*7919))" "$i" > "$f"
done
send() {
  env -u HERDR_ENV -u HERDR_SESSION -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HERDR_CLIENT_SESSION -u FM_HERDR_RUNTIME \
    -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u FM_SEND_REMOTE_BUDGET \
    PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$fb/fake-ssh" FM_REMOTE_CODE_ROOT="$ROOT" \
    FM_TEST_NO_HERDR_SOCK="$dir/no-herdr.sock" FM_TEST_HERDR_BIN="$fb/herdr" \
    "$ROOT/bin/fm-send.sh" "$@"
}
run() {  # <label> args...
  local label=$1 s e rc=0; shift
  s=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  send "$@" > "$dir/$label.out" 2> "$dir/$label.err" || rc=$?
  e=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  printf '%-14s rc=%-3s elapsed=%6.2fs  stderr: %s\n' "$label" "$rc" "$(echo "$e - $s" | bc)" "$(tr '\n' ' ' < "$dir/$label.err" | cut -c1-160)"
}
echo "code root: $ROOT  handled records: $N  default FM_SEND_REMOTE_BUDGET (30s)"
run marked-steer rsm "please rename the metric"
run faf-first rsm --fire-and-forget aaaabbbbccccdddd $'status ping\nline two'
run faf-resend rsm --fire-and-forget aaaabbbbccccdddd $'status ping\nline two'
echo "unhandled records now in inbox root:"
for f in "$inbox"/*.msg; do [ -e "$f" ] && { printf '  %s: ' "${f##*/}"; sed -n '/^--$/,$p' "$f" | sed 1d | tr '\n' '|'; echo; }; done
echo "leftover temp/lock files: $(find "$inbox" -maxdepth 1 \( -name '.dedup.*' -o -name '.staging.*' -o -name '.seq.lock*' \) | wc -l | tr -d ' ')"
