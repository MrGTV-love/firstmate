#!/usr/bin/env bash
# Regression tests for the pinned shared no-mistakes gate action, and for the
# workflow step that carries an attestation across clean base merges
# (bin/fm-attestation-carry.py, whose header owns the rule).
#
# The carry cases run the real workflow: the helper step's env, command and
# continue-on-error, and the action's inputs, are resolved from
# .github/workflows/no-mistakes-required.yml and the pinned action.yml, and the
# verifier is fetched at the workflow's own pin. A local fake API serves the
# live PR, a local bare origin serves refs/heads/main and refs/pull/7/head, and
# the checkout is a shallow fetch of the merge ref at the workflow's fetch-depth.
# GITHUB_OUTPUT is read by path after the step and parsed as the runner does.
# Each case judges the output bytes, the verifier's exit and stderr, the API
# request log and the checkout's refs, never the helper's summary alone.
# Invariant, authority and boundary: design K1 (case plan K1-C01 to K1-C31).
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ACTION_REF=32d396ac0f29135daf7fcb9964aba9d5f4e796d6
TMP_ROOT=$(fm_test_tmproot fm-no-mistakes-required)
VERIFY="$TMP_ROOT/verify.py"
OLD_SHA=1111111111111111111111111111111111111111
NEW_SHA=2222222222222222222222222222222222222222
SIGNATURE='Updates from [git push no-mistakes](https://github.com/kunchenguid/no-mistakes)'
COMPLETED_STEPS='[{"step":"review","status":"completed"},{"step":"test","status":"completed"},{"step":"document","status":"completed"}]'
WORKFLOW="$ROOT/.github/workflows/no-mistakes-required.yml"
RUNNER="$TMP_ROOT/runner.py"
LAB="$TMP_ROOT/lab"
K1_PATH=$PATH
REAL_GIT=$(command -v git)

fetch_shared_verifier() {
  command -v curl >/dev/null 2>&1 || fail "curl is required to exercise the pinned shared action"
  command -v python3 >/dev/null 2>&1 || fail "python3 is required to exercise the pinned shared action"
  curl --fail --silent --show-error --location \
    "https://raw.githubusercontent.com/kunchenguid/no-mistakes/${ACTION_REF}/.github/actions/require-no-mistakes/verify.py" \
    > "$VERIFY" || fail "could not fetch the pinned shared action verifier"
  [ -s "$VERIFY" ] || fail "the pinned shared action verifier was empty"
}

run_verifier() {
  local body=$1 head=$2
  PR_BODY="$body" PR_HEAD_SHA="$head" PR_AUTHOR=regression PR_NUMBER=3006 \
    python3 "$VERIFY" 2>&1
}

test_matching_head_and_completed_steps_pass() {
  local body output rc
  body="$SIGNATURE
<!-- no-mistakes-pipeline-attestation:v1 {\"head_sha\":\"$NEW_SHA\",\"steps\":$COMPLETED_STEPS} -->"
  rc=0
  output=$(run_verifier "$body" "$NEW_SHA") || rc=$?
  expect_code 0 "$rc" "shared action rejected an attestation bound to the current PR head"
  assert_contains "$output" "Found structurally compliant pipeline step attestation." \
    "shared action did not report the matching attestation as compliant"
  pass "shared action accepts a matching head_sha with completed required steps"
}

test_mismatched_head_fails_with_both_shas() {
  local body output rc
  body="$SIGNATURE
<!-- no-mistakes-pipeline-attestation:v1 {\"head_sha\":\"$OLD_SHA\",\"steps\":$COMPLETED_STEPS} -->"
  rc=0
  output=$(run_verifier "$body" "$NEW_SHA") || rc=$?
  [ "$rc" -ne 0 ] || fail "shared action accepted an attestation from a different PR head"
  assert_contains "$output" "$OLD_SHA" \
    "mismatched-head failure did not name the attestation head SHA"
  assert_contains "$output" "$NEW_SHA" \
    "mismatched-head failure did not name the actual PR head SHA"
  pass "shared action rejects a mismatched head_sha and names both SHAs"
}

test_missing_head_fails() {
  local body output rc
  body="$SIGNATURE
<!-- no-mistakes-pipeline-attestation:v1 {\"steps\":$COMPLETED_STEPS} -->"
  rc=0
  output=$(run_verifier "$body" "$NEW_SHA") || rc=$?
  [ "$rc" -ne 0 ] || fail "shared action accepted an attestation without head_sha"
  assert_contains "$output" "structured pipeline step attestation" \
    "missing-head failure did not explain that the attestation is invalid"
  pass "shared action rejects an attestation with no head_sha"
}

# --- the carry harness ------------------------------------------------------

write_runner() {
  cat > "$RUNNER" <<'PY'
"""Fake API, job emulation and fault wrapper for the attestation-carry cases."""
import http.server, importlib.util, json, os, re, shutil, subprocess, sys
from pathlib import Path

def api(directory):
    d = Path(directory)
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            answers = json.loads((d / "answers.json").read_text())
            log = d / "log"
            seen = len(log.read_text().splitlines()) if log.exists() else 0
            with open(log, "a") as handle:
                handle.write(self.path + "\n")
            answer = answers[min(seen, len(answers) - 1)]
            data = json.dumps(answer["body"]).encode()
            self.send_response(answer["status"])
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        def log_message(self, *args):
            pass
    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    (d / "port.tmp").write_text(str(server.server_port))
    os.replace(d / "port.tmp", d / "port")
    server.serve_forever()

def event(path, head, body_file, base, author, number=7):
    pull = {"number": number, "body": Path(body_file).read_text(newline=""), "user": {"login": author},
            "head": {"ref": "k1-branch", "repo": {"full_name": "o/r"}}}
    if head != "-":
        pull["head"]["sha"] = head
    if base != "-":
        pull["base"] = {"ref": base, "repo": {"full_name": "o/r"}}
    Path(path).write_text(json.dumps({"action": "synchronize", "number": number, "pull_request": pull}))

def live(answers, head, body_file, base, repo, status):
    pull = {"number": 7, "head": {"repo": {"full_name": repo}}, "base": {"ref": base, "repo": {"full_name": "o/r"}},
            "body": None if body_file == "null" else Path(body_file).read_text(newline="")}
    if head != "-":
        pull["head"]["sha"] = head
    path = Path(answers)
    items = json.loads(path.read_text()) if path.exists() else []
    items.append({"status": int(status), "body": pull})
    path.write_text(json.dumps(items))

EXPR = re.compile(r"\$\{\{\s*(.*?)\s*\}\}")

def expand(value, context):
    def one(match):
        key = match.group(1)
        if key not in context:
            sys.exit(f"runner: unsupported expression {key!r}")
        return context[key]
    return EXPR.sub(one, str(value))

def parse_output(path):
    """Read GITHUB_OUTPUT by path after the step, as FileCommandManager does."""
    outputs = {}
    try:
        lines = Path(path).read_text().splitlines() if os.path.lexists(path) else []
    except OSError:
        return outputs, True
    index = 0
    while index < len(lines):
        line = lines[index]
        index += 1
        if not line:
            continue
        equals, heredoc = line.find("="), line.find("<<")
        if equals >= 0 and (heredoc < 0 or equals < heredoc):
            outputs[line[:equals]] = line[equals + 1:]
        elif heredoc >= 0:
            key, delimiter = line[:heredoc], line[heredoc + 2:]
            if delimiter not in lines[index:]:
                return outputs, True
            end = lines.index(delimiter, index)
            outputs[key] = "\n".join(lines[index:end])
            index = end + 1
        else:
            return outputs, True
    return outputs, False

def job(case, checkout, api_url, path, workflow, action_yml, action_dir, command, pre, skip_step):
    case = Path(case)
    result, cmd = case / "result", case / "cmd"
    for d in (result, cmd):
        shutil.rmtree(d, ignore_errors=True)
        d.mkdir(parents=True)
    steps = json.loads(Path(workflow).read_text())["jobs"]["check"]["steps"]
    step = next(s for s in steps if s.get("id") == "attested_head")
    action_step = next(s for s in steps if s.get("uses", "").startswith("kunchenguid/no-mistakes/"))
    action = json.loads(Path(action_yml).read_text())
    number = str(json.loads((case / "event.json").read_text())["number"])
    context = {"github.token": "fake-token", "github.event.pull_request.number": number}
    home = case / "home"
    home.mkdir(exist_ok=True)
    runner_env = {"PATH": path, "HOME": str(home), "GITHUB_EVENT_PATH": str(case / "event.json"),
                  "GITHUB_REPOSITORY": "o/r", "GITHUB_API_URL": api_url, "GITHUB_WORKSPACE": checkout,
                  "RUNNER_TEMP": str(home)}
    write = lambda name, value: (result / name).write_text(str(value))
    outputs = {}
    if not skip_step:
        out = cmd / "set_output_step"
        if pre == "dir":
            out.mkdir()
        else:
            out.write_bytes(Path(pre).read_bytes() if pre else b"")
        env = {**runner_env, **{k: expand(v, context) for k, v in step.get("env", {}).items()},
               "GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(result / "summary")}
        ran = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", command or step["run"]],
                             cwd=checkout, env=env, capture_output=True, text=True, timeout=600)
        outputs, parse_failed = parse_output(out)
        failed = ran.returncode != 0 or parse_failed
        conclusion = "success" if not failed or step.get("continue-on-error") is True else "failure"
        write("step_exit", ran.returncode)
        write("step_log", ran.stdout + ran.stderr)
        write("outcome", "failure" if failed else "success")
        write("conclusion", conclusion)
        if out.is_file():
            shutil.copyfile(out, result / "output")
        write("temps", len([p for p in cmd.iterdir() if p.name != "set_output_step"]))
        if conclusion == "failure":
            write("job", "failure")
            return
    write("head", outputs.get("head", ""))
    context.update({f"steps.attested_head.outputs.{k}": v for k, v in outputs.items()})
    context.setdefault("steps.attested_head.outputs.head", "")
    given = {k: expand(v, context) for k, v in action_step.get("with", {}).items()}
    for name, spec in action["inputs"].items():
        context[f"inputs.{name}"] = given[name] if name in given else expand(spec.get("default", ""), context)
    run = action["runs"]["steps"][0]
    env = {**runner_env, **{k: expand(v, context) for k, v in run.get("env", {}).items()},
           "GITHUB_ACTION_PATH": action_dir, "GITHUB_OUTPUT": str(cmd / "set_output_action")}
    verified = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", run["run"]],
                              cwd=checkout, env=env, capture_output=True, text=True, timeout=120)
    write("pr_head_sha", env.get("PR_HEAD_SHA", ""))
    write("pr_body", env.get("PR_BODY", ""))
    write("verifier_exit", verified.returncode)
    write("verifier_log", verified.stdout + verified.stderr)
    write("job", "success" if verified.returncode == 0 else "failure")

def order(workflow):
    steps = json.loads(Path(workflow).read_text())["jobs"]["check"]["steps"]
    upload = next(i for i, s in enumerate(steps) if s.get("name") == "Upload tested merge tree")
    carry = next((i for i, s in enumerate(steps) if s.get("id") == "attested_head"), -1)
    action = next(i for i, s in enumerate(steps) if s.get("uses", "").startswith("kunchenguid/no-mistakes/"))
    print(upload, carry, action)

def wrapper(helper, fault):
    """Run the real helper with one fault injected at a named point in emit."""
    spec = importlib.util.spec_from_file_location("carry", helper)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    emit, real_write = module.emit, os.write
    def short_write(fd, data):
        real_write(fd, data[:15])
        if fault == "kill-after-partial":
            os._exit(137)
        raise OSError(5, "injected short write")
    def failed_replace(*args):
        raise OSError(5, "injected rename failure")
    def faulty_emit(result):
        if fault == "kill-before-write":
            os._exit(137)
        if fault in ("short-write", "kill-after-partial"):
            os.write = short_write
        if fault == "rename-fails":
            os.replace = failed_replace
        return emit(result)
    module.emit = faulty_emit
    sys.exit(module.main())

def newer(found, wanted):
    nums = lambda text: [int(x) for x in re.findall(r"\d+", text)[:3]]
    print("yes" if nums(found) >= nums(wanted) else "no")

if __name__ == "__main__":
    globals()[sys.argv[1]](*sys.argv[2:])
PY
}

k1_setup() {
  local pin base
  command -v ruby >/dev/null 2>&1 || fail "ruby is required to resolve the real workflow"
  write_runner
  ruby -ryaml -rjson -e 'puts JSON.generate(YAML.load_file(ARGV[0]))' "$WORKFLOW" > "$TMP_ROOT/workflow.json" ||
    fail "could not parse $WORKFLOW"
  pin=$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["jobs"]["check"]["steps"]
print(next(x["uses"] for x in s if x.get("uses","").startswith("kunchenguid/no-mistakes/")).split("@")[1])' "$TMP_ROOT/workflow.json")
  DEPTH=$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["jobs"]["check"]["steps"]
print(next(x for x in s if x.get("uses","").startswith("actions/checkout@"))["with"]["fetch-depth"])' "$TMP_ROOT/workflow.json")
  mkdir -p "$TMP_ROOT/action" "$TMP_ROOT/api"
  base="https://raw.githubusercontent.com/kunchenguid/no-mistakes/$pin/.github/actions/require-no-mistakes"
  if ! curl --fail --silent --show-error --location "$base/verify.py" > "$TMP_ROOT/action/verify.py" ||
    ! curl --fail --silent --show-error --location "$base/action.yml" > "$TMP_ROOT/action/action.yml"; then
    fail "could not fetch the pinned action at $pin"
  fi
  ruby -ryaml -rjson -e 'puts JSON.generate(YAML.load_file(ARGV[0]))' "$TMP_ROOT/action/action.yml" > "$TMP_ROOT/action.json" ||
    fail "could not parse the pinned action.yml"
  python3 "$RUNNER" api "$TMP_ROOT/api" &
  API_PID=$!
  trap 'kill "$API_PID" 2>/dev/null; wait "$API_PID" 2>/dev/null; fm_test_cleanup' EXIT
  local deadline=$((SECONDS + 20))
  until [ -s "$TMP_ROOT/api/port" ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the fake API did not start"
    sleep 0.05
  done
  API_URL="http://127.0.0.1:$(cat "$TMP_ROOT/api/port")"
  build_lab
}

lab() { git -C "$LAB" -c merge.verbosity=0 -c user.email=k1@example.invalid -c user.name=k1 -c advice.graftFileDeprecated=false "$@"; }
edit() { perl -pi -e "$2" "$LAB/$1"; }
lab_commit() { lab add -A && lab commit -qm "$1" && lab rev-parse HEAD; }

# The commits are the design's probe B shapes: F fork point, P the attested head,
# M1-M3 base commits, and one head per case.
build_lab() {
  git init -q -b main "$LAB"
  seq 1 40 > "$LAB/a.txt"; seq 1 40 > "$LAB/b.txt"; F=$(lab_commit base)
  lab switch -qc pr; edit a.txt 's/^5$/5-pr/'; echo pr > "$LAB/pr.txt"; P=$(lab_commit pr)
  lab switch -q main; edit a.txt 's/^30$/30-main1/'; M1=$(lab_commit m1)
  edit b.txt 's/^20$/20-main2/'; M2=$(lab_commit m2)
  edit a.txt 's/^5$/5-main3/'; M3=$(lab_commit m3)
  lab switch -qc h1 "$P"; lab merge -q --no-ff -m "Merge branch 'main'" "$M1"; H1=$(lab rev-parse HEAD)
  lab merge -q --no-ff -m "Merge branch 'main'" "$M2"; H2=$(lab rev-parse HEAD)
  lab switch -qc evil "$H1"; echo x >> "$LAB/b.txt"; lab commit -q -a --amend --no-edit; E=$(lab rev-parse HEAD)
  lab switch -qc side "$F"; echo side > "$LAB/side.txt"; SD=$(lab_commit side)
  lab switch -qc offbase "$P"; lab merge -q --no-ff -m "merge side" "$SD"; O=$(lab rev-parse HEAD)
  lab switch -qc ordinary "$P"; echo y > "$LAB/y.txt"; lab_commit y >/dev/null
  lab merge -q --no-ff -m m "$M1"; OR=$(lab rev-parse HEAD)
  lab switch -qc rebased "$P"; lab rebase -q "$M1"; RB=$(lab rev-parse HEAD)
  lab switch -qc conflict "$P"; lab merge -q -m c "$M3" >/dev/null 2>&1
  grep -v -e '^<<<<<<<' -e '^=======' -e '^>>>>>>>' "$LAB/a.txt" > "$TMP_ROOT/a" && mv "$TMP_ROOT/a" "$LAB/a.txt"
  C=$(lab_commit resolved)
  lab switch -qc neutral "$P"; echo y > "$LAB/y.txt"; lab_commit add-y >/dev/null; lab rm -q y.txt
  lab commit -qm drop-y; lab commit -q --allow-empty -m empty; lab merge -q --no-ff -m m "$M1"; NT=$(lab rev-parse HEAD)
  lab switch -qc sidegone "$P"; lab merge -q --no-ff -m "merge side" "$SD"; lab rm -q side.txt; lab commit -qm drop-side
  lab merge -q --no-ff -m m "$M1"; SG=$(lab rev-parse HEAD)
  lab switch -qc midconflict "$P"; edit a.txt 's/^30$/30-x/'; lab_commit x >/dev/null
  lab merge -q -m c "$M1" >/dev/null 2>&1
  perl -0pi -e 's/^<<<<<<<[^\n]*\n.*?^=======\n(.*?)^>>>>>>>[^\n]*\n/$1/gms' "$LAB/a.txt"
  MC=$(lab_commit resolved-to-base)
  lab switch -qc base-shared "$M2"; printf 'shared\n' > "$LAB/shared.txt"; BS=$(lab_commit base-shared)
  lab switch -qc side-shared "$F"; printf 'shared\n' > "$LAB/shared.txt"; SS=$(lab_commit side-shared)
  lab switch -qc overlap "$P"; lab merge -q --no-ff -m "merge side" "$SS"; lab merge -q --no-ff -m m "$BS"; OV=$(lab rev-parse HEAD)
  lab switch -qc side-shared2 "$F"; printf 'shared!\n' > "$LAB/shared.txt"; SS2=$(lab_commit side-shared2)
  lab switch -qc overlap2 "$P"; lab merge -q --no-ff -m "merge side" "$SS2"; lab merge -q --no-ff -m m "$BS" >/dev/null 2>&1
  lab checkout -q --ours shared.txt; OV2=$(lab_commit resolved-to-side)
  lab switch -q --orphan orphan; echo o > "$LAB/o.txt"; OP=$(lab_commit orphan)
  lab commit -q --allow-empty -m on-orphan; OH=$(lab rev-parse HEAD)
  [ -n "$OH" ] || fail "could not build the fixture history"
}

# k1_fixture <name> <pull-head> <base-tip> [base-branch]: a bare origin and a
# shallow checkout of refs/pull/7/merge, with the helper copied in as the
# workflow's own checkout would hold it.
k1_fixture() {
  local name=$1 head=$2 tip=$3 branch=${4:-main} tree merge
  CASE="$TMP_ROOT/case-$name"
  CO="$CASE/checkout"
  rm -rf "$CASE"; mkdir -p "$CASE"
  tree=$(lab merge-tree --write-tree "$tip" "$head" 2>/dev/null) || tree=$(lab rev-parse "$tip^{tree}")
  merge=$(lab commit-tree "$tree" -p "$tip" -p "$head" -m "Merge $head into $tip")
  git init -q --bare "$CASE/origin.git"
  lab push -q "$CASE/origin.git" "$tip:refs/heads/$branch" "$head:refs/pull/7/head" "$merge:refs/pull/7/merge" ||
    fail "could not publish the fixture origin"
  git init -q "$CO"
  git -C "$CO" remote add origin "file://$CASE/origin.git"
  if ! git -C "$CO" fetch -q --no-tags --depth="$DEPTH" origin +refs/pull/7/merge:refs/remotes/pull/7/merge ||
    ! git -C "$CO" -c advice.detachedHead=false checkout -q refs/remotes/pull/7/merge; then
    fail "could not make the shallow fixture checkout"
  fi
  mkdir -p "$CO/bin"
  cp "$ROOT/bin/fm-attestation-carry.py" "$ROOT/bin/fm-review-record.py" "$CO/bin/"
  rm -f "$TMP_ROOT/api/answers.json" "$TMP_ROOT/api/log"
}

# k1_body <file> <attested-sha> [review-status]
k1_body() {
  printf '%s\n<!-- no-mistakes-pipeline-attestation:v1 {"head_sha":"%s","steps":[{"step":"review","status":"%s"},{"step":"test","status":"completed"},{"step":"document","status":"completed"}]} -->' \
    "$SIGNATURE" "$2" "${3:-completed}" > "$1"
}
k1_event() { python3 "$RUNNER" event "$CASE/event.json" "$1" "$2" "${3:-main}" "${4:-regression}"; }
k1_live() { python3 "$RUNNER" live "$TMP_ROOT/api/answers.json" "$1" "$2" "${3:-main}" "${4:-o/r}" "${5:-200}"; }

# k1_job [--command CMD] [--pre FILE|dir] [--skip-step]: one run of the job.
k1_job() {
  local command='' pre='' skip=''
  while [ "$#" -gt 0 ]; do
    case $1 in
      --command) command=$2; shift 2 ;;
      --pre) pre=$2; shift 2 ;;
      --skip-step) skip=1; shift ;;
    esac
  done
  : > "$TMP_ROOT/api/log"
  python3 "$RUNNER" job "$CASE" "$CO" "$API_URL" "$K1_PATH" "$TMP_ROOT/workflow.json" "$TMP_ROOT/action.json" \
    "$TMP_ROOT/action" "$command" "$pre" "$skip" || fail "the job emulation failed for $CASE"
}
r() { cat "$CASE/result/$1" 2>/dev/null; }
out_bytes() { if [ -f "$CASE/result/output" ]; then wc -c < "$CASE/result/output" | tr -d ' '; else echo 0; fi; }
requests() { grep -c . "$TMP_ROOT/api/log"; }

# k1_simple <name> <head> <tip> <attested>: event and live PR agree, body attests <attested>.
k1_simple() {
  k1_fixture "$1" "$2" "$3"
  k1_body "$CASE/body" "$4"
  k1_event "$2" "$CASE/body"
  k1_live "$2" "$CASE/body"
  k1_job
}

expect_carry() {  # <red> <attested> <head> <base-point> <tip> <n>
  [ "$(r output)" = "head=$2" ] && [ "$(out_bytes)" = 46 ] || fail "$1: output was '$(r output)', not head=$2"
  [ "$(r verifier_exit)" = 0 ] || fail "$1: verifier exit $(r verifier_exit): $(r verifier_log)"
  local summary; summary=$(r summary)
  for part in "head $3" "attested head $2" "base content $4" "base tip $5" "N=$6 "; do
    assert_contains "$summary" "$part" "$1: the summary lacks '$part': $summary"
  done
}

expect_no_carry() {  # <red> [verifier-exit]
  [ "$(r step_exit)" = 0 ] || fail "$1: the helper exited $(r step_exit): $(r step_log)"
  [ "$(out_bytes)" = 0 ] && [ -z "$(r head)" ] && [ -z "$(r pr_head_sha)" ] ||
    fail "$1: the helper published '$(r output)'"
  [ "$(r verifier_exit)" = "${2:-1}" ] || fail "$1: verifier exit $(r verifier_exit), expected ${2:-1}: $(r verifier_log)"
}

no_fetch() { [ -z "$(git -C "$CO" for-each-ref refs/fm-carry)" ] || fail "$1: the helper fetched for a refused head"; }

# expect_today <red>: the verdict equals the unchanged workflow's (no helper step) on the same live state.
expect_today() {
  local exit log
  exit=$(r verifier_exit); log=$(r verifier_log | grep '::error::' | head -1)
  k1_job --skip-step
  [ "$exit" = "$(r verifier_exit)" ] && [ "$log" = "$(r verifier_log | grep '::error::' | head -1)" ] ||
    fail "$1: verdict '$exit $log' differs from the unchanged workflow's '$(r verifier_exit)'"
}

shim() {  # <dir> <body> -> a git first on PATH
  mkdir -p "$1"
  printf '#!/usr/bin/env bash\nREAL_GIT=%q\n%s\n' "$REAL_GIT" "$2" > "$1/git"
  chmod +x "$1/git"
}

test_k1_c01_clean_merge_carries() {
  local red="a clean base merge did not carry the attestation"
  k1_simple c01 "$H1" "$M2" "$P"
  expect_carry "$red" "$P" "$H1" "$M1" "$M2" 1
  k1_fixture c01-crlf "$H1" "$M2"
  k1_body "$CASE/lf" "$P"; perl -pe 's/\n/\r\n/' "$CASE/lf" > "$CASE/body"
  k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/body"; k1_job
  expect_carry "$red (CRLF body)" "$P" "$H1" "$M1" "$M2" 1
  pass "K1-C01 a clean base merge carries the attestation, also with a CRLF body"
}

test_k1_c02_two_clean_merges_carry() {
  k1_simple c02 "$H2" "$M2" "$P"
  expect_carry "two clean base merges did not carry the attestation" "$P" "$H2" "$M2" "$M2" 2
  pass "K1-C02 two clean base merges carry, N=2"
}

test_k1_c03_evil_merge_fails() {
  k1_simple c03 "$E" "$M2" "$P"
  expect_no_carry "an evil merge carried the attestation"
  pass "K1-C03 a merge amended by one byte does not carry"
}

test_k1_c04_offbase_merge_fails() {
  k1_simple c04 "$O" "$M2" "$P"
  expect_no_carry "a merge of a branch not on the base carried the attestation"
  pass "K1-C04 a merge of a branch not on the base does not carry"
}

test_k1_c05_ordinary_commit_fails() {
  k1_simple c05 "$OR" "$M2" "$P"
  expect_no_carry "an unattested commit carried the attestation"
  pass "K1-C05 an ordinary commit before the merge does not carry"
}

# The fetch never brings P after a rebase, so the lab's objects are borrowed: the ancestry rule alone must refuse it.
test_k1_c06_rebase_fails() {
  k1_fixture c06 "$RB" "$M2"; lab rev-parse --path-format=absolute --git-path objects > "$CO/.git/objects/info/alternates"
  k1_body "$CASE/body" "$P"; k1_event "$RB" "$CASE/body"; k1_live "$RB" "$CASE/body"; k1_job
  expect_no_carry "a rebase carried the attestation"
  pass "K1-C06 a rebase does not carry"
}

test_k1_c07_hand_resolved_conflict_fails() {
  k1_simple c07 "$C" "$M3" "$P"
  expect_no_carry "a hand-resolved conflict carried the attestation"
  assert_contains "$(r summary)" "exit 1" "a hand-resolved conflict carried the attestation: merge-tree did not exit 1"
  pass "K1-C07 a hand-resolved conflict does not carry"
}

test_k1_c08_failed_lookup_fails_closed() {
  k1_fixture c08 "$H1" "$M2"; k1_body "$CASE/body" "$P"; k1_event "$H1" "$CASE/body"
  k1_live "$H1" "$CASE/body" main o/r 500; k1_job
  expect_no_carry "a failed live lookup did not fail the gate closed"
  assert_contains "$(r verifier_log)" "Could not verify this PR's live body/head" \
    "a failed live lookup did not fail the gate closed"
  pass "K1-C08 a failed live lookup fails the gate closed"
}

test_k1_c09_body_must_match_the_event() {
  local red="a body other than the live body was judged"
  k1_fixture c09 "$H1" "$M2"; k1_body "$CASE/body" "$P"; k1_body "$CASE/failed" "$P" failed
  k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/failed"; k1_job
  expect_no_carry "$red"
  rm -f "$TMP_ROOT/api/answers.json"; k1_live "$H1" null; k1_job
  expect_no_carry "$red (null live body)"
  pass "K1-C09 a live body that differs from the event body is never carried"
}

test_k1_c10_carry_reaches_the_verifier() {
  local red="the carry did not reach the verifier through the workflow"
  k1_simple c10 "$H1" "$M2" "$P"
  [ "$(r pr_head_sha)" = "$P" ] || fail "$red: PR_HEAD_SHA was '$(r pr_head_sha)'"
  [ -z "$(r pr_body)" ] || fail "$red: PR_BODY was forwarded"
  [ "$(r verifier_exit)" = 0 ] || fail "$red: verifier exit $(r verifier_exit)"
  pass "K1-C10 the real workflow forwards only the carried head to the verifier"
}

test_k1_c11_worker_push_unchanged() {
  local red="a head that equals its attestation no longer passes as before"
  k1_fixture c11 "$H1" "$M2"; git -C "$CO" remote set-url origin "file://$CASE/missing.git"
  k1_body "$CASE/body" "$H1"; k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/body"; k1_job
  expect_no_carry "$red" 0
  no_fetch "$red"
  pass "K1-C11 a worker push (P == H) fetches nothing and passes as before"
}

test_k1_c12_exempt_author_unchanged() {
  local red="an exempt author's PR no longer passes as before"
  k1_fixture c12 "$H1" "$M2"; : > "$CASE/body"
  k1_event "$H1" "$CASE/body" main kunchenguid; k1_live "$H1" "$CASE/body"; k1_job
  expect_no_carry "$red" 0
  assert_contains "$(r verifier_log)" "Skipping no-mistakes enforcement" "$red"
  pass "K1-C12 an exempt author is skipped as before"
}

test_k1_c13_failed_merge_tree_fails() {
  local code
  for code in 128 129; do
    shim "$TMP_ROOT/shim-$code" "for a in \"\$@\"; do [ \"\$a\" = merge-tree ] && exit $code; done; exec \"\$REAL_GIT\" \"\$@\""
    K1_PATH="$TMP_ROOT/shim-$code:$PATH" k1_simple "c13-$code" "$H1" "$M2" "$P"
    expect_no_carry "a failed merge computation carried the attestation (exit $code)"
  done
  pass "K1-C13 a merge-tree that exits 128 or 129 does not carry"
}

test_k1_c14_unproven_base_fails() {
  local red="an unproven base carried the attestation"
  k1_fixture c14 "$H1" "$M2"; git -C "$CASE/origin.git" update-ref -d refs/heads/main
  k1_body "$CASE/body" "$P"; k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/body"; k1_job
  expect_no_carry "$red (no base branch)"
  # shellcheck disable=SC2016 # the shim's own expansions run inside the shim
  shim "$TMP_ROOT/shim-shallow" 'args=(); for a in "$@"; do [ "$a" = --unshallow ] || args+=("$a"); done; exec "$REAL_GIT" "${args[@]}"'
  K1_PATH="$TMP_ROOT/shim-shallow:$PATH" k1_simple c14-shallow "$H1" "$M2" "$P"
  expect_no_carry "$red (shallow history)"
  [ "$(git -C "$CO" rev-parse --is-shallow-repository)" = true ] || fail "$red: the shim did not keep history shallow"
  pass "K1-C14 a missing base branch or shallow history does not carry"
}

test_k1_c15_invalid_attestation_unchanged() {
  local kind
  for kind in none json upper v2; do
    k1_fixture "c15-$kind" "$H1" "$M2"; k1_body "$CASE/body" "$P"
    case $kind in
      none) printf '%s\n' "$SIGNATURE" > "$CASE/body" ;;
      json) perl -pi -e 's/"head_sha"/head_sha/' "$CASE/body" ;;
      upper) perl -pi -e "s/$P/\\U$P/" "$CASE/body" ;;
      v2) perl -pi -e 's/attestation:v1/attestation:v2/' "$CASE/body" ;;
    esac
    k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/body"; k1_job
    expect_no_carry "a body without a valid v1 attestation was carried ($kind)"
    expect_today "a body without a valid v1 attestation was carried ($kind)"
  done
  pass "K1-C15 a body without a valid v1 attestation keeps today's verdict"
}

test_k1_c16_helper_crash_never_fails_the_step() {
  local red="a helper crash failed the step or carried the attestation"
  k1_fixture c16 "$H1" "$M2"; k1_body "$CASE/body" "$P"; k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/body"
  k1_job --pre dir
  expect_no_carry "$red"
  [ -z "$(find "$CASE/cmd/set_output_step" -mindepth 1)" ] || fail "$red: the helper wrote into GITHUB_OUTPUT"
  pass "K1-C16 a GITHUB_OUTPUT the helper cannot publish to keeps today's verdict and exit 0"
}

test_k1_c17_step_order() {
  local upload carry action
  read -r upload carry action < <(python3 "$RUNNER" order "$TMP_ROOT/workflow.json")
  [ "$upload" -lt "$carry" ] && [ "$carry" -lt "$action" ] ||
    fail "attested_head is not between the tested-tree upload and the action ($upload $carry $action)"
  pass "K1-C17 attested_head runs after the tested-tree upload and before the action"
}

test_k1_c18_event_head_binds() {
  k1_fixture c18 "$H1" "$M2"; k1_body "$CASE/body" "$P"
  k1_event "$E" "$CASE/body"; k1_live "$H1" "$CASE/body"; k1_job
  expect_no_carry "a run raised for one head turned green on another head's proof"
  pass "K1-C18 a run raised for an evil head never carries on a later clean head's proof"
}

test_k1_c19_retarget_binds_the_base() {
  local red="a retargeted PR carried on content from a branch other than its event base"
  k1_fixture c19 "$O" "$SD" release; lab push -q "$CASE/origin.git" "$M2:refs/heads/main"
  k1_body "$CASE/body" "$P"; k1_event "$O" "$CASE/body"; k1_live "$O" "$CASE/body" release; k1_job
  expect_no_carry "$red"
  no_fetch "$red"
  pass "K1-C19 a PR retargeted after its event never carries and fetches nothing"
}

test_k1_c20_fork_never_carries() {
  local red="a fork PR carried the attestation"
  k1_fixture c20 "$H1" "$M2"; k1_body "$CASE/body" "$P"
  k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/body" main other/r; k1_job
  expect_no_carry "$red"
  no_fetch "$red"
  pass "K1-C20 a fork PR never carries and fetches nothing"
}

# The lab's objects are borrowed so a replace ref or graft can name commits the fetch never brings.
test_k1_c21_replace_refs_and_grafts_off() {
  local red="a replace ref or graft let an unattested head carry"
  k1_fixture c21 "$E" "$M2"; lab rev-parse --path-format=absolute --git-path objects > "$CO/.git/objects/info/alternates"
  git -C "$CO" replace "$E" "$H1"
  k1_body "$CASE/body" "$P"; k1_event "$E" "$CASE/body"; k1_live "$E" "$CASE/body"; k1_job
  expect_no_carry "$red (replace ref)"
  k1_fixture c21-graft "$RB" "$M2"; lab rev-parse --path-format=absolute --git-path objects > "$CO/.git/objects/info/alternates"
  printf '%s %s %s\n' "$RB" "$P" "$M1" > "$CO/.git/info/grafts"
  k1_body "$CASE/body" "$P"; k1_event "$RB" "$CASE/body"; k1_live "$RB" "$CASE/body"; k1_job
  expect_no_carry "$red (graft)"
  pass "K1-C21 a replace ref or graft cannot make an unattested head carry"
}

test_k1_c22_malformed_head_or_event_unchanged() {
  local kind
  for kind in short upper missing nobase; do
    k1_fixture "c22-$kind" "$H1" "$M2"; k1_body "$CASE/body" "$P"
    case $kind in
      short) k1_event abc "$CASE/body"; k1_live abc "$CASE/body" ;;
      upper) k1_event "$(printf '%s' "$H1" | tr a-f A-F)" "$CASE/body"; k1_live "$(printf '%s' "$H1" | tr a-f A-F)" "$CASE/body" ;;
      missing) k1_event - "$CASE/body"; k1_live - "$CASE/body" ;;
      nobase) k1_event "$H1" "$CASE/body" -; k1_live "$H1" "$CASE/body" ;;
    esac
    k1_job
    expect_no_carry "a malformed head or event was carried ($kind)" "$(r verifier_exit)"
    expect_today "a malformed head or event was carried ($kind)"
  done
  pass "K1-C22 a malformed head or an event without a base keeps today's verdict"
}

test_k1_c23_no_merge_base_fails() {
  k1_simple c23 "$OH" "$M2" "$OP"
  expect_no_carry "a head with no merge base carried the attestation"
  assert_contains "$(r summary)" "no merge base" "a head with no merge base carried the attestation"
  pass "K1-C23 a head with no history shared with the base does not carry"
}

test_k1_c24_moved_base_still_carries() {
  k1_simple c24 "$H1" "$M3" "$P"
  expect_carry "base movement after the update stopped a clean merge from carrying" "$P" "$H1" "$M1" "$M3" 1
  pass "K1-C24 a base tip that moved on after the update still carries, B = M1"
}

k1_wrapped() {  # <name> <fault> [pre-file]
  k1_fixture "$1" "$H1" "$M2"; k1_body "$CASE/body" "$P"; k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/body"
  k1_job --command "python3 $RUNNER wrapper bin/fm-attestation-carry.py $2" ${3:+--pre "$3"}
}

test_k1_c25_failed_publish_keeps_todays_verdict() {
  local red="a partial publish reached the verifier, or a failed publish failed the job" fault
  for fault in short-write rename-fails kill-after-partial one-byte; do
    if [ "$fault" = one-byte ]; then printf '\n' > "$TMP_ROOT/one-byte"; k1_wrapped "c25-$fault" none "$TMP_ROOT/one-byte"
    else k1_wrapped "c25-$fault" "$fault"; fi
    [ "$(r conclusion)" = success ] || fail "$red ($fault): step conclusion $(r conclusion)"
    [ "$(out_bytes)" = "$([ "$fault" = one-byte ] && echo 1 || echo 0)" ] || fail "$red ($fault): output '$(r output)'"
    [ -z "$(r head)" ] && [ -z "$(r pr_head_sha)" ] || fail "$red ($fault): head '$(r head)' reached the verifier"
    [ "$(r temps)" = "$([ "$fault" = kill-after-partial ] && echo 1 || echo 0)" ] || fail "$red ($fault): $(r temps) temp files"
    [ "$(r verifier_exit)" = 1 ] || fail "$red ($fault): verifier exit $(r verifier_exit)"
    expect_today "$red ($fault)"
  done
  k1_wrapped c25-kill-before kill-before-write
  [ "$(r outcome)" = failure ] && [ "$(r conclusion)" = success ] ||
    fail "$red (killed before any write): outcome $(r outcome), conclusion $(r conclusion)"
  [ "$(out_bytes)" = 0 ] && [ -z "$(r pr_head_sha)" ] || fail "$red (killed before any write): output '$(r output)'"
  expect_today "$red (killed before any write)"
  printf 'head=%s\n' "${P:0:10}" > "$TMP_ROOT/prefix"
  k1_wrapped c25-prefix none "$TMP_ROOT/prefix"
  [ "$(r step_exit)" = 0 ] && [ "$(r output)" = "head=${P:0:10}" ] && [ "$(r pr_head_sha)" = "${P:0:10}" ] ||
    fail "$red (pre-existing prefix): step $(r step_exit), output '$(r output)', head '$(r pr_head_sha)'"
  [ "$(r verifier_exit)" = 1 ] || fail "$red (pre-existing prefix): verifier exit $(r verifier_exit)"
  pass "K1-C25 an interrupted or refused publish leaves no head and keeps the job running"
}

test_k1_c26_one_live_read() {
  local red="the verdict read facts newer than the run's own event"
  k1_fixture c26 "$H1" "$M2"; k1_body "$CASE/body" "$P"; k1_body "$CASE/body2" "$H2"
  k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/body"; k1_live "$H2" "$CASE/body2"; k1_job
  expect_carry "$red" "$P" "$H1" "$M1" "$M2" 1
  [ "$(requests)" = 1 ] || fail "$red: the API saw $(requests) requests"
  pass "K1-C26 a carry judges the run's own event with one live read"
}

test_k1_c27_newest_git_same_verdicts() {
  local dir=${FM_K1_NEWEST_GIT_DIR:-} found
  [ -n "$dir" ] || dir=$(dirname "$REAL_GIT")
  found=$("$dir/git" --version)
  if [ "$(python3 "$RUNNER" newer "$found" 2.56.1)" != yes ]; then
    printf 'skip: K1-C27 needs git >= 2.56.1 (set FM_K1_NEWEST_GIT_DIR); found %s\n' "$found"
    return 0
  fi
  printf '# K1-C27 under %s\n' "$found"
  local saved=$K1_PATH
  K1_PATH="$dir:$PATH"
  test_k1_c01_clean_merge_carries; test_k1_c03_evil_merge_fails; test_k1_c06_rebase_fails
  test_k1_c21_replace_refs_and_grafts_off; test_k1_c23_no_merge_base_fails; test_k1_c28_content_neutral_history_carries
  K1_PATH=$saved
  pass "K1-C27 the newest git release gives the same verdicts"
}

test_k1_c28_content_neutral_history_carries() {
  k1_simple c28 "$NT" "$M2" "$P"
  expect_carry "the accepted class changed from content to commit shape without a plan amendment" "$P" "$NT" "$M1" "$M2" 4
  pass "K1-C28 content-neutral commits then a clean merge carry, N=4"
}

test_k1_c29_interrupted_publish_equals_no_output() {
  local red="an interrupted publish changed the verdict from the no-output verdict"
  k1_fixture c29 "$H1" "$M2"; k1_body "$CASE/body" "$P"; k1_body "$CASE/body2" "$H2"
  k1_event "$H1" "$CASE/body"; k1_live "$H1" "$CASE/body"; k1_live "$H2" "$CASE/body2"
  k1_job --command "python3 $RUNNER wrapper bin/fm-attestation-carry.py kill-after-partial"
  [ "$(out_bytes)" = 0 ] && [ -z "$(r pr_head_sha)" ] || fail "$red: '$(r output)' reached the verifier"
  [ "$(r verifier_exit)" = 0 ] || fail "$red: verifier exit $(r verifier_exit): $(r verifier_log)"
  rm -f "$TMP_ROOT/api/answers.json"; k1_live "$H2" "$CASE/body2"; k1_job --skip-step
  [ "$(r verifier_exit)" = 0 ] || fail "$red: the no-output run gave exit $(r verifier_exit)"
  pass "K1-C29 a publish cut mid-write gives exactly the no-output verdict"
}

test_k1_c30_final_tree_class_carries() {
  local red="a side merge or intermediate conflict that leaves H's tree equal to the clean merge did not carry as the reassessment states"
  k1_simple c30-side "$SG" "$M2" "$P"
  expect_carry "$red (side merge removed)" "$P" "$SG" "$M1" "$M2" 4
  k1_simple c30-conflict "$MC" "$M2" "$P"
  expect_carry "$red (conflict resolved to base)" "$P" "$MC" "$M1" "$M2" 2
  pass "K1-C30 a removed side merge and a conflict resolved to the base side carry"
}

test_k1_c31_offbase_content_judged_by_bytes() {
  local red="off-base content byte-equal to base content did not carry, or off-base content that differs from it carried"
  if ! lab merge-base --is-ancestor "$SS" "$OV" || lab merge-base --is-ancestor "$SS" "$BS"; then fail "$red: fixture shape"; fi
  k1_simple c31-equal "$OV" "$BS" "$P"
  expect_carry "$red (identical bytes)" "$P" "$OV" "$BS" "$BS" 3
  k1_simple c31-differ "$OV2" "$BS" "$P"
  expect_no_carry "$red (one byte different)"
  pass "K1-C31 off-base content carries only when byte-equal to base content"
}

fetch_shared_verifier
k1_setup
fm_test_only
test_matching_head_and_completed_steps_pass
test_mismatched_head_fails_with_both_shas
test_missing_head_fails
for k1_case in $(declare -F | awk '$3 ~ /^test_k1_c/ {print $3}' | sort); do
  "$k1_case"
done
