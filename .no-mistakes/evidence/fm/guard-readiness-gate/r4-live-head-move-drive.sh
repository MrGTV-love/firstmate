#!/usr/bin/env bash
# Round-4 head-move drive of bin/fm-guard-readiness.py check against disposable git repos and
# record dirs (target commit 518e1ca75). Usage: r3-live-gate-drive.sh <worktree>
set -u
WT=$1
GATE="$WT/bin/fm-guard-readiness.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-r4-gate.XXXXXX")
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
g() { local r=$1; shift; git -C "$r" -c user.name=Live -c user.email=live@example.invalid "$@"; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
mt() { python3 -c 'import os,sys;t=int(sys.argv[2]);os.utime(sys.argv[1],(t,t))' "$1" "$2"; }

fixture() { # name
  C="$T/$1"; REPO="$C/repo"; REC="$C/rec"; CFG="$C/skill.md"
  mkdir -p "$REPO/bin" "$REPO/docs/guards" "$REC"
  g "$REPO" init -q -b main
  echo '# b' > "$REPO/README.md"; echo '{"schema_version":1,"guards":[]}' > "$REPO/docs/guards/registry.json"
  g "$REPO" add -A; GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' g "$REPO" commit -q -m base
  BASE=$(g "$REPO" rev-parse HEAD)
  echo '# skill' > "$CFG"
  cat > "$REC/case-plan.json" <<'JSON'
{"schema":"fm-case-plan.v1",
 "callers":["bin/fm-pr-merge.sh"],"routes":["demo CLI"],"states":["absent input"],
 "contract_criteria":[{"id":"C1","description":"check_a rejects empty"}],
 "required_cases":[{"id":"R1","source":"C1","description":"empty vs non-empty"}],
 "decision_points":[{"id":"D1","location":"bin/demo.py::check_a","branch":"Rejects empty input"}]}
JSON
  printf 'def check_a(x):\n    return bool(x)\n' > "$REPO/bin/demo.py"
  g "$REPO" add -A; GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' g "$REPO" commit -q -m impl
  HEAD=$(g "$REPO" rev-parse HEAD)
  printf 'Model: openai-codex/gpt-6.1-terra\nVerdict: PASS\nPlan-SHA256: X\n\nPre-code check passed.\n' > "$REC/pre-code-check.md"
  cat > "$REC/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$BASE","head_sha":"$HEAD",
 "plan_sha256":"X","config_sha256":"$(sha "$CFG")","harm_record":"case-plan.json:1",
 "author_models":["claude-opus-5-5"],"late_plan":false,"late_reason":"",
 "pre_code_probe":{"command":"python3 bin/demo.py","observed":"ok"},
 "criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t a","observed":"ok","result":"pass"}],
 "decision_point_faults":[{"decision_id":"D1","location":"bin/demo.py::check_a","branch":"Empty refusal",
   "fault_kind":"absent","test_command":"t f","observed":"refused","result":"pass",
   "control_command":"t c","control_observed":"bypass failed"}]}
JSON
  rehash
}
rehash() { # recompute plan hash after editing case-plan.json; keep on-time mtimes
  local ps; ps=$(sha "$REC/case-plan.json"); printf '%s  case-plan.json\n' "$ps" > "$REC/case-plan.sha256"
  sed -i '' "s/^Plan-SHA256:.*/Plan-SHA256: $ps/" "$REC/pre-code-check.md"
  jq --arg p "$ps" '.plan_sha256=$p' "$REC/readiness.json" > "$REC/x" && mv "$REC/x" "$REC/readiness.json"
  mt "$REC/case-plan.json" 1700000500; mt "$REC/case-plan.sha256" 1700000500; mt "$REC/pre-code-check.md" 1700000600
}
plan() { jq "$1" "$REC/case-plan.json" > "$REC/x" && mv "$REC/x" "$REC/case-plan.json"; rehash; }
rdy() { jq "$1" "$REC/readiness.json" > "$REC/x" && mv "$REC/x" "$REC/readiness.json"; }
body() { printf '%b' "$1" >> "$REC/pre-code-check.md"; mt "$REC/pre-code-check.md" 1700000600; }
regcase() { # name base_reg head_reg('' = delete)
  fixture "$1"; rm -f "$REC/readiness.json"
  echo "$2" > "$REPO/docs/guards/registry.json"; g "$REPO" add -A
  GIT_AUTHOR_DATE='1700001050 +0000' GIT_COMMITTER_DATE='1700001050 +0000' g "$REPO" commit -q --allow-empty -m seed; BASE=$(g "$REPO" rev-parse HEAD)
  if [ -n "$3" ]; then echo "$3" > "$REPO/docs/guards/registry.json"; g "$REPO" add -A; else g "$REPO" rm -q docs/guards/registry.json; fi
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' g "$REPO" commit -q -m change; HEAD=$(g "$REPO" rev-parse HEAD)
}
run() { # label scope [repo-override]
  local label=$1 scope=$2 out rc=0
  local a=(python3 "$GATE" check --auto --json --record-dir "$REC" --repo-dir "${3:-$REPO}" --base "$BASE" --head "$HEAD" --config-file "$CFG")
  [ -n "$scope" ] && a+=(--scope "$scope")
  out=$("${a[@]}" 2>&1) || rc=$?
  printf '\n### %s (scope=%s)\n$ fm-guard-readiness.py check --auto --json ...\nexit=%s\n%s\n' "$label" "${scope:-<none>}" "$rc" \
    "$(jq -c '{ok,in_scope,reasons}' <<<"$out" 2>/dev/null || echo "$out")"
}
echo "== H. readiness.json head binding after a pipeline fix commit =="
fixture h1; run "H1 readiness saved at head H1 -> ready" strict
printf 'def check_b(x):\n    return x is not None\n' >> "$REPO/bin/demo.py"; g "$REPO" add -A
GIT_AUTHOR_DATE='1700001200 +0000' GIT_COMMITTER_DATE='1700001200 +0000' g "$REPO" commit -q -m "pipeline fix"; HEAD=$(g "$REPO" rev-parse HEAD)
run "H2 pipeline fix commit moves head to H2, readiness.json not refreshed -> refused" strict
rdy ".head_sha=\"$HEAD\""; run "H3 worker refreshes readiness.json head_sha to H2 -> ready again" strict
