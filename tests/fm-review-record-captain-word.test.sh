#!/usr/bin/env bash
# Custody, provenance, concurrency, crash-recovery, merge-boundary, and
# single-fault sensitivity tests for fm-review-record.py captain-word & fm-pr-merge.sh (D1).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity

unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE \
  FM_TASK_ID FM_SUPERVISION_ACTOR FM_WRITE_CONFINEMENT FM_SANDBOX_MODE FM_WAKE_ACK_AWAY_DAEMON \
  FM_AUTONOMOUS_LOOP FM_PR_AUTO_REVIEW_ACTIVE FM_YOLO_LOOP

RECORD="$ROOT/bin/fm-review-record.py"
PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
DOD_REG="$ROOT/bin/fm-dod-registry.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-review-record-cw)
URL="https://github.com/example/repo/pull/42"

TEMPLATE_ORIGIN="$TMP_ROOT/origin.git"
git init -q --bare "$TEMPLATE_ORIGIN"
TEMPLATE_WT="$TMP_ROOT/template-wt"
fm_git_init_commit "$TEMPLATE_WT"
BASE=$(git -C "$TEMPLATE_WT" rev-parse HEAD)
git -C "$TEMPLATE_WT" branch -M main
git -C "$TEMPLATE_WT" checkout -q -b fm/fixture
git -C "$TEMPLATE_WT" -c user.name='Tests' -c user.email='tests@example.invalid' \
  commit -q --allow-empty -m 'ship change'
HEAD1=$(git -C "$TEMPLATE_WT" rev-parse HEAD)
COMMIT_TS=$(git -C "$TEMPLATE_WT" show -s --format=%ct "$HEAD1")
git -C "$TEMPLATE_WT" remote add origin "$TEMPLATE_ORIGIN"
git -C "$TEMPLATE_WT" push -q origin main fm/fixture

write_cw_contract() {  # <dest>
  cat > "$1" <<'EOF'
# Acceptance Contract
## Definition Of Done
### User Outcome Achieved
- Problem: Sample deliverable requires verifiable behavior.
- Required change: Update README and test.
- Scope: Limited to README.md.
- **C1** Deliverable passes verification *(mandatory)*
  - Basis: Request [inferred: A1].
  - Expected: `README.md` passes verification.
  - Verify: `test -s README.md`
  - Edge/negative: Empty file fails exit 1.
  - Evidence: `README.md`
  - Authority: gate
## Assumptions
- **A1** [inferred] README.md is non-empty. Source: Request. Invalidated if: File empty.
## How You're Graded
Every mandatory criterion must pass; supporting criteria never offset a mandatory failure.
## Contract Review
- Revision: r1
- Reviewer: openai-codex/gpt-6.1-terra
- Exit and basis: pass - reviewed by openai-codex/gpt-6.1-terra
- Budget: 1 round
EOF
}

make_cw_case() {  # <name>
  local name=$1 case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/home/state" "$case_dir/home/data/task-x1" "$case_dir/fakebin"
  cp -R "$TEMPLATE_WT" "$case_dir/wt"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=gpt-5.1" "branch=fm/fixture" "mode=direct-PR" "pr=$URL"
  write_cw_contract "$case_dir/home/data/task-x1/contract.md"
  ln -sf "$JQ_BIN" "$case_dir/fakebin/jq"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
case "$1:$2" in
  pr:view)
    state_val="OPEN"
    [ -z "${FM_TEST_GH_MERGED_FILE:-}" ] || [ ! -e "$FM_TEST_GH_MERGED_FILE" ] || state_val="MERGED"
    cat <<JSON
{"state":"$state_val","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$FM_TEST_GH_HEAD_VAL","baseRefName":"main","baseRefOid":"$FM_TEST_GH_BASE_VAL","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}
JSON
    exit 0 ;;
  pr:merge)
    [ -z "${FM_TEST_GH_MERGED_FILE:-}" ] || : > "$FM_TEST_GH_MERGED_FILE"
    echo "merged"
    exit 0 ;;
  api:*)
    if printf '%s' "$*" | grep -q 'pullRequest('; then
      if [ -n "${FM_TEST_GH_MERGED_FILE:-}" ] && [ -e "$FM_TEST_GH_MERGED_FILE" ]; then
        printf 'state=MERGED\nmerged=true\nqueued=false\nbase=main\n'
      else
        printf 'state=OPEN\nmerged=false\nqueued=false\nbase=main\n'
      fi
      exit 0
    fi
    if printf '%s' "$*" | grep -q 'graphql'; then
      printf '{"data":{"repository":{"object":{"oid":"%s","statusCheckRollup":{"contexts":{"totalCount":1,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","id":"chk-1"}]}}}}}}\n' "$FM_TEST_GH_HEAD_VAL"
      exit 0
    fi
    if printf '%s' "$*" | grep -q '/rules/branches/'; then
      printf '[]\n'
      exit 0
    fi
    if printf '%s' "$*" | grep -q '/branches/[^/]*/protection\|/branches/main'; then
      printf '{"name":"main","protected":false,"protection":{"enabled":false,"required_status_checks":{"enforcement_level":"off","contexts":[],"checks":[]}}}\n'
      exit 0
    fi
    ;;
esac
echo "unexpected gh call: $*" >&2
exit 99
SH
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}:${2:-}" in
  pr:view)
    if printf '%s' "$*" | grep -q -- '--json'; then
      shift
      exec gh pr "$@"
    fi
    st="open"
    [ -z "${FM_TEST_GH_MERGED_FILE:-}" ] || [ ! -e "$FM_TEST_GH_MERGED_FILE" ] || st="merged"
    printf 'pull_request:\n  number: %s\n  state: %s\n' "${3:-42}" "$st"
    exit 0 ;;
  pr:*)
    shift
    exec gh pr "$@" ;;
  *)
    exec gh "$@" ;;
esac
SH
  chmod +x "$case_dir/fakebin/gh" "$case_dir/fakebin/gh-axi"
  printf '%s\n' "$case_dir"
}

record_review() {
  local case_dir=$1 head=$2 verdict=$3 reader=${4:-claude-sonnet-5-5} authors=${5:-'{"ship":["gpt-5.1"]}'}
  shift $(( $# < 5 ? $# : 5 ))
  printf 'VERDICT: %s head=%s\nReader findings.\n' "$verdict" "$head" > "$case_dir/report.md"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$RECORD" review --pr "$URL" --head "$head" --verdict "$verdict" \
    --reader-model "$reader" --author-groups "$authors" \
    --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
    --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 \
    --report "$case_dir/report.md" "$@"
}

run_cw_pty() {
  local case_dir=$1 head=$2 words=$3
  shift 3
  python3 - "$RECORD" "$case_dir/home" "$URL" "$head" "$words" "$@" <<'PY'
import os, pty, subprocess, sys
rec_bin, home, pr, head, words, *extra = sys.argv[1:]
master, slave = pty.openpty()
env = {**os.environ, "FM_HOME": home, "FM_STATE_OVERRIDE": os.path.join(home, "state")}
try:
    proc = subprocess.Popen(["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr, "--head", head, "--words", words, "--interactive-override", *extra], stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    os.close(slave); slave = -1
    out, err = proc.communicate()
finally:
    if slave >= 0: os.close(slave)
    os.close(master)
sys.stdout.write(out); sys.stderr.write(err)
raise SystemExit(proc.returncode)
PY
}

run_merge_case() {
  local mode=$1 case_dir=$2
  shift 2
  rm -f "$case_dir/gh.merged"
  python3 - "$mode" "$PR_MERGE" "$case_dir" "$URL" "$HEAD1" "$BASE" "$@" <<'PY'
import os, pty, subprocess, sys
mode, merge_bin, case_dir, pr, head, base, *extra = sys.argv[1:]
home = os.path.join(case_dir, "home")
env = {
    **os.environ,
    "FM_HOME": home,
    "FM_STATE_OVERRIDE": os.path.join(home, "state"),
    "FM_TEST_GH_LOG": os.path.join(case_dir, "gh.log"),
    "FM_TEST_GH_MERGED_FILE": os.path.join(case_dir, "gh.merged"),
    "FM_TEST_GH_HEAD_VAL": head,
    "FM_TEST_GH_BASE_VAL": base,
    "FM_PR_GITHUB_MERGEABLE_RETRY_DELAY": "0",
    "PATH": f"{os.path.join(case_dir, 'fakebin')}:{os.environ.get('PATH', '')}",
}
if mode == "pty":
    master, slave = pty.openpty()
    try:
        proc = subprocess.Popen(["/bin/bash", "-p", merge_bin, "task-x1", pr, *extra], stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
        os.close(slave); slave = -1
        out, err = proc.communicate()
    finally:
        if slave >= 0: os.close(slave)
        os.close(master)
    rc = proc.returncode
else:
    r = subprocess.run(["/bin/bash", "-p", merge_bin, "task-x1", pr, *extra], stdin=subprocess.DEVNULL, capture_output=True, text=True, env=env)
    out, err, rc = r.stdout, r.stderr, r.returncode
sys.stdout.write(out); sys.stderr.write(err)
raise SystemExit(rc)
PY
}

test_d1_slack_green_channel_binding_and_postures() {
  local case_dir out rc=0
  case_dir=$(make_cw_case slack-green)
  python3 - "$ROOT" "$RECORD" "$PR_MERGE" "$DOD_REG" "$case_dir" "$URL" "$HEAD1" "$BASE" "$COMMIT_TS" <<'PY' || fail "D1 Slack green/binding/posture checks failed"
import contextlib, hashlib, http.server, json, os, pathlib, shutil, socketserver, subprocess, sys, threading, time

root, rec_bin, merge_bin, reg_bin, case_dir, pr_url, head1, base, commit_ts_s = sys.argv[1:10]
orig_rec_bin = rec_bin
case = pathlib.Path(case_dir)
home = case / "home"
state = home / "state"
sw_dir = state / "slack-watch"
sw_dir.mkdir(parents=True, exist_ok=True)
commit_ts = int(commit_ts_s)
future_ts = max(commit_ts, int(time.time())) + 3600

# Isolated test_bin copy with fm_slack.py patched ONLY for test HTTP mock server (no PYTHONPATH injection)
test_bin = case / "test_bin"
test_bin.mkdir(parents=True, exist_ok=True)
for src in (pathlib.Path(root) / "bin").iterdir():
    if src.name == "__pycache__" or not src.is_file():
        continue
    dst = test_bin / src.name
    if src.name == "fm_slack.py":
        dst.write_text(
            src.read_text(encoding="utf-8").replace(
                "base = 'https://slack.com/api/'",
                "base = os.environ.get('FM_TEST_SLACK_BASE') or 'https://slack.com/api/'",
                1,
            ),
            encoding="utf-8",
        )
    else:
        shutil.copy2(src, dst)
rec_bin = str(test_bin / "fm-review-record.py")
merge_bin = str(test_bin / "fm-pr-merge.sh")

MESSAGES = {}

class MockSlackHandler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode("utf-8", "replace")
        import urllib.parse
        params = dict(urllib.parse.parse_qsl(body))
        method = self.path.rsplit("/", 1)[-1]
        chan = params.get("channel", "")
        ts = params.get("ts") or params.get("latest") or ""
        msgs = MESSAGES.get((chan, ts), [])
        payload = json.dumps({"ok": True, "messages": msgs}).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
    def log_message(self, *_a):
        return

class ThreadingHTTP(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

srv = ThreadingHTTP(("127.0.0.1", 0), MockSlackHandler)
port = srv.server_address[1]
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()

base_env = {
    **os.environ,
    "FM_HOME": str(home),
    "FM_STATE_OVERRIDE": str(state),
    "FM_ROOT_OVERRIDE": root,
    "SLACK_BOT_TOKEN": "xoxb-test-token-12345",
    "FM_SLACK_DM_USER": "U01OWNER99",
    "FM_TEST_SLACK_BASE": f"http://127.0.0.1:{port}/api/",
    "FM_TEST_GH_LOG": str(case / "gh.log"),
    "FM_TEST_GH_MERGED_FILE": str(case / "gh.merged"),
    "FM_TEST_GH_HEAD_VAL": head1,
    "FM_TEST_GH_BASE_VAL": base,
    "FM_PR_GITHUB_MERGEABLE_RETRY_DELAY": "0",
    "PATH": f"{case / 'fakebin'}:{os.environ.get('PATH', '')}",
}

def cw(*args, extra_env=None):
    env = {**base_env, **(extra_env or {})}
    return subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr_url, "--head", head1, *args],
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, env=env)

try:
    ev_path = sw_dir / "state.json"
    ts_standalone = f"{future_ts + 50}.001000"
    ev_path.write_text(json.dumps({
        "schema": "fm-slack-watch.v1",
        "channel": "D01TESTCH01",
        "user": "U01OWNER99",
        "latest_override_ts": ts_standalone,
    }), encoding="utf-8")
    MESSAGES[("D01TESTCH01", ts_standalone)] = [{
        "ts": ts_standalone,
        "user": "U01OWNER99",
        "channel": "D01TESTCH01",
        "text": f"Approve merge for <{pr_url}|PR42> head={head1[:12]} op=merge",
    }]

    # 1) Standalone Slack green channel (no --dod-id -> zero dod-registry.jsonl writes)
    r = cw("--words", "Merge PR 42 now.", "--channel-evidence", str(ev_path))
    assert r.returncode == 0, f"standalone Slack failed: {r.stdout} {r.stderr}"
    assert not (home / "data" / "dod" / "dod-registry.jsonl").exists(), "standalone Slack wrote dod-registry.jsonl"
    ledger_rows = [json.loads(l) for l in (state / "review-records.jsonl").read_text().splitlines() if l.strip()]
    assert len(ledger_rows) == 1 and ledger_rows[0]["channel_event_key"] == f"D01TESTCH01:{ts_standalone}"
    assert ledger_rows[0]["provenance"] == "slack"

    # check-slack-provenance verifies cleanly
    rp = subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "check-slack-provenance", "--pr", pr_url, "--head", head1, "--json"],
                        capture_output=True, text=True, env=base_env)
    assert rp.returncode == 0 and json.loads(rp.stdout)["ok"] is True, rp.stdout + rp.stderr

    # RC-D1-F2c-replay-dup (Slack): replay of identical (channel, ts) MUST fail rc=2 and keep 1 row
    dup = cw("--words", "Replay attempt.", "--channel-evidence", str(ev_path))
    assert dup.returncode == 2, f"replay Slack should exit 2, got {dup.returncode}: {dup.stderr}"
    assert len((state / "review-records.jsonl").read_text().splitlines()) == 1

    # RC-D1-green-channel + RC-D1-refusal-postures on fm-pr-merge.sh:
    # Default fm-pr-merge.sh refuses on captain-word-only PR (defaults to --review-only)
    m_def = subprocess.run(["/bin/bash", "-p", merge_bin, "task-x1", pr_url], stdin=subprocess.DEVNULL, capture_output=True, text=True, env=base_env)
    assert m_def.returncode == 1 and "captain-word is not a substitute" in m_def.stderr, m_def.stderr

    # Autonomous / worker / sandbox / branch callers calling --attended-override or --allow-captain-word EVEN with Slack provenance REFUSED!
    for flag in ("--attended-override", "--allow-captain-word"):
        for bad_var in ({"FM_AUTONOMOUS_LOOP": "1"}, {"FM_TASK_ID": "ship-1"}, {"FM_WRITE_CONFINEMENT": "seatbelt-v1"}):
            mb = subprocess.run(["/bin/bash", "-p", merge_bin, "task-x1", pr_url, flag],
                                stdin=subprocess.DEVNULL, capture_output=True, text=True, env={**base_env, **bad_var})
            assert mb.returncode == 2, f"autonomous {flag} with {bad_var} must exit 2: {mb.returncode} {mb.stderr}"
        mb_br = subprocess.run(["/bin/bash", "-p", merge_bin, "task-x1", pr_url, flag],
                               stdin=subprocess.DEVNULL, capture_output=True, text=True, env={**base_env, "FM_SUPERVISION_ACTOR": "branch"})
        assert mb_br.returncode in (2, 6), f"branch actor {flag} must refuse: {mb_br.returncode} {mb_br.stderr}"

    # Positive non-TTY unconfined main fm-pr-merge.sh with Slack provenance PASSES rc=0 for BOTH flags!
    for idx, flag in enumerate(("--attended-override", "--allow-captain-word"), 1):
        (case / "gh.merged").unlink(missing_ok=True)
        m_ok = subprocess.run(["/bin/bash", "-p", merge_bin, "task-x1", pr_url, flag],
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, env=base_env)
        assert m_ok.returncode == 0, f"non-TTY Slack merge with {flag} failed: {m_ok.stdout} {m_ok.stderr}"
    assert (case / "gh.log").read_text().count("pr merge") == 2

    # 2) Register DoD ID and record a FAIL -> Slack override with --dod-id + --override-reason
    reg_res = subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-CW-1", "--contract",
                              str(home / "data" / "task-x1" / "contract.md"), "--stage", "implementation",
                              "--repo", "example/repo", "--repo-root", str(case / "wt"), "--json"],
                             capture_output=True, text=True, env=base_env)
    assert reg_res.returncode == 0, reg_res.stdout + reg_res.stderr
    tree_sha = subprocess.check_output(["git", "-C", str(case / "wt"), "rev-parse", f"{head1}^{{tree}}"], text=True).strip()

    rep_p = case / "fail.md"
    rep_p.write_text(f"VERDICT: FAIL head={head1}\nCV-02 failure.\n", encoding="utf-8")
    f_res = subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "review", "--pr", pr_url, "--head", head1, "--verdict", "FAIL",
        "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}',
        "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
        "--report", str(rep_p), "--dod-id", "DOD-CW-1", "--surface-tree-sha", tree_sha,
    ], capture_output=True, text=True, env=base_env)
    assert f_res.returncode == 0, f_res.stdout + f_res.stderr

    # Omitting --override-reason over standing FAIL fails rc=2
    no_rsn = cw("--words", "Missing reason", "--channel-evidence", str(ev_path), "--channel-ts", f"{future_ts + 80}.001")

    assert no_rsn.returncode == 2, f"omitted override-reason expected rc=2, got {no_rsn.returncode}: {no_rsn.stderr}"

    # 4 remote mismatch cases (RC-D1-slack-remote-binding): pr, head, hold op, override_reason mismatch + author/bot mismatch
    before_lines = (state / "review-records.jsonl").read_text().splitlines()
    for tag, bad_msg in (
        ("wrong-pr", {"ts": f"{future_ts + 81}.001", "user": "U01OWNER99", "channel": "D01TESTCH01",
                      "text": f"Approve <https://github.com/example/repo/pull/999> head={head1[:12]} op=override\noverride_reason: Checked and safe"}),
        ("wrong-head", {"ts": f"{future_ts + 81}.002", "user": "U01OWNER99", "channel": "D01TESTCH01",
                        "text": f"Approve <{pr_url}> head=deadbeef1234 op=override\noverride_reason: Checked and safe"}),
        ("6-hex-head", {"ts": f"{future_ts + 81}.007", "user": "U01OWNER99", "channel": "D01TESTCH01",
                        "text": f"Approve <{pr_url}> head={head1[:6]} op=override\noverride_reason: Checked and safe"}),
        ("hold-op", {"ts": f"{future_ts + 81}.003", "user": "U01OWNER99", "channel": "D01TESTCH01",
                     "text": f"Approve <{pr_url}> head={head1[:12]} op=hold\noverride_reason: Checked and safe"}),
        ("wrong-reason", {"ts": f"{future_ts + 81}.004", "user": "U01OWNER99", "channel": "D01TESTCH01",
                          "text": f"Approve <{pr_url}> head={head1[:12]} op=override\noverride_reason: Different remote reason"}),
        ("bot-msg", {"ts": f"{future_ts + 81}.005", "user": "U01OWNER99", "bot_id": "B999", "channel": "D01TESTCH01",
                     "text": f"Approve <{pr_url}> head={head1[:12]} op=override\noverride_reason: Checked and safe"}),
        ("wrong-author", {"ts": f"{future_ts + 81}.006", "user": "U99ATTACKER", "channel": "D01TESTCH01",
                          "text": f"Approve <{pr_url}> head={head1[:12]} op=override\noverride_reason: Checked and safe"}),
    ):
        MESSAGES[("D01TESTCH01", bad_msg["ts"])] = [bad_msg]
        bad_r = cw("--words", "Override fail", "--override-reason", "Checked and safe",
                   "--channel-evidence", str(ev_path), "--channel-ts", bad_msg["ts"])
        assert bad_r.returncode == 2, f"{tag} must exit 2, got {bad_r.returncode}: {bad_r.stdout} {bad_r.stderr}"
    assert (state / "review-records.jsonl").read_text().splitlines() == before_lines, "mismatch mutated ledger"

    # RC-D1-F2c-stale-ts (Slack): ts <= FAIL time rejected rc=2
    stale_ts = f"{commit_ts - 10}.001"
    MESSAGES[("D01TESTCH01", stale_ts)] = [{
        "ts": stale_ts, "user": "U01OWNER99", "channel": "D01TESTCH01",
        "text": f"Approve <{pr_url}> head={head1[:12]} op=override\noverride_reason: Checked and safe",
    }]
    r_stale = cw("--words", "Stale Slack", "--override-reason", "Checked and safe",
                 "--channel-evidence", str(ev_path), "--channel-ts", stale_ts)
    assert r_stale.returncode == 2, f"stale Slack ts expected rc=2, got {r_stale.returncode}: {r_stale.stderr}"

    # Boundary check: unambiguous 7-hex head prefix ACCEPTED rc=0 (while 6-hex refused rc=2 above)
    ts_7hex = f"{future_ts + 115}.001"
    MESSAGES[("D01TESTCH01", ts_7hex)] = [{
        "ts": ts_7hex, "user": "U01OWNER99", "channel": "D01TESTCH01",
        "text": f"Approve <{pr_url}> head={head1[:7]} op=override\noverride_reason: Checked and safe",
    }]
    assert cw("--words", "7-hex boundary", "--override-reason", "Checked and safe", "--channel-evidence", str(ev_path), "--channel-ts", ts_7hex).returncode == 0

    # Valid Slack override with --dod-id in home AND with FM_DATA_OVERRIDE (RC-D3-F4b-ovr)
    ovr_ts = f"{future_ts + 120}.005"
    MESSAGES[("D01TESTCH01", ovr_ts)] = [{
        "ts": ovr_ts, "user": "U01OWNER99", "channel": "D01TESTCH01",
        "text": f"Approve <{pr_url}> head={head1[:12]} op=override\noverride_reason: Checked and safe",
    }]
    r_ovr_home = cw("--words", "Valid Slack override.", "--dod-id", "DOD-CW-1",
                    "--override-reason", "Checked and safe", "--surface-tree-sha", tree_sha,
                    "--channel-evidence", str(ev_path), "--channel-ts", ovr_ts)
    assert r_ovr_home.returncode == 0, f"--dod-id Slack override failed: {r_ovr_home.stdout} {r_ovr_home.stderr}"
    # Note 1: Real unmodified CLI refuses SLACK_API_BASE / ignores FM_TEST_SLACK_BASE (0 requests hit local mock)
    bad_base_env = {k: v for k, v in base_env.items() if k != "PYTHONPATH"}
    seen_before = sum(len(v) for v in MESSAGES.values())
    r_nb = subprocess.run(["/usr/bin/python3", "-I", "-B", orig_rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "Bad base env", "--override-reason", "Checked and safe", "--channel-evidence", str(ev_path), "--channel-ts", ovr_ts], stdin=subprocess.DEVNULL, capture_output=True, text=True, env={**bad_base_env, "SLACK_API_BASE": f"http://127.0.0.1:{port}/api/"})
    r_nb2 = subprocess.run(["/usr/bin/python3", "-I", "-B", orig_rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "Bad base 2", "--override-reason", "Checked and safe", "--channel-evidence", str(ev_path), "--channel-ts", ovr_ts], stdin=subprocess.DEVNULL, capture_output=True, text=True, env={**bad_base_env, "FM_TEST_SLACK_BASE": f"http://127.0.0.1:{port}/api/", "SLACK_BOT_TOKEN": "xoxb-bad", "FM_HOME": str(home), "FM_STATE_OVERRIDE": str(state)})
    assert r_nb.returncode == 2 and r_nb2.returncode == 2, (r_nb.returncode, r_nb2.returncode)
    cw_row_h = json.loads((state / "review-records.jsonl").read_text().splitlines()[-1])
    fx_h = pathlib.Path(cw_row_h["override_fixture_path"])
    assert (fx_h.stat().st_mode & 0o777) == 0o444
    assert hashlib.sha256(fx_h.read_bytes()).hexdigest() == cw_row_h["override_fixture_sha256"]

    # Record another FAIL, then test FM_DATA_OVERRIDE across register + captain-word --dod-id
    subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "review", "--pr", pr_url, "--head", head1, "--verdict", "FAIL",
        "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}',
        "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
        "--report", str(rep_p),
    ], check=True, env=base_env)
    ovr_data = case / "override-data"
    ovr_env = {**base_env, "FM_DATA_OVERRIDE": str(ovr_data)}
    subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-CW-OVR", "--contract",
                    str(home / "data" / "task-x1" / "contract.md"), "--stage", "implementation",
                    "--repo", "example/repo", "--repo-root", str(case / "wt"), "--json"],
                   check=True, capture_output=True, text=True, env=ovr_env)
    ovr_ts2 = f"{future_ts + 130}.005"
    MESSAGES[("D01TESTCH01", ovr_ts2)] = [{
        "ts": ovr_ts2, "user": "U01OWNER99", "channel": "D01TESTCH01",
        "text": f"Approve <{pr_url}> head={head1[:12]} op=override\noverride_reason: Override under FM_DATA_OVERRIDE",
    }]
    r_ovr = cw("--words", "Valid Slack override under FM_DATA_OVERRIDE.", "--dod-id", "DOD-CW-OVR",
               "--override-reason", "Override under FM_DATA_OVERRIDE", "--surface-tree-sha", tree_sha,
               "--channel-evidence", str(ev_path), "--channel-ts", ovr_ts2,
               extra_env={"FM_DATA_OVERRIDE": str(ovr_data)})
    assert r_ovr.returncode == 0, f"FM_DATA_OVERRIDE Slack override failed: {r_ovr.stdout} {r_ovr.stderr}"
    cw_row = json.loads((state / "review-records.jsonl").read_text().splitlines()[-1])
    fx = pathlib.Path(cw_row["override_fixture_path"])
    assert str(ovr_data / "regression-fixtures") in str(fx), f"FM_DATA_OVERRIDE ignored: {fx}"
    assert (fx.stat().st_mode & 0o777) == 0o444
    assert hashlib.sha256(fx.read_bytes()).hexdigest() == cw_row["override_fixture_sha256"]
finally:
    srv.shutdown()
PY
  pass "D1 Slack API remote binding, standalone vs dod-id custody, replay lock, FM_DATA_OVERRIDE, and non-TTY merge"
}

test_d1_tty_pty_matrix_and_posture_refusals() {
  local case_dir out rc=0 t_cw t_post
  case_dir=$(make_cw_case tty-matrix)
  t_cw=$((COMMIT_TS + 20))
  t_post=$((COMMIT_TS + 40))

  # (b) /dev/null non-TTY pipe --interactive-override MUST exit 2 and write nothing
  out=$(FM_HOME="$case_dir/home" "$RECORD" captain-word --pr "$URL" --head "$HEAD1" \
    --words "Pipe word" --interactive-override </dev/null 2>&1) || rc=$?
  expect_code 2 "$rc" "pipe --interactive-override must exit 2: $out"
  [ ! -e "$case_dir/home/state/review-records.jsonl" ] || fail "pipe call created review-records.jsonl"

  # (c) PTY with away, quiet, FM_TASK_ID, non-main actor, seatbelt-v1 MUST ALL refuse exit 2
  rc=0
  out=$(FM_TASK_ID=ship-99 run_cw_pty "$case_dir" "$HEAD1" "Worker PTY" 2>&1) || rc=$?
  expect_code 2 "$rc" "FM_TASK_ID PTY must exit 2: $out"
  rc=0
  out=$(FM_SUPERVISION_ACTOR=branch run_cw_pty "$case_dir" "$HEAD1" "Actor PTY" 2>&1) || rc=$?
  expect_code 2 "$rc" "non-main actor PTY must exit 2: $out"
  rc=0
  out=$(FM_WRITE_CONFINEMENT=seatbelt-v1 run_cw_pty "$case_dir" "$HEAD1" "Sandbox PTY" 2>&1) || rc=$?
  expect_code 2 "$rc" "seatbelt PTY must exit 2: $out"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$ROOT/bin/fm-afk-contract.sh" enter --words 'away' >/dev/null
  rc=0
  out=$(run_cw_pty "$case_dir" "$HEAD1" "Away PTY" 2>&1) || rc=$?
  expect_code 2 "$rc" "away PTY must exit 2: $out"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$ROOT/bin/fm-afk-return.sh" >/dev/null 2>&1 || true
  FM_AFK_MODE=quiet FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null 2>&1
  rc=0
  out=$(run_cw_pty "$case_dir" "$HEAD1" "Quiet PTY" 2>&1) || rc=$?
  expect_code 2 "$rc" "quiet PTY must exit 2: $out"
  rm -f "$case_dir/home/state/.afk-contract" "$case_dir/home/state/.afk" "$case_dir/home/state/.afk-return-blocked" "$case_dir/home/state/.last-watcher-beat"
  [ ! -e "$case_dir/home/state/review-records.jsonl" ] || fail "refused posture PTY calls wrote ledger"

  # (a) Unconfined main pty.openpty() --interactive-override --at <ts> -> rc=0 (disclosed cooperative same-UID PTY limit verified)
  out=$(run_cw_pty "$case_dir" "$HEAD1" "Interactive merge." --at "$t_cw" 2>&1) || fail "unconfined PTY failed: $out"
  # Positive PTY fm-pr-merge.sh succeeds; non-TTY lacking Slack provenance MUST fail rc=2!
  rc=0
  out=$(run_merge_case pipe "$case_dir" --attended-override 2>&1) || rc=$?
  expect_code 2 "$rc" "non-TTY merge lacking Slack provenance must exit 2: $out"
  rc=0
  out=$(run_merge_case pipe "$case_dir" --allow-captain-word 2>&1) || rc=$?
  expect_code 2 "$rc" "non-TTY --allow-captain-word lacking Slack provenance must exit 2: $out"
  run_merge_case pty "$case_dir" --attended-override >/dev/null 2>&1 || fail "PTY --attended-override merge failed"
  run_merge_case pty "$case_dir" --allow-captain-word >/dev/null 2>&1 || fail "PTY --allow-captain-word merge failed"

  # (d) Standing duplicate interactive override without intervening FAIL -> refused rc=2
  rc=0
  out=$(run_cw_pty "$case_dir" "$HEAD1" "Duplicate interactive." --at "$((t_cw + 5))" 2>&1) || rc=$?
  expect_code 2 "$rc" "duplicate interactive override without intervening FAIL must exit 2: $out"

  # New intervening FAIL -> stale --at (<= head_commit_at or <= floor prev_cw/fail) rejected, strictly newer --at + --override-reason accepted!
  record_review "$case_dir" "$HEAD1" FAIL claude-sonnet-5-5 >/dev/null || fail "record FAIL"
  rc=0
  out=$(run_cw_pty "$case_dir" "$HEAD1" "Stale commit ts" --override-reason "Checked" --at "$COMMIT_TS" 2>&1) || rc=$?
  expect_code 2 "$rc" "stale <= commit_at --at must exit 2: $out"
  rc=0
  out=$(run_cw_pty "$case_dir" "$HEAD1" "Stale floor ts" --override-reason "Checked" --at "$t_cw" 2>&1) || rc=$?
  expect_code 2 "$rc" "stale <= floor --at must exit 2: $out"
  out=$(run_cw_pty "$case_dir" "$HEAD1" "Re-override after FAIL" --override-reason "Reviewed FAIL safely" --at "$((t_post + 999999))" 2>&1) \
    || fail "post-FAIL strictly newer interactive re-override failed: $out"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" >/dev/null 2>&1 \
    || fail "post-FAIL re-override should verify exit 0"
  # Far-future cw --at followed by newer FAIL index STILL blocks verify() (index order, not clock)!
  record_review "$case_dir" "$HEAD1" FAIL claude-sonnet-5-5 >/dev/null || fail "post-future FAIL"
  rc=0; FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "post-future FAIL must STILL fail verify() by ledger index"

  # Fresh FAIL-only home: --at == fail_at rejected exit 2, --at == fail_at + 1 accepted exit 0
  local fail_only fail_at
  fail_only=$(make_cw_case fail-ts-boundary)
  record_review "$fail_only" "$HEAD1" FAIL claude-sonnet-5-5 >/dev/null || fail "record FAIL boundary"
  fail_at=$(jq -r 'select(.kind == "review" and .verdict == "FAIL") | .at' "$fail_only/home/state/review-records.jsonl" | tail -n 1)
  rc=0
  out=$(run_cw_pty "$fail_only" "$HEAD1" "Equal FAIL at" --override-reason "Checked" --at "$fail_at" 2>&1) || rc=$?
  expect_code 2 "$rc" "--at == fail_at must exit 2: $out"
  out=$(run_cw_pty "$fail_only" "$HEAD1" "Newer than FAIL at" --override-reason "Checked" --at "$((fail_at + 1))" 2>&1) \
    || fail "--at == fail_at + 1 failed: $out"

  # review --override-reason always refused rc=2
  rc=0
  out=$(record_review "$case_dir" "$HEAD1" PASS claude-sonnet-5-5 '{"ship":["gpt-5.1"]}' --override-reason "sneaky" 2>&1) || rc=$?
  expect_code 2 "$rc" "review --override-reason must exit 2: $out"

  pass "D1 TTY/PTY matrix, cooperative limit, standing-duplicate refusal, post-FAIL re-override, and merge auth boundaries pass"
}

test_d1_race_and_crash_recovery_and_fixture_integrity() {
  local case_dir
  case_dir=$(make_cw_case race-crash)
  python3 - "$ROOT" "$RECORD" "$DOD_REG" "$case_dir" "$URL" "$HEAD1" "$BASE" "$COMMIT_TS" <<'PY' || fail "D1 race/crash recovery tests failed"
import importlib.util, json, os, pathlib, shutil, subprocess, sys, threading, time

root, rec_bin, reg_bin, case_dir, pr_url, head1, base, commit_ts_s = sys.argv[1:9]
future_ts = max(int(commit_ts_s), int(time.time())) + 3600
case = pathlib.Path(case_dir)
home = case / "home"
state = home / "state"
sys.path.insert(0, os.path.join(root, "bin"))

# (a) Synchronized barrier racing review FAIL vs un-reasoned interactive captain-word:
# review-records.jsonl must NEVER end up with a post-FAIL un-reasoned captain-word.
for i in range(6):
    sub = case / f"race-{i}"
    sh = sub / "home"
    (sh / "state").mkdir(parents=True, exist_ok=True)
    rep = sub / "fail.md"
    rep.write_text(f"VERDICT: FAIL head={head1}\nRace FAIL.\n", encoding="utf-8")
    env = {**os.environ, "FM_HOME": str(sh), "FM_STATE_OVERRIDE": str(sh / "state")}
    barrier = threading.Barrier(2)
    res = {}
    def do_fail():
        barrier.wait()
        r = subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "review", "--pr", pr_url, "--head", head1, "--verdict", "FAIL",
                            "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}',
                            "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
                            "--report", str(rep)], capture_output=True, text=True, env=env)
        res["fail"] = r.returncode
    def do_cw():
        import pty
        m, s = pty.openpty()
        try:
            barrier.wait()
            p = subprocess.Popen(["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr_url, "--head", head1,
                                  "--words", "Race merge", "--interactive-override", "--at", str(future_ts + 50 + i)],
                                 stdin=s, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
            os.close(s); s = -1; p.communicate()
            res["cw"] = p.returncode
        finally:
            if s >= 0: os.close(s)
            os.close(m)
    t1, t2 = threading.Thread(target=do_fail), threading.Thread(target=do_cw)
    t1.start(); t2.start(); t1.join(); t2.join()
    rows = [json.loads(l) for l in (sh / "state" / "review-records.jsonl").read_text().splitlines() if l.strip()]
    fail_idx = next((idx for idx, r in enumerate(rows) if r["kind"] == "review" and r["verdict"] == "FAIL"), None)
    cw_idx = next((idx for idx, r in enumerate(rows) if r["kind"] == "captain-word"), None)
    if fail_idx is not None and cw_idx is not None and cw_idx > fail_idx:
        raise AssertionError(f"race-{i}: un-reasoned captain-word committed AFTER FAIL! rows={rows}")

# (b1) Crash injected BEFORE/ON review-records.jsonl os.write after 0444 fixture + --dod-id append -> retry reuses idempotently
crash_home = case / "crash-write" / "home"
(crash_home / "state").mkdir(parents=True, exist_ok=True)
(crash_home / "data" / "task-x1").mkdir(parents=True, exist_ok=True)
contract = crash_home / "data" / "task-x1" / "contract.md"
shutil.copy2(home / "data" / "task-x1" / "contract.md", contract)
c_env = {**os.environ, "FM_HOME": str(crash_home), "FM_STATE_OVERRIDE": str(crash_home / "state")}
subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-CR-1", "--contract", str(contract),
                "--stage", "implementation", "--repo", "example/repo", "--repo-root", str(case / "wt")], check=True, env=c_env)
rep = case / "crash-write" / "fail.md"
rep.write_text(f"VERDICT: FAIL head={head1}\nCrash test fail.\n")
tree_sha = subprocess.check_output(["git", "-C", str(case / "wt"), "rev-parse", f"{head1}^{{tree}}"], text=True).strip()
subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "review", "--pr", pr_url, "--head", head1, "--verdict", "FAIL",
                "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}',
                "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
                "--report", str(rep)], check=True, env=c_env)

real_write = os.write
rr_ledger = str((crash_home / "state" / "review-records.jsonl").resolve())
def fail_on_rr_write(fd, data):
    if os.path.realpath(f"/dev/fd/{fd}") if os.path.exists(f"/dev/fd/{fd}") else False:
        pass
    raise OSError(5, "injected write failure")

# Direct module fault injection via dod_store.append_jsonl / os.write on review-records fd
orig_os_write = os.write
def inject_write_err(fd, buf):
    if b'"kind":"captain-word"' in buf:
        raise OSError(5, "injected append failure")
    return orig_os_write(fd, buf)

import fm_dod_store as dod_store
spec = importlib.util.spec_from_file_location("rr_mod", rec_bin)
rr_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rr_mod)
fmgr_inproc = rr_mod._load_guard_readiness_module(crash_home)
orig_inproc_auth = fmgr_inproc._require_trusted_supervisor_caller
fmgr_inproc._require_trusted_supervisor_caller = lambda *a, **kw: None
old_stdin_isatty = sys.stdin.isatty
os.environ["FM_HOME"] = str(crash_home)
os.environ["FM_STATE_OVERRIDE"] = str(crash_home / "state")
sys.stdin.isatty = lambda: True
os.write = inject_write_err
try:
    sys.argv = [rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "Retry merge.",
                "--dod-id", "DOD-CR-1", "--override-reason", "Safe override", "--surface-tree-sha", tree_sha,
                "--interactive-override", "--at", str(future_ts + 100)]
    rc_crash = rr_mod.main()
finally:
    os.write = orig_os_write
    sys.stdin.isatty = old_stdin_isatty
assert rc_crash == 1, f"append crash should return 1, got {rc_crash}"
rr_rows_pre = [json.loads(l) for l in (crash_home / "state" / "review-records.jsonl").read_text().splitlines()]
assert sum(1 for r in rr_rows_pre if r["kind"] == "captain-word") == 0, "crash leaked captain-word row"
# Fixture & DoD assessed row exist pre-crash; retry MUST succeed and NOT duplicate assessed row!
sys.stdin.isatty = lambda: True
try:
    sys.argv = [rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "Retry merge.",
                "--dod-id", "DOD-CR-1", "--override-reason", "Safe override", "--surface-tree-sha", tree_sha,
                "--interactive-override", "--at", str(future_ts + 100)]
    rc_retry = rr_mod.main()
finally:
    sys.stdin.isatty = old_stdin_isatty
assert rc_retry == 0, f"idempotent retry failed: {rc_retry}"
dod_rows_after = [json.loads(l) for l in (crash_home / "data" / "dod" / "dod-registry.jsonl").read_text().splitlines()]
assessed_fails = [r for r in dod_rows_after if r.get("event") == "assessed" and r.get("verdict") == "FAIL"]
assert len(assessed_fails) == 1, f"expected idempotent single FAIL assessed row on retry, got {len(assessed_fails)}"

# (b2) os.fsync fault AFTER complete os.write valid line -> UnavailableError rc=1, AND retry sees committed interactive row and refuses double-mint!
fs_home = case / "crash-fsync" / "home"
(fs_home / "state").mkdir(parents=True, exist_ok=True)
os.environ["FM_HOME"] = str(fs_home); os.environ["FM_STATE_OVERRIDE"] = str(fs_home / "state")
orig_fsync = os.fsync
fsync_hits = [0]
def inject_fsync_once(fd):
    fsync_hits[0] += 1
    if fsync_hits[0] == 1:
        raise OSError(5, "injected fsync fault")
    return orig_fsync(fd)
os.fsync = inject_fsync_once
sys.stdin.isatty = lambda: True
try:
    sys.argv = [rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "Fsync test",
                "--interactive-override", "--at", str(future_ts + 200)]
    rc_fs = rr_mod.main()
finally:
    os.fsync = orig_fsync
    sys.stdin.isatty = old_stdin_isatty
assert rc_fs == 1, f"failed fsync must raise UnavailableError exit 1, got {rc_fs}"
# Retry sees durable complete line under Lock 1 -> refuses standing duplicate (1 row total!)
sys.stdin.isatty = lambda: True
try:
    sys.argv = [rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "Fsync retry",
                "--interactive-override", "--at", str(future_ts + 201)]
    rc_fs2 = rr_mod.main()
finally:
    sys.stdin.isatty = old_stdin_isatty
assert rc_fs2 == 2, f"retry after valid line landed must refuse double-mint rc=2, got {rc_fs2}"
assert len((fs_home / "state" / "review-records.jsonl").read_text().splitlines()) == 1
fmgr_inproc._require_trusted_supervisor_caller = orig_inproc_auth

# (c) Trailing partial line without newline MUST refuse UnavailableError rc=1
p_home = case / "partial" / "home"
(p_home / "state").mkdir(parents=True, exist_ok=True)
(p_home / "state" / "review-records.jsonl").write_bytes(b'{"schema":"fm-review-record.v1"')
r_part = subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "verify", "--pr", pr_url, "--head", head1,
                         "--task", "task-x1", "--base", base],
                        capture_output=True, text=True,
                        env={**os.environ, "FM_HOME": str(p_home), "FM_STATE_OVERRIDE": str(p_home / "state")})
assert r_part.returncode == 1, f"partial trailing line expected rc=1, got {r_part.returncode}"

# (RC-D1-F2a-fx) Missing/corrupted override fixture without settlement tombstone MUST fail verify MISSING_FIXTURE;
# lawful fixture-retired tombstone MUST pass verify()!
wt_home = case / "fx-verify" / "home"
(wt_home / "state").mkdir(parents=True, exist_ok=True)
(wt_home / "state" / "task-x1.meta").write_text(f"worktree={case / 'wt'}\nkind=ship\nmodel=gpt-5.1\n")
v_env = {**os.environ, "FM_HOME": str(wt_home), "FM_STATE_OVERRIDE": str(wt_home / "state")}
rep_f = case / "fx-verify" / "fail.md"
rep_f.parent.mkdir(parents=True, exist_ok=True)
rep_f.write_text(f"VERDICT: FAIL head={head1}\nFAIL note.\n")
subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "review", "--pr", pr_url, "--head", head1, "--verdict", "FAIL",
                "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}',
                "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
                "--report", str(rep_f)], check=True, env=v_env)
import pty
m, s = pty.openpty()
try:
    p = subprocess.Popen(["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "Override.", "--override-reason", "Verified", "--interactive-override", "--at", str(future_ts + 300)], stdin=s, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=v_env)
    os.close(s); s = -1; p.communicate()
finally:
    if s >= 0: os.close(s)
    os.close(m)
assert p.returncode == 0
row_cw = json.loads((wt_home / "state" / "review-records.jsonl").read_text().splitlines()[-1])
fx_file = pathlib.Path(row_cw["override_fixture_path"])
fx_file.unlink()
r_missing = subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "verify", "--pr", pr_url, "--head", head1,
                            "--task", "task-x1", "--base", base, "--json"],
                           capture_output=True, text=True, env=v_env)
assert r_missing.returncode == 1 and json.loads(r_missing.stdout)["error"]["code"] == "MISSING_FIXTURE", r_missing.stdout
# Three invalid tombstone variants MUST fail MISSING_FIXTURE: unsettled PR, bad digest, non-settled reason
(wt_home / "data" / "dod").mkdir(parents=True, exist_ok=True); reg_fx = wt_home / "data" / "dod" / "dod-registry.jsonl"
base_tomb = {"schema_version": "fm-dod-registry.v1", "event": "fixture-retired", "fixture_path": str(fx_file), "fixture_sha256": row_cw["override_fixture_sha256"], "pr_url": pr_url, "head": head1, "dod_id": "", "retired_at": "2026-12-11T00:00:00Z", "reason": "settled-pr-retirement"}
for bad_t in (base_tomb, {**base_tomb, "fixture_sha256": "0"*64}, {**base_tomb, "reason": "manual-cleanup"}):
    reg_fx.write_text((json.dumps({"schema_version": "fm-dod-registry.v1", "event": "pr-settled", "pr_url": pr_url, "dod_id": "", "settled_at": "2026-12-11T00:00:00Z"}) + "\n" if bad_t is not base_tomb else "") + json.dumps(bad_t) + "\n", encoding="utf-8")
    rb_t = subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "verify", "--pr", pr_url, "--head", head1, "--task", "task-x1", "--base", base, "--json"], capture_output=True, text=True, env=v_env)
    assert rb_t.returncode == 1 and json.loads(rb_t.stdout)["error"]["code"] == "MISSING_FIXTURE", rb_t.stdout
# Now record lawful pr-settled + valid fixture-retired tombstone -> verify passes!
reg_fx.write_text(json.dumps({"schema_version": "fm-dod-registry.v1", "event": "pr-settled", "pr_url": pr_url, "dod_id": "", "settled_at": "2026-12-11T00:00:00Z"}) + "\n" + json.dumps(base_tomb) + "\n", encoding="utf-8")
r_tomb = subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "verify", "--pr", pr_url, "--head", head1, "--task", "task-x1", "--base", base, "--json"], capture_output=True, text=True, env=v_env)
assert r_tomb.returncode == 0 and json.loads(r_tomb.stdout)["basis"] == "captain-word", r_tomb.stdout + r_tomb.stderr
PY
  pass "D1 race barrier, pre-write crash/idempotent retry, fsync fault, partial JSONL line, and missing/tombstoned fixture verify pass"
}

test_d1_single_fault_sensitivity_controls() {
  python3 - "$ROOT" "$RECORD" "$PR_MERGE" "$URL" "$HEAD1" "$BASE" "$COMMIT_TS" "$TMP_ROOT" <<'PY' || fail "D1 single-fault sensitivity controls failed"
import http.server, json, os, pathlib, pty, shutil, socketserver, subprocess, sys, threading, time, urllib.parse

root, rec_bin, merge_bin, pr_url, head1, base, commit_ts_s, tmp_root = sys.argv[1:9]
commit_ts = int(commit_ts_s); future_ts = max(commit_ts, int(time.time())) + 3600
orig_rec = pathlib.Path(rec_bin).read_text(encoding="utf-8")
orig_merge = pathlib.Path(merge_bin).read_text(encoding="utf-8")
ctrl_root = pathlib.Path(tmp_root) / "d1-controls"
ctrl_root.mkdir(parents=True, exist_ok=True)

# Copy bin dir dependencies cleanly via symlink except target & readiness module under fault
def make_mutated_rec(name, old_snip, new_snip, mock_slack=False):
    assert old_snip in orig_rec, f"{name}: missing snippet {old_snip!r}"
    d = ctrl_root / name
    (d / "bin").mkdir(parents=True, exist_ok=True)
    for src in [p for p in (pathlib.Path(root) / "bin").iterdir() if p.name != "__pycache__"]:
        if src.name == "fm-review-record.py":
            (d / "bin" / src.name).write_text(orig_rec.replace(old_snip, new_snip, 1), encoding="utf-8")
            (d / "bin" / src.name).chmod(0o755)
        elif src.name == "fm-guard-readiness.py":
            shutil.copy2(src, d / "bin" / src.name)
        elif mock_slack and src.name == "fm_slack.py":
            (d / "bin" / src.name).write_text(
                src.read_text(encoding="utf-8").replace(
                    "base = 'https://slack.com/api/'",
                    "base = os.environ.get('FM_TEST_SLACK_BASE') or 'https://slack.com/api/'",
                    1,
                ),
                encoding="utf-8",
            )
        elif not (d / "bin" / src.name).exists():
            os.symlink(src, d / "bin" / src.name)
    return str(d / "bin" / "fm-review-record.py")

def run_pty(cmd, env):
    m, s = pty.openpty()
    try:
        p = subprocess.Popen(cmd, stdin=s, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
        os.close(s); s = -1; out, err = p.communicate()
    finally:
        if s >= 0: os.close(s)
        os.close(m)
    return p.returncode, out, err

# Setup one FAIL home
def setup_fail_home(tag):
    h = ctrl_root / tag / "home"
    (h / "state").mkdir(parents=True, exist_ok=True)
    rep = ctrl_root / tag / "fail.md"; rep.write_text(f"VERDICT: FAIL head={head1}\nFAIL.\n")
    env = {**os.environ, "FM_HOME": str(h), "FM_STATE_OVERRIDE": str(h / "state")}
    subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "review", "--pr", pr_url, "--head", head1, "--verdict", "FAIL", "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}', "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no", "--report", str(rep)], check=True, env=env)
    return h, env

# 1 & 2. RC-D1-F2b & RC-D1-F2d-rev
h, env = setup_fail_home("f2b")
m_rec = make_mutated_rec("f2b", "if standing_fail is not None and not override_reason:", "if False and standing_fail is not None and not override_reason:")
assert run_pty(["/usr/bin/python3", "-I", "-B", m_rec, "captain-word", "--pr", pr_url, "--head", head1, "--words", "bypass", "--interactive-override", "--at", str(future_ts + 50)], env)[0] == 0
h, env = setup_fail_home("f2d-rev")
m_rec = make_mutated_rec("f2d-rev", "def reject_review_override_reason(override_reason):", "def reject_review_override_reason(override_reason):\n    return")
rep = ctrl_root / "f2d-rev" / "pass.md"; rep.write_text(f"VERDICT: PASS head={head1}\nPASS.\n")
assert subprocess.run(["/usr/bin/python3", "-I", "-B", m_rec, "review", "--pr", pr_url, "--head", head1, "--verdict", "PASS", "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}', "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no", "--dod-grades-verified", "--skill-receipt-sha256", "1"*64, "--report", str(rep), "--override-reason", "bad"], env=env).returncode == 0

# 3-7. RC-D1-F2c-{away,quiet,taskid,actor,sandbox}
for cname, target, prep in [
    ("f2c-away", "def refuse_away(state):", lambda h, e: subprocess.run([os.path.join(root, "bin", "fm-afk-contract.sh"), "enter", "--words", "away"], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=e)),
    ("f2c-quiet", "def verify_unattended_quiet(state):", lambda h, e: subprocess.run([os.path.join(root, "bin", "fm-afk-contract.sh"), "enter"], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env={**e, "FM_AFK_MODE": "quiet"})),
    ("f2c-taskid", "def reject_worker_task_env():", lambda h, e: e.__setitem__("FM_TASK_ID", "ship-1")),
    ("f2c-actor", "def reject_non_main_actor():", lambda h, e: e.__setitem__("FM_SUPERVISION_ACTOR", "branch")),
    ("f2c-sandbox", "def reject_seatbelt_sandbox():", lambda h, e: e.__setitem__("FM_WRITE_CONFINEMENT", "seatbelt-v1")),
]:
    h = ctrl_root / cname / "home"; (h / "state").mkdir(parents=True, exist_ok=True); e = {**os.environ, "FM_HOME": str(h), "FM_STATE_OVERRIDE": str(h / "state")}; prep(h, e)
    m_rec = make_mutated_rec(cname, target, f"{target}\n    return")
    rc, o, err = run_pty(["/usr/bin/python3", "-I", "-B", m_rec, "captain-word", "--pr", pr_url, "--head", head1, "--words", "bypass", "--interactive-override", "--at", str(future_ts + 50)], e)
    assert rc == 0, f"{cname} control failed: rc={rc} {o} {err}"

# 8. RC-D1-F2c-tty: skip sys.stdin.isatty() check
h = ctrl_root / "f2c-tty" / "home"; (h / "state").mkdir(parents=True, exist_ok=True)
e = {**os.environ, "FM_HOME": str(h), "FM_STATE_OVERRIDE": str(h / "state")}
m_rec = make_mutated_rec("f2c-tty", "if interactive_override and not sys.stdin.isatty():", "if False and interactive_override and not sys.stdin.isatty():")
r = subprocess.run(["/usr/bin/python3", "-I", "-B", m_rec, "captain-word", "--pr", pr_url, "--head", head1, "--words", "pipe", "--interactive-override", "--at", str(future_ts + 50)], stdin=subprocess.DEVNULL, env=e)
assert r.returncode == 0, "RC-D1-F2c-tty control failed"

# 9. RC-D1-F2c-replay-dup: bypass check_causal_replay_lock (BOTH interactive & Slack)
h = ctrl_root / "f2c-dup" / "home"; (h / "state").mkdir(parents=True, exist_ok=True)
e = {**os.environ, "FM_HOME": str(h), "FM_STATE_OVERRIDE": str(h / "state")}
m_rec = make_mutated_rec("f2c-dup", "def check_causal_replay_lock(pr_rows, all_rows, pr, head, slack_info, interactive_override):",
                         "def check_causal_replay_lock(pr_rows, all_rows, pr, head, slack_info, interactive_override):\n    return")
rc1, _, _ = run_pty(["/usr/bin/python3", "-I", "-B", m_rec, "captain-word", "--pr", pr_url, "--head", head1, "--words", "one", "--interactive-override", "--at", str(future_ts + 50)], e)
rc2, _, _ = run_pty(["/usr/bin/python3", "-I", "-B", m_rec, "captain-word", "--pr", pr_url, "--head", head1, "--words", "two", "--interactive-override", "--at", str(future_ts + 51)], e)
assert rc1 == 0 and rc2 == 0, "RC-D1-F2c-replay-dup control failed"

# 10. RC-D1-F2c-stale-ts: bypass check_causal_timestamp_order
h, env = setup_fail_home("f2c-stale")
m_rec = make_mutated_rec("f2c-stale", "def check_causal_timestamp_order(pr_rows, head, event_epoch, head_commit_at=None):",
                         "def check_causal_timestamp_order(pr_rows, head, event_epoch, head_commit_at=None):\n    return")
rc, _, _ = run_pty(["/usr/bin/python3", "-I", "-B", m_rec, "captain-word", "--pr", pr_url, "--head", head1, "--words", "stale", "--override-reason", "safe", "--interactive-override", "--at", str(commit_ts - 10)], env)
assert rc == 0, "RC-D1-F2c-stale-ts control failed"

# 11 & 12. RC-D1-F2c-chan & RC-D1-F2c-bind via mock Slack (strict 1-gate isolation)
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode("utf-8", "replace")
        chan = dict(urllib.parse.parse_qsl(body)).get("channel", "")
        msg = ({"ts": f"{future_ts+60}.001", "user": "U99BADUSER", "channel": "D01CHANCH01", "text": f"Approve <{pr_url}> head={head1[:12]} op=merge"}
               if chan == "D01CHANCH01" else ({"ts": f"{future_ts+60}.001", "user": "U01OWNER99", "channel": "D01BIND6X01", "text": f"Approve <{pr_url}> head={head1[:6]} op=merge"}
                                              if chan == "D01BIND6X01" else {"ts": f"{future_ts+60}.001", "user": "U01OWNER99", "channel": "D01BINDCH01", "text": "wrong pr and reason"}))
        p = json.dumps({"ok": True, "messages": [msg]}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(p))); self.end_headers(); self.wfile.write(p)
    def log_message(self, *_a): return
srv = type("S", (socketserver.ThreadingMixIn, http.server.HTTPServer), {"daemon_threads": True})(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
try:
    for cname, chan_id, old_s, new_s in [
        ("f2c-chan", "D01CHANCH01", "if msg_user != owner_user or (allowed and msg_user not in allowed):", "if False and (msg_user != owner_user or (allowed and msg_user not in allowed)):"),
        ("f2c-bind", "D01BINDCH01", "def verify_slack_message_binding(remote_info, pr, head, override_reason):", "def verify_slack_message_binding(remote_info, pr, head, override_reason):\n    return"),
        ("f2c-bind-6hex", "D01BIND6X01", "([0-9a-f]{7,64})", "([0-9a-f]{6,64})"),
    ]:
        h = ctrl_root / cname / "home"; (h / "state" / "slack-watch").mkdir(parents=True, exist_ok=True); evp = h / "state" / "slack-watch" / "state.json"
        evp.write_text(json.dumps({"schema": "fm-slack-watch.v1", "channel": chan_id, "user": "U01OWNER99", "latest_override_ts": f"{future_ts+60}.001"}))
        e = {**os.environ, "FM_HOME": str(h), "FM_STATE_OVERRIDE": str(h / "state"), "SLACK_BOT_TOKEN": "xoxb-t", "FM_TEST_SLACK_BASE": f"http://127.0.0.1:{srv.server_address[1]}/api/"}
        assert subprocess.run(["/usr/bin/python3", "-I", "-B", make_mutated_rec(cname, old_s, new_s, mock_slack=True), "captain-word", "--pr", pr_url, "--head", head1, "--words", "slack", "--channel-evidence", str(evp)], env=e).returncode == 0
finally: srv.shutdown()

# 13. RC-D1-F2a-fx: skip verify_override_fixture
h, env = setup_fail_home("f2a-fx"); src_wt = ctrl_root / "f2a-fx" / "wt"; shutil.copytree(os.path.join(tmp_root, "template-wt"), src_wt)
(h / "state" / "task-x1.meta").write_text(f"worktree={src_wt}\nkind=ship\nmodel=gpt-5.1\n")
assert run_pty(["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "ovr", "--override-reason", "safe", "--interactive-override", "--at", str(future_ts + 50)], env)[0] == 0
pathlib.Path(json.loads((h / "state" / "review-records.jsonl").read_text().splitlines()[-1])["override_fixture_path"]).unlink()
m_rec = make_mutated_rec("f2a-fx", "def verify_override_fixture(home, word, rows, dod_rows=None):", "def verify_override_fixture(home, word, rows, dod_rows=None):\n    return")
assert subprocess.run(["/usr/bin/python3", "-I", "-B", m_rec, "verify", "--pr", pr_url, "--head", head1, "--task", "task-x1", "--base", base, "--json"], capture_output=True, text=True, env=env).returncode == 0

# 13b. RC-D1-F2a-tomb: bypassing require_settled=True admits unsettled tombstone rc=0!
h_tb, env_tb = setup_fail_home("f2a-tomb"); src_tb = ctrl_root / "f2a-tomb" / "wt"; shutil.copytree(os.path.join(tmp_root, "template-wt"), src_tb)
(h_tb / "state" / "task-x1.meta").write_text(f"worktree={src_tb}\nkind=ship\nmodel=gpt-5.1\n")
assert run_pty(["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "ovr", "--override-reason", "safe", "--interactive-override", "--at", str(future_ts + 50)], env_tb)[0] == 0
row_tb = json.loads((h_tb / "state" / "review-records.jsonl").read_text().splitlines()[-1]); fx_tb = row_tb["override_fixture_path"]; pathlib.Path(fx_tb).unlink()
(h_tb / "data" / "dod").mkdir(parents=True, exist_ok=True); (h_tb / "data" / "dod" / "dod-registry.jsonl").write_text(json.dumps({"schema_version": "fm-dod-registry.v1", "event": "fixture-retired", "fixture_path": fx_tb, "fixture_sha256": row_tb["override_fixture_sha256"], "pr_url": pr_url, "head": head1, "retired_at": "2026-12-11T00:00:00Z", "reason": "settled-pr-retirement"}) + "\n")
m_tomb = make_mutated_rec("f2a-tomb", "review_rows=rows, state_dir=state_dir(home), require_settled=True,", "review_rows=rows, state_dir=state_dir(home), require_settled=False,")
assert subprocess.run(["/usr/bin/python3", "-I", "-B", m_tomb, "verify", "--pr", pr_url, "--head", head1, "--task", "task-x1", "--base", base], capture_output=True, env=env_tb).returncode == 0

# 14. RC-D1-F2d-atom: both real atomic rollback on unwritable fixture dir AND mutated pre-fixture append sensitivity control
h, env = setup_fail_home("f2d-atom"); (h / "data" / "regression-fixtures").mkdir(parents=True, exist_ok=True); (h / "data" / "regression-fixtures").chmod(0o555)
try:
    assert run_pty(["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "atom", "--override-reason", "safe", "--interactive-override", "--at", str(future_ts + 60)], env)[0] != 0
    assert not any(r["kind"] == "captain-word" for r in [json.loads(l) for l in (h / "state" / "review-records.jsonl").read_text().splitlines()])
    d_atom = ctrl_root / "f2d-atom-mut"; (d_atom / "bin").mkdir(parents=True, exist_ok=True)
    orig_store = pathlib.Path(root, "bin", "fm_dod_store.py").read_text(encoding="utf-8")
    old_order = '        row = build_row_fn(fx_path_str, fx_sha); review_validator(row)\n        _write_and_fsync_ledger_line(rfd, (json.dumps(row, separators=(",", ":"), ensure_ascii=True) + "\\n").encode("ascii"))'
    anchor = "        if fx_bytes is not None:"
    assert old_order in orig_store and anchor in orig_store, "f2d-atom mutation anchor not found"
    faulty = orig_store.replace(old_order, "        # moved", 1).replace(anchor, '        row = build_row_fn("", ""); review_validator(row)\n        _write_and_fsync_ledger_line(rfd, (json.dumps(row, separators=(",", ":"), ensure_ascii=True) + "\\n").encode("ascii"))\n        if fx_bytes is not None:', 1)
    for src in [p for p in (pathlib.Path(root) / "bin").iterdir() if p.name != "__pycache__"]:
        if src.name == "fm_dod_store.py": (d_atom / "bin" / src.name).write_text(faulty, encoding="utf-8")
        elif src.name in ("fm-review-record.py", "fm-guard-readiness.py"): shutil.copy2(src, d_atom / "bin" / src.name)
        elif not (d_atom / "bin" / src.name).exists(): os.symlink(src, d_atom / "bin" / src.name)
    assert run_pty(["/usr/bin/python3", "-I", "-B", str(d_atom / "bin" / "fm-review-record.py"), "captain-word", "--pr", pr_url, "--head", head1, "--words", "atom-leak", "--override-reason", "safe", "--interactive-override", "--at", str(future_ts + 61)], env)[0] != 0
    assert any(r["kind"] == "captain-word" and r["words"] == "atom-leak" for r in [json.loads(l) for l in (h / "state" / "review-records.jsonl").read_text().splitlines()])
finally: (h / "data" / "regression-fixtures").chmod(0o755)

# 15 & 16. RC-D1-F2e & RC-D1-F2e-auth on bin/fm-pr-merge.sh copy
m_case = ctrl_root / "merge-ctrl"; (m_case / "bin").mkdir(parents=True, exist_ok=True); (m_case / "home" / "state").mkdir(parents=True, exist_ok=True); (m_case / "home" / "data").mkdir(parents=True, exist_ok=True); (m_case / "fakebin").mkdir(parents=True, exist_ok=True)
src_wt = m_case / "wt"; shutil.copytree(os.path.join(tmp_root, "template-wt"), src_wt); (m_case / "home" / "state").chmod(0o700)
(m_case / "home" / "state" / "task-x1.meta").write_text(f"worktree={src_wt}\nkind=ship\nmodel=gpt-5.1\nbranch=fm/fixture\nmode=direct-PR\npr={pr_url}\n"); (m_case / "home" / "state" / "task-x1.meta").chmod(0o600)
for src in [p for p in (pathlib.Path(root) / "bin").iterdir() if p.name != "__pycache__"]:
    if src.name == "fm-pr-merge.sh": continue
    if src.name in ("fm-pr-poll.sh", "fm-guard-readiness.py", "fm-review-record.py"): shutil.copy2(src, m_case / "bin" / src.name)
    elif not (m_case / "bin" / src.name).exists(): os.symlink(src, m_case / "bin" / src.name)
shutil.copy2(os.path.join(tmp_root, "slack-green", "fakebin", "gh"), m_case / "fakebin" / "gh"); shutil.copy2(os.path.join(tmp_root, "slack-green", "fakebin", "gh-axi"), m_case / "fakebin" / "gh-axi"); os.symlink(shutil.which("jq"), m_case / "fakebin" / "jq")
m_env = {**os.environ, "FM_HOME": str(m_case / "home"), "FM_STATE_OVERRIDE": str(m_case / "home" / "state"), "FM_ROOT_OVERRIDE": root, "FM_TEST_GH_LOG": str(m_case / "gh.log"), "FM_TEST_GH_MERGED_FILE": str(m_case / "gh.merged"), "FM_TEST_GH_HEAD_VAL": head1, "FM_TEST_GH_BASE_VAL": base, "FM_PR_GITHUB_MERGEABLE_RETRY_DELAY": "0", "PATH": f"{m_case / 'fakebin'}:{os.environ.get('PATH', '')}"}
run_pty(["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr_url, "--head", head1, "--words", "Merge.", "--interactive-override", "--at", str(future_ts + 70)], m_env)

# F2e & F2e-auth
for mname, old_m, new_m, xenv in [
    ("fm-pr-merge-f2e.sh", "rev_flags=(--review-only --standing-merge)", "rev_flags=()", {}),
    ("fm-pr-merge-f2ea.sh", 'require_attended_override_context || return "$?"', "true", {"FM_AUTONOMOUS_LOOP": "1"}),
]:
    (m_case / "gh.merged").unlink(missing_ok=True); assert old_m in orig_merge; mf = m_case / "bin" / mname; mf.write_text(orig_merge.replace(old_m, new_m, 1), encoding="utf-8"); mf.chmod(0o755)
    assert subprocess.run(["/bin/bash", "-p", str(mf), "task-x1", pr_url, *(["--allow-captain-word"] if xenv else [])], stdin=subprocess.DEVNULL, capture_output=True, text=True, env={**m_env, **xenv}).returncode == 0

# 17. RC-D3-F4b-ovr: ignoring FM_DATA_OVERRIDE writes fixture outside $FM_DATA_OVERRIDE
d_ovr = ctrl_root / "f4b-ovr"
(d_ovr / "bin").mkdir(parents=True, exist_ok=True)
orig_store = pathlib.Path(root, "bin", "fm_dod_store.py").read_text(encoding="utf-8")
old_ovr = 'os.environ.get("FM_DATA_OVERRIDE", "")'
assert old_ovr in orig_store, "FM_DATA_OVERRIDE anchor missing"
for src in [p for p in (pathlib.Path(root) / "bin").iterdir() if p.name != "__pycache__"]:
    if src.name == "fm_dod_store.py":
        (d_ovr / "bin" / src.name).write_text(orig_store.replace(old_ovr, '""', 1), encoding="utf-8")
    elif src.name in ("fm-review-record.py", "fm-guard-readiness.py"):
        shutil.copy2(src, d_ovr / "bin" / src.name)
    elif not (d_ovr / "bin" / src.name).exists():
        os.symlink(src, d_ovr / "bin" / src.name)
h_ovr, env_ovr = setup_fail_home("f4b-ovr-home")
ovr_dest = ctrl_root / "ovr-dir"
rc_o, _, err_o = run_pty(["/usr/bin/python3", "-I", "-B", str(d_ovr / "bin" / "fm-review-record.py"), "captain-word", "--pr", pr_url, "--head", head1,
                          "--words", "Ovr bypass", "--override-reason", "safe", "--interactive-override", "--at", str(future_ts + 80)],
                         {**env_ovr, "FM_DATA_OVERRIDE": str(ovr_dest)})
assert rc_o == 0, f"f4b-ovr control run failed: {err_o}"
cw_ovr_row = json.loads((h_ovr / "state" / "review-records.jsonl").read_text().splitlines()[-1])
assert str(ovr_dest) not in cw_ovr_row["override_fixture_path"], f"FM_DATA_OVERRIDE should be bypassed in fault control: {cw_ovr_row}"

# 18. RC-D1-lock-recheck-fail: skipping fcntl.flock in _open_locked_jsonl allows post-FAIL un-reasoned captain-word commit race
def make_mutated_store(name, old_s, new_s):
    d = ctrl_root / name; (d / "bin").mkdir(parents=True, exist_ok=True); assert old_s in orig_store, f"{name}: missing {old_s!r}"
    for src in [p for p in (pathlib.Path(root) / "bin").iterdir() if p.name != "__pycache__"]:
        if src.name == "fm_dod_store.py": (d / "bin" / src.name).write_text(orig_store.replace(old_s, new_s, 1), encoding="utf-8")
        elif src.name in ("fm-review-record.py", "fm-guard-readiness.py"): shutil.copy2(src, d / "bin" / src.name)
        elif not (d / "bin" / src.name).exists(): os.symlink(src, d / "bin" / src.name)
    return d / "bin"
flock_bin = make_mutated_store("f2-lock", "fcntl.flock(fd, fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH); yield fd", "pass; yield fd")
h_lk = ctrl_root / "f2-lock" / "home"; (h_lk / "state").mkdir(parents=True, exist_ok=True); rep_lk = ctrl_root / "f2-lock" / "fail.md"; rep_lk.write_text(f"VERDICT: FAIL head={head1}\nLock race FAIL.\n")
env_lk = {**os.environ, "FM_HOME": str(h_lk), "FM_STATE_OVERRIDE": str(h_lk / "state")}
import importlib.util as _ilu
sys.path.insert(0, str(flock_bin))
spec_lk = _ilu.spec_from_file_location("ds_lk", flock_bin / "fm_dod_store.py"); ds_lk = _ilu.module_from_spec(spec_lk); sys.modules["fm_dod_store"] = ds_lk; spec_lk.loader.exec_module(ds_lk)
spec_rr = _ilu.spec_from_file_location("rr_lk", flock_bin / "fm-review-record.py"); rr_lk = _ilu.module_from_spec(spec_rr); spec_rr.loader.exec_module(rr_lk)
sys.path.pop(0)
ev_entered, ev_fail_done = threading.Event(), threading.Event()
orig_read_lk = ds_lk.read_review_rows
def paused_read_lk(fd, validator=None):
    rows = orig_read_lk(fd, validator=validator)
    if not ev_entered.is_set(): ev_entered.set(); ev_fail_done.wait()
    return rows
ds_lk.read_review_rows = paused_read_lk
def fail_sub():
    try:
        ev_entered.wait()
        subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "review", "--pr", pr_url, "--head", head1, "--verdict", "FAIL", "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}', "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no", "--report", str(rep_lk)], check=True, env=env_lk)
    finally:
        ev_fail_done.set()
t_lk = threading.Thread(target=fail_sub); t_lk.start()
old_isatty = sys.stdin.isatty; old_argv = sys.argv; os.environ["FM_HOME"] = str(h_lk); os.environ["FM_STATE_OVERRIDE"] = str(h_lk / "state"); sys.stdin.isatty = lambda: True
fmgr_lk = rr_lk._load_guard_readiness_module(h_lk)
orig_lk_auth = fmgr_lk._require_trusted_supervisor_caller
fmgr_lk._require_trusted_supervisor_caller = lambda *a, **kw: None
try:
    sys.argv = [str(flock_bin / "fm-review-record.py"), "captain-word", "--pr", pr_url, "--head", head1, "--words", "Race post-FAIL", "--interactive-override", "--at", str(future_ts + 90)]
    rc_lk = rr_lk.main()
finally:
    fmgr_lk._require_trusted_supervisor_caller = orig_lk_auth
    sys.stdin.isatty = old_isatty; sys.argv = old_argv; ds_lk.read_review_rows = orig_read_lk
t_lk.join()
lk_rows = [json.loads(l) for l in (h_lk / "state" / "review-records.jsonl").read_text().splitlines() if l.strip()]
f_idx = next(i for i, r in enumerate(lk_rows) if r["kind"] == "review" and r["verdict"] == "FAIL")
c_idx = next(i for i, r in enumerate(lk_rows) if r["kind"] == "captain-word")
assert rc_lk == 0 and c_idx > f_idx, f"RC-D1-lock-recheck-fail control did not admit post-FAIL race: rc={rc_lk} rows={lk_rows}"

# 19. RC-D1-partial-tail: ignoring missing trailing newline in _read_jsonl_fd clears verify rc=0 on truncated ledger
part_bin = make_mutated_store("f2-part", 'if not raw.endswith(b"\\n"): raise RegistryError(err_code, f"{label} line {lineno} is incomplete (missing newline)", 1)', 'if not raw.endswith(b"\\n"): continue')
h_pt = ctrl_root / "f2-part" / "home"; (h_pt / "state").mkdir(parents=True, exist_ok=True); src_pt = ctrl_root / "f2-part" / "wt"; shutil.copytree(os.path.join(tmp_root, "template-wt"), src_pt)
(h_pt / "state" / "task-x1.meta").write_text(f"worktree={src_pt}\nkind=ship\nmodel=gpt-5.1\n")
env_pt = {**os.environ, "FM_HOME": str(h_pt), "FM_STATE_OVERRIDE": str(h_pt / "state")}
rep_pt = ctrl_root / "f2-part" / "pass.md"; rep_pt.write_text(f"VERDICT: PASS head={head1}\nPASS.\n")
subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "review", "--pr", pr_url, "--head", head1, "--verdict", "PASS", "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}', "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no", "--dod-grades-verified", "--skill-receipt-sha256", "2"*64, "--report", str(rep_pt)], check=True, env=env_pt)
with open(h_pt / "state" / "review-records.jsonl", "ab") as fh: fh.write(b'{"schema":"fm-review-record.v1"')
assert subprocess.run(["/usr/bin/python3", "-I", "-B", rec_bin, "verify", "--pr", pr_url, "--head", head1, "--task", "task-x1", "--base", base], capture_output=True, env=env_pt).returncode == 1
assert subprocess.run(["/usr/bin/python3", "-I", "-B", str(part_bin / "fm-review-record.py"), "verify", "--pr", pr_url, "--head", head1, "--task", "task-x1", "--base", base], capture_output=True, env=env_pt).returncode == 0
PY
  pass "D1 single-fault sensitivity controls prove every refusal guard flips to pass on single-gate bypass"
}

cw_test_cases=(test_d1_slack_green_channel_binding_and_postures test_d1_tty_pty_matrix_and_posture_refusals test_d1_race_and_crash_recovery_and_fixture_integrity test_d1_single_fault_sensitivity_controls)
fm_test_run_cases "${cw_test_cases[@]}" -- "$@"
