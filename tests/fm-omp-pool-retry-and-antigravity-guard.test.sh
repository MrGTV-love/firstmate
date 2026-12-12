#!/usr/bin/env bash
# Behavior, parity, WAL non-mutation, and 28 atomic single-fault sensitivity
# tests for Antigravity/Gemini refusal on omp (G1), bounded openai-codex pooled
# 400 model_not_found retry (G2), and guard registry S1/S2 site wiring (G3).
# Strictly uses synthetic SQLite stores in TMP_ROOT; never reads or touches ~/.omp/agent/agent.db.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=bin/fm-api-key-guard-lib.sh
. "$ROOT/bin/fm-api-key-guard-lib.sh"
# shellcheck source=bin/fm-dispatch-capacity-lib.sh
. "$ROOT/bin/fm-dispatch-capacity-lib.sh"
# shellcheck source=bin/fm-spawn-harness-launch-lib.sh
. "$ROOT/bin/fm-spawn-harness-launch-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-omp-pool-retry-guard)
export PI_CODING_AGENT_DIR='' OMP_PROFILE='' PI_PROFILE=''

write_fake_harnesses() {  # <fakebin> <logdir>
  local fb=$1 ld=$2
  mkdir -p "$fb" "$ld"
  cat > "$fb/omp" <<'PY'
#!/usr/bin/env python3
import json, os, re, sqlite3, sys, time
from pathlib import Path
args = sys.argv[1:]
ld = Path(os.environ["HOME"]).parent / "logs"
ld.mkdir(parents=True, exist_ok=True)
if args and args[0] == "--version":
    print("omp/19.5.1"); sys.exit(0)
if args and args[0] == "models":
    print(json.dumps({"models": [
        {"provider": "openai-codex", "id": "gpt-6.1-sol", "selector": "openai-codex/gpt-6.1-sol"},
        {"provider": "openai-codex", "id": "gpt-6-astra", "selector": "openai-codex/gpt-6-astra"},
        {"provider": "zai", "id": "glm-5.4", "selector": "zai/glm-5.4"},
        {"provider": "lab", "id": "native-model", "selector": "lab/native-model"},
        {"provider": "ollama", "id": "qwen3:8b", "selector": "ollama/qwen3:8b"},
    ]}))
    sys.exit(0)
def opt(flag):
    return args[args.index(flag) + 1] if flag in args else ""
model = opt("--model")
sdir = opt("--session-dir")
agent_dir = os.environ.get("PI_CODING_AGENT_DIR", "")
cred_rows = []
if agent_dir and Path(agent_dir, "agent.db").is_file():
    conn = sqlite3.connect(str(Path(agent_dir) / "agent.db"))
    try:
        cred_rows = conn.execute(
            "SELECT id, provider, identity_key, data FROM auth_credentials ORDER BY id ASC"
        ).fetchall()
    finally:
        conn.close()
entry = {
    "harness": "omp",
    "model": model,
    "agent_dir": agent_dir,
    "omp_profile": os.environ.get("OMP_PROFILE"),
    "pi_profile": os.environ.get("PI_PROFILE"),
    "db_mode": oct(os.stat(Path(agent_dir) / "agent.db").st_mode & 0o777) if agent_dir and Path(agent_dir, "agent.db").is_file() else None,
    "dir_mode": oct(os.stat(agent_dir).st_mode & 0o777) if agent_dir and Path(agent_dir).is_dir() else None,
    "cred_rows": [{"id": r[0], "provider": r[1], "key": r[2], "data": r[3]} for r in cred_rows],
}
with open(ld / "calls.jsonl", "a", encoding="utf-8") as fh:
    fh.write(json.dumps(entry) + "\n")
mode_file = ld / "omp.scenario"
scenario = mode_file.read_text(encoding="utf-8").strip() if mode_file.is_file() else "pass"
idx_file = ld / "call_idx"
idx = int(idx_file.read_text(encoding="utf-8")) + 1 if idx_file.is_file() else 1
idx_file.write_text(str(idx), encoding="utf-8")
cwd = Path.cwd()
skill_path = cwd / ".claude/skills/assess-done-and-grade/SKILL.md"
provider, mname = model.split("/", 1) if "/" in model else ("custom", model)
fmt = (cwd / "report-format.md").read_text(encoding="utf-8")
head = [l.split("head=")[1].strip("` ") for l in fmt.splitlines() if "head=" in l][0]
ids = re.findall(r"^- (\S+) \((?:mandatory|supporting)(?:, after-merge)?\)$", fmt, re.M) or ["G1"]
def write_session(lines):
    rec = Path(sdir) / f"{time.time_ns()}_{idx}.jsonl"
    rec.parent.mkdir(parents=True, exist_ok=True)
    rec.write_text("\n".join(json.dumps(x) for x in lines) + "\n", encoding="utf-8")
def write_pass_artifacts(shell_call=False, omit_receipt=False):
    lines = [{"type": "message", "message": {"role": "user", "content": [{"type": "text", "text": args[-1] if args else ""}]}}]
    if not omit_receipt:
        lines += [
            {"type": "message", "message": {"role": "assistant", "provider": provider, "model": mname, "content": [
                {"type": "toolCall", "id": "c1", "name": "read", "arguments": {"path": "skill://assess-done-and-grade"}}]}},
            {"type": "message", "message": {"role": "toolResult", "toolCallId": "c1", "toolName": "read",
                                            "details": {"resolvedPath": str(skill_path)}}},
        ]
    if shell_call:
        lines.append({"type": "message", "message": {"role": "assistant", "provider": provider, "model": mname, "content": [
            {"type": "toolCall", "id": "cb", "name": "bash", "arguments": {"command": "echo nope"}}]}})
    lines.append({"type": "message", "message": {"role": "assistant", "provider": provider, "model": mname, "content": [
        {"type": "text", "text": "VERDICT: PASS"}]}})
    write_session(lines)
    (cwd / "review.md").write_text("\n".join([
        f"VERDICT: PASS head={head}",
        *[f"DoD {i}: Passed - fixture" for i in ids],
        "loosens a deny or allow list: no",
        "widens what a guard permits: no",
        "touches customer data, billing or spend: no",
        "Protected class: no - fixture",
        "VERDICT: PASS",
        "",
    ]), encoding="utf-8")
tok = cred_rows[0][3] if len(cred_rows) == 1 else ""
if scenario == "pool-retry-2-pass" and tok in ("tok-cred1", "tok-dup1", "tok-null1"):
    write_session([{"type": "message", "message": {"role": "assistant", "stopReason": "error", "errorStatus": 400,
        "errorMessage": '400 {"error":{"code":"model_not_found","message":"The model does not exist"}}'}}])
    print('400 {"status":400,"error":{"code":"model_not_found","message":"The model does not exist"}}', file=sys.stderr)
    sys.exit(1)
if scenario == "pool-chatgpt-msg" and idx == 1:
    print(f"The '{model}' model is not supported when using Codex with a ChatGPT account.", file=sys.stderr)
    sys.exit(1)
if scenario == "pool-plain-400-mnf" and idx == 1:
    print("400 model_not_found", file=sys.stderr)
    sys.exit(1)
if scenario == "pool-req-id-collision" and idx == 1:
    err_json = json.dumps({"status": 400, "error": {"code": "model_not_found", "message": "The model does not exist"}, "request_id": "req_429_401"})
    write_session([{"type": "message", "message": {"role": "assistant", "stopReason": "error", "errorStatus": 400, "errorMessage": err_json}}])
    print(err_json, file=sys.stderr)
    sys.exit(1)
if scenario == "pool-all-mnf":
    print('{"status":400,"error":{"code":"model_not_found","message":"The model does not exist"}}', file=sys.stderr)
    sys.exit(1)
if scenario == "halt-404-json":
    print('{"status":404,"error":{"code":"not_found","message":"Route /v1/models not found"}}', file=sys.stderr)
    sys.exit(1)
if scenario == "halt-404-plain":
    print("404 Not Found: session path missing", file=sys.stderr)
    sys.exit(1)
if scenario == "halt-non-model-400":
    print('{"status":400,"error":{"code":"missing_required_parameter","message":"Missing messages"}}', file=sys.stderr)
    sys.exit(1)
if scenario == "halt-429-noisy":
    print('{"status":429,"error":{"code":"usage_limit_reached","message":"model_not_found rate noise"}}', file=sys.stderr)
    sys.exit(1)
if scenario in ("halt-401", "halt-403", "halt-500"):
    code = scenario.split("-")[1]
    print(f"HTTP {code} Error: unauthorized_or_server", file=sys.stderr)
    sys.exit(1)
if scenario == "halt-sleep-timeout":
    # fixed-wait: product-timeout - trigger FM_REVIEW_RUNNER_TIMEOUT 124 kill gate
    time.sleep(5)
    sys.exit(1)
if scenario == "halt-tamper-with-400" and idx == 1:
    p = cwd / "contract.md"
    p.chmod(0o644); p.write_text("tampered\n", encoding="utf-8")
    print('{"status":400,"error":{"code":"model_not_found","message":"The model does not exist"}}', file=sys.stderr)
    sys.exit(1)
if scenario == "halt-shell-call":
    write_pass_artifacts(shell_call=True)
    sys.exit(1)
if scenario == "halt-missing-receipt-rc0":
    write_pass_artifacts(omit_receipt=True)
    sys.exit(0)
write_pass_artifacts()
sys.exit(0)
PY
  cat > "$fb/agy" <<'PY'
#!/usr/bin/env python3
import json, os, re, sys, time
from pathlib import Path
args = sys.argv[1:]
ld = Path(os.environ["HOME"]).parent / "logs"
ld.mkdir(parents=True, exist_ok=True)
if args and args[0] == "--version":
    print("agy/1.0.0"); sys.exit(0)
if args and args[0] == "models":
    if "--json" in args:
        print(json.dumps({"models": [{"provider": "google", "id": "gemini-3.1-pro", "selector": "google/gemini-3.1-pro"}]}))
    else:
        print("gemini-3.1-pro\ngoogle/gemini-3.1-pro\ngemini-4-neon-xhigh")
    sys.exit(0)
model = args[args.index("--model") + 1] if "--model" in args else "gemini-4-neon-xhigh"
prompt = args[args.index("-p") + 1] if "-p" in args else ""
with open(ld / "calls.jsonl", "a", encoding="utf-8") as fh:
    fh.write(json.dumps({"harness": "agy", "model": model}) + "\n")
cid = f"agy-conv-{time.time_ns()}"
app = Path(os.environ.get("AGY_APP_DATA_DIR") or (Path.home() / ".gemini/antigravity-cli"))
tr = app / "brain" / cid / ".system_generated/logs/transcript.jsonl"
tr.parent.mkdir(parents=True, exist_ok=True)
cwd = Path.cwd()
skill_path = str(cwd / ".agents/skills/assess-done-and-grade/SKILL.md")
head_m = re.search(r"at (?:head|target) ([0-9a-f]{40,64})", prompt)
head = head_m.group(1) if head_m else "a" * 40
tr.write_text("\n".join([
    json.dumps({"step_index": 0, "type": "USER_INPUT", "content": prompt}),
    json.dumps({"step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "model": model, "tool_calls": [{"name": "read_file", "args": {"Path": json.dumps(skill_path)}}]}),
    json.dumps({"step_index": 2, "type": "GENERIC", "source": "MODEL", "error": None, "content": "# Assess"}),
    json.dumps({"step_index": 3, "type": "PLANNER_RESPONSE", "source": "MODEL", "model": model}),
]) + "\n", encoding="utf-8")
(cwd / "review.md").write_text(f"VERDICT: PASS head={head}\nDoD G1: Passed - agy\nloosens a deny or allow list: no\nwidens what a guard permits: no\ntouches customer data, billing or spend: no\nProtected class: no - agy\nVERDICT: PASS\n", encoding="utf-8")
print(json.dumps({"conversation_id": cid, "status": "SUCCESS"}))
PY
  chmod +x "$fb/omp" "$fb/agy"
}

SELECTOR_VECTORS=$(cat <<'VEC'
google/gemini-3.1-pro|1|1
google/gemma-3|1|1
google-antigravity/gemini-3.1-pro|1|1
google-gemini-cli/gemini-3-pro|1|1
google-vertex/gemini-3-pro|1|1
google-ai-studio/gemini-2.5-pro|1|1
antigravity/gemini-3.1-pro-high|1|1
gemini/gemini-4-neon|1|1
openrouter/google/gemini-3.1-pro|1|1
custom/antigravity-pro|1|1
openrouter/google/gemma-3|0|1
openai/gpt-6.1-sol|0|1
deepseek/deepseek-chat|0|1
gemini-4-neon-xhigh|1|1
gemini3|1|1
gemini3.1-pro|1|1
gemini_2_5_flash|1|1
antigravity|1|1
antigravity2|1|1
  Google-Antigravity / Gemini-3.1-Pro : High  |1|1
  GEMINI-4-NEON-XHIGH:xhigh  |1|1
openai-codex/gpt-6.1-sol|0|0
 openai-codex / gpt-6.1-sol:high |0|0
zai/glm-5.4|0|0
lab/native-model|0|0
ollama/qwen3:8b|0|0
claude-bridge/claude-opus-4-6|0|0
astra|0|0
geminiexpert|0|0
default|0|0
|0|0
VEC
)

build_case_pack() {  # <case_dir> <harness> <model>
  local cd=$1 h=$2 m=$3 head
  mkdir -p "$cd/home/config" "$cd/home/data" "$cd/home/state" "$cd/pack" "$cd/wt" "$cd/logs" "$cd/agy-data"
  fm_git_init_commit "$cd/wt"
  head=$(git -C "$cd/wt" rev-parse HEAD)
  jq -cn --arg h "$h" --arg m "$m" '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":$h,"model":$m,"effort":"high"}]}]}' > "$cd/home/config/crew-dispatch.json"
  printf '# Contract\n- **G1** test *(mandatory)*\n' > "$cd/pack/contract.md"
  printf 'diff --git a/a b/a\n' > "$cd/pack/pr.diff"
  printf 'checks ok\n' > "$cd/pack/ci-evidence.md"
  printf 'mandatory now G1\n' > "$cd/pack/dod-items.txt"
  printf '%s\n' "$head"
}

seed_pool_db() {  # <db_path> <mode: wal|delete> <spec_json>
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, shutil, sqlite3, sys
db, jmode, rows = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
conn = sqlite3.connect(db)
conn.executescript(f"""
PRAGMA journal_mode = {jmode};
CREATE TABLE auth_schema_version (id INTEGER PRIMARY KEY CHECK (id = 1), version INTEGER NOT NULL);
INSERT INTO auth_schema_version (id, version) VALUES (1, 9);
CREATE TABLE schema_version (version INTEGER NOT NULL);
INSERT INTO schema_version (version) VALUES (8);
CREATE TABLE auth_change_revision (id INTEGER PRIMARY KEY CHECK (id = 1), revision INTEGER NOT NULL);
INSERT INTO auth_change_revision (id, revision) VALUES (1, 0);
CREATE TABLE auth_credentials (
  id INTEGER PRIMARY KEY AUTOINCREMENT, provider TEXT NOT NULL, credential_type TEXT NOT NULL,
  data TEXT NOT NULL, disabled_cause TEXT DEFAULT NULL, identity_key TEXT DEFAULT NULL,
  created_at INTEGER NOT NULL DEFAULT 1, updated_at INTEGER NOT NULL DEFAULT 1, salt BLOB
);
CREATE TABLE auth_credential_blocks (credential_id INTEGER, model_key TEXT, reason TEXT, blocked_at INTEGER, expires_at INTEGER, PRIMARY KEY (credential_id, model_key));
CREATE TABLE cache (key TEXT PRIMARY KEY, value TEXT, updated_at INTEGER);
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE model_usage (model TEXT PRIMARY KEY, count INTEGER DEFAULT 0, updated_at INTEGER);
""")
for r in rows:
    conn.execute(
        "INSERT INTO auth_credentials (provider, credential_type, data, disabled_cause, identity_key, created_at, updated_at, salt) VALUES (?, 'oauth', ?, ?, ?, 1, 2, X'0102')",
        (r["provider"], r["data"], r.get("disabled"), r.get("key")),
    )
conn.commit()
if jmode == "wal":
    # Force non-empty -wal and -shm companions to remain on disk un-checkpointed.
    conn.execute("PRAGMA wal_autocheckpoint = 0")
    conn.commit()
    rconn = sqlite3.connect(db)
    rconn.execute("BEGIN DEFERRED").fetchall()
    rconn.execute("SELECT count(*) FROM auth_credentials").fetchall()
    conn.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('wal_probe', 'active')")
    conn.commit()
    conn.close()
    wal_bytes = open(db + "-wal", "rb").read() if os.path.exists(db + "-wal") else b""
    shm_bytes = open(db + "-shm", "rb").read() if os.path.exists(db + "-shm") else b""
    db_bytes = open(db, "rb").read()
    rconn.close()
    if wal_bytes and not os.path.exists(db + "-wal"):
        open(db, "wb").write(db_bytes); open(db + "-wal", "wb").write(wal_bytes)
        if shm_bytes: open(db + "-shm", "wb").write(shm_bytes)
else:
    conn.close()
PY
}

snapshot_stat_sig() {  # <db_path>
  python3 - "$1" <<'PY'
import hashlib, os, sys
from pathlib import Path
out = {}
for suf in ("", "-wal", "-shm"):
    p = Path(sys.argv[1] + suf)
    if p.exists():
        st = os.lstat(p)
        out[suf or ".db"] = [hashlib.sha256(p.read_bytes()).hexdigest(), st.st_mtime_ns, st.st_ino]
print(repr(out))
PY
}

test_g1_shared_selector_vector_parity() {
  local selector exp_ag exp_rt out rc got_ag got_rt
  while IFS='|' read -r selector exp_ag exp_rt; do
    out=$(fm_omp_antigravity_gemini_check "$selector" 2>&1); rc=$?
    got_ag=0; [ "$rc" -eq 0 ] || got_ag=1
    [ "$got_ag" = "$exp_ag" ] || fail "Bash ag check mismatch on '$selector': got=$got_ag exp=$exp_ag ($out)"
    if [ "$exp_ag" -eq 1 ]; then
      assert_contains "$out" 'agy' "Bash ag check refusal for '$selector' must name agy"
    fi
    out=$(fm_omp_api_billing_route_check "$selector" 2>&1); rc=$?
    got_rt=0; [ "$rc" -eq 0 ] || got_rt=1
    [ "$got_rt" = "$exp_rt" ] || fail "Bash route check mismatch on '$selector': got=$got_rt exp=$exp_rt ($out)"
  done <<<"$SELECTOR_VECTORS"

  python3 - "$ROOT/bin/fm-review-runner.py" "$SELECTOR_VECTORS" <<'PY' || fail "Python selector parity failed"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("rr", sys.argv[1])
rr = importlib.util.module_from_spec(spec); spec.loader.exec_module(rr)
for line in sys.argv[2].splitlines():
    sel, exp_ag, _ = line.split("|")
    got = 1 if rr.is_antigravity_or_gemini_model(sel) else 0
    assert got == int(exp_ag), f"Python parity mismatch on {sel!r}: got={got} exp={exp_ag}"
PY
  pass "G1 shared inline selector vector table agrees 100% across Bash and Python"
}

test_g1_dispatch_control_spawn_and_runner_paths() {
  local cd head fb out rc
  cd="$TMP_ROOT/g1-runner"
  fb="$cd/fakebin"
  head=$(build_case_pack "$cd" agy google/gemini-3.1-pro)
  write_fake_harnesses "$fb" "$cd/logs"

  # 1. Happy paths: agy on Gemini/Antigravity, omp on zai/lab/ollama/claude-bridge/astra.
  out=$(HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
    AGY_APP_DATA_DIR="$cd/agy-data" FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
    python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" google/gemini-3.1-pro 2>&1) || fail "agy happy path failed: $out"
  assert_contains "$out" "served-model: google/gemini-3.1-pro" "agy must serve Antigravity models cleanly"

  local pm
  for pm in zai/glm-5.4 lab/native-model ollama/qwen3:8b claude-bridge/claude-opus-4-6 astra; do
    jq -cn --arg m "$pm" '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":$m,"effort":"high"}]}]}' > "$cd/home/config/crew-dispatch.json"
    out=$(HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
      FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
      python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" "$pm" 2>&1) || fail "omp permitted $pm failed: $out"
    assert_contains "$out" "skill-receipt-sha256:" "permitted omp route $pm must complete cleanly"
  done

  # 2. Runner refusals in both review() and --dod standalone_review() with 0 omp calls.
  : > "$cd/logs/calls.jsonl"
  jq -cn '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"google/gemini-3.1-pro-preview","effort":"high"},{"harness":"omp","model":"gemini-4-neon-xhigh","effort":"high"}]}]}' > "$cd/home/config/crew-dispatch.json"
  for pm in google/gemini-3.1-pro-preview gemini-4-neon-xhigh; do
    rc=0; out=$(HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
      FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
      python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" "$pm" 2>&1) || rc=$?
    expect_code 2 "$rc" "runner review() must exit 2 for omp+$pm: $out"
    assert_contains "$out" "agy" "runner review() refusal must name agy"
  done
  local dod_reg="$cd/dod-reg.jsonl"
  cat > "$cd/pack/dod-full.md" <<'EOF'
# Acceptance Contract

## Definition Of Done

### User Outcome Achieved

- Problem: Standalone deliverable verification must enforce runner contract gates.
- Required change: Add verifiable artifact output.
- Scope: Limited to output.txt.
- Deliverables: output.txt

- **G1** Sample output file exists and passes verification *(mandatory)*
  - Basis: Policy [inferred: A1].
  - Expected: `output.txt` exists with result marker.
  - Verify: `grep -q ok output.txt`
  - Edge/negative: Empty output exits nonzero.
  - Evidence: `output.txt`
  - Authority: gate

## Assumptions

- **A1** [inferred] Output format is plain text. Source: Fixture. Invalidated if: Binary output requested.

## How You're Graded

Every mandatory criterion must pass.

## Contract Review

- Revision: r1
- Reviewer: openai-codex/gpt-6.1-terra
- Exit and basis: pass - fixture
- Budget: 1 round
EOF
  python3 "$ROOT/bin/fm-dod-registry.py" register --registry "$dod_reg" --dod-id DOD-G1-TEST --contract "$cd/pack/dod-full.md" --stage implementation --repo wt --scope home --json >/dev/null || fail "register DOD-G1-TEST"
  rc=0; out=$(HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
    FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
    python3 "$ROOT/bin/fm-review-runner.py" --dod DOD-G1-TEST --target "$head" --repo "$cd/wt" --author-families anthropic --model gemini-4-neon-xhigh --registry "$dod_reg" --review-dir "$cd/dod-rev" 2>&1) || rc=$?
  expect_code 2 "$rc" "runner --dod must exit 2 for omp+gemini-4-neon-xhigh: $out"
  assert_contains "$out" "agy" "runner --dod refusal must name agy"
  [ ! -s "$cd/logs/calls.jsonl" ] || fail "refused runner routes invoked fake omp"

  # 3. Spawn canonical (agy pass vs omp refusal), raw extended selectors, comma modelRoles.default, fm_dispatch_select, and fm-control relaunch.
  local sp="$TMP_ROOT/g1-spawn" sp_fb
  sp_fb=$(make_spawn_fakebin "$sp/fake" claude)
  cp "$fb/omp" "$sp_fb/omp"; cp "$fb/agy" "$sp_fb/agy"
  fm_test_spawn_home "$sp/home" agy
  fm_git_worktree "$sp/proj" "$sp/wt" wt-g1s
  fm_test_spawn_brief "$sp/home" s-agy
  printf 'esc to cancel\n' > "$sp/agy.screen"
  out=$(FM_FAKE_CAPTURE_FILE="$sp/agy.screen" FM_AGY_READY_POLLS=3 FM_AGY_POLL_INTERVAL=0 FM_FAKE_LAUNCH_LOG="$sp/launch.log" fm_test_run_spawn "$sp/home" "$sp/wt" "$sp_fb" s-agy "$sp/proj" --harness agy --model google/gemini-3.1-pro --scout 2>&1) || fail "agy scout spawn must pass: $out"

  jq -n '{"version":1,"roles":{"fast":{"omp":{"model":"google/gemini-3.1-pro"}},"gem":{"omp":{"model":"openai-codex/gpt-6.1-sol","stand_in":"gemini-4-neon-xhigh"}}},"retired":[]}' > "$sp/home/config/model-index.json"
  for sel in google/gemini-3.1-pro gemini-4-neon-xhigh gemini3 role:fast stand-in:gem; do
    fm_test_spawn_brief "$sp/home" s-ref
    rc=0; out=$(FM_TEST_HARNESS_LOG_DIR="$cd/logs" FM_FAKE_LAUNCH_LOG="$sp/refuse.log" fm_test_run_spawn "$sp/home" "$sp/wt" "$sp_fb" s-ref "$sp/proj" --harness omp --model "$sel" --scout 2>&1) || rc=$?
    expect_code 1 "$rc" "spawn must refuse omp --model $sel: $out"
    assert_contains "$out" "agy" "spawn refusal for $sel must name agy"
  done
  [ ! -s "$sp/refuse.log" ] || fail "refused spawn logged launch"

  # Direct omp_model_validate & omp_default_role_validate (extended flags/env + comma modelRoles.default).
  local agd="$sp/agent-yaml"
  mkdir -p "$agd"
  printf 'modelRoles:\n  default: "openai-codex/gpt-6-astra, gemini-4-neon-xhigh"\n' > "$agd/config.yml"
  for raw_cmd in \
    "omp --model=google/gemini-3.1-pro -p hi" \
    "omp -m=gemini3 -p hi" \
    "omp -mgemini-4-neon-xhigh -p hi" \
    "omp --smol gemini3 -p hi" \
    "omp --smol=antigravity2 -p hi" \
    "omp --slow google/gemini-3.1-pro -p hi" \
    "omp --plan gemini-4-neon-xhigh -p hi" \
    "omp --prewalk-into google/gemini-3.1-pro -p hi" \
    "omp --plan-yolo-into gemini3 -p hi" \
    "omp --models openai-codex/gpt-6.1-sol,gemini3 -p hi" \
    "omp --provider google -p hi" \
    "PI_SMOL_MODEL=gemini3 omp -p hi" \
    "PI_SLOW_MODEL=google/gemini-3.1-pro omp -p hi" \
    "PI_PLAN_MODEL=antigravity/pro omp -p hi"; do
    rc=0; out=$(FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$sp_fb:$PATH" omp_default_role_validate "$sp_fb/omp" "" "$raw_cmd" "$agd" 2>&1) || rc=$?
    expect_code 1 "$rc" "raw '$raw_cmd' must refuse"
    assert_contains "$out" "agy" "raw '$raw_cmd' refusal must name agy"
  done
  rc=0; out=$(FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$sp_fb:$PATH" omp_default_role_validate "$sp_fb/omp" default "" "$agd" 2>&1) || rc=$?
  expect_code 1 "$rc" "comma-split modelRoles.default with gemini must refuse"
  assert_contains "$out" "agy" "default role refusal must name agy"

  # fm_dispatch_select fallback rejection (bin/fm-dispatch-capacity-lib.sh).
  local dc="$TMP_ROOT/dc"
  mkdir -p "$dc/cfg" "$dc/fb"
  cp "$fb/omp" "$dc/fb/omp"
  printf '{"version":1,"roles":{},"retired":[]}\n' > "$dc/cfg/model-index.json"
  rc=0; out=$(PATH="$dc/fb:$PATH" FM_TEST_HARNESS_LOG_DIR="$cd/logs" fm_dispatch_select "$dc/cfg" "r1" \
    '{"harness":"claude","model":"claude-sonnet-4-6","effort":"high"}' \
    '[{"harness":"omp","model":"google/gemini-3.1-pro","effort":"high"},{"harness":"omp","model":"gemini-4-neon-xhigh","effort":"high"}]' \
    '{"status":"exhausted"}' "$dc/cfg" 2>&1) || rc=$?
  expect_code 1 "$rc" "fm_dispatch_select must reject Antigravity fallback candidates: $out"
  assert_contains "$out" "agy" "fm_dispatch_select refusal must name agy"

  # fm-control.sh relaunch refusal preserving live worker (isolated child bash so its EXIT trap owns its own $$ tmproot).
  bash -c '
    ROOT=$1; . "$ROOT/tests/fm-control-relaunch-helpers.sh"
    trap relaunch_cleanup EXIT
    cdir=$(new_case "g1-ctrl" "ctrl-g1"); wt="$cdir/wt"
    add_ship_task "$cdir" "ctrl-g1" omp fmses "$wt"
    printf "omp" > "$cdir/fake/command"
    for sel in google/gemini-3.1-pro gemini-4-neon-xhigh; do
      : > "$cdir/fake/literal"
      rc_c=0; out_c=$(run_control "$cdir" "ctrl-g1" relaunch --harness omp --model "$sel" 2>&1) || rc_c=$?
      [ "$rc_c" -ne 0 ] || fail "fm-control relaunch must refuse omp+$sel"
      assert_contains "$out_c" "agy" "fm-control refusal must name agy"
      [ ! -s "$cdir/fake/literal" ] && [ "$(cat "$cdir/fake/command")" = omp ] || fail "fm-control stopped live worker"
    done
  ' _ "$ROOT" || fail "fm-control relaunch G1 refusal failed"
  pass "G1 happy paths (agy + permitted omp) pass and all refusal surfaces block before launch/stop"
}

test_g2_pool_retry_wal_isolation_and_gates() {
  local cd head fb out rc sig_before sig_after
  cd="$TMP_ROOT/g2-main"
  fb="$cd/fakebin"
  head=$(build_case_pack "$cd" omp openai-codex/gpt-6.1-sol)
  write_fake_harnesses "$fb" "$cd/logs"
  mkdir -p "$cd/home/.omp/agent" "$cd/home/.omp/profiles/work/agent"

  local db="$cd/home/.omp/agent/agent.db"
  seed_pool_db "$db" wal '[
    {"provider":"google-antigravity","key":"personal","data":"CANARY_GMAIL_charles-personal@example.com"},
    {"provider":"zai","key":"zai-1","data":"CANARY_ZAI_SECRET"},
    {"provider":"openai-codex","key":"acct-rev","disabled":"revoked","data":"CANARY_REVOKED"},
    {"provider":"openai-codex","key":"acct-1","data":"tok-cred1"},
    {"provider":"openai-codex","key":"acct-1","data":"tok-dup-skip"},
    {"provider":"openai-codex","key":"acct-2","data":"tok-cred2"}
  ]'
  sig_before=$(snapshot_stat_sig "$db")

  # Happy path 1: cred1 400 model_not_found -> retries cred2 -> PASS rc=0, 0 leakage, WAL immutable.
  printf 'pool-retry-2-pass\n' > "$cd/logs/omp.scenario"; rm -f "$cd/logs/call_idx" "$cd/logs/calls.jsonl"
  out=$(HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
    FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
    python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" openai-codex/gpt-6.1-sol 2>"$cd/err") || fail "pooled recovery failed: $(cat "$cd/err")"
  assert_contains "$out" "served-model: openai-codex/gpt-6.1-sol" "recovery must emit served-model:"
  assert_contains "$out" "skill-receipt-sha256:" "recovery must emit skill-receipt-sha256:"
  assert_present "$cd/pack/review.md" "recovery must write review.md"
  sig_after=$(snapshot_stat_sig "$db")
  [ "$sig_before" = "$sig_after" ] || fail "WAL pool DB/.wal/.shm mutated on recovery"
  assert_not_contains "$(cat "$cd/err")" "CANARY_" "stderr must never log canary secrets"
  python3 - "$cd/logs/calls.jsonl" <<'PY' || fail "isolated attempt DB check failed"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
assert len(calls) == 2, f"expected 2 attempts (deduped acct-1 then acct-2), got {len(calls)}"
for c in calls:
    assert c["omp_profile"] is None and c["pi_profile"] is None, c
    assert c["db_mode"] == "0o600" and c["dir_mode"] == "0o700", c
    assert len(c["cred_rows"]) == 1 and c["cred_rows"][0]["provider"] == "openai-codex", c
    assert "CANARY" not in json.dumps(c["cred_rows"]), c
assert calls[0]["cred_rows"][0]["data"] == "tok-cred1"
assert calls[1]["cred_rows"][0]["data"] == "tok-cred2"
PY

  # Real omp shapes: ChatGPT Codex text, plain 400 model_not_found, req_429_401 collision, plus standalone --dod parity.
  local dod_reg="$cd/dod-reg.jsonl"
  cp "$TMP_ROOT/g1-runner/pack/dod-full.md" "$cd/pack/dod-full.md"
  python3 "$ROOT/bin/fm-dod-registry.py" register --registry "$dod_reg" --dod-id DOD-POOL --contract "$cd/pack/dod-full.md" --stage implementation --repo wt --scope home --json >/dev/null || fail "register DOD-POOL"
  for sc in pool-chatgpt-msg pool-plain-400-mnf pool-req-id-collision; do
    printf '%s\n' "$sc" > "$cd/logs/omp.scenario"; rm -f "$cd/logs/call_idx" "$cd/logs/calls.jsonl"
    out=$(HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
      FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
      python3 "$ROOT/bin/fm-review-runner.py" --dod DOD-POOL --target "$head" --repo "$cd/wt" --author-families anthropic --model openai-codex/gpt-6.1-sol --registry "$dod_reg" --review-dir "$cd/dod-$sc" 2>"$cd/err-$sc") || fail "$sc failed in --dod: $(cat "$cd/err-$sc")"
    assert_contains "$out" "verdict: PASS" "$sc must pass --dod standalone_review"
    [ "$(wc -l < "$cd/logs/calls.jsonl" | tr -d ' ')" -eq 2 ] || fail "$sc must perform 2 attempts"
  done

  # NULL / blank identity_key -> row:<id> distinct retries (2 attempts, never conflated).
  local null_db="$cd/null_agent/agent.db"
  mkdir -p "$cd/null_agent"
  seed_pool_db "$null_db" delete '[{"provider":"openai-codex","key":null,"data":"tok-null1"},{"provider":"openai-codex","key":"  ","data":"tok-null2"}]'
  printf 'pool-retry-2-pass\n' > "$cd/logs/omp.scenario"; rm -f "$cd/logs/call_idx" "$cd/logs/calls.jsonl"
  PI_CODING_AGENT_DIR="$cd/null_agent" HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
    FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
    python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" openai-codex/gpt-6.1-sol >/dev/null 2>"$cd/err-null" || fail "NULL key distinct retry failed"
  [ "$(wc -l < "$cd/logs/calls.jsonl" | tr -d ' ')" -eq 2 ] || fail "NULL identity_key rows must retry once per row"

  # Exhausted pool stops cleanly at N=2 attempts, no review.md, WAL untouched.
  printf 'pool-all-mnf\n' > "$cd/logs/omp.scenario"; rm -f "$cd/logs/call_idx" "$cd/logs/calls.jsonl"
  rc=0; HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
    FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
    python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" openai-codex/gpt-6.1-sol >/dev/null 2>"$cd/err-exh" || rc=$?
  [ "$rc" -ne 0 ] || fail "all-exhausted pool must exit nonzero"
  assert_absent "$cd/pack/review.md" "all-exhausted pool must leave no review.md"
  [ "$(wc -l < "$cd/logs/calls.jsonl" | tr -d ' ')" -eq 2 ] || fail "exhausted 2-cred pool must execute strictly 2 launches"
  [ "$sig_before" = "$(snapshot_stat_sig "$db")" ] || fail "exhausted pool mutated WAL"

  # Non-retry gates: 404 JSON/plain, non-model 400, 429, 401, 403, 500, timeout 124, tamper, shell-call, missing receipt -> strictly 1 launch.
  for sc in halt-404-json halt-404-plain halt-non-model-400 halt-429-noisy halt-401 halt-403 halt-500 halt-tamper-with-400 halt-shell-call halt-missing-receipt-rc0; do
    printf '%s\n' "$sc" > "$cd/logs/omp.scenario"; rm -f "$cd/logs/call_idx" "$cd/logs/calls.jsonl"
    rc=0; HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
      FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
      python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" openai-codex/gpt-6.1-sol >/dev/null 2>"$cd/err-$sc" || rc=$?
    [ "$rc" -ne 0 ] || fail "$sc must fail nonzero"
    [ "$(wc -l < "$cd/logs/calls.jsonl" | tr -d ' ')" -eq 1 ] || fail "$sc must halt cleanly with strictly 1 launch"
  done
  printf 'halt-sleep-timeout\n' > "$cd/logs/omp.scenario"; rm -f "$cd/logs/call_idx" "$cd/logs/calls.jsonl"
  rc=0; FM_REVIEW_RUNNER_TIMEOUT=1 HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
    FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
    python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" openai-codex/gpt-6.1-sol >/dev/null 2>"$cd/err-124" || rc=$?
  [ "$rc" -ne 0 ] && [ "$(wc -l < "$cd/logs/calls.jsonl" | tr -d ' ')" -eq 1 ] || fail "timeout 124 must halt with 1 launch"

  # Store resolution, traversal, symlink, chmod 000, orphaned -wal, corrupt, empty, torn-WAL, stale PID sweep.
  printf 'pass\n' > "$cd/logs/omp.scenario"
  local bad_dir="$cd/badstores"; mkdir -p "$bad_dir"
  for prof in '../evil' 'a/b' 'a\b'; do
    rm -f "$cd/logs/calls.jsonl"
    rc=0; OMP_PROFILE="$prof" HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
      FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
      python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" openai-codex/gpt-6.1-sol >/dev/null 2>&1 || rc=$?
    expect_code 2 "$rc" "traversal profile '$prof' must exit 2"
    [ ! -s "$cd/logs/calls.jsonl" ] || fail "traversal profile launched omp"
  done
  mkdir -p "$bad_dir/orphan" && printf 'wal' > "$bad_dir/orphan/agent.db-wal"
  mkdir -p "$bad_dir/sym" && ln -s "$db" "$bad_dir/sym/agent.db"
  mkdir -p "$bad_dir/corrupt" && printf 'not sqlite' > "$bad_dir/corrupt/agent.db"
  mkdir -p "$bad_dir/empty" && seed_pool_db "$bad_dir/empty/agent.db" delete '[{"provider":"zai","key":"z1","data":"z"}]'
  mkdir -p "$bad_dir/unreadable" && cp "$db" "$bad_dir/unreadable/agent.db" && chmod 000 "$bad_dir/unreadable/agent.db"
  for bdir in orphan sym corrupt empty unreadable; do
    rm -f "$cd/logs/calls.jsonl"
    rc=0; PI_CODING_AGENT_DIR="$bad_dir/$bdir" HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
      FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
      python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" openai-codex/gpt-6.1-sol >/dev/null 2>&1 || rc=$?
    expect_code 2 "$rc" "invalid store '$bdir' must exit 2"
    [ ! -s "$cd/logs/calls.jsonl" ] || fail "invalid store '$bdir' launched omp"
  done
  chmod 600 "$bad_dir/unreadable/agent.db"

  # Absent DB mock-shim compatibility + torn-WAL hook recovery & exhaustion + _cleanup_stale_runner_dirs safety.
  mkdir -p "$bad_dir/absent"
  PI_CODING_AGENT_DIR="$bad_dir/absent" HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
    FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
    python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" openai-codex/gpt-6.1-sol >/dev/null 2>&1 || fail "absent agent.db must stay compatible"

  python3 - "$ROOT/bin/fm-review-runner.py" "$db" "$TMP_ROOT" <<'PY' || fail "torn WAL & stale cleanup checks failed"
import importlib.util, os, shutil, sys, tempfile
from pathlib import Path
spec = importlib.util.spec_from_file_location("rr", sys.argv[1])
rr = importlib.util.module_from_spec(spec); spec.loader.exec_module(rr)
tmp = Path(sys.argv[3]) / "torn-and-stale"
tmp.mkdir(parents=True, exist_ok=True)
wdb = tmp / "agent.db"
shutil.copy2(sys.argv[2], wdb)
shutil.copy2(sys.argv[2] + "-wal", str(wdb) + "-wal")
orig_copy = rr.snapshot_file_readonly
calls = {"n": 0}
def mutate_pass0(src, dest):
    res = orig_copy(src, dest)
    if str(src).endswith("-wal"):
        calls["n"] += 1
        if calls["n"] == 1:
            with open(src, "ab") as fh: fh.write(b"\x00" * 16)
    return res
rr.snapshot_file_readonly = mutate_pass0
snap1 = rr.snapshot_wal_store_pair(wdb, tmp / "snap-ok")
assert snap1.is_file() and calls["n"] == 2, calls

def mutate_always(src, dest):
    res = orig_copy(src, dest)
    if str(src).endswith("-wal"):
        with open(src, "ab") as fh: fh.write(b"\x00" * 16)
    return res
rr.snapshot_file_readonly = mutate_always
try:
    rr.snapshot_wal_store_pair(wdb, tmp / "snap-fail")
    raise AssertionError("persistent torn WAL must raise Refused")
except rr.Refused:
    pass

# Stale dir sweep: dead PID reaped, live PID preserved, symlink untouched, PermissionError preserved.
sroot = tmp / "sroot"; sroot.mkdir()
dead = sroot / "fm-review-p999999-abc"; dead.mkdir()
live = sroot / f"fm-review-p{os.getpid()}-abc"; live.mkdir()
other_alive = sroot / "fm-review-dod-p424242-abc"; other_alive.mkdir()
target = tmp / "sym-target"; target.mkdir()
sym = sroot / "fm-review-p999998-sym"
os.symlink(target, sym)
orig_kill = os.kill
def fake_kill(pid, sig):
    if pid == 999999: raise ProcessLookupError()
    if pid == 424242: raise PermissionError()
    return orig_kill(pid, sig)
os.kill = fake_kill
try:
    rr._cleanup_stale_runner_dirs(str(sroot))
finally:
    os.kill = orig_kill
assert not dead.exists(), "dead PID dir must be reaped"
assert live.exists() and other_alive.exists(), "live/PermissionError dirs must stay intact"
assert sym.is_symlink() and target.exists(), "symlink entry must never be followed or target deleted"
PY

  # Integrated read-only bin/fm-pr-auto-review.py PASS preservation without burning openai tier.
  (
    . "$ROOT/tests/fm-pr-merge-helpers.sh"
    ac=$(auto_case "g2-auto" "claude-opus-5-5")
    printf '%s\n' "$ROOT/bin/fm-review-runner.py" > "$ac/home/config/review-runner"
    printf '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"openai-codex/gpt-6.1-sol","effort":"high"},{"harness":"zai","model":"zai/glm-5.4","effort":"high"}]}]}\n' > "$ac/home/config/crew-dispatch.json"
    mkdir -p "$ac/home/.omp/agent" "$ac/logs"
    seed_pool_db "$ac/home/.omp/agent/agent.db" wal '[{"provider":"openai-codex","key":"a1","data":"tok-cred1"},{"provider":"openai-codex","key":"a2","data":"tok-cred2"}]'
    write_fake_harnesses "$ac/fakebin" "$ac/logs"
    printf 'pool-retry-2-pass\n' > "$ac/logs/omp.scenario"
    FM_TEST_USER_HOME="$ac/home" auto_step "$ac"
    FM_TEST_USER_HOME="$ac/home" auto_wait "$ac"
    FM_TEST_USER_HOME="$ac/home" auto_step "$ac"
    recs=$(jq -r 'select(.kind == "review") | "\(.verdict) \(.reader_model)"' "$ac/state/review-records.jsonl" | paste -sd, -)
    expect_code "PASS openai-codex/gpt-6.1-sol" "$recs" "auto-review must record PASS on openai-codex without burning openai tier"
  ) || fail "integrated bin/fm-pr-auto-review.py pooled recovery failed"
  pass "G2 WAL snapshot, isolation, recovery, negative halts, auto-review PASS, torn WAL, and stale sweep all pass"
}

test_g2_non_codex_bypass() {
  local cd head fb out sig0 sig1
  cd="$TMP_ROOT/g2-noncodex"
  fb="$cd/fakebin"
  head=$(build_case_pack "$cd" omp zai/glm-5.4)
  write_fake_harnesses "$fb" "$cd/logs"
  mkdir -p "$cd/home/.omp/agent"
  local db="$cd/home/.omp/agent/agent.db"
  seed_pool_db "$db" wal '[{"provider":"zai","key":"z1","data":"CANARY_ZAI_KEEP"},{"provider":"google-antigravity","key":"g1","data":"CANARY_GMAIL"}]'
  sig0=$(snapshot_stat_sig "$db")
  for m in zai/glm-5.4 lab/native-model ollama/qwen3:8b claude-bridge/claude-opus-4-6 astra; do
    jq -cn --arg m "$m" '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":$m,"effort":"high"}]}]}' > "$cd/home/config/crew-dispatch.json"
    rm -f "$cd/logs/calls.jsonl"
    out=$(HOME="$cd/home" FM_HOME="$cd/home" FM_CONFIG_OVERRIDE="$cd/home/config" FM_STATE_OVERRIDE="$cd/home/state" \
      FM_TEST_HARNESS_LOG_DIR="$cd/logs" PATH="$fb:$PATH" \
      python3 "$ROOT/bin/fm-review-runner.py" "$cd/pack" https://example.test/pr/1 "$head" pr.diff "$cd/wt" "$m" 2>&1) || fail "non-codex bypass failed for $m: $out"
    assert_contains "$out" "skill-receipt-sha256:" "non-codex $m must emit receipt"
    python3 - "$cd/logs/calls.jsonl" "$cd/home/.omp/agent" <<'PY' || fail "non-codex isolation check failed"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
assert len(calls) == 1 and calls[0]["agent_dir"] in ("", sys.argv[2]), calls
PY
  done
  sig1=$(snapshot_stat_sig "$db")
  [ "$sig0" = "$sig1" ] || fail "non-codex bypass touched agent.db"
  pass "G2 _should_use_codex_pool leaves zai/lab/ollama/claude-bridge/bare omp models on single unmodified path"
}

test_g3_all_28_atomic_sensitivity_controls() {
  # 1-5: Bash guard & launch lib controls + 6-7: fm-spawn.sh predispatch & omp) arm controls.
  local sd="$TMP_ROOT/sens-sh"; mkdir -p "$sd"
  cp "$ROOT/bin/fm-api-key-guard-lib.sh" "$sd/ag.sh"
  cp "$ROOT/bin/fm-spawn-harness-launch-lib.sh" "$sd/hl.sh"

  python3 - "$sd/ag.sh" "$sd/hl.sh" <<'PY'
from pathlib import Path
import sys
ag = Path(sys.argv[1]).read_text()
(Path(sys.argv[1]).parent / "ag_m1.sh").write_text(ag.replace("fm_omp_antigravity_gemini_check() {", "fm_omp_antigravity_gemini_check() {\n  return 0", 1))
(Path(sys.argv[1]).parent / "ag_m2.sh").write_text(ag.replace('  fm_omp_antigravity_gemini_check "$1" || return 1\n  local provider=${1%%/*}\n  [ "${1#*/}" != "$1" ] || return 0',
    '  local provider=${1%%/*}\n  [ "${1#*/}" != "$1" ] || return 0\n  fm_omp_antigravity_gemini_check "$1" || return 1', 1))
hl = Path(sys.argv[2]).read_text()
(Path(sys.argv[2]).parent / "hl_m1.sh").write_text(hl.replace('  fm_omp_antigravity_gemini_check "$model" || return 1\n', '', 1))
(Path(sys.argv[2]).parent / "hl_m2.sh").write_text(hl.replace('fm_omp_antigravity_gemini_check "$selector" || return 1\n    fm_omp_api_billing_route_check "$selector" || return 1\n    case "$selector" in */*) ;; *) continue ;; esac',
    'case "$selector" in */*) ;; *) continue ;; esac', 1))
(Path(sys.argv[2]).parent / "hl_m3.sh").write_text(hl.replace('const envModelKeys = ["PI_SMOL_MODEL", "PI_SLOW_MODEL", "PI_PLAN_MODEL"];',
    'const envModelKeys = [];', 1).replace('roleValueFlags.has(option)', 'false'))
PY

  bash -c '. "$1" && fm_omp_antigravity_gemini_check "google/gemini-3.1-pro"' _ "$sd/ag_m1.sh" || fail "RC-G1-S-api-antigravity"
  bash -c '. "$1" && fm_omp_api_billing_route_check "gemini-4-neon-xhigh:high"' _ "$sd/ag_m2.sh" || fail "RC-G1-S-route-bare"
  local fb="$TMP_ROOT/g1-runner/fakebin"
  PATH="$fb:$PATH" bash -c '. "$1"; . "$2" && omp_model_validate "$3" "google/gemini-3.1-pro" 2>/dev/null' _ "$ROOT/bin/fm-api-key-guard-lib.sh" "$sd/hl_m1.sh" "$fb/omp" || fail "RC-G1-S-model-validate"
  mkdir -p "$sd/agd"; printf 'modelRoles:\n  default: "openai-codex/gpt-6-astra, gemini-4-neon-xhigh"\n' > "$sd/agd/config.yml"
  SCRIPT_DIR="$ROOT/bin" PATH="$fb:$PATH" bash -c '. "$1"; . "$2" && omp_default_role_validate "$3" default "" "$4" 2>/dev/null' _ "$ROOT/bin/fm-api-key-guard-lib.sh" "$sd/hl_m2.sh" "$fb/omp" "$sd/agd" || fail "RC-G1-S-default-role"
  PATH="$fb:$PATH" bash -c '. "$1"; . "$2" && omp_default_role_validate "$3" "" "PI_SMOL_MODEL=gemini3 omp -p hi" "" 2>/dev/null' _ "$ROOT/bin/fm-api-key-guard-lib.sh" "$sd/hl_m3.sh" "$fb/omp" || fail "RC-G1-S-raw-selectors"

  # 6-7: fm-spawn.sh pre-dispatch vs omp) launch arm isolation on disposable repo clones.
  local sp_wt="$sd/sp-wt" sfb out_sp
  git clone -q --shared "$ROOT" "$sp_wt"
  cp "$ROOT/bin/fm-api-key-guard-lib.sh" "$ROOT/bin/fm-spawn-harness-launch-lib.sh" "$ROOT/bin/fm-dispatch-capacity-lib.sh" "$sp_wt/bin/"
  mkdir -p "$sd/shome/user-home"
  sfb=$(make_spawn_fakebin "$sd/sfake" claude)
  cp "$fb/omp" "$sfb/omp"; cp "$fb/agy" "$sfb/agy"
  fm_test_spawn_home "$sd/shome" omp
  fm_git_worktree "$sd/sproj" "$sd/swt" wt-sp
  python3 - "$ROOT/bin/fm-spawn.sh" "$sp_wt/bin/sp_predispatch.sh" "$sp_wt/bin/sp_launch_arm.sh" "$sp_wt/bin/fm-dispatch-capacity-lib.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
old1 = 'if [ "$HARNESS" = omp ]; then\n  spawn_enforce_omp_model_route || exit 1\nfi'
old2 = 'omp)\n  spawn_enforce_omp_model_route || exit 1'
assert old1 in src and old2 in src
open(sys.argv[2], "w").write(src.replace(old1, 'if [ "$HARNESS" = omp ]; then :; fi', 1))
open(sys.argv[3], "w").write(src.replace(old2, 'omp)\n  :', 1))
dc = open(sys.argv[4]).read()
dc = dc.replace('evidence=$(fm_dispatch_capacity "$(jq -r .harness <<<"$profile")" "$(jq -r \'.model // ""\' <<<"$profile")")',
                'evidence=${FM_TEST_FORCE_CAP:-$(fm_dispatch_capacity "$(jq -r .harness <<<"$profile")" "$(jq -r \'.model // ""\' <<<"$profile")")}')
dc = dc.replace('fm_dispatch_fallback_supported "$config" "$candidate" "$routing_config" || continue',
                '[ "${FM_TEST_ALLOW_FALLBACK:-0}" = 1 ] || fm_dispatch_fallback_supported "$config" "$candidate" "$routing_config" || continue')
open(sys.argv[4], "w").write(dc)
PY
  chmod +x "$sp_wt/bin/sp_predispatch.sh" "$sp_wt/bin/sp_launch_arm.sh"
  printf '{"version":1,"roles":{},"retired":[]}\n' > "$sd/shome/config/model-index.json"
  # 6: pre-dispatch omitted on exhausted omp+gemini falling back to allowed omp zai/glm-5.4 -> rc=0!
  fm_test_spawn_brief "$sd/shome" s-pre
  printf '{"rules":[{"when":"Exercise the spawn behavior under test.","use":{"harness":"omp","model":"google/gemini-3.1-pro","effort":"high"},"fallback":[{"harness":"omp","model":"zai/glm-5.4","effort":"high"}]}]}\n' > "$sd/shome/config/crew-dispatch.json"
  fm_test_record_dispatch_off "$sd/shome"
  out_sp=$(FM_SPAWN_NO_GUARD=1 HOME="$sd/shome/user-home" TMUX="fake,1,0" FM_FAKE_PANE_PATH="$sd/swt" FM_CLAUDE_START_POLL_INTERVAL=0.02 FM_GIT_HOOKS_VERDICT_POLLS=0 \
    FM_TEST_FORCE_CAP='{"status":"exhausted"}' FM_FAKE_LAUNCH_LOG="$sd/pre.log" FM_BACKEND=tmux FM_HOME="$sd/shome" FM_CONFIG_OVERRIDE="$sd/shome/config" \
    FM_DATA_OVERRIDE="$sd/shome/data" FM_STATE_OVERRIDE="$sd/shome/state" FM_PROJECTS_OVERRIDE="$sd/shome/projects" PATH="$sfb:$PATH" \
    bash "$sp_wt/bin/sp_predispatch.sh" s-pre "$sd/sproj" --harness omp --model google/gemini-3.1-pro --effort high --scout 2>&1) || fail "RC-G1-S-spawn-predispatch: $out_sp"
  assert_contains "$(cat "$sd/pre.log")" "zai/glm-5.4" "RC-G1-S-spawn-predispatch must switch to zai/glm-5.4"

  # 7: omp) arm omitted on exhausted claude falling back to index-admitted omp+google/gemini-3.1-pro -> launches omp!
  printf '{"version":1,"roles":{"fast":{"omp":{"model":"google/gemini-3.1-pro"}}},"retired":[]}\n' > "$sd/shome/config/model-index.json"
  fm_test_spawn_brief "$sd/shome" s-arm
  printf '{"rules":[{"when":"Exercise the spawn behavior under test.","use":{"harness":"claude","model":"claude-sonnet-4-6","effort":"high"},"fallback":[{"harness":"omp","model":"google/gemini-3.1-pro","effort":"high"}]}]}\n' > "$sd/shome/config/crew-dispatch.json"
  fm_test_record_dispatch_off "$sd/shome"
  out_sp=$(FM_SPAWN_NO_GUARD=1 HOME="$sd/shome/user-home" TMUX="fake,1,0" FM_FAKE_PANE_PATH="$sd/swt" FM_CLAUDE_START_POLL_INTERVAL=0.02 FM_GIT_HOOKS_VERDICT_POLLS=0 \
    FM_TEST_FORCE_CAP='{"status":"exhausted"}' FM_TEST_ALLOW_FALLBACK=1 FM_FAKE_LAUNCH_LOG="$sd/arm.log" FM_BACKEND=tmux FM_HOME="$sd/shome" FM_CONFIG_OVERRIDE="$sd/shome/config" \
    FM_DATA_OVERRIDE="$sd/shome/data" FM_STATE_OVERRIDE="$sd/shome/state" FM_PROJECTS_OVERRIDE="$sd/shome/projects" PATH="$sfb:$PATH" \
    bash "$sp_wt/bin/sp_launch_arm.sh" s-arm "$sd/sproj" --harness claude --model claude-sonnet-4-6 --effort high --scout 2>&1) || fail "RC-G1-S-spawn-launch-arm: $out_sp"
  assert_contains "$(cat "$sd/arm.log")" "google/gemini-3.1-pro" "RC-G1-S-spawn-launch-arm must detect fallback omp launch"

  # 8-27: Atomic single-fault Python mutations on disposable repo/bin copies of bin/fm-review-runner.py.
  python3 - "$ROOT" "$TMP_ROOT" <<'PY' || fail "Python atomic single-fault sensitivity controls failed"
import importlib.util, json, os, shutil, sqlite3, subprocess, sys
from pathlib import Path

root, tmp = Path(sys.argv[1]), Path(sys.argv[2])
orig = (root / "bin/fm-review-runner.py").read_text(encoding="utf-8")
orig_pool = (root / "bin/fm_review_runner_omp_pool.py").read_text(encoding="utf-8")
srepo = tmp / "sens-py-repo"; sdir = srepo / "bin"
sdir.mkdir(parents=True, exist_ok=True)
for dname in (".omp", ".claude", ".agents", "docs"):
    lnk = srepo / dname
    if (root / dname).exists() and not os.path.lexists(lnk):
        os.symlink(root / dname, lnk)
for bitem in (root / "bin").iterdir():
    dst = sdir / bitem.name
    if not os.path.lexists(dst):
        os.symlink(bitem, dst)
sys.path.insert(0, str(sdir))

fb = tmp / "g1-runner/fakebin"
db_ok = tmp / "g2-main/home/.omp/agent/agent.db"
pack, wt, home_g2 = tmp / "g2-main/pack", tmp / "g2-main/wt", tmp / "g2-main/home"
head = os.popen(f"git -C {wt} rev-parse HEAD").read().strip()

def load_mut(name, old, new):
    assert old in orig, f"missing anchor for {name}"
    p = sdir / f"{name}.py"
    p.write_text(orig.replace(old, new, 1), encoding="utf-8")
    spec = importlib.util.spec_from_file_location(name, p)
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    return mod

def load_pool_mut(name, old, new):
    assert old in orig_pool, f"missing pool anchor for {name}"
    pp = sdir / f"{name}_pool.py"
    pp.write_text(orig_pool.replace(old, new, 1), encoding="utf-8")
    (sdir / f"{name}.py").write_text(
        orig.replace("import fm_review_runner_omp_pool as omp_pool", f"import {name}_pool as omp_pool", 1),
        encoding="utf-8",
    )
    spec = importlib.util.spec_from_file_location(f"{name}_pool", pp)
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    return mod

def run_cli(mod_path, extra_env, args, scen="pass", home_dir=home_g2):
    log_here = home_dir.parent / "logs"
    log_here.mkdir(parents=True, exist_ok=True)
    (log_here / "calls.jsonl").unlink(missing_ok=True)
    (log_here / "call_idx").unlink(missing_ok=True)
    (log_here / "omp.scenario").write_text(scen + "\n")
    env = {**os.environ, "HOME": str(home_dir), "FM_HOME": str(home_dir), "FM_CONFIG_OVERRIDE": str(home_dir / "config"),
           "FM_STATE_OVERRIDE": str(home_dir / "state"), "PATH": f"{fb}:{os.environ['PATH']}"}
    env.pop("OMP_PROFILE", None); env.pop("PI_PROFILE", None); env.pop("PI_CODING_AGENT_DIR", None)
    env.update(extra_env)
    p = subprocess.run([sys.executable, str(mod_path), *args], env=env, capture_output=True, text=True)
    calls = [json.loads(l) for l in (log_here / "calls.jsonl").read_text().splitlines()] if (log_here / "calls.jsonl").is_file() else []
    return p.returncode, p.stdout, p.stderr, calls

pr_args = [str(pack), "https://example.test/pr/1", head, "pr.diff", str(wt), "openai-codex/gpt-6.1-sol"]

# RC-G1-S-runner-antigravity
head_g1 = os.popen(f"git -C {tmp}/g1-runner/wt rev-parse HEAD").read().strip()
load_mut("g1_runner", '    if harness_name == "omp" and is_antigravity_or_gemini_model(model):', '    if False and harness_name == "omp":')
_, _, _, calls = run_cli(sdir / "g1_runner.py", {}, [str(tmp / "g1-runner/pack"), "https://example.test/pr/1", head_g1, "pr.diff", str(tmp / "g1-runner/wt"), "google/gemini-3.1-pro-preview"], home_dir=tmp / "g1-runner/home")
assert len(calls) == 1, f"RC-G1-S-runner-antigravity calls={calls}"

# RC-G2-S-codex-pool-gate
home_nc = tmp / "g2-noncodex/home"
(home_nc / "config/crew-dispatch.json").write_text(json.dumps({"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"zai/glm-5.4","effort":"high"}]}]}))
load_mut("g2_gate", '    return norm.split("/", 1)[0].strip().lower() == "openai-codex"', '    return True')
nz_env = {"PI_CODING_AGENT_DIR": str(tmp / "g2-main/badstores/empty")}
rc, _, _, _ = run_cli(sdir / "g2_gate.py", nz_env, [str(tmp / "g2-noncodex/pack"), "https://example.test/pr/1", os.popen(f"git -C {tmp}/g2-noncodex/wt rev-parse HEAD").read().strip(), "pr.diff", str(tmp / "g2-noncodex/wt"), "zai/glm-5.4"], home_dir=home_nc)
assert rc == 2, f"RC-G2-S-codex-pool-gate expected rc=2, got {rc}"

# RC-G2-S-profile-traversal
m = load_pool_mut("g2_trav", '    if not text.strip() or "/" in text or "\\\\" in text or ".." in text or "\\x00" in text:', '    if False:')
assert str(m.resolve_omp_codex_pool_store({"HOME": str(home_g2), "OMP_PROFILE": "../../etc"})) != "", "RC-G2-S-profile-traversal"

# RC-G2-S-profile-precedence
m = load_pool_mut("g2_prec", '    if prof:', '    if False and prof:')
t_dir = sdir / "prec_agent"; t_dir.mkdir(exist_ok=True); (t_dir / "agent.db").touch()
assert m.resolve_omp_codex_pool_store({"HOME": str(home_g2), "OMP_PROFILE": "work", "PI_CODING_AGENT_DIR": str(t_dir)}) == t_dir / "agent.db", "RC-G2-S-profile-precedence"

# RC-G2-S-orphaned-wal
m = load_pool_mut("g2_owal", '        if os.path.lexists(str(db_path) + "-wal"):\n            raise Refused(f"orphaned WAL file present without database at {db_path}")', '        pass')
assert m.resolve_omp_codex_pool_store({"PI_CODING_AGENT_DIR": str(tmp / "g2-main/badstores/orphan")}) is None, "RC-G2-S-orphaned-wal"

# RC-G2-S-snapshot-nofollow (atomic check on snapshot_file_readonly: intact refuses symlink; dropping O_NOFOLLOW follows it)
m = load_pool_mut("g2_sym", '    no_follow = getattr(os, "O_NOFOLLOW", 0)', '    no_follow = 0')
assert m.snapshot_file_readonly(tmp / "g2-main/badstores/sym/agent.db", tmp / "sn_sym_bad.db") and (tmp / "sn_sym_bad.db").is_file(), "RC-G2-S-snapshot-nofollow"

# RC-G2-S-snapshot-byte-copy (direct sqlite3 mode=ro mutates -shm)
m = load_pool_mut("g2_bcopy", '    snap_db = (snapshot_pair_fn or snapshot_wal_store_pair)(db_path, snap_dir)', '    sqlite3.connect(f"file:{db_path}?mode=ro", uri=True).execute("SELECT count(*) FROM auth_credentials").fetchall(); snap_db = db_path')
wal_copy = tmp / "wal_probe"; wal_copy.mkdir(exist_ok=True)
for sfx in ("", "-wal", "-shm"):
    shutil.copy2(str(db_ok) + sfx, str(wal_copy / ("agent.db" + sfx)))
before_shm = (wal_copy / "agent.db-shm").read_bytes()
m.read_codex_pool_credentials(wal_copy / "agent.db", tmp / "sn")
assert (wal_copy / "agent.db-shm").read_bytes() != before_shm, "RC-G2-S-snapshot-byte-copy"

# RC-G2-S-snapshot-wal-consistency
m = load_pool_mut("g2_wcons", '        if db_pre == db_post and had_wal == has_wal_post and wal_pre == wal_post:', '        if True:')
orig_sf = m.snapshot_file_readonly
m.snapshot_file_readonly = lambda s, d: (orig_sf(s, d), open(s, "ab").write(b"\x01") if str(s).endswith("-wal") else None)[0]
assert m.snapshot_wal_store_pair(wal_copy / "agent.db", tmp / "sn2").is_file(), "RC-G2-S-snapshot-wal-consistency"

# RC-G2-S-filter-disabled & RC-G2-S-filter-provider
m = load_pool_mut("g2_fdis", "WHERE provider = 'openai-codex' AND disabled_cause IS NULL", "WHERE provider = 'openai-codex'")
dis_dir = tmp / "dis_db"; dis_dir.mkdir(exist_ok=True)
c_d = sqlite3.connect(str(dis_dir / "agent.db")); c_d.executescript(
    "CREATE TABLE auth_credentials (id INTEGER PRIMARY KEY, provider TEXT, credential_type TEXT, data TEXT, disabled_cause TEXT, identity_key TEXT, created_at INTEGER, updated_at INTEGER, salt BLOB);"
    "INSERT INTO auth_credentials VALUES (1,'openai-codex','oauth','d','revoked','k1',1,1,X'01');"); c_d.commit(); c_d.close()
assert len(m.query_active_codex_rows(dis_dir / "agent.db")) == 1, "RC-G2-S-filter-disabled"

m = load_pool_mut("g2_fprov", "WHERE provider = 'openai-codex' AND disabled_cause IS NULL", "WHERE disabled_cause IS NULL")
snap_fp = m.snapshot_wal_store_pair(wal_copy / "agent.db", tmp / "sn_fp")
assert any(r["provider"] != "openai-codex" for r in m.query_active_codex_rows(snap_fp)), "RC-G2-S-filter-provider"

# RC-G2-S-schema-corrupt-empty & RC-G2-S-dedup
m = load_pool_mut("g2_empty", '    if not creds:\n        raise Refused(f"no active openai-codex credentials found in {db_path}")', '    if not creds:\n        return []')
assert m.read_codex_pool_credentials(tmp / "g2-main/badstores/empty/agent.db", tmp / "sn3") == [], "RC-G2-S-schema-corrupt-empty"
m = load_pool_mut("g2_dedup", '        if dedup_key in seen_keys:\n            continue', '        if False:\n            continue')
assert len(m.read_codex_pool_credentials(db_ok, tmp / "sn4")) == 3, "RC-G2-S-dedup"

# RC-G2-S-stage-single-row & RC-G2-S-stage-env-isolation
load_mut("g2_srow", '        _, env_override = stage_isolated_codex_agent_dir(attempt_dir, cred)',
         '        ag_d, env_override = stage_isolated_codex_agent_dir(attempt_dir, cred)\n        c=__import__("sqlite3").connect(str(ag_d/"agent.db")); c.execute("INSERT INTO auth_credentials VALUES (2,\'zai\',\'oauth\',\'LEAK\',NULL,\'z\',1,1,X\'01\')"); c.commit(); c.close()')
_, _, _, calls = run_cli(sdir / "g2_srow.py", {}, pr_args, "pass")
assert len(calls[0]["cred_rows"]) == 2, f"RC-G2-S-stage-single-row {calls}"

load_pool_mut("g2_senv", '    return agent_dir, {"PI_CODING_AGENT_DIR": str(agent_dir)}', '    return agent_dir, {}')
leaked_ag = home_g2 / ".omp/profiles/leaked/agent"
leaked_ag.mkdir(parents=True, exist_ok=True)
for sfx in ("", "-wal", "-shm"):
    if os.path.exists(str(db_ok) + sfx):
        shutil.copy2(str(db_ok) + sfx, str(leaked_ag / ("agent.db" + sfx)))
_, _, _, calls = run_cli(sdir / "g2_senv.py", {"OMP_PROFILE": "leaked"}, pr_args, "pass")
assert calls and calls[0]["agent_dir"] == "", f"RC-G2-S-stage-env-isolation {calls}"

# RC-G2-S-mnf-detect, RC-G2-S-non-mnf-halt, RC-G2-S-status-code-precedence
load_pool_mut("g2_mnf", 'def is_codex_model_not_found_error(rc, output, entries):', 'def is_codex_model_not_found_error(rc, output, entries):\n    return False')
rc, _, _, calls = run_cli(sdir / "g2_mnf.py", {}, pr_args, "pool-retry-2-pass")
assert rc != 0 and len(calls) == 1, "RC-G2-S-mnf-detect"

load_pool_mut("g2_nonmnf", '    if any(s != 400 for s in statuses):\n        return False', '    if "not found" in joined.lower():\n        return True\n    if any(s != 400 for s in statuses):\n        return False')
_, _, _, calls = run_cli(sdir / "g2_nonmnf.py", {}, pr_args, "halt-404-json")
assert len(calls) == 2, f"RC-G2-S-non-mnf-halt calls={len(calls)}"

m2 = load_pool_mut("g2_prec_meta2", 'def _extract_structured_error_meta(output, entries):\n    """Extract structured HTTP statuses and error codes BEFORE flat text fallback, ignoring request/trace IDs."""',
              'def _extract_structured_error_meta(output, entries):\n    if "429" in str(output): return {"statuses":[429],"codes":[],"texts":[str(output)]}')
assert m2.is_codex_model_not_found_error(1, '{"status":400,"error":{"code":"model_not_found"},"request_id":"req_429_401"}', []) is False, "RC-G2-S-status-code-precedence"

# RC-G2-S-tamper-before-retry, RC-G2-S-pool-iteration-bound, RC-G2-S-standalone-parity
load_mut("g2_tamp", '    if (altered := changed(scratch, staged)):', '    et = read_jsonl(harness.record(output))[0] if harness.record(output) else None\n    if rc != 0 and is_codex_model_not_found_error(rc, output, et): return {"status": "model_not_found", "rc": rc, "error": ""}\n    if (altered := changed(scratch, staged)):')
_, _, _, calls = run_cli(sdir / "g2_tamp.py", {}, pr_args, "halt-tamper-with-400")
assert len(calls) == 2, f"RC-G2-S-tamper-before-retry calls={len(calls)}"

load_mut("g2_bound", '    for attempt_idx, cred in enumerate(pool_creds, start=1):', '    for attempt_idx, cred in enumerate(pool_creds + pool_creds[:1], start=1):')
_, _, _, calls = run_cli(sdir / "g2_bound.py", {}, pr_args, "pool-all-mnf")
assert len(calls) == 3, f"RC-G2-S-pool-iteration-bound calls={len(calls)}"

s_parts = orig.split("def standalone_review(")
assert len(s_parts) == 2
(sdir / "g2_stand.py").write_text(s_parts[0] + "def standalone_review(" + s_parts[1].replace("    res = _run_staged_review(", "    res = review_staging.stage_and_run_isolated_review(", 1), encoding="utf-8")
rc, _, _, calls = run_cli(sdir / "g2_stand.py", {}, ["--dod", "DOD-POOL", "--target", head, "--repo", str(wt), "--author-families", "anthropic", "--model", "openai-codex/gpt-6.1-sol", "--registry", str(tmp / "g2-main/dod-reg.jsonl"), "--review-dir", str(tmp / "dod-mut")], "pool-plain-400-mnf")
assert rc != 0 and len(calls) == 1, f"RC-G2-S-standalone-parity rc={rc} calls={len(calls)}"
PY

  # 28: RC-G3-S-registry-sites (removing omp-antigravity-model-refusal fails fm-guard-lint --mode new-or-touched S1).
  local grepo="$sd/grepo"
  mkdir -p "$grepo"
  git clone -q --shared "$ROOT" "$grepo"
  cp "$ROOT/bin/fm-review-runner.py" "$grepo/bin/fm-review-runner.py"
  cp "$ROOT/bin/fm_review_runner_omp_pool.py" "$grepo/bin/fm_review_runner_omp_pool.py"
  cp "$ROOT/bin/fm-api-key-guard-lib.sh" "$grepo/bin/fm-api-key-guard-lib.sh"
  cp "$ROOT/bin/fm-spawn-harness-launch-lib.sh" "$grepo/bin/fm-spawn-harness-launch-lib.sh"
  cp "$ROOT/bin/fm-spawn.sh" "$grepo/bin/fm-spawn.sh"
  cp "$ROOT/tests/fm-omp-pool-retry-and-antigravity-guard.test.sh" "$grepo/tests/fm-omp-pool-retry-and-antigravity-guard.test.sh"
  cp "$ROOT/tests/fm-api-key-guard-lib.test.sh" "$grepo/tests/fm-api-key-guard-lib.test.sh"
  python3 - "$ROOT/docs/guards/registry.json" "$grepo/docs/guards/registry.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["beyond_audit_active"] = [x for x in d["beyond_audit_active"] if x != "omp-antigravity-model-refusal"]
d["guards"] = [g for g in d["guards"] if g.get("id") != "omp-antigravity-model-refusal"]
json.dump(d, open(sys.argv[2], "w"), indent=2)
PY
  local lint_out lint_rc=0
  lint_out=$(bash "$ROOT/bin/fm-guard-lint.sh" --mode new-or-touched --root "$grepo" --base HEAD 2>&1) || lint_rc=$?
  expect_code 1 "$lint_rc" "RC-G3-S-registry-sites must fail S1 when entry omitted: $lint_out"
  assert_contains "$lint_out" "VIOLATION S1" "omitted guard entry must emit S1 violation"
  pass "all 28 atomic single-fault sensitivity controls turned RED on their designated sensors"
}

test_g1_shared_selector_vector_parity
test_g1_dispatch_control_spawn_and_runner_paths
test_g2_pool_retry_wal_isolation_and_gates
test_g2_non_codex_bypass
test_g3_all_28_atomic_sensitivity_controls

echo "all fm-omp-pool-retry-and-antigravity-guard tests passed"
