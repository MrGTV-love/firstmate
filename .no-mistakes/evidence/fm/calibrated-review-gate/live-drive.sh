#!/usr/bin/env bash
# Live drive of bin/fm-review-record.py verify/plan against a state.sqlite whose
# schema was created by the real installed no-mistakes binary in a disposable
# NM_HOME. Usage: live-drive.sh <repo-root> <template-state.sqlite> <scratch-dir>
set -u
ROOT=$1 TEMPLATE_DB=$2 T=$3
RECORD="$ROOT/bin/fm-review-record.py"
URL=https://github.com/example/repo/pull/9
G() { git -C "$1" -c user.name=t -c user.email=t@example.invalid "${@:2}"; }

new_case() {  # <name> <ship-model> <prefixed-commit yes|no>; sets C, WT, BASE, HEAD, NM
  C="$T/$1"; WT="$C/wt"; NM="$C/nm"
  mkdir -p "$C/home/state" "$NM" "$WT"
  git -C "$WT" init -q -b main
  echo base > "$WT/README.md"; G "$WT" add README.md; G "$WT" commit -qm initial
  BASE=$(git -C "$WT" rev-parse HEAD)
  G "$WT" checkout -q -b fm/fixture
  echo change > "$WT/app.txt"; G "$WT" add app.txt
  if [ "$3" = yes ]; then G "$WT" commit -qm 'no-mistakes(review): fix'; else G "$WT" commit -qm 'ship change'; fi
  HEAD=$(git -C "$WT" rev-parse HEAD)
  printf 'worktree=%s\nkind=ship\nmodel=%s\nbranch=fm/fixture\nmode=no-mistakes\n' "$WT" "$2" > "$C/home/state/task-x1.meta"
  cp "$TEMPLATE_DB" "$NM/state.sqlite"
}

seed() {  # <run-id> <reviewed-head> <served> <provider> <widens> <protected> <override|""> <writer-model> <writer-provider>
  python3 - "$NM/state.sqlite" "$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$WT")" "$URL" "$WT" "$@" <<'PY'
import sqlite3, subprocess, sys
db_path, wt_real, url, wt, run_id, rhead, served, prov, widens, prot, override, wmodel, wprov = sys.argv[1:]
tree = subprocess.check_output(["git", "-C", wt, "rev-parse", rhead + "^{tree}"], text=True).strip()
db = sqlite3.connect(db_path)
db.execute("INSERT OR IGNORE INTO repos (id, working_path, upstream_url, created_at) VALUES ('repo1', ?, 'git@example:r.git', 1)", (wt_real,))
db.execute("""INSERT INTO runs (id, repo_id, branch, head_sha, base_sha, status, pr_url, review_approved_head_sha,
  reviewed_head, reviewed_tree, served_model, served_model_provider, loosens_deny_allow_list, widens_guard,
  customer_data_billing_spend, protected_class, review_certified_at, created_at, updated_at)
  VALUES (?, 'repo1', 'fm/fixture', ?, ?, 'running', ?, ?, ?, ?, ?, ?, 'no', ?, 'no', ?, 1700000100, 1700000100, 1700000100)""",
  (run_id, rhead, rhead, url, rhead, rhead, tree, served, prov, widens, prot))
db.execute("""INSERT INTO agent_invocations (id, run_id, step_name, round, purpose, agent, model, model_provider, session_mode,
  started_at, completed_at, duration_ms, exit_status, role) VALUES (?, ?, 'review', 1, 'review', 'codex', ?, ?, 'fresh', 1, 2, 1, 'ok', 'reader')""",
  (run_id + "-r", run_id, served, prov))
if wmodel != "-":
    db.execute("""INSERT INTO agent_invocations (id, run_id, step_name, round, purpose, agent, model, model_provider, session_mode,
      started_at, completed_at, duration_ms, exit_status, role) VALUES (?, ?, 'review', 1, 'fix', ?, ?, ?, 'fresh', 1, 2, 1, 'ok', 'writer')""",
      (run_id + "-w", run_id, "codex" if not wmodel else "claude", wmodel or None, wprov or None))
db.execute("""INSERT INTO step_results (id, run_id, step_name, step_order, status, override_reason)
  VALUES (?, ?, 'review', 3, 'completed', ?)""", (run_id + "-s", run_id, override or None))
db.commit()
PY
}

verify() {  # [extra flags]
  NM_HOME="$NM" FM_HOME="$C/home" python3 "$RECORD" verify --pr "$URL" --head "$HEAD" --task task-x1 --base "$BASE" --json "$@"
}
plan() {
  NM_HOME="$NM" FM_HOME="$C/home" python3 "$RECORD" plan --pr "$URL" --head "$HEAD" --task task-x1 --base "$BASE"
}
show() {  # <label> <cmd...>
  local out rc
  out=$("${@:2}" 2>&1); rc=$?
  printf '\n### %s\n$ %s\nexit=%s\n%s\n' "$1" "${*:2}" "$rc" "$(printf '%s' "$out" | python3 -c 'import sys,json
s=sys.stdin.read()
try: print(json.dumps(json.loads(s), indent=1)[:1800])
except Exception: print(s[:1800])')"
}

echo "# Live drive: fm-review-record.py against real no-mistakes schema ($(no-mistakes --version 2>/dev/null))"

new_case s1-cross anthropic-ship yes; sed -i '' 's/model=anthropic-ship/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" gpt-5.4 openai no no "" claude-opus-4-6 anthropic
show "S1 cross-family in-gate cert (ship+writer anthropic, served openai) -> verify passes, 0 review rows" verify
show "S1b plan from same cert" plan
show "S1c verify --review-only" verify --review-only
printf 'review-records rows: %s\n' "$(cat "$C/home/state/review-records.jsonl" 2>/dev/null | wc -l | tr -d ' ')"

new_case s2-protected x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" gpt-5.4 openai no yes "" claude-opus-4-6 anthropic
show "S2 protected_class=yes -> not-qualified/protected_class" verify

new_case s3-widens x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" gpt-5.4 openai yes no "" claude-opus-4-6 anthropic
show "S3 widens_guard=yes -> refused" verify

new_case s4-samefam x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" claude-sonnet-4-5 anthropic no no "" claude-opus-4-6 anthropic
show "S4 same-family served_model -> refused" verify

new_case s5-unknown x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" mystery-model-9 "" no no "" claude-opus-4-6 anthropic
show "S5 unknown served_model -> refused" verify

new_case s6-override x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" gpt-5.4 openai no no "operator skipped review" claude-opus-4-6 anthropic
show "S6 review step override_reason set -> not credited" verify

new_case s7-symlink x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" gpt-5.4 openai no no "" claude-opus-4-6 anthropic
mv "$NM/state.sqlite" "$C/real.sqlite"; ln -s "$C/real.sqlite" "$NM/state.sqlite"
show "S7 symlinked state.sqlite -> fail closed" verify

new_case s8-hardlink x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" gpt-5.4 openai no no "" claude-opus-4-6 anthropic
ln "$NM/state.sqlite" "$C/second-link.sqlite"
show "S8 multi-link state.sqlite -> fail closed" verify

new_case s9-unknown-writer x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" gpt-5.4 openai no no "" "" ""
show "S9 codex writer with no model/provider (no-mistakes:unknown) + openai in-gate cert -> refused" verify
show "S9b plan names reader_outside" plan
printf 'VERDICT: PASS head=%s\nok\n' "$HEAD" > "$C/r.md"
FM_HOME="$C/home" NM_HOME="$NM" python3 "$RECORD" review --pr "$URL" --head "$HEAD" --verdict PASS --reader-model gemini-2.5-pro \
  --author-groups '{"ship":["claude-opus-4-6"],"no-mistakes:unknown":["unknown"]}' --covered-groups '["no-mistakes:unknown"]' \
  --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report "$C/r.md" 2>&1 | tail -1
show "S9c after a google external PASS of no-mistakes:unknown -> verify passes" verify

new_case s10-extfail x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
seed run-1 "$HEAD" gpt-5.4 openai no no "" claude-opus-4-6 anthropic
printf 'VERDICT: FAIL head=%s\nbug found\n' "$HEAD" > "$C/r.md"
FM_HOME="$C/home" NM_HOME="$NM" python3 "$RECORD" review --pr "$URL" --head "$HEAD" --verdict FAIL --reader-model gemini-2.5-pro \
  --author-groups '{"ship":["claude-opus-4-6"]}' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report "$C/r.md" >/dev/null 2>&1
show "S10 standing external FAIL + in-gate cert -> refused" verify

new_case s11-carry x yes; sed -i '' 's/model=x/model=claude-opus-4-6/' "$C/home/state/task-x1.meta"
REVIEWED=$HEAD
seed run-1 "$REVIEWED" gpt-5.4 openai no no "" claude-opus-4-6 anthropic
G "$WT" checkout -q main; echo other > "$WT/other.txt"; G "$WT" add other.txt; G "$WT" commit -qm 'base moves'
BASE=$(git -C "$WT" rev-parse HEAD)
G "$WT" checkout -q fm/fixture; G "$WT" merge -q --no-edit main; HEAD=$(git -C "$WT" rev-parse HEAD)
show "S11 cert at R, live head = clean merge of base -> verify passes (carried)" verify
echo extra >> "$WT/app.txt"; G "$WT" commit -qam 'unreviewed edit'; HEAD=$(git -C "$WT" rev-parse HEAD)
show "S11b adversarial: unreviewed commit after merge -> refused" verify

new_case s12-ancestor x no; sed -i '' -e 's/model=x/model=claude-opus-4-6/' -e 's/mode=no-mistakes/mode=direct-PR/' "$C/home/state/task-x1.meta"
rm -f "$NM/state.sqlite"
PARENT=$(git -C "$WT" rev-parse HEAD~1)
printf 'VERDICT: PASS head=%s\nok\n' "$HEAD" > "$C/r.md"
FM_HOME="$C/home" python3 "$RECORD" review --pr "$URL" --head "$HEAD" --verdict PASS --reader-model gpt-5.4 \
  --author-groups '{"ship":["claude-opus-4-6"]}' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report "$C/r.md" >/dev/null 2>&1
printf 'VERDICT: PASS head=%s\nold\n' "$PARENT" > "$C/r2.md"
FM_HOME="$C/home" python3 "$RECORD" review --pr "$URL" --head "$PARENT" --verdict PASS --reader-model gpt-5.4 \
  --author-groups '{"ship":["claude-opus-4-6"]}' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report "$C/r2.md" >/dev/null 2>&1
printf 'review-records rows (live-head PASS then delayed ancestor row): %s\n' "$(wc -l < "$C/home/state/review-records.jsonl" | tr -d ' ')"
show "S12 external PASS at live head, later ancestor row, no NM DB -> verify still passes" verify
show "S12b same with --review-only" verify --review-only
