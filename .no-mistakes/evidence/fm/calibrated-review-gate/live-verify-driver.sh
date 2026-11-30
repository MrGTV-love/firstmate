#!/usr/bin/env bash
# Hand driver: real bin/fm-review-record.py + bin/fm-dod-lib.sh against throwaway git repos and NM_HOME state DBs.
set -u
ROOT=$1; T=$2
RECORD="$ROOT/bin/fm-review-record.py"
URL=https://github.com/example/repo/pull/9
g() { git -C "$1" -c user.name=lab -c user.email=lab@example.invalid "${@:2}"; }
mkdb() { # db wt prot widens served status reviewed_head tree [extra-python]
  rm -f "$1"; mkdir -p "$(dirname "$1")"
  python3 - "$@" <<'PY'
import sqlite3, sys
db_path, wt, prot, widens, served, status, rh, tree, *extra = sys.argv[1:]
fam = {"gpt": "openai", "claude": "anthropic"}.get(served.split("-")[0], "")
with sqlite3.connect(db_path) as db:
    db.executescript('''CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT, status TEXT, created_at INTEGER,
      reviewed_head TEXT, review_approved_head_sha TEXT, reviewed_tree TEXT, served_model TEXT, served_model_provider TEXT,
      loosens_deny_allow_list TEXT, widens_guard TEXT, customer_data_billing_spend TEXT, protected_class TEXT, review_certified_at INTEGER);
    CREATE TABLE agent_invocations (run_id TEXT, step_name TEXT, agent TEXT, model TEXT, model_provider TEXT, status TEXT, role TEXT);
    CREATE TABLE step_results (run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT);''')
    db.execute("INSERT INTO repos VALUES ('r1', ?)", (wt,))
    db.execute("INSERT INTO runs VALUES ('run-live',  'r1', 'fm/fixture', 'https://github.com/example/repo/pull/9', ?, 100, ?, ?, ?, ?, ?, 'no', ?, 'no', ?, 1700000100)",
               (status, rh, rh, tree, served, fam, widens, prot))
    db.execute("INSERT INTO agent_invocations VALUES ('run-live','review','codex',?,?,'completed','reader')", (served, fam))
    db.execute("INSERT INTO step_results VALUES ('run-live','review','completed',NULL)")
PY
}
newcase() { # name author -> sets C, H, BASE, TRUNK(after merge)
  C="$T/$1"; mkdir -p "$C/home/state" "$C/wt"
  g "$C/wt" init -q -b main; echo base > "$C/wt/a.txt"; g "$C/wt" add a.txt; g "$C/wt" commit -qm base
  BASE=$(g "$C/wt" rev-parse HEAD)
  g "$C/wt" checkout -qb pr; echo change > "$C/wt/app.txt"; g "$C/wt" add app.txt; g "$C/wt" commit -qm 'ship change'
  H=$(g "$C/wt" rev-parse HEAD)
  printf '%s\n' "worktree=$C/wt" kind=ship "model=$2" branch=fm/fixture "mode=${3:-no-mistakes}" > "$C/home/state/task-x1.meta"
}
tree_of() { g "$C/wt" rev-parse "$1^{tree}"; }
run() { # label cmd...
  printf '\n### %s\n$ %s\n' "$1" "${*:2}" | sed "s#$T#\$LAB#g"
  out=$("${@:2}" 2>&1); rc=$?
  printf '%s\n[exit %s]\n' "$out" "$rc" | sed "s#$T#\$LAB#g"
}
verify() { NM_HOME="$C/nm" FM_HOME="$C/home" "$RECORD" verify --pr "$URL" --head "$1" --task task-x1 --base "${2:-$BASE}" --json; }
plan()   { NM_HOME="$C/nm" FM_HOME="$C/home" "$RECORD" plan --pr "$URL" --head "$1" --task task-x1 --base "$BASE"; }

echo "# Live CLI transcript: calibrated no-mistakes review gate (bin/fm-review-record.py)"
echo "# Author (ship) model = claude-opus-4-6 (anthropic) unless noted. No external review rows unless noted."

newcase s1-routine claude-opus-4-6; mkdb "$C/nm/state.sqlite" "$C/wt" no no gpt-5.4 running "$H" "$(tree_of "$H")"
run "S1 routine cross-family cert (reader gpt-5.4, protected=no, widens=no): verify credits no-mistakes" verify "$H"
run "S1 plan reports zero uncovered families" plan "$H"

newcase s2-protected claude-opus-4-6; mkdb "$C/nm/state.sqlite" "$C/wt" yes no gpt-5.4 completed "$H" "$(tree_of "$H")"
run "S2 protected_class=yes at exact head: hold with not-qualified/protected_class" verify "$H"

newcase s3-widens claude-opus-4-6; mkdb "$C/nm/state.sqlite" "$C/wt" no yes gpt-5.4 completed "$H" "$(tree_of "$H")"
run "S3 widens_guard=yes: refuse credit" verify "$H"

newcase s4-samefam claude-opus-4-6; mkdb "$C/nm/state.sqlite" "$C/wt" no no claude-sonnet-4-5 completed "$H" "$(tree_of "$H")"
run "S4 same-family reader (claude reviewing claude): writer family not covered, refuse" verify "$H"

newcase s5-unknown claude-opus-4-6; mkdb "$C/nm/state.sqlite" "$C/wt" no no mystery-model-1 completed "$H" "$(tree_of "$H")"
run "S5 unknown served_model family: refuse" verify "$H"

newcase s6-symlink claude-opus-4-6; mkdb "$C/real/state.sqlite" "$C/wt" no no gpt-5.4 completed "$H" "$(tree_of "$H")"
mkdir -p "$C/nm"; ln -s "$C/real/state.sqlite" "$C/nm/state.sqlite"
run "S6 symlinked state.sqlite: fail closed" verify "$H"

newcase s7-absent claude-opus-4-6
run "S7 absent state.sqlite: no credit" verify "$H"

newcase s8-hardlink claude-opus-4-6; mkdb "$C/nm/state.sqlite" "$C/wt" no no gpt-5.4 completed "$H" "$(tree_of "$H")"
ln "$C/nm/state.sqlite" "$C/hardlink.sqlite"
run "S8 multi-link (hard-linked) state.sqlite: fail closed" verify "$H"

newcase s9-basemerge claude-opus-4-6; R=$H; mkdb "$C/nm/state.sqlite" "$C/wt" no no gpt-5.4 completed "$R" "$(tree_of "$R")"
g "$C/wt" checkout -qb trunk "$BASE"; echo other > "$C/wt/other.txt"; g "$C/wt" add other.txt; g "$C/wt" commit -qm 'base moves'
TRUNK=$(g "$C/wt" rev-parse HEAD); g "$C/wt" checkout -q pr; g "$C/wt" merge -q --no-edit trunk; LIVE=$(g "$C/wt" rev-parse HEAD)
run "S9 routine cert at R, clean base merge to live head: credit carries" verify "$LIVE" "$TRUNK"

newcase s10-r2 claude-opus-4-6 direct-PR; R=$H; mkdb "$C/nm/state.sqlite" "$C/wt" yes no gpt-5.4 failed "$R" "$(tree_of "$R")"
g "$C/wt" checkout -qb trunk "$BASE"; echo other > "$C/wt/other.txt"; g "$C/wt" add other.txt; g "$C/wt" commit -qm 'base moves'
TRUNK=$(g "$C/wt" rev-parse HEAD)
run "S10a failed protected_class=yes run at R, live head R: hold" verify "$R" "$TRUNK"
g "$C/wt" checkout -q pr; g "$C/wt" merge -q --no-edit trunk; LIVE=$(g "$C/wt" rev-parse HEAD)
run "S10b (round-4 R2) same run, clean base merge, ZERO review rows: still hold" verify "$LIVE" "$TRUNK"

newcase s11-r1 claude-opus-4-6 direct-PR; R=$H; mkdb "$C/nm/state.sqlite" "$C/wt" yes no gpt-5.4 failed "$R" "$(tree_of "$R")"
g "$C/wt" checkout -qb trunk "$BASE"; echo other > "$C/wt/other.txt"; g "$C/wt" add other.txt; g "$C/wt" commit -qm 'base moves'
TRUNK=$(g "$C/wt" rev-parse HEAD)
printf 'VERDICT: PASS head=%s\nIndependent reader evidence.\n' "$R" > "$C/report.md"
run "S11 record external PASS at R answering Protected class: no" env FM_HOME="$C/home" "$RECORD" review --pr "$URL" --head "$R" --verdict PASS --reader-model gpt-5.4 --author-groups '{"ship":["claude-opus-4-6"]}' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report "$C/report.md"
g "$C/wt" checkout -q pr; g "$C/wt" merge -q --no-edit trunk; LIVE=$(g "$C/wt" rev-parse HEAD)
run "S11 (round-2 R1) carried external 'no' at R after clean base merge: earlier yes still holds" verify "$LIVE" "$TRUNK"

newcase s12-fail claude-opus-4-6; mkdb "$C/nm/state.sqlite" "$C/wt" no no gpt-5.4 completed "$H" "$(tree_of "$H")"
printf 'VERDICT: FAIL head=%s\nBlocking defect.\n' "$H" > "$C/report.md"
FM_HOME="$C/home" "$RECORD" review --pr "$URL" --head "$H" --verdict FAIL --reader-model gpt-5.4 --author-groups '{"ship":["claude-opus-4-6"]}' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report "$C/report.md" >/dev/null 2>&1 || echo "(FAIL record rc=$?)"
run "S12 standing external FAIL at H beside a routine cert: refuse" verify "$H"
