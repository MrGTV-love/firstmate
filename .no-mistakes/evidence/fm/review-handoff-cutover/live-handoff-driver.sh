#!/usr/bin/env bash
# transient live driver: real bin/ scripts; stand-in forge (gh), no-mistakes CLI and review runner only
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"
unset NM_HOME NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_CREW_STATE_BIN
landing_home_config() { mkdir -p "$1/data" "$1/state" "$1/config"; fm_test_tasks_toml "$1/.tasks.toml"; printf "%s\n" "## In flight" "" "## Queued" "" "## Done" > "$1/data/backlog.md"; [ -z "${2:-}" ] || printf "maintainer %s\n" "$2" > "$1/config/firstmate-role"; }
san() { sed -e "s#$TMP_ROOT#<tmp>#g"; }

# fake no-mistakes CLI answering for the case's branch from files
fake_nm() {  # <case> 
  cat > "$1/fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
d=$(cd "$(dirname "$0")/.." && pwd)
case "${1:-} ${2:-}" in
  "axi status"|"axi ") cat "$d/axi.toon" ;;
  "axi logs") cat "$d/ci.log" ;;
  "daemon status") echo 'daemon running (pid 1)' ;;
esac
exit 0
SH
  chmod +x "$1/fakebin/no-mistakes"
  printf '#!/usr/bin/env bash\nprintf "all quiet\\n> \\n"\n[ "${1:-}" != list-windows ] || echo fm-task-x1\n' > "$1/fakebin/tmux"; chmod +x "$1/fakebin/tmux"
}
axi() {  # <case> <run-status> <ci-step> <outcome|-> <plan yes|no>
  local c=$1 h; h=$(auto_sha "$c" h1); mkdir -p "$c/data/task-x1"; printf 'plan bytes\n' > "$c/plan.txt"; cp "$c/plan.txt" "$c/data/task-x1/verification-plan.md"
  local sha; sha=$(shasum -a 256 "$c/plan.txt" | cut -d' ' -f1)
  { printf 'run:\n  id: "01RUN"\n  branch: fm/fixture\n  status: %s\n  head: "%s"\n  head_sha: %s\n  pr: "%s"\n  findings: none\n' "$2" "${h:0:8}" "$h" "$AUTO_URL"
    if [ "$5" = yes ]; then printf '  verification_plan:\n    path: %s\n    sha256: %s\n    source_path: %s\n    captured_at: 1796000000\n' "$c/plan.txt" "$sha" "$c/data/task-x1/verification-plan.md"; else printf '  verification_plan: none\n'; fi
    printf '  steps[4]{step,status,findings,duration_ms}:\n    intent,completed,0,0\n    review,completed,0,0\n    push,completed,0,0\n    ci,%s,0,0\n' "$3"
    [ "$4" = - ] || printf 'outcome: %s\n' "$4"
  } > "$c/axi.toon"
}
nmdb() {  # <case> <reader model> <provider>
  local c=$1 h t; h=$(auto_sha "$c" h1); t=$(git -C "$c/wt" rev-parse "$h^{tree}")
  python3 - "$c/user-home/.no-mistakes/state.sqlite" "$c/wt" "$AUTO_URL" "$h" "$t" "$2" "$3" <<'PY'
import os,sqlite3,sys
p,wt,url,h,t,m,pr=sys.argv[1:]
os.remove(p)
with sqlite3.connect(p) as db:
    db.executescript('''CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT, status TEXT, created_at INTEGER, reviewed_head TEXT, review_approved_head_sha TEXT, reviewed_tree TEXT, served_model TEXT, served_model_provider TEXT, loosens_deny_allow_list TEXT, widens_guard TEXT, customer_data_billing_spend TEXT, protected_class TEXT, review_certified_at INTEGER);
    CREATE TABLE agent_invocations (run_id TEXT, step_name TEXT, agent TEXT, model TEXT, model_provider TEXT, status TEXT, role TEXT);
    CREATE TABLE step_results (run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT);''')
    db.execute('INSERT INTO repos VALUES (?,?)',('r',wt))
    db.execute('INSERT INTO runs VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',('01RUN','r','fm/fixture',url,'running',1700000100,h,h,t,m,pr,'no','no','no','no',1700000100))
    db.execute('INSERT INTO agent_invocations VALUES (?,?,?,?,?,?,?)',('01RUN','review','codex',m,pr,'completed','reader'))
    db.execute('INSERT INTO step_results VALUES (?,?,?,?)',('01RUN','review','completed',None))
PY
}
live_case() {  # <name> [author]: a ready ship with NO recorded pr= and NO done declaration
  local c; c=$(auto_case "$1" "${2:-claude-sonnet-5-5}")
  grep -v '^pr=' "$c/state/task-x1.meta" > "$c/meta.new"; cat "$c/meta.new" > "$c/state/task-x1.meta"
  printf 'working [at=1796000000]: validating with /no-mistakes\n' > "$c/state/task-x1.status"
  rm -rf "$c/state/task-x1.inbox/.dummy"
  fake_nm "$c"
  printf 'monitoring CI for PR #9 (timeout: 4h0m0s)...\nall CI checks passed - still monitoring until merged or closed\n' > "$c/ci.log"
  axi "$c" running running - yes
  printf '%s\n' "$c"
}
real() {  # <case> <script> [args]: run a real bin/ script in the sandbox
  local c=$1 saved=$PR_MERGE rc=0; PR_MERGE=$ROOT/bin/$2; shift 2
  FM_AUTO_CASE="$c" FM_PR_AUTO_REVIEW_INTERVAL=0 run_pr_merge "$c" "$@" > "$c/out" 2>&1 || rc=$?
  PR_MERGE=$saved; LAST_RC=$rc
}
show() { printf '$ %s\n' "$1"; shift; real "$@"; san < "$LC/out"; printf '[exit %s]\n' "$LAST_RC"; }
cs() { LC=$1; show 'fm-crew-state.sh task-x1' "$1" fm-crew-state.sh task-x1; printf '$ fm-crew-state.sh task-x1 --ready-pr\n'; real "$1" fm-crew-state.sh task-x1 --ready-pr; printf '[%s] [exit %s]\n' "$(cat "$1/out")" "$LAST_RC"; }
pass_() { LC=$1; show 'fm-pr-ready-reconcile.sh   # real fm-crew-state / fm-pr-check / fm-pr-auto-review / fm-review-record / fm-pr-merge' "$1" fm-pr-ready-reconcile.sh; }
summary() { local c=$1; echo "meta: $(grep -E '^pr(_head)?=' "$c/state/task-x1.meta" | tr '\n' ' ')"; echo "external runner calls: $(auto_calls "$c")   recorded external verdicts: $(auto_reviews "$c")   forge merge calls: $(auto_merges "$c")"; grep '^pr merge ' "$c/gh.log" || true; echo "review lane: $(auto_state "$c" | san)"; }

echo "===== S1 qualifying in-gate PASS, green run, no done line: register -> guarded merge, zero external review ====="
c=$(live_case s1); nmdb "$c" "$AUTO_TERRA" openai
cs "$c"; pass_ "$c"; summary "$c"; pass_ "$c"; summary "$c"; pass_ "$c"; summary "$c"
echo "events:"; san < "$(auto_event_file "$c")"

echo; echo "===== S2 same-family in-gate review: only the missing different-family read is dispatched ====="
c=$(live_case s2); nmdb "$c" claude-opus-4-6 anthropic
pass_ "$c"; pass_ "$c"; auto_wait "$c"; pass_ "$c"; pass_ "$c"; summary "$c"
echo "runner reader models: $(sed -E 's/.*\|([^| ]+) contract=.*/\1/' "$c/runner.calls" | tr '\n' ' ')"
echo "events:"; san < "$(auto_event_file "$c")"

echo; echo "===== S3 adversarial: qualifying review but required CI red: no merge, no read ====="
c=$(live_case s3); nmdb "$c" "$AUTO_TERRA" openai
write_github_red_json "$c" "$(auto_sha "$c" h1)" ci
pass_ "$c"; pass_ "$c"; pass_ "$c"; summary "$c"

echo; echo "===== S4 adversarial: busy / relapsed / unverified / failed / direct-PR runs never register ====="
for v in pending relapse fixing noplan failed directpr; do
  echo "--- variant: $v"
  c=$(live_case "s4$v"); nmdb "$c" "$AUTO_TERRA" openai
  case $v in
    pending) printf 'monitoring CI for PR #9...\nwaiting for checks to register...\nno CI checks reported yet, waiting for checks to register...\n' > "$c/ci.log" ;;
    relapse) printf 'all CI checks passed - still monitoring until merged or closed\nissues detected: ci - auto-fixing (attempt 1/10)...\n' > "$c/ci.log" ;;
    fixing) axi "$c" fixing fixing - yes ;;
    noplan) axi "$c" running running - no ;;
    failed) axi "$c" completed failed failed yes; : > "$c/ci.log" ;;
    directpr) sed 's/^mode=.*/mode=direct-PR/' "$c/state/task-x1.meta" > "$c/meta.new"; cat "$c/meta.new" > "$c/state/task-x1.meta" ;;
  esac
  cs "$c"; pass_ "$c"; summary "$c"
  if [ "$v" = directpr ]; then grep -q '^pr=' "$c/state/task-x1.meta" && echo "VARIANT FAIL $v"; else grep -q '^pr=' "$c/state/task-x1.meta" && echo "VARIANT FAIL $v"; fi
done

echo; echo "===== S5 outcome: checks-passed (finished run) registers through --ready-pr ====="
c=$(live_case s5); nmdb "$c" "$AUTO_TERRA" openai; axi "$c" completed completed checks-passed yes
cs "$c"; pass_ "$c"; summary "$c"

echo; echo "===== S6 draft refusal: one wake, retained, then manual registration after the cause is cleared ====="
c=$(live_case s6); nmdb "$c" "$AUTO_TERRA" openai
h=$(auto_sha "$c" h1)
sed 's/"isDraft":false/"isDraft":true/' "$c/github-view.json" > "$c/v" && cat "$c/v" > "$c/github-view.json"
pass_ "$c"; pass_ "$c"; summary "$c"; echo "wake queue:"; cat "$c/state/.wake-queue" "$c/state/.wake-queue" 2>/dev/null | sort -u | san
write_github_live_json "$c" "$h"
LC=$c; show "fm-pr-check.sh task-x1 $AUTO_URL" "$c" fm-pr-check.sh task-x1 "$AUTO_URL"; summary "$c"

echo; echo "===== S7 green run whose CI monitor ended, no ready signal: nothing automatic; documented manual fallback works ====="
c=$(live_case s7); nmdb "$c" "$AUTO_TERRA" openai; axi "$c" failed failed failed yes
printf 'run:\n' >/dev/null
cat > "$c/fakebin/gh.wrap" <<'SH'
SH
mv "$c/fakebin/gh" "$c/fakebin/gh.real"
cat > "$c/fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in "api graphql"*number=*pullRequest*|"api graphql"*pullRequest*state*merged*) printf 'state=OPEN\nmerged=false\n'; exit 0 ;; esac
exec "$(dirname "$0")/gh.real" "$@"
SH
chmod +x "$c/fakebin/gh"
cs "$c"; pass_ "$c"; summary "$c"
LC=$c; show "fm-pr-check.sh task-x1 $AUTO_URL" "$c" fm-pr-check.sh task-x1 "$AUTO_URL"; summary "$c"
pass_ "$c"; summary "$c"

echo; echo "===== S8 --ready-pr argument guard ====="
c=$(live_case s8); LC=$c
show 'fm-crew-state.sh task-x1 --bogus' "$c" fm-crew-state.sh task-x1 --bogus
show 'fm-crew-state.sh task-x1 --ready-pr extra' "$c" fm-crew-state.sh task-x1 --ready-pr extra

echo; echo "===== S9 non-Main home refusal hands off to Main without ordering a new review ====="
c=$(make_case s9); main="$c/wt"; git -C "$main" remote add origin https://github.com/Example/Repo.git
add_gh_mocks "$c" "$(git -C "$main" rev-parse HEAD)"; landing_home_config "$main" github.com/example/repo
rc=0; FM_TEST_CODE_ROOT="$main" run_pr_merge "$c" task-x1 https://github.com/example/repo/pull/9 > "$c/out" 2>&1 || rc=$?
echo '$ fm-pr-merge.sh task-x1 https://github.com/example/repo/pull/9   # from a home that is not Main'; san < "$c/out"; echo "[exit $rc]  forge merge calls: $(auto_merges "$c")"
