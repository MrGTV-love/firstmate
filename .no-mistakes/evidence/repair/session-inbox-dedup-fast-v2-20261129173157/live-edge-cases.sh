#!/usr/bin/env bash
# Live edge cases against the real steering-inbox library. Usage: <code-root> <scratch-dir>
set -u
CODE=$1 DIR=$2
. "$CODE/bin/fm-task-inbox-lib.sh"
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (want=$3 got=$2)"; fi; }
nl=$'\n'

# 1. State path containing a newline: dedup must find the existing record.
st="$DIR/state with${nl}newline"; mkdir -p "$st"
r1=$(fm_task_inbox_write_idempotent "$st" t1 $'hello\nworld')
r2=$(fm_task_inbox_write_idempotent "$st" t1 $'hello\nworld')
check "newline state path: resend returns same record" "$r2" "$r1"
check "newline state path: one record only" "$(ls "$st/t1.inbox" | grep -c '\.msg$')" 1

# 2. Empty first line text (grep prefilter skipped -> fallback scan) dedups.
st="$DIR/empty"; mkdir -p "$st"
r1=$(fm_task_inbox_write_idempotent "$st" t1 $'\nbody after blank line')
r2=$(fm_task_inbox_write_idempotent "$st" t1 $'\nbody after blank line')
check "empty first line: resend returns same record" "$r2" "$r1"
r3=$(fm_task_inbox_write_idempotent "$st" t1 "")
r4=$(fm_task_inbox_write_idempotent "$st" t1 "")
check "empty text: resend returns same record" "$r4" "$r3"
check "empty text: distinct from blank-first-line record" "$([ "$r3" != "$r1" ] && echo y)" y

# 3. First-line collision: same first line, different tail -> new record.
st="$DIR/collide"; mkdir -p "$st"
r1=$(fm_task_inbox_write_idempotent "$st" t1 $'same first\ntail A')
r2=$(fm_task_inbox_write_idempotent "$st" t1 $'same first\ntail B')
check "first-line collision: different tail gets new record" "$([ "$r1" != "$r2" ] && echo y)" y
r3=$(fm_task_inbox_write_idempotent "$st" t1 $'same first\ntail A\n')
check "trailing newline is a different byte string" "$([ "$r3" != "$r1" ] && echo y)" y

# 4. NUL-bearing record: idempotent dedup skips it; external body reader still returns NUL bytes.
st="$DIR/nul"; mkdir -p "$st/t1.inbox/handled"
printf 'schema=fm-task-inbox.v1\nat=x\n--\nnul text\0tail' > "$st/t1.inbox/handled/001.msg"
r1=$(fm_task_inbox_write_idempotent "$st" t1 'nul text')
check "NUL record not matched by its pre-NUL prefix" "${r1##*/}" 002.msg
check "fm_task_inbox_body keeps NUL bytes for external callers" "$(fm_task_inbox_body "$st/t1.inbox/handled/001.msg" | od -An -c | tr -d ' \n')" "nultext\\0tail"
(_fm_task_inbox_skip_nul=1; fm_task_inbox_body "$st/t1.inbox/handled/001.msg" >/dev/null; echo $?) | { read -r rc; check "body returns 3 on NUL inside idempotent dedup" "$rc" 3; }

# 5. is_fire_and_forget: root, handled/ twin fallback, neither -> 2.
st="$DIR/mode"; mkdir -p "$st"
r=$(fm_task_inbox_write "$st" t1 "x" fire-and-forget)
fm_task_inbox_is_fire_and_forget "$r"; check "fire-and-forget root record -> 0" $? 0
mv "$r" "${r%/*}/handled/"
fm_task_inbox_is_fire_and_forget "$r"; check "moved to handled/ -> twin read -> 0" $? 0
o=$(fm_task_inbox_write "$st" t1 "y")
fm_task_inbox_is_fire_and_forget "$o"; check "ordinary record -> 1" $? 1
fm_task_inbox_is_fire_and_forget "${r%/*}/999.msg"; check "neither path opens -> 2" $? 2

# 6. Sequence allocation skips non-numeric stems, honors handled/ max, base-10 with leading zeros.
st="$DIR/seq"; mkdir -p "$st/t1.inbox/handled"
: > "$st/t1.inbox/handled/0099.msg"; : > "$st/t1.inbox/notes.msg"; : > "$st/t1.inbox/012a.msg"; : > "$st/t1.inbox/0008.msg"
check "next_seq = max(handled 0099) + 1" "$(fm_task_inbox_next_seq "$st/t1.inbox")" 100
