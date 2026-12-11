#!/usr/bin/env bash
# Report the diff size, check the merge with current base, run the repository's
# own fast CI guards, and then run its local pre-push hooks against
# merge-base..HEAD before pushing, so merges that conflict with current base,
# guard and coverage-partition failures, and push-time hook failures (complexity,
# scope-title, etc.) surface locally in minutes instead of failing a CI cycle.
#
# Usage:
#   fm-prepush-check.sh [--base <ref>] [--record-dir <dir>] [--repair-lane] [-h|--help]
#
# Behavior:
#   - Checks the git worktree containing the current directory.
#   - Fails closed (exit 1) when no base ref or merge-base can be resolved.
#     Pass a freshly fetched base (the brief-rendered preflight fetches it into
#     FETCH_HEAD); a stale base makes the size report and merge check judge
#     stale history.
#   - Exits 0 when HEAD equals merge-base.
#   - Size: counts changed lines (added + deleted, `git diff --numstat -M`
#     merge-base..HEAD; binary files count 0) and prints the count and the 10
#     largest files for the reviewer. Size is advisory and never fails the check.
#   - Merge: runs `git merge-tree --write-tree <base> HEAD` (git 2.38+). A
#     conflict prints the conflicting paths and exits 1 before any guard or hook
#     runs; a clean merge prints `merge_tree=<tree-id>` so callers can run
#     CI-parity checks on that tree.
#   - CI guards: when the checked repository ships them (firstmate does), runs
#     its `bin/fm-pr-guards.sh --base <merge-base>`,
#     `bin/fm-test-run.sh --check-coverage`, and
#     `bin/fm-lint.sh --changed-base <merge-base>` - the fast checks its CI runs -
#     printing each one's own output, then `CI_GUARD <script> rc=<n> secs=<n>`.
#     All three run even after one fails; any failure exits 1 before any hook
#     runs. A repository without a script skips that check.
#   - Then exits 0 if the repo has no .pre-commit-config.yaml.
#   - Prefers `uv run pre-commit` when `uv run pre-commit --version` succeeds;
#     otherwise uses `pre-commit`.
#   - Fails closed (exit 1) when .pre-commit-config.yaml exists but no pre-commit
#     runner is available (hooks can inherit their stages from defaults or remote
#     manifests).
#   - Runs `pre-commit run --hook-stage pre-push --from-ref <base-sha> --to-ref <head-sha> ...`
#     with the full ref names and remote push URL pre-commit receives on git push.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: fm-prepush-check.sh [--base <ref>] [--record-dir <dir>] [--repair-lane] [-h|--help]

Report the current worktree's diff size, check its merge with base, enforce Row 1-3
design-gate readiness on matching diffs, run the repository's own fast CI guards when
it ships them, then run its local pre-push hooks against merge-base..HEAD before pushing.

Options:
  --base <ref>         Base ref for merge-base and merge checks (default: origin/HEAD, origin/main, origin/master, main, master)
  --record-dir <dir>   Task readiness record directory (default: resolved from FM_TASK_ID, state/*.meta, or branch)
  --repair-lane        Explicit gate-removal repair-lane exemption
  -h, --help           Show this help message
EOF
}

fm_prepush_self_dir=${BASH_SOURCE[0]%/*}
[ "$fm_prepush_self_dir" != "${BASH_SOURCE[0]}" ] || fm_prepush_self_dir=.
SCRIPT_DIR="$(cd "$fm_prepush_self_dir" && pwd)"
BASE_REF=""
RECORD_DIR=""
REPAIR_LANE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --base)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --base requires an argument" >&2; exit 2; }
      BASE_REF=$2
      shift 2
      ;;
    --record-dir)
      [ $# -ge 2 ] || { echo "fm-prepush-check: --record-dir requires an argument" >&2; exit 2; }
      RECORD_DIR=$2
      shift 2
      ;;
    --record-dir=*)
      RECORD_DIR=${1#--record-dir=}
      shift
      ;;
    --repair-lane)
      REPAIR_LANE=1
      shift
      ;;
    --brief)
      # Ignored: briefs scaffolded while the size budget was enforced still pass
      # their own path here, and the size is now only reported.
      [ $# -ge 2 ] || { echo "fm-prepush-check: --brief requires an argument" >&2; exit 2; }
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "fm-prepush-check: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

TOPLEVEL=$(git rev-parse --show-toplevel 2>/dev/null || true)
if [ -z "$TOPLEVEL" ]; then
  echo "fm-prepush-check: not a git repository: $PWD" >&2
  exit 1
fi
cd "$TOPLEVEL"

resolve_base_ref() {
  local explicit=$1
  local candidate origin_head
  if [ -n "$explicit" ]; then
    if git rev-parse --verify --quiet "$explicit^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$explicit"
      return 0
    fi
    return 1
  fi
  origin_head=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  for candidate in "$origin_head" origin/main origin/master main master; do
    [ -n "$candidate" ] || continue
    if git rev-parse --verify --quiet "$candidate^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

RESOLVED_BASE=$(resolve_base_ref "$BASE_REF" || true)
if [ -z "$RESOLVED_BASE" ]; then
  echo "fm-prepush-check: unable to resolve base ref (tried explicit '${BASE_REF:-none}', origin/HEAD, origin/main, origin/master, main, master)" >&2
  exit 1
fi

BASE_SHA=$(git merge-base HEAD "$RESOLVED_BASE" 2>/dev/null || true)
if [ -z "$BASE_SHA" ]; then
  echo "fm-prepush-check: no merge-base between HEAD and $RESOLVED_BASE" >&2
  exit 1
fi

HEAD_SHA=$(git rev-parse HEAD)
if [ "$BASE_SHA" = "$HEAD_SHA" ]; then
  echo "fm-prepush-check: HEAD matches merge-base $BASE_SHA ($RESOLVED_BASE); nothing to check"
  exit 0
fi

TAB=$(printf '\t')
NUMSTAT=$(git diff --numstat -M "$BASE_SHA" "$HEAD_SHA") || {
  echo "fm-prepush-check: cannot diff $BASE_SHA..$HEAD_SHA" >&2
  exit 1
}
SIZES=$(printf '%s\n' "$NUMSTAT" | awk -F '\t' 'NF >= 3 { printf "%d\t%s\n", ($1 == "-" ? 0 : $1) + ($2 == "-" ? 0 : $2), $3 }')
CHANGED=$(printf '%s\n' "$SIZES" | awk -F '\t' '{ t += $1 } END { print t + 0 }')
echo "fm-prepush-check: changed lines $CHANGED (merge-base $BASE_SHA..HEAD), reported for the reviewer; largest files:"
printf '%s\n' "$SIZES" | sort -t "$TAB" -k1,1nr | awk -F '\t' 'NF && NR <= 10 { printf "  %7d  %s\n", $1, $2 }'

BASE_TIP=$(git rev-parse --verify "$RESOLVED_BASE^{commit}")
MERGE_RC=0
MERGE_OUT=$(git merge-tree --write-tree --name-only --no-messages "$BASE_TIP" "$HEAD_SHA" 2>&1) || MERGE_RC=$?
case "$MERGE_RC" in
  0)
    echo "fm-prepush-check: HEAD merges cleanly with $RESOLVED_BASE ($BASE_TIP)"
    echo "merge_tree=${MERGE_OUT%%$'\n'*}"
    ;;
  1)
    echo "fm-prepush-check: FAIL: HEAD conflicts with $RESOLVED_BASE ($BASE_TIP); merge or rebase onto it and resolve these paths:" >&2
    printf '%s\n' "$MERGE_OUT" | awk 'NR > 1 && NF { print "  " $0 }' >&2
    exit 1
    ;;
  *)
    echo "fm-prepush-check: git merge-tree --write-tree failed (exit $MERGE_RC; needs git 2.38+): $MERGE_OUT" >&2
    exit 1
    ;;
esac

check_diff_design_readiness() {
  if [ "$REPAIR_LANE" -eq 1 ]; then
    echo "fm-prepush-check: design-gate readiness skipped under --repair-lane"
    return 0
  fi
  local py_bin readiness_py branch_short common_dir common_parent resolved_info=""
  local rec_dir="" state_dir="" meta_file="" seal_file="" task_id="" kind="" mode=""
  local gate_out="" gate_rc=0 check_err=""
  local -a check_args=()

  py_bin=$(command -v python3 2>/dev/null || true)
  if [ -z "$py_bin" ] && [ -x /usr/bin/python3 ]; then
    py_bin=/usr/bin/python3
  fi
  if [ -z "$py_bin" ]; then
    echo "fm-prepush-check: FAIL: python3 is required for Row 1-3 design-gate readiness checks" >&2
    return 1
  fi
  if [ -f "$SCRIPT_DIR/fm-guard-readiness.py" ]; then
    readiness_py="$SCRIPT_DIR/fm-guard-readiness.py"
  elif [ -f "$TOPLEVEL/bin/fm-guard-readiness.py" ]; then
    readiness_py="$TOPLEVEL/bin/fm-guard-readiness.py"
  else
    echo "fm-prepush-check: FAIL: fm-guard-readiness.py missing; cannot verify design-gate readiness" >&2
    return 1
  fi

  branch_short=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  common_parent=""
  [ -z "$common_dir" ] || common_parent=${common_dir%/*}

  if ! resolved_info=$("$py_bin" - "$TOPLEVEL" "$RECORD_DIR" "${FM_TASK_ID:-}" "${FM_HOME:-}" "${FM_STATE_OVERRIDE:-}" "${FM_DATA_OVERRIDE:-}" "$common_parent" "$branch_short" "$SCRIPT_DIR" "${FM_WRITE_CONFINEMENT:-}" <<'PY'
import json, os, stat, sys
from pathlib import Path

toplevel, exp_rec, env_tid, fm_home, state_ovr, data_ovr, common_parent, branch, script_dir, write_conf = sys.argv[1:11]
wt_real = os.path.realpath(toplevel)
script_parent = str(Path(script_dir).resolve().parent) if script_dir else ""
in_confined_wt = bool(write_conf.strip()) or any(seg in (".pool", ".treehouse") for seg in Path(wt_real).parts)

cand_states = []
if state_ovr:
    cand_states.append(state_ovr)
if fm_home:
    cand_states.append(os.path.join(fm_home, "state"))
if exp_rec:
    rpath_cand = Path(os.path.abspath(exp_rec))
    if rpath_cand.parent.name == "data":
        cand_states.append(str(rpath_cand.parent.parent / "state"))
for par in Path(wt_real).parents:
    if par.name in (".pool", ".treehouse", ".repair-worktrees") and os.path.isdir(str(par.parent / "state")):
        cand_states.append(str(par.parent / "state"))
if common_parent:
    cand_states.append(os.path.join(common_parent, "state"))
    if Path(common_parent).parent.name == "projects":
        cand_states.append(str(Path(common_parent).parent.parent / "state"))
if not fm_home and not state_ovr and script_parent and os.path.isdir(os.path.join(script_parent, "state")):
    cand_states.append(os.path.join(script_parent, "state"))

ordered_states, seen_states = [], set()
for st_cand in cand_states:
    if not st_cand:
        continue
    key = os.path.realpath(st_cand) if os.path.exists(st_cand) else os.path.abspath(st_cand)
    if key not in seen_states:
        seen_states.add(key)
        ordered_states.append(st_cand)

home_cand = fm_home or common_parent
state_dir = ordered_states[0] if ordered_states else (state_ovr or (os.path.join(home_cand, "state") if home_cand else ""))
data_dir = data_ovr or (os.path.join(home_cand, "data") if home_cand else "")

def read_meta_kv(path):
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise ValueError(f"task metadata {path} must be a regular non-symlink file")
    text = Path(path).read_text(encoding="utf-8")
    kv = {}
    for ln in text.splitlines():
        if "=" in ln:
            k, v = ln.split("=", 1)
            kv[k] = v.strip()
    return kv

rec_dir = os.path.abspath(exp_rec) if exp_rec else ""
env_tid = env_tid.strip()
task_id = ""
explicit_tid = bool(env_tid)
meta_file = ""
seal_file = ""
kind = ""
mode = ""

# 1. Scan candidate state directories for an authoritative worktree match FIRST, regardless of FM_TASK_ID.
for cand_st in ordered_states:
    if not os.path.isdir(cand_st):
        continue
    matches = []
    for fn in sorted(os.listdir(cand_st)):
        if not fn.endswith(".meta"):
            continue
        cand_m = os.path.join(cand_st, fn)
        try:
            st = os.lstat(cand_m)
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                continue
            kv = read_meta_kv(cand_m)
        except (OSError, UnicodeError, ValueError):
            continue
        mw = kv.get("worktree", "")
        if mw and os.path.realpath(mw) == wt_real:
            matches.append((fn[:-5], cand_m, kv))
    if len(matches) > 1:
        print(f"ERROR:multiple state/*.meta entries claim worktree {wt_real}", file=sys.stderr)
        sys.exit(1)
    if len(matches) == 1:
        auth_tid, meta_file, kv = matches[0]
        if env_tid and env_tid != auth_tid:
            print(f"ERROR:FM_TASK_ID={env_tid!r} mismatches authoritative worktree task {auth_tid!r} ({meta_file})", file=sys.stderr)
            sys.exit(1)
        if exp_rec:
            rp = Path(rec_dir)
            if rp.parent.name == "data" and rp.name != auth_tid:
                print(f"ERROR:--record-dir task {rp.name!r} mismatches authoritative worktree task {auth_tid!r}", file=sys.stderr)
                sys.exit(1)
        task_id = auth_tid
        state_dir = cand_st
        data_dir = data_ovr or str(Path(cand_st).parent / "data")
        kind = kv.get("kind", "")
        mode = kv.get("mode", "")
        explicit_tid = True
        break

if not meta_file:
    task_id = env_tid
    if rec_dir:
        rpath = Path(rec_dir)
        if rpath.parent.name == "data":
            if env_tid and rpath.name != env_tid:
                print(f"ERROR:FM_TASK_ID={env_tid!r} mismatches --record-dir task {rpath.name!r}", file=sys.stderr)
                sys.exit(1)
            task_id = task_id or rpath.name
            if not state_dir:
                cand_st = rpath.parent.parent / "state"
                if os.path.isdir(str(cand_st)):
                    state_dir = str(cand_st)
    if task_id:
        for cand_st in ([state_dir] if state_dir else []) + ordered_states:
            if not cand_st:
                continue
            m = os.path.join(cand_st, f"{task_id}.meta")
            if os.path.lexists(m):
                try:
                    kv = read_meta_kv(m)
                except (OSError, UnicodeError, ValueError) as exc:
                    print(f"ERROR:{exc}", file=sys.stderr)
                    sys.exit(1)
                mw = kv.get("worktree", "")
                if mw and os.path.realpath(mw) != wt_real:
                    print(f"ERROR:task {task_id!r} metadata belongs to worktree {mw!r}, not {wt_real!r}", file=sys.stderr)
                    sys.exit(1)
                kind = kv.get("kind", "")
                mode = kv.get("mode", "")
                meta_file = m
                state_dir = cand_st
                data_dir = data_ovr or str(Path(cand_st).parent / "data")
                explicit_tid = True
                break

if not rec_dir:
    if task_id and data_dir and os.path.isdir(os.path.join(data_dir, task_id)):
        rec_dir = os.path.join(data_dir, task_id)
    elif data_dir and branch:
        b_id = branch.split("/", 1)[-1] if "/" in branch else branch
        if b_id and os.path.lexists(os.path.join(data_dir, b_id)):
            rec_dir = os.path.join(data_dir, b_id)
            task_id = task_id or b_id
    if not rec_dir:
        rec_dir = os.path.join(toplevel, ".git", "fm-nonexistent-design-gate-record")

if task_id and state_dir:
    s_cand = os.path.join(state_dir, f"{task_id}.pre-code-seal.json")
    if os.path.lexists(s_cand):
        seal_file = s_cand
        explicit_tid = True

require_seal = bool(meta_file or seal_file or env_tid or explicit_tid or in_confined_wt)

print(json.dumps({
    "record_dir": rec_dir,
    "state_dir": state_dir,
    "task_id": task_id if explicit_tid else "",
    "meta_file": meta_file,
    "seal_file": seal_file,
    "kind": kind,
    "mode": mode,
    "require_seal": require_seal,
}))
PY
); then
    echo "fm-prepush-check: FAIL: cannot resolve task metadata for design-gate readiness check" >&2
    return 1
  fi

  eval "$("$py_bin" - "$resolved_info" <<'PY'
import json, shlex, sys
d = json.loads(sys.argv[1])
for k, v in (
    ("rec_dir", d.get("record_dir", "")),
    ("state_dir", d.get("state_dir", "")),
    ("task_id", d.get("task_id", "")),
    ("meta_file", d.get("meta_file", "")),
    ("seal_file", d.get("seal_file", "")),
    ("kind", d.get("kind", "")),
    ("mode", d.get("mode", "")),
    ("require_seal", "1" if d.get("require_seal") else ""),
):
    print(f"{k}={shlex.quote(str(v))}")
PY
)"

  if [ "$kind" = scout ]; then
    echo "fm-prepush-check: design-gate readiness exempted for kind=scout"
    return 0
  fi
  if [ "$mode" = repair-lane ]; then
    echo "fm-prepush-check: design-gate readiness skipped for mode=repair-lane"
    return 0
  fi

  check_args=(check --auto --json --record-dir "$rec_dir" --repo-dir "$TOPLEVEL" --base "$BASE_SHA" --head "$HEAD_SHA")
  [ -z "$task_id" ] || check_args+=(--task-id "$task_id")
  [ -z "$state_dir" ] || check_args+=(--state-dir "$state_dir")
  [ -z "$meta_file" ] || check_args+=(--meta-file "$meta_file")
  [ -z "$seal_file" ] || check_args+=(--seal-file "$seal_file")
  [ -z "$require_seal" ] || check_args+=(--require-seal)
  if [ -n "${FM_GUARD_READINESS_CONFIG:-}" ]; then
    check_args+=(--config-file "$FM_GUARD_READINESS_CONFIG")
  fi

  gate_out=$("$py_bin" "$readiness_py" "${check_args[@]+"${check_args[@]}"}" 2>&1) || gate_rc=$?
  if ! check_err=$("$py_bin" - "$gate_rc" "$gate_out" <<'PY'
import json, sys
rc = int(sys.argv[1])
raw = sys.argv[2]
try:
    doc = json.loads(raw)
except ValueError:
    print(f"unparseable fm-guard-readiness.py output (rc={rc}): {raw.strip()[:240]}")
    sys.exit(1)
if not isinstance(doc, dict) or doc.get("schema") != "fm-guard-readiness-result.v1":
    print("invalid fm-guard-readiness.py output schema")
    sys.exit(1)
if rc != 0 or doc.get("ok") is not True:
    reasons = doc.get("reasons") or [f"exit {rc}"]
    print("; ".join(str(r) for r in reasons))
    sys.exit(1)
sys.exit(0)
PY
); then
    echo "fm-prepush-check: FAIL: design-gate readiness refused push: $check_err" >&2
    echo "fm-prepush-check: remedy: complete pre-code design/case/eval artifacts, run supervisor 'python3 bin/fm-guard-readiness.py run-pre-code-check' before committing, write verified readiness.json (or pass --record-dir <dir>; use --repair-lane only for explicit gate-removal PRs)" >&2
    return 1
  fi
}

check_diff_design_readiness || exit 1

GUARD_FAILED=0
run_ci_guard() {  # <repo-relative script> <args...>
  local script=$1 rc=0 start=$SECONDS
  shift
  [ -x "$script" ] || return 0
  echo "fm-prepush-check: running $script $*"
  "./$script" "$@" || rc=$?
  echo "CI_GUARD $script rc=$rc secs=$((SECONDS - start))"
  [ "$rc" -eq 0 ] || GUARD_FAILED=1
}
if [ -x "$TOPLEVEL/bin/fm-fast-guards.sh" ]; then
  run_ci_guard bin/fm-fast-guards.sh --base "$RESOLVED_BASE" --root "$TOPLEVEL" --skip-lint
else
  run_ci_guard bin/fm-pr-guards.sh --base "$BASE_SHA"
  run_ci_guard bin/fm-test-run.sh --check-coverage
fi
run_ci_guard bin/fm-lint.sh --changed-base "$BASE_SHA"
if [ "$GUARD_FAILED" -ne 0 ]; then
  echo "fm-prepush-check: FAIL: a CI guard above failed, so CI would fail the same way; fix it before pushing" >&2
  exit 1
fi

if [ ! -f .pre-commit-config.yaml ]; then
  echo "fm-prepush-check: no .pre-commit-config.yaml in $TOPLEVEL; nothing to run"
  exit 0
fi

if command -v uv >/dev/null 2>&1 && uv run pre-commit --version >/dev/null 2>&1; then
  RUNNER=(uv run pre-commit)
elif command -v pre-commit >/dev/null 2>&1; then
  RUNNER=(pre-commit)
else
  echo "fm-prepush-check: .pre-commit-config.yaml exists, but neither 'uv run pre-commit' nor 'pre-commit' is available" >&2
  exit 1
fi

BRANCH_REF=$(git symbolic-ref --quiet HEAD 2>/dev/null || printf 'HEAD')
REMOTE_URL=$(git remote get-url --push origin 2>/dev/null || true)

"${RUNNER[@]}" run --hook-stage pre-push --from-ref "$BASE_SHA" --to-ref "$HEAD_SHA" --local-branch "$BRANCH_REF" --remote-branch "$BRANCH_REF" --remote-name origin --remote-url "$REMOTE_URL"
