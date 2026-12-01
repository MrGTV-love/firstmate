#!/usr/bin/env bash
# Manual live drive, part 2: frozen, keyed answers, withdraw, bindings, reconcile, guards, concurrency, secondmate, legacy.
set -u
ROOT="$1"; H="$2"
CH="$ROOT/bin/fm-captain-hold.sh"
export FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$H/data" FM_STATE_OVERRIDE="$H/state" FM_CONFIG_OVERRIDE="$H/config" FM_PROJECTS_OVERRIDE="$H/projects" FM_DURATION_FILE=off
L="$H/data/hold-ledger.json"; B="$H/data/backlog.md"
run() { echo; echo "\$ ${*/$ROOT\/bin\//bin/}"; "$@"; echo "[rc=$?]"; }
mode() { /usr/bin/stat -f %Lp "$L"; }
sum() { shasum "$L" | cut -c1-12; }
H_() { "$CH" hold "$1" --title "Call $1" --reason "${2:-Approve $1?}" --boundary spend --if-no "Do nothing" >/dev/null; echo "(held $1 rc=$?)"; }
printf 'yes\n' > "$H/yes.txt"; printf 'no, never\n' > "$H/no.txt"

echo "=== S7 frozen follows the project of a worker task"
H_ fz-1
run "$CH" freeze fz-1 --project demo
printf 'project=%s/projects/demo\nkind=ship\n' "$H" > "$H/state/worker-x.meta"
printf 'project=%s/projects/other\nkind=ship\n' "$H" > "$H/state/worker-y.meta"
run "$CH" frozen worker-x
run "$CH" frozen worker-y
run "$CH" query --view frozen --task worker-x
run "$CH" answer fz-1 --decision-file "$H/yes.txt"
run "$CH" frozen worker-x

echo "=== S8 keyed answers on stdin"
H_ k1; H_ k2; H_ k3; H_ k4
printf 'k1\tyes please\tYes\n k2\treconcile\tReconcile\nk3\tok\tOK\tbogusmode\nk4\tgo\tGo\trelease\nk-missing\tyes\tYes\n' | sed 's/^ //' > "$H/answers.tsv"
echo; echo "\$ bin/fm-captain-hold.sh answers --any-origin --source 'test board' < answers.tsv"; cat -t "$H/answers.tsv"
"$CH" answers --any-origin --source "test board" < "$H/answers.tsv"; echo "[rc=$?]"
for k in k1 k2 k3 k4; do "$CH" open $k; echo "open $k rc=$?"; done
grep -n "^- \[.\] k[1-4] " "$B"
jq -c '.entries.k1.resolutions' "$L"

echo "=== S9 withdraw --ruling"
H_ moot-1; H_ moot-2
printf 'The ruling made this call moot.\n' > "$H/ev.txt"
H_ ruling-open "Decide moot-1 direction"
run "$CH" withdraw moot-1 --evidence-file "$H/ev.txt" --ruling ruling-open
run "$CH" withdraw moot-1 --evidence-file "$H/ev.txt" --ruling no-such-ruling
run "$CH" withdraw moot-1 --evidence-file "$H/ev.txt"
sleep 1
H_ ruling-1 "Decide the vendor direction"
printf 'Skip moot-1, we go with vendor Z.\n' > "$H/ruling.txt"
sleep 1
run "$CH" answer ruling-1 --decision-file "$H/ruling.txt"
run "$CH" withdraw moot-2 --evidence-file "$H/ev.txt" --ruling ruling-1
run "$CH" open moot-2
run "$CH" withdraw moot-1 --evidence-file "$H/ev.txt" --ruling ruling-1
run "$CH" open moot-1
jq '.entries["moot-1"].resolutions' "$L"
grep -n "^- \[.\] moot-1 " "$B"

echo "=== S10 bind / binding / unbind / open-bound"
run "$CH" binding src-1
run "$CH" bind src-1 --any-origin
run "$CH" binding src-1
H_ card-1
run "$CH" open-bound src-1 card-1
run "$CH" query --view open-bound --source-id src-1 --card-key card-1
run "$CH" answer card-1 --decision-file "$H/yes.txt"
run "$CH" open-bound src-1 card-1
run "$CH" open-bound src-1 no-such-card
run "$CH" open-bound src-unbound card-1
run "$CH" unbind src-1
run "$CH" binding src-1
run "$CH" open-bound src-1 card-1

echo "=== S11 reconcile requests / list / note / close / close-key"
run "$CH" bind src-2
H_ rc-1; H_ rc-2
printf 'rc-1\tplease check\nnot-held-task\n' > "$H/req.tsv"
echo; echo "\$ bin/fm-captain-hold.sh reconcile-requests --source-id src-2 --source 'board run' < req.tsv"
"$CH" reconcile-requests --source-id src-2 --source "board run" < "$H/req.tsv"; echo "[rc=$?]"
run "$CH" reconcile list
run "$CH" query --view reconcile-list
printf 'Checked: still open.\n' > "$H/note.txt"
run "$CH" reconcile note rc-1 --note-file "$H/note.txt"
run "$CH" open rc-1
printf 'Verified: the captain gave the answer in chat. Nothing is open.\n' > "$H/rev.txt"
printf 'Different evidence text.\n' > "$H/rev2.txt"
: > "$H/empty.txt"
run "$CH" reconcile close rc-2 --evidence-file "$H/rev.txt"
run "$CH" open rc-2
run "$CH" reconcile close rc-1 --evidence-file "$H/empty.txt"
run "$CH" reconcile close rc-1 --evidence-file "$H/rev.txt"
run "$CH" open rc-1
run "$CH" reconcile close rc-1 --evidence-file "$H/rev.txt"
run "$CH" reconcile close rc-1 --evidence-file "$H/rev2.txt"
run "$CH" reconcile list
run "$CH" reconcile close rc-2 --evidence-file "$H/rev.txt" --verified-outcome moot
run "$CH" open rc-2
jq '.entries["rc-1"] | {active, reconcile_notes, resolutions}' "$L"
printf 'needs-decision [key=pending-reply-1]: pending-reply-missed: check\nneeds-decision [key=custom-q]: pick strategy\n' > "$H/state/worker-1.status"
run "$CH" reconcile close-key worker-1 --key pending-reply-1 --verified-outcome answered --evidence-file "$H/rev.txt"
run "$CH" reconcile close-key worker-1 --key custom-q --verified-outcome answered --evidence-file "$H/rev.txt"
echo "--- status file after:"; cat "$H/state/worker-1.status"
echo "--- evidence saved:"; (cd "$H/state" && find reconcile-evidence -type f)
run "$CH" diverged
echo "mode: $(mode)"
