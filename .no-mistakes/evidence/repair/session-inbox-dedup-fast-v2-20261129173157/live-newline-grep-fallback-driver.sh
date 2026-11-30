set -u
ROOT=$1 W=$2
S="$W/state with"$'\n'"newline"
mkdir -p "$S"
export FM_STATE_OVERRIDE="$S"
. "$ROOT/bin/fm-task-inbox-lib.sh"
a=$(fm_task_inbox_write_idempotent "$S" t1 $'newline path body\nx' fire-and-forget)
b=$(fm_task_inbox_write_idempotent "$S" t1 $'newline path body\nx' fire-and-forget)
mv "$a" "$S/t1.inbox/handled/"
c=$(fm_task_inbox_write_idempotent "$S" t1 $'newline path body\nx' fire-and-forget)
printf 'newline-path: first=%s again=%s after-ack=%s\n' "${a##*/}" "${b##*/}" "${c#"$S"/t1.inbox/}"
[ "$a" = "$b" ] && [ "$c" = "$S/t1.inbox/handled/${a##*/}" ] && echo "PASS newline-containing state path dedups (root and handled/)" || echo FAIL newline
# grep error fallback: shim grep exits 2 for every call
d=$(PATH="$W/shim:$PATH" bash -c '. "$1"; fm_task_inbox_write_idempotent "$2" t1 "$3" fire-and-forget' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$S" $'newline path body\nx' 2>&1)
e=$(PATH="$W/shim:$PATH" bash -c '. "$1"; fm_task_inbox_write_idempotent "$2" t1 "$3"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$S" "brand new" 2>&1)
printf 'grep-error fallback: resend=%s new=%s\n' "${d#"$S"/t1.inbox/}" "${e#"$S"/t1.inbox/}"
[ "$d" = "$c" ] && [ "$e" = "$S/t1.inbox/002.msg" ] && echo "PASS grep exit 2 falls back to full scan: resend still dedups, new text gets next seq" || echo FAIL grep-fallback
