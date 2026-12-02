#!/usr/bin/env bash
# fm-test-run.sh - thin execution runner for Firstmate behavior tests.
#
# Declarative test metadata, lane budgets, lint weights, and path rules live in
# tests/manifest.json; scheduling, dependency scanning, coverage validation, and
# report formatting live in bin/fm_test_scheduler.py.
#
# Selection modes (exactly one of: --all, --family, --changed, --lane,
# --proven-isolated, or script paths):
#   fm-test-run.sh --all
#   fm-test-run.sh --family <name>
#   fm-test-run.sh --changed [--base <git-ref>]
#   fm-test-run.sh --lane <lane-name> [--shard <k/n>]
#   fm-test-run.sh --proven-isolated
#   fm-test-run.sh tests/<name>.test.sh [more scripts...]
#
# Inspection & reporting:
#   fm-test-run.sh --list|--list-scheduled <selection>
#   fm-test-run.sh --list-proven-isolated
#   fm-test-run.sh --modeled-lane-ms <selection>
#   fm-test-run.sh --list-families|--list-concurrent-safe-families|--list-lanes
#   fm-test-run.sh --concurrent-safe-family-jobs-max <name>
#   fm-test-run.sh --check-coverage
#   fm-test-run.sh --aggregate-json <out.json> <lane.json>...
#   fm-test-run.sh <selection> [--json <path>] [--junit-xml <path>]
set -eu
shopt -u patsub_replacement 2>/dev/null || true

now_ms() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print(int(time.time() * 1000))'
  else
    echo $(($(date +%s) * 1000))
  fi
}

RUN_STARTED_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RUN_STARTED_MS=$(now_ms)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
SCHEDULER="$ROOT/bin/fm_test_scheduler.py"

RUN_STARTED_LOAD=
if [ -r "$ROOT/bin/fm-duration-lib.sh" ]; then
  # shellcheck source=bin/fm-duration-lib.sh
  . "$ROOT/bin/fm-duration-lib.sh"
  RUN_STARTED_LOAD=$(fm_duration_load)
fi

ORIGINAL_ARGS=("$@")
MODE=
LIST_ONLY=0
LIST_SCHEDULED=0
LIST_PROVEN_ISOLATED=0
NO_INHERITED=0
PRINT_MODELED_LANE=0
LIST_FAMILIES=0
LIST_CONCURRENT_SAFE_FAMILIES=0
LIST_LANES=0
CHECK_COVERAGE=0
AGGREGATE_OUT=
FAMILY=
LANE=
SHARD=
BASE_REF=origin/main
JSON_PATH=
JUNIT_XML_PATH=
SCRIPTS=()
EXCLUDE_FAMILIES=()
FAIL_ON_GATE_SKIP=()
JOBS=1
JOBS_EXPLICIT=0
JOBS_MAX=8
MAX_WALL_MS=
PER_SCRIPT_TIMEOUT_SECS=0
PROGRESS_GUARD=0

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0" >&2
}

die() {
  printf 'fm-test-run: %s\n' "$*" >&2
  exit 2
}

log() {
  printf 'fm-test-run: %s\n' "$*" >&2
}

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

json_escape() {
  local s=$1 bs="\\" dq='"'
  s=${s//"$bs"/"$bs$bs"}
  s=${s//"$dq"/"$bs$dq"}
  s=${s//$'\t'/"${bs}t"}
  s=${s//$'\r'/"${bs}r"}
  s=${s//$'\n'/"${bs}n"}
  printf '%s' "$s" | LC_ALL=C tr -d '\000-\037'
}

xml_escape() {
  local s=$1 dq='"' sq="'"
  s=${s//&/&amp;}
  s=${s//</&lt;}
  s=${s//>/&gt;}
  s=${s//"$dq"/&quot;}
  s=${s//"$sq"/&apos;}
  printf '%s' "$s" | LC_ALL=C tr -d '\000-\010\013\014\016-\037'
}

ms_to_secs() {
  local ms=${1:-0}
  case "$ms" in ''|*[!0-9]*) ms=0 ;; esac
  printf '%d.%03d' "$((ms / 1000))" "$((ms % 1000))"
}

write_json_report() {
  local out_path=$1 run_id=$2 started_at=$3 finished_at=$4 selection=$5
  local total=$6 failed=$7 skipped=$8 duration_ms=$9
  local records_file=${10:-} families_file=${11:-}
  local out_dir first line rest name count dur fail_cnt
  local path family expected rc_s gate reason cpu_s cpu_json
  out_dir=$(dirname "$out_path")
  mkdir -p "$out_dir" || return 1
  {
    printf '{\n'
    printf '  "families": ['
    first=1
    if [ -n "$families_file" ] && [ -s "$families_file" ]; then
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        name=${line%%$'\t'*}
        rest=${line#*$'\t'}
        count=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        dur=${rest%%$'\t'*}
        fail_cnt=${rest#*$'\t'}
        if [ "$first" -eq 1 ]; then
          printf '\n'
          first=0
        else
          printf ',\n'
        fi
        printf '    {\n'
        printf '      "count": %s,\n' "$count"
        printf '      "duration_ms": %s,\n' "$dur"
        printf '      "failed": %s,\n' "$fail_cnt"
        printf '      "name": "%s"\n' "$(json_escape "$name")"
        printf '    }'
      done < <(LC_ALL=C sort -t$'\t' -k1,1 "$families_file")
      if [ "$first" -eq 0 ]; then
        printf '\n  '
      fi
    fi
    printf '],\n'
    printf '  "finished_at": "%s",\n' "$(json_escape "$finished_at")"
    printf '  "run_id": "%s",\n' "$(json_escape "$run_id")"
    printf '  "scripts": ['
    first=1
    if [ -n "$records_file" ] && [ -s "$records_file" ]; then
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        path=${line%%$'\t'*}
        rest=${line#*$'\t'}
        family=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        expected=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        rc_s=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        dur=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        gate=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        reason=${rest%%$'\t'*}
        cpu_s=${rest#*$'\t'}
        case "$cpu_s" in
          ''|*[!0-9]*) cpu_json=null ;;
          *) cpu_json=$cpu_s ;;
        esac
        if [ "$gate" = true ]; then
          gate=true
        else
          gate=false
        fi
        if [ "$first" -eq 1 ]; then
          printf '\n'
          first=0
        else
          printf ',\n'
        fi
        printf '    {\n'
        printf '      "cpu_ms": %s,\n' "$cpu_json"
        printf '      "duration_ms": %s,\n' "$dur"
        printf '      "exit": %s,\n' "$rc_s"
        printf '      "expected_gate_skip": "%s",\n' "$(json_escape "$expected")"
        printf '      "family": "%s",\n' "$(json_escape "$family")"
        printf '      "gate_skip": %s,\n' "$gate"
        printf '      "gate_skip_reason": "%s",\n' "$(json_escape "$reason")"
        printf '      "path": "%s"\n' "$(json_escape "$path")"
        printf '    }'
      done <"$records_file"
      if [ "$first" -eq 0 ]; then
        printf '\n  '
      fi
    fi
    printf '],\n'
    printf '  "selection": "%s",\n' "$(json_escape "$selection")"
    printf '  "started_at": "%s",\n' "$(json_escape "$started_at")"
    printf '  "summary": {\n'
    printf '    "duration_ms": %s,\n' "$duration_ms"
    printf '    "failed": %s,\n' "$failed"
    printf '    "skipped_gate": %s,\n' "$skipped"
    printf '    "total": %s\n' "$total"
    printf '  }\n'
    printf '}\n'
  } >"$out_path"
}

write_junit_xml_report() {
  local out_path=$1 selection=$2 total=$3 failed=$4 skipped=$5 duration_ms=$6
  local records_file=${7:-}
  local out_dir suite_name line rest path family _expected rc_s dur gate reason
  out_dir=$(dirname "$out_path")
  mkdir -p "$out_dir" || return 1
  suite_name=${selection:-fm-test-run}
  {
    printf "<?xml version='1.0' encoding='utf-8'?>\n"
    printf '<testsuite name="%s" tests="%s" failures="%s" skipped="%s" time="%s">' \
      "$(xml_escape "$suite_name")" "$total" "$failed" "$skipped" "$(ms_to_secs "$duration_ms")"
    if [ -n "$records_file" ] && [ -s "$records_file" ]; then
      printf '\n'
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        path=${line%%$'\t'*}
        rest=${line#*$'\t'}
        family=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        _expected=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        rc_s=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        dur=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        gate=${rest%%$'\t'*}
        rest=${rest#*$'\t'}
        reason=${rest%%$'\t'*}
        [ -n "$family" ] || family=unclassified
        if [ "${rc_s:-0}" -ne 0 ]; then
          printf '  <testcase classname="%s" name="%s" time="%s">\n' \
            "$(xml_escape "$family")" "$(xml_escape "$path")" "$(ms_to_secs "$dur")"
          printf '    <failure message="exit %s">script exited with status %s</failure>\n' "$rc_s" "$rc_s"
          printf '  </testcase>\n'
        elif [ "$gate" = true ]; then
          printf '  <testcase classname="%s" name="%s" time="%s">\n' \
            "$(xml_escape "$family")" "$(xml_escape "$path")" "$(ms_to_secs "$dur")"
          printf '    <skipped message="%s" />\n' "$(xml_escape "${reason:-gate skip}")"
          printf '  </testcase>\n'
        else
          printf '  <testcase classname="%s" name="%s" time="%s" />\n' \
            "$(xml_escape "$family")" "$(xml_escape "$path")" "$(ms_to_secs "$dur")"
        fi
      done <"$records_file"
      printf '</testsuite>\n'
    else
      printf '</testsuite>\n'
    fi
  } >"$out_path"
}

refuse_primary_checkout_for_task() {
  local task_id git_dir common_dir top
  task_id=${FM_TASK_ID:-}
  [ -n "$task_id" ] || return 0
  git_dir=$(git -C "$ROOT" rev-parse --absolute-git-dir 2>/dev/null) \
    && git_dir=$(cd "$git_dir" 2>/dev/null && pwd -P) || git_dir=
  common_dir=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    && common_dir=$(cd "$common_dir" 2>/dev/null && pwd -P) || common_dir=
  [ -n "$git_dir" ] && [ -n "$common_dir" ] || return 0
  [ "$git_dir" = "$common_dir" ] || return 0
  top=$(cd "$ROOT" && pwd -P)
  die "refusing to run in the repository primary checkout $top while FM_TASK_ID=$task_id is set; run from the assigned task worktree instead"
}

cpu_count() {
  local n
  n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$n" in
    ''|*[!0-9]*) n=1 ;;
  esac
  [ "$n" -ge 1 ] || n=1
  printf '%s\n' "$n"
}

normalize_script_path() {
  local p=$1
  case "$p" in
    /*) printf '%s\n' "$p" ;;
    tests/*|./tests/*)
      p=${p#./}
      printf '%s\n' "$p"
      ;;
    *.test.sh)
      if [ -f "tests/$p" ]; then
        printf 'tests/%s\n' "$p"
      else
        printf '%s\n' "$p"
      fi
      ;;
    *)
      printf '%s\n' "$p"
      ;;
  esac
}

require_scheduler() {
  command -v python3 >/dev/null 2>&1 || die "$1 requires python3"
  [ -r "$SCHEDULER" ] || die "$1 requires bin/fm_test_scheduler.py"
}

detect_gate_skip() {
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  case "$first" in
    skip:*) return 0 ;;
    *) return 1 ;;
  esac
}

gate_skip_reason() {
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  first=${first#skip:}
  printf '%s\n' "$first" | tr '\t' ' ' | sed -e 's/^ *//' -e 's/ *$//'
}

detect_gate_skip_token() {
  local file=$1 token=$2
  [ -n "$token" ] || return 1
  grep -F -q "skip: $token" "$file" 2>/dev/null
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --all)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=all
      shift
      ;;
    --family)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--family requires a name"
      MODE=family
      FAMILY=$2
      shift 2
      ;;
    --family=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=family
      FAMILY=${1#--family=}
      shift
      ;;
    --lane)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--lane requires a name (see --list-lanes)"
      MODE=lane
      LANE=$2
      shift 2
      ;;
    --lane=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=lane
      LANE=${1#--lane=}
      shift
      ;;
    --shard)
      [ "$#" -gt 1 ] || die "--shard requires K/N or KofN"
      SHARD=$2
      shift 2
      ;;
    --shard=*)
      SHARD=${1#--shard=}
      shift
      ;;
    --proven-isolated)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=proven-isolated
      shift
      ;;
    --list-proven-isolated)
      LIST_PROVEN_ISOLATED=1
      shift
      ;;
    --changed)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=changed
      shift
      ;;
    --base)
      [ "$#" -gt 1 ] || die "--base requires a git ref"
      BASE_REF=$2
      shift 2
      ;;
    --base=*)
      BASE_REF=${1#--base=}
      shift
      ;;
    --json)
      [ "$#" -gt 1 ] || die "--json requires a path"
      JSON_PATH=$2
      shift 2
      ;;
    --json=*)
      JSON_PATH=${1#--json=}
      shift
      ;;
    --junit-xml)
      [ "$#" -gt 1 ] || die "--junit-xml requires a path"
      JUNIT_XML_PATH=$2
      shift 2
      ;;
    --junit-xml=*)
      JUNIT_XML_PATH=${1#--junit-xml=}
      shift
      ;;
    --jobs)
      [ "$#" -gt 1 ] || die "--jobs requires a positive integer"
      JOBS=$2
      JOBS_EXPLICIT=1
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#--jobs=}
      JOBS_EXPLICIT=1
      shift
      ;;
    --max-wall-ms)
      [ "$#" -gt 1 ] || die "--max-wall-ms requires a positive integer"
      MAX_WALL_MS=$2
      shift 2
      ;;
    --max-wall-ms=*)
      MAX_WALL_MS=${1#--max-wall-ms=}
      shift
      ;;
    --per-script-timeout-secs)
      [ "$#" -gt 1 ] || die "--per-script-timeout-secs requires a whole number of seconds"
      PER_SCRIPT_TIMEOUT_SECS=$2
      shift 2
      ;;
    --per-script-timeout-secs=*)
      PER_SCRIPT_TIMEOUT_SECS=${1#--per-script-timeout-secs=}
      shift
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    --list-scheduled)
      LIST_SCHEDULED=1
      shift
      ;;
    --no-inherited)
      NO_INHERITED=1
      shift
      ;;
    --modeled-lane-ms)
      PRINT_MODELED_LANE=1
      shift
      ;;
    --list-families)
      LIST_FAMILIES=1
      shift
      ;;
    --list-concurrent-safe-families)
      LIST_CONCURRENT_SAFE_FAMILIES=1
      shift
      ;;
    --concurrent-safe-family-jobs-max)
      [ "$#" -gt 1 ] || die "--concurrent-safe-family-jobs-max requires a family name"
      require_scheduler "--concurrent-safe-family-jobs-max"
      exec python3 "$SCHEDULER" plan --repo-root "$ROOT" \
        --query-mode concurrent-safe-family-jobs-max --family "$2"
      ;;
    --concurrent-safe-family-jobs-max=*)
      require_scheduler "--concurrent-safe-family-jobs-max"
      exec python3 "$SCHEDULER" plan --repo-root "$ROOT" \
        --query-mode concurrent-safe-family-jobs-max --family "${1#--concurrent-safe-family-jobs-max=}"
      ;;
    --list-lanes)
      LIST_LANES=1
      shift
      ;;
    --check-coverage)
      CHECK_COVERAGE=1
      shift
      ;;
    --aggregate-json)
      [ "$#" -gt 1 ] || die "--aggregate-json requires an output path"
      AGGREGATE_OUT=$2
      shift 2
      MODE=aggregate
      ;;
    --exclude-family)
      [ "$#" -gt 1 ] || die "--exclude-family requires a name"
      EXCLUDE_FAMILIES+=("$2")
      shift 2
      ;;
    --exclude-family=*)
      EXCLUDE_FAMILIES+=("${1#--exclude-family=}")
      shift
      ;;
    --fail-on-gate-skip)
      [ "$#" -gt 1 ] || die "--fail-on-gate-skip requires a token (e.g. 'herdr not found')"
      FAIL_ON_GATE_SKIP+=("$2")
      shift 2
      ;;
    --fail-on-gate-skip=*)
      FAIL_ON_GATE_SKIP+=("${1#--fail-on-gate-skip=}")
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        SCRIPTS+=("$1")
        [ -n "$MODE" ] || MODE=scripts
        shift
      done
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      if [ "${MODE:-}" = "aggregate" ]; then
        SCRIPTS+=("$1")
      elif [ -z "$MODE" ] || [ "$MODE" = scripts ]; then
        MODE=scripts
        SCRIPTS+=("$1")
      else
        die "script paths cannot be combined with --$MODE"
      fi
      shift
      ;;
  esac
done

if [ "$LIST_FAMILIES" -eq 1 ]; then
  require_scheduler "--list-families"
  exec python3 "$SCHEDULER" plan --repo-root "$ROOT" --query-mode list-families
fi

if [ "$LIST_CONCURRENT_SAFE_FAMILIES" -eq 1 ]; then
  require_scheduler "--list-concurrent-safe-families"
  exec python3 "$SCHEDULER" plan --repo-root "$ROOT" --query-mode list-concurrent-safe-families
fi

if [ "$LIST_LANES" -eq 1 ]; then
  require_scheduler "--list-lanes"
  exec python3 "$SCHEDULER" plan --repo-root "$ROOT" --query-mode list-lanes
fi

if [ "$LIST_PROVEN_ISOLATED" -eq 1 ]; then
  require_scheduler "--list-proven-isolated"
  exec python3 "$SCHEDULER" plan --repo-root "$ROOT" --query-mode list-proven-isolated
fi

if [ -n "${FM_CPU_PASS_HELD+x}" ]; then
  case "$FM_CPU_PASS_HELD" in
    ''|*[!0-9]*)
      log "FM_CPU_PASS_HELD must be a nonnegative decimal integer"
      exit 125 ;;
  esac
fi

if [ "$CHECK_COVERAGE" -eq 1 ]; then
  require_scheduler "--check-coverage"
  if [ -z "${FM_CPU_PASS_HELD+x}" ] && [ -x "$ROOT/bin/fm-cpu-pass.sh" ] \
    && { [ -r "$ROOT/bin/fm_cpu_semaphore.py" ] || [ -r "$ROOT/bin/fm-cpu-pass.py" ]; } \
    && command -v python3 >/dev/null 2>&1; then
    exec "$ROOT/bin/fm-cpu-pass.sh" run --label "fm-test-run --check-coverage" -- \
      "$ROOT/bin/fm-test-run.sh" ${ORIGINAL_ARGS[@]+"${ORIGINAL_ARGS[@]}"}
  fi
  python3 "$SCHEDULER" check-coverage --repo-root "$ROOT"
  exit $?
fi

if [ "${MODE:-}" = "aggregate" ]; then
  [ -n "$AGGREGATE_OUT" ] || die "--aggregate-json requires an output path"
  [ "${#SCRIPTS[@]}" -gt 0 ] || die "--aggregate-json requires at least one input timing JSON"
  for s in "${SCRIPTS[@]}"; do
    [ -f "$s" ] || die "aggregate input not found: $s"
  done
  require_scheduler "--aggregate-json"
  exec python3 "$SCHEDULER" format-report --aggregate-json "$AGGREGATE_OUT" -- "${SCRIPTS[@]}"
fi

case "$JOBS" in
  ''|*[!0-9]*) die "--jobs must be a positive integer" ;;
esac
[ "$JOBS" -ge 1 ] || die "--jobs must be >= 1"
[ "$JOBS" -le "$JOBS_MAX" ] || die "--jobs is capped at $JOBS_MAX (got $JOBS)"

if [ -n "$MAX_WALL_MS" ]; then
  case "$MAX_WALL_MS" in
    ''|*[!0-9]*) die "--max-wall-ms requires a positive integer" ;;
  esac
  [ "$MAX_WALL_MS" -gt 0 ] || die "--max-wall-ms requires a positive integer"
fi

case "$PER_SCRIPT_TIMEOUT_SECS" in
  ''|*[!0-9]*) die "--per-script-timeout-secs requires a whole number of seconds (0 disables)" ;;
esac

if [ -n "${MODE:-}" ] && [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ] \
  && [ "$PRINT_MODELED_LANE" -eq 0 ]; then
  refuse_primary_checkout_for_task
fi

case "${MODE:-}" in
  all) SELECTION_DESC="all" ;;
  family) SELECTION_DESC="family=$FAMILY" ;;
  lane) SELECTION_DESC="lane=$LANE" ;;
  proven-isolated) SELECTION_DESC="proven-isolated" ;;
  changed) SELECTION_DESC="changed:base=$BASE_REF" ;;
  scripts) SELECTION_DESC="scripts" ;;
  *)
    die "select with --all, --family <name>, --lane <name>, --proven-isolated, --changed, or one or more script paths (see --help)"
    ;;
esac

if [ -n "$SHARD" ] && [ "${MODE:-}" != "lane" ]; then
  die "--shard requires --lane"
fi

if [ "${#EXCLUDE_FAMILIES[@]}" -gt 0 ]; then
  SELECTION_DESC="${SELECTION_DESC};exclude-family=$(IFS=,; printf '%s' "${EXCLUDE_FAMILIES[*]}")"
fi
for token in "${FAIL_ON_GATE_SKIP[@]+"${FAIL_ON_GATE_SKIP[@]}"}"; do
  SELECTION_DESC="${SELECTION_DESC};fail-on-gate-skip=$token"
done

ITEM_PATHS=()
ITEM_FAMILIES=()
ITEM_EXPECTED=()
CONCURRENT_SCRIPTS=()
SERIAL_TAIL_SCRIPTS=()
CONCURRENT_PHASE_BREAK=__fm_test_concurrent_phase_break__
PLAN_STATUS=ok
PLAN_DETAIL=

meta_family_for() {
  local want=$1 i=0
  while [ "$i" -lt "${#ITEM_PATHS[@]}" ]; do
    if [ "${ITEM_PATHS[$i]}" = "$want" ]; then
      printf '%s\n' "${ITEM_FAMILIES[$i]}"
      return 0
    fi
    i=$((i + 1))
  done
  printf 'unclassified\n'
}

meta_expected_for() {
  local want=$1 i=0
  while [ "$i" -lt "${#ITEM_PATHS[@]}" ]; do
    if [ "${ITEM_PATHS[$i]}" = "$want" ]; then
      printf '%s\n' "${ITEM_EXPECTED[$i]}"
      return 0
    fi
    i=$((i + 1))
  done
  printf 'none\n'
}

# Pure-Bash explicit-script fallback when python3 or bin/fm_test_scheduler.py is absent.
if [ "$MODE" = scripts ] && [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ] \
  && [ "$PRINT_MODELED_LANE" -eq 0 ] \
  && { ! command -v python3 >/dev/null 2>&1 || [ ! -r "$SCHEDULER" ]; }; then
  [ "$JOBS" -eq 1 ] || require_scheduler "--jobs $JOBS"
  [ "${#EXCLUDE_FAMILIES[@]}" -eq 0 ] || require_scheduler "--exclude-family"
  norm_list=()
  for raw_s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    ns=$(normalize_script_path "$raw_s")
    seen_ns=0
    for ex_ns in "${norm_list[@]+"${norm_list[@]}"}"; do
      [ "$ex_ns" = "$ns" ] && { seen_ns=1; break; }
    done
    if [ "$seen_ns" -eq 0 ]; then
      norm_list+=("$ns")
      ITEM_PATHS+=("$ns")
      ITEM_FAMILIES+=("unclassified")
      ITEM_EXPECTED+=("none")
    fi
  done
  SCRIPTS=("${norm_list[@]+"${norm_list[@]}"}")
else
  require_scheduler "test scheduling"
  PLAN_ARGS=(plan --repo-root "$ROOT" --cpu-count "$(cpu_count)")
  case "$MODE" in
    all) PLAN_ARGS+=(--all) ;;
    family) PLAN_ARGS+=(--family "$FAMILY") ;;
    lane)
      PLAN_ARGS+=(--lane "$LANE")
      [ -z "$SHARD" ] || PLAN_ARGS+=(--shard "$SHARD")
      ;;
    proven-isolated) PLAN_ARGS+=(--proven-isolated) ;;
    changed) PLAN_ARGS+=(--changed --base "$BASE_REF") ;;
  esac
  [ "$NO_INHERITED" -eq 0 ] || PLAN_ARGS+=(--no-inherited)
  for ex in "${EXCLUDE_FAMILIES[@]+"${EXCLUDE_FAMILIES[@]}"}"; do
    PLAN_ARGS+=(--exclude-family "$ex")
  done
  if [ "$JOBS_EXPLICIT" -eq 1 ]; then
    PLAN_ARGS+=(--jobs "$JOBS")
  fi
  if [ "$PRINT_MODELED_LANE" -eq 1 ]; then
    PLAN_ARGS+=(--modeled-lane-ms)
  elif [ "$LIST_SCHEDULED" -eq 1 ]; then
    PLAN_ARGS+=(--query-mode list-scheduled)
  elif [ "$LIST_ONLY" -eq 1 ]; then
    PLAN_ARGS+=(--query-mode list)
  else
    PLAN_ARGS+=(--query-mode execute)
  fi
  if [ "$MODE" = scripts ]; then
    PLAN_ARGS+=(-- "${SCRIPTS[@]+"${SCRIPTS[@]}"}")
  fi

  if [ "$PRINT_MODELED_LANE" -eq 1 ] || [ "$LIST_ONLY" -eq 1 ] || [ "$LIST_SCHEDULED" -eq 1 ]; then
    python3 "$SCHEDULER" "${PLAN_ARGS[@]}"
    exit $?
  fi

  PLAN_OUT=$(python3 "$SCHEDULER" "${PLAN_ARGS[@]}") || exit $?
  SCRIPTS=()
  while IFS=$'\t' read -r rec_kind f1 f2 f3 f4 f5 f6 _f7; do
    case "$rec_kind" in
      STATUS)
        PLAN_STATUS=$f1
        JOBS=$f2
        PLAN_DETAIL=$f5
        ;;
      NOTE)
        log "$f1"
        ;;
      BATCH)
        [ "$f1" = "100" ] || CONCURRENT_SCRIPTS+=("$CONCURRENT_PHASE_BREAK$f3")
        ;;
      ITEM)
        # f1=phase f2=path f3=basename f4=family f5=weight_ms f6=expected_gate_skip
        SCRIPTS+=("$f2")
        ITEM_PATHS+=("$f2")
        ITEM_FAMILIES+=("$f4")
        ITEM_EXPECTED+=("$f6")
        if [ "$f1" = "100" ]; then
          SERIAL_TAIL_SCRIPTS+=("$f2")
        else
          CONCURRENT_SCRIPTS+=("$f2")
        fi
        ;;
    esac
  done <<<"$PLAN_OUT"
fi

case "$PLAN_STATUS" in
  empty)
    if [ "$MODE" = changed ]; then
      log "no tests selected for changes vs $BASE_REF (map is conservative; use --all for the complete suite)"
    fi
    log "nothing to run"
    empty_finished_ms=$(now_ms)
    empty_duration=$((empty_finished_ms - RUN_STARTED_MS))
    [ "$empty_duration" -ge 0 ] || empty_duration=0
    empty_rc=0
    printf 'FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=%s\n' "$empty_duration"
    if [ -n "$MAX_WALL_MS" ]; then
      printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$empty_duration"
      if [ "$empty_duration" -gt "$MAX_WALL_MS" ]; then
        log "wall-clock budget exceeded: ${empty_duration}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
        empty_rc=1
      fi
    fi
    if [ -n "$JSON_PATH" ] || [ -n "$JUNIT_XML_PATH" ]; then
      empty_finished_iso=$(now_iso)
      if [ -n "$JSON_PATH" ]; then
        if ! write_json_report "$JSON_PATH" "fm-test-run-${RUN_STARTED_MS}-$$" \
          "$RUN_STARTED_ISO" "$empty_finished_iso" "$SELECTION_DESC" 0 0 0 "$empty_duration"; then
          log "timing artifact finalization failed: $JSON_PATH"
          empty_rc=1
        fi
      fi
      if [ -n "$JUNIT_XML_PATH" ]; then
        if ! write_junit_xml_report "$JUNIT_XML_PATH" "$SELECTION_DESC" 0 0 0 "$empty_duration"; then
          log "timing artifact finalization failed: $JUNIT_XML_PATH"
          empty_rc=1
        fi
      fi
    fi
    exit "$empty_rc"
    ;;
  unproven_serial_jobs)
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      [ -f "$s" ] || die "test script not found: $s"
      [ -x "$s" ] || [ -r "$s" ] || die "test script not readable: $s"
    done
    case "$LANE" in
      portable-serial|portable-serial-*) die "--jobs $JOBS refused: portable serial lanes stay serial; use --jobs 1" ;;
      *) die "--jobs $JOBS refused: portable serial lanes stay serial; use --jobs 1" ;;
    esac
    ;;
  unproven_script_jobs)
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      [ -f "$s" ] || die "test script not found: $s"
      [ -x "$s" ] || [ -r "$s" ] || die "test script not readable: $s"
    done
    s=$PLAN_DETAIL
    die "--jobs $JOBS refused: $s is not in the proven-isolated set (see bin/fm-test-isolation-proof.sh --list) and its family has no recorded concurrent proof. Unproven stateful scripts stay serial."
    ;;
  exceeds_family_jobs_max)
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      [ -f "$s" ] || die "test script not found: $s"
      [ -x "$s" ] || [ -r "$s" ] || die "test script not readable: $s"
    done
    family=${PLAN_DETAIL%%:*}
    family_jobs_max=${PLAN_DETAIL#*:}
    [ "$JOBS" -le "$family_jobs_max" ] \
      || die "--jobs $JOBS refused: family $family is proven only up to $family_jobs_max concurrent workers"
    ;;
esac

if [ "${#SCRIPTS[@]}" -eq 0 ]; then
  log "nothing to run"
  empty_finished_ms=$(now_ms)
  empty_duration=$((empty_finished_ms - RUN_STARTED_MS))
  [ "$empty_duration" -ge 0 ] || empty_duration=0
  printf 'FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=%s\n' "$empty_duration"
  exit 0
fi

for s in "${SCRIPTS[@]}"; do
  [ -f "$s" ] || die "test script not found: $s"
  [ -x "$s" ] || [ -r "$s" ] || die "test script not readable: $s"
done

if [ "$MODE" = changed ] && [ "$JOBS_EXPLICIT" -eq 0 ] && [ "$PER_SCRIPT_TIMEOUT_SECS" -eq 0 ]; then
  PROGRESS_GUARD=1
fi

CPU_PASS_ACTIVE=1
CPU_PASS_LOG_FD=8
exec 8>&2
RUN_PASS_SHARE=
CONCURRENT_PASS_SHARE=
NESTED_LEASE=0
if [ -n "${FM_CPU_PASS_HELD+x}" ]; then
  inherited_passes=$FM_CPU_PASS_HELD
  while [ "${inherited_passes#0}" != "$inherited_passes" ]; do
    inherited_passes=${inherited_passes#0}
  done
  if [ -n "$inherited_passes" ] && [ "${#inherited_passes}" -le "${#JOBS}" ] \
    && [ "$inherited_passes" -lt "$JOBS" ]; then
    printf 'fm-test-run: reducing --jobs %s to inherited FM_CPU_PASS_HELD=%s\n' \
      "$JOBS" "$inherited_passes" >&"$CPU_PASS_LOG_FD"
    JOBS=$inherited_passes
  fi
  if [ -n "$inherited_passes" ]; then
    RUN_PASS_SHARE=$inherited_passes
    CONCURRENT_PASS_SHARE=$inherited_passes
    if [ "${#inherited_passes}" -le 6 ] && [ "${#JOBS}" -le 6 ]; then
      CONCURRENT_PASS_SHARE=$((inherited_passes / JOBS))
      if [ -n "${FM_CPU_PASS_TOKENS:-}" ] && [ -d "$FM_CPU_PASS_TOKENS" ] \
        && [ -x "$ROOT/bin/fm-cpu-pass.sh" ] \
        && { [ -r "$ROOT/bin/fm_cpu_semaphore.py" ] || [ -r "$ROOT/bin/fm-cpu-pass.py" ]; } \
        && command -v python3 >/dev/null 2>&1; then
        NESTED_LEASE=1
      fi
    fi
  fi
  CPU_PASS_ACTIVE=0
elif [ ! -x "$ROOT/bin/fm-cpu-pass.sh" ] \
  || { [ ! -r "$ROOT/bin/fm_cpu_semaphore.py" ] && [ ! -r "$ROOT/bin/fm-cpu-pass.py" ]; }; then
  CPU_PASS_ACTIVE=0
elif ! command -v python3 >/dev/null 2>&1; then
  CPU_PASS_ACTIVE=0
  log "running without CPU passes: python3 not found"
fi

TEST_SLOT_ACTIVE=1
if [ "${FM_TEST_KEY_SLOTS-}" = 0 ] || [ ! -r "$ROOT/bin/fm-duration.py" ] \
  || ! command -v python3 >/dev/null 2>&1; then
  TEST_SLOT_ACTIVE=0
fi
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) TEST_SLOT_ACTIVE=0; PROGRESS_GUARD=0 ;;
esac
PROC_BUDGET_ACTIVE=1
if [ ! -x "$ROOT/bin/fm-proc-budget.sh" ]; then
  PROC_BUDGET_ACTIVE=0
fi
if [ "$JOBS" -gt 1 ] || [ "$MODE" = changed ] || [ "$MODE" = scripts ]; then
  SELECTION_DESC="${SELECTION_DESC};jobs=$JOBS"
fi

if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ]; then
  [ -r "$ROOT/bin/fm-timeout-lib.sh" ] || die "per-script timeout helper not found: bin/fm-timeout-lib.sh"
fi
if [ "$PROGRESS_GUARD" -eq 1 ]; then
  [ -r "$ROOT/bin/fm-duration.py" ] || die "automatic --changed progress guard helper not found: bin/fm-duration.py"
  command -v python3 >/dev/null 2>&1 || die "automatic --changed progress guard needs python3"
fi

RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run.XXXXXX")
RECORDS="$RUN_TMP/records.tsv"
FAMILIES_TSV="$RUN_TMP/families.tsv"
: >"$RECORDS"
declare -a WORKER_PIDS=()
declare -a WORKER_IDX=()
declare -a WORKER_SCRIPTS=()

# shellcheck disable=SC2329
cleanup_run() {
  chmod -R u+w "$RUN_TMP" 2>/dev/null || true
  rm -rf "$RUN_TMP"
}

trap cleanup_run EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

FM_TEST_SWEEP_ALL=1 bash -c '. "$1/tests/lib.sh"' _ "$ROOT" >/dev/null 2>&1 || true

RUN_ID="fm-test-run-${RUN_STARTED_MS}-$$"
TOTAL=0
FAILED=0
SKIPPED_GATE=0
AGG_RC=0

family_bump() {
  local fam=$1 dur=$2 failed_delta=$3
  local line name count duration failed_count rest
  local found=0
  local tmp="$RUN_TMP/families.new"
  : >"$tmp"
  if [ -s "$FAMILIES_TSV" ]; then
    while IFS= read -r line; do
      name=${line%%$'\t'*}
      rest=${line#*$'\t'}
      count=${rest%%$'\t'*}
      rest=${rest#*$'\t'}
      duration=${rest%%$'\t'*}
      failed_count=${rest#*$'\t'}
      if [ "$name" = "$fam" ]; then
        count=$((count + 1))
        duration=$((duration + dur))
        failed_count=$((failed_count + failed_delta))
        found=1
      fi
      printf '%s\t%s\t%s\t%s\n' "$name" "$count" "$duration" "$failed_count" >>"$tmp"
    done <"$FAMILIES_TSV"
  fi
  if [ "$found" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\n' "$fam" 1 "$dur" "$failed_delta" >>"$tmp"
  fi
  mv "$tmp" "$FAMILIES_TSV"
}

slot_wait_ms() {
  local waited=0
  if [ -r "$1.slotwait" ]; then
    read -r waited <"$1.slotwait" || true
  fi
  case "$waited" in
    ''|*[!0-9]*) waited=0 ;;
  esac
  printf '%s\n' "$waited"
}

pass_wait_ms() {
  local waited=0
  if [ -r "$1.passwait" ]; then
    read -r waited <"$1.passwait" || true
  fi
  case "$waited" in
    ''|*[!0-9]*) waited=0 ;;
  esac
  printf '%s\n' "$waited"
}

record_script_result() {
  local script=$1 rc=$2 duration=$3 out=$4 end_iso=$5 load_start=${6:-}
  local family expected gate_skip gate_reason fail_delta token sample timed_out=0 cpu_ms=
  if [ "$rc" -eq 124 ] && [ -e "$out.expired" ]; then
    :
  elif [ -f "$out.cpu" ]; then
    cpu_ms=$(head -n 1 "$out.cpu" 2>/dev/null || true)
    case "$cpu_ms" in ''|*[!0-9]*) cpu_ms= ;; esac
  fi
  family=$(meta_family_for "$script")
  expected=$(meta_expected_for "$script")

  for token in "${FAIL_ON_GATE_SKIP[@]+"${FAIL_ON_GATE_SKIP[@]}"}"; do
    if detect_gate_skip_token "$out" "$token"; then
      log "required gate skip token seen in $script: skip: $token"
      rc=1
    fi
  done

  gate_skip=false
  gate_reason=
  if [ "$rc" -eq 0 ] && detect_gate_skip "$out"; then
    gate_skip=true
    gate_reason=$(gate_skip_reason "$out")
    SKIPPED_GATE=$((SKIPPED_GATE + 1))
    log "gate skip: $script: ${gate_reason:-<no reason given>}"
  fi

  printf 'FM_TEST_END %s %s exit=%s duration_ms=%s gate_skip=%s\n' \
    "$end_iso" "$script" "$rc" "$duration" "$gate_skip"

  fail_delta=0
  if [ "$rc" -ne 0 ]; then
    FAILED=$((FAILED + 1))
    fail_delta=1
    AGG_RC=1
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$script" "$family" "$expected" "$rc" "$duration" "$gate_skip" "$gate_reason" "$cpu_ms" >>"$RECORDS"
  if [ "$gate_skip" = false ] && declare -F fm_duration_record >/dev/null 2>&1 && [ ! -e "$out.guarded" ]; then
    if [ "$rc" -eq 124 ] && [ -e "$out.expired" ]; then
      timed_out=1
    fi
    sample=$((duration - $(pass_wait_ms "$out")))
    if [ "$sample" -lt 0 ]; then
      sample=0
    fi
    if [ "$(slot_wait_ms "$out")" -gt 0 ] || [ "$(pass_wait_ms "$out")" -gt 0 ]; then
      load_start=
    fi
    fm_duration_record "test.$script" "$sample" "$rc" '' 1 "$load_start" "$timed_out"
  fi
  family_bump "$family" "$duration" "$fail_delta"
  TOTAL=$((TOTAL + 1))
}

reap_script_leftovers() {
  local reaper="$ROOT/bin/fm-test-reap-orphans.sh" line base=${TMPDIR:-/tmp}
  local -a owners=()
  [ -x "$reaper" ] || return 0
  [ ! -e "${base%/}/.git" ] || base=/tmp
  owners=(--owners "${base%/}/fm-test-owners")
  [ "${base%/}" = /tmp ] || owners+=(--owners /tmp/fm-test-owners)
  while IFS= read -r line; do
    [ -z "$line" ] || log "reaped after $1: $line"
  done < <("$reaper" "${owners[@]}" 2>/dev/null || true)
  return 0
}

# shellcheck disable=SC2329
run_guarded_script() {
  local rc
  bash "$1" 2>&1 | tee "$2"
  rc=${PIPESTATUS[0]}
  if [ "$rc" -eq 0 ] && [ -n "${FM_DURATION_CALIBRATION_FILE:-}" ] && detect_gate_skip "$2"; then
    printf '0\n' >"$FM_DURATION_CALIBRATION_FILE"
  fi
  return "$rc"
}

run_script_bounded() {
  local script=$1 out=$2 stream=$3 id=$4
  local GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM
  # shellcheck source=tests/git-config-helpers.sh
  . "$ROOT/tests/git-config-helpers.sh" || return
  local rc script_seconds=$PER_SCRIPT_TIMEOUT_SECS
  local lease=
  if [ -n "${RUN_PASS_SHARE:-}" ]; then
    if [ "$NESTED_LEASE" -eq 1 ]; then
      lease=$RUN_PASS_SHARE
    else
      local FM_CPU_PASS_HELD
      export FM_CPU_PASS_HELD=$RUN_PASS_SHARE
    fi
  fi
  if [ "$script_seconds" -gt 0 ] && declare -F fm_duration_limit >/dev/null 2>&1; then
    script_seconds=$(fm_duration_limit "test.$script" "$script_seconds" 99) || return $?
  fi
  local -a cmd pass_option
  : "$id"
  if [ "$PROGRESS_GUARD" -eq 1 ]; then
    # shellcheck disable=SC2016
    cmd=(bash -c "$(declare -f detect_gate_skip run_guarded_script)"'; run_guarded_script "$@"' _ "$script" "$out")
  elif [ "$stream" -eq 1 ]; then
    # shellcheck disable=SC2016
    cmd=(bash -c 'bash "$1" 2>&1 | tee "$2"; exit "${PIPESTATUS[0]}"' _ "$script" "$out")
  else
    cmd=(bash "$script")
  fi
  if [ "$PROC_BUDGET_ACTIVE" -eq 1 ]; then
    cmd=("$ROOT/bin/fm-proc-budget.sh" -- "${cmd[@]}")
  fi
  if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ]; then
    # shellcheck disable=SC2016
    cmd=(bash -c '. "$1" || exit 125; expired=$2; shift 2
      ms() { perl -MTime::HiRes=time -e "printf q(%.0f), time * 1000"; }
      started=$(ms); fm_run_timed "$@"; rc=$?
      [ "$rc" -ne 124 ] || [ $(($(ms) - started)) -lt $(($1 * 1000)) ] || : >"$expired"
      exit "$rc"' _ "$ROOT/bin/fm-timeout-lib.sh" "$out.expired" "$script_seconds" "${cmd[@]}")
  fi
  if [ "$PROGRESS_GUARD" -eq 1 ]; then
    : >"$out.guarded"
    cmd=(python3 "$ROOT/bin/fm-duration.py" run "test.$script" -- "${cmd[@]}")
  fi
  if [ "$TEST_SLOT_ACTIVE" -eq 1 ]; then
    pass_option=()
    if [ "$CPU_PASS_ACTIVE" -eq 1 ]; then
      pass_option=(--cpu-pass "fm-test-run $script")
    elif [ -n "$lease" ]; then
      pass_option=(--cpu-pass "fm-test-run $script" --passes "$lease")
      lease=
    fi
    cmd=(python3 "$ROOT/bin/fm-duration.py" gate --log-fd "$CPU_PASS_LOG_FD" \
      --wait-file "$out.slotwait" --pass-wait-file "$out.passwait" --cpu-file "$out.cpu" ${pass_option[@]+"${pass_option[@]}"} \
      "test.$script" -- "${cmd[@]}")
  elif [ "$CPU_PASS_ACTIVE" -eq 1 ]; then
    cmd=("$ROOT/bin/fm-cpu-pass.sh" run --label "fm-test-run $script" \
      --log-fd "$CPU_PASS_LOG_FD" --wait-file "$out.passwait" -- "${cmd[@]}")
  fi
  if [ -n "$lease" ]; then
    cmd=("$ROOT/bin/fm-cpu-pass.sh" run --passes "$lease" --label "fm-test-run $script" \
      --log-fd "$CPU_PASS_LOG_FD" --wait-file "$out.passwait" -- "${cmd[@]}")
  fi
  set +e
  if [ "$stream" -eq 1 ]; then
    "${cmd[@]}"
  elif [ "$PROGRESS_GUARD" -eq 1 ]; then
    "${cmd[@]}" >/dev/null
  else
    "${cmd[@]}" >"$out" 2>&1
  fi
  rc=$?
  if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ] && [ "$rc" -eq 124 ]; then
    printf 'not ok - %s exceeded the per-script bound of %ss and was terminated\n' \
      "$script" "$script_seconds" >>"$out"
    [ "$stream" -eq 1 ] && tail -1 "$out"
  fi
  reap_script_leftovers "$script"
  return "$rc"
}

run_one_serial() {
  local script=$1
  local family expected out begin_iso begin_ms end_ms end_iso duration rc load_start=
  family=$(meta_family_for "$script")
  expected=$(meta_expected_for "$script")
  out="$RUN_TMP/out.$TOTAL"
  begin_iso=$(now_iso)
  if declare -F fm_duration_load >/dev/null 2>&1; then
    load_start=$(fm_duration_load)
  fi
  begin_ms=$(now_ms)

  printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
    "$begin_iso" "$script" "$family" "$expected"

  set +e
  run_script_bounded "$script" "$out" 1 "s$TOTAL"
  rc=$?
  set -e
  : "${rc:=1}"

  end_ms=$(now_ms)
  end_iso=$(now_iso)
  duration=$((end_ms - begin_ms - $(slot_wait_ms "$out")))
  if [ "$duration" -lt 0 ]; then
    duration=0
  fi
  record_script_result "$script" "$rc" "$duration" "$out" "$end_iso" "$load_start"
}

if [ "$JOBS" -eq 1 ]; then
  for script in "${SCRIPTS[@]}"; do
    run_one_serial "$script"
  done
else
  worker_n=0
  active_workers=0
  batch_jobs=$JOBS
  if [ -z "${FM_DURATION_FILE:-}" ] && [ -r "$ROOT/bin/fm-duration.py" ] && command -v python3 >/dev/null 2>&1; then
    if FM_DURATION_FILE=$(python3 "$ROOT/bin/fm-duration.py" path); then
      export FM_DURATION_FILE
    else
      unset FM_DURATION_FILE
    fi
  fi

  worker_root_mode_is_enforceable() {
    case "$(uname -s)" in
      MINGW*|MSYS*) return 1 ;;
      *) return 0 ;;
    esac
  }

  wait_one_job_worker() {
    local slot=$1 pid idx work script rc duration mode out end_iso
    pid=${WORKER_PIDS[$slot]}
    idx=${WORKER_IDX[$slot]}
    script=${WORKER_SCRIPTS[$slot]}
    set +e
    wait "$pid"
    set -e
    unset 'WORKER_PIDS[slot]'
    unset 'WORKER_IDX[slot]'
    unset 'WORKER_SCRIPTS[slot]'
    active_workers=$((active_workers - 1))
    work="$RUN_TMP/w$idx"
    rc=$(cat "$work/exit" 2>/dev/null || echo 1)
    duration=$(cat "$work/duration_ms" 2>/dev/null || echo 0)
    out="$work/output"
    end_iso=$(now_iso)
    if [ -s "$out" ]; then
      cat "$out"
    fi
    if worker_root_mode_is_enforceable; then
      mode=$(stat -c %a "$work" 2>/dev/null || /usr/bin/stat -f %Lp "$work" 2>/dev/null || echo unknown)
      case "$mode" in
        700|0700) ;;
        *)
          log "isolation failure: worker root mode is $mode, expected 0700 ($work)"
          rc=1
          ;;
      esac
    fi
    record_script_result "$script" "$rc" "$duration" "$out" "$end_iso" "$(cat "$work/load_start" 2>/dev/null || true)"
  }

  worker_pid_is_running() {
    local want=$1 running inventory="$RUN_TMP/running-pids"
    jobs -r -p >"$inventory"
    while IFS= read -r running; do
      [ "$running" = "$want" ] && return 0
    done <"$inventory"
    return 1
  }

  wait_one_completed_job_worker() {
    local slot work
    while :; do
      for slot in "${!WORKER_PIDS[@]}"; do
        work="$RUN_TMP/w${WORKER_IDX[$slot]}"
        if [ -f "$work/exit" ] || ! worker_pid_is_running "${WORKER_PIDS[$slot]}"; then
          wait_one_job_worker "$slot"
          return
        fi
      done
      sleep 0.01
    done
  }

  for script in "${CONCURRENT_SCRIPTS[@]+"${CONCURRENT_SCRIPTS[@]}"}"; do
    case "$script" in
      "$CONCURRENT_PHASE_BREAK"*)
        while [ "$active_workers" -gt 0 ]; do
          wait_one_completed_job_worker
        done
        batch_jobs=${script#"$CONCURRENT_PHASE_BREAK"}
        [ "$batch_jobs" -le "$JOBS" ] || batch_jobs=$JOBS
        continue
        ;;
    esac
    while [ "$active_workers" -ge "$batch_jobs" ]; do
      wait_one_completed_job_worker
    done
    worker_n=$((worker_n + 1))
    work="$RUN_TMP/w$worker_n"
    mkdir -p "$work/tmp"
    chmod 0700 "$work" "$work/tmp" || die "could not chmod 0700 worker root $work"
    family=$(meta_family_for "$script")
    expected=$(meta_expected_for "$script")
    printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
      "$(now_iso)" "$script" "$family" "$expected"
    (
      trap - EXIT HUP INT TERM
      set +e
      unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_ROOT_OVERRIDE \
        FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE FM_BACKEND FM_TASK_ID 2>/dev/null || true
      cd "$ROOT" || exit 1
      if declare -F fm_duration_load >/dev/null 2>&1; then
        fm_duration_load >"$work/load_start"
      fi
      begin_ms=$(now_ms)
      set +e
      RUN_PASS_SHARE=$CONCURRENT_PASS_SHARE
      TMPDIR="$work/tmp" TMP="$work/tmp" run_script_bounded "$script" "$work/output" 0 "w$worker_n"
      rc=$?
      set -e
      end_ms=$(now_ms)
      duration=$((end_ms - begin_ms - $(slot_wait_ms "$work/output")))
      if [ "$duration" -lt 0 ]; then
        duration=0
      fi
      printf '%s\n' "$duration" >"$work/duration_ms"
      printf '%s\n' "$rc" >"$work/exit"
      exit 0
    ) &
    worker_pid=$!
    WORKER_PIDS[worker_n]=$worker_pid
    WORKER_IDX[worker_n]=$worker_n
    WORKER_SCRIPTS[worker_n]=$script
    active_workers=$((active_workers + 1))
  done
  while [ "$active_workers" -gt 0 ]; do
    wait_one_completed_job_worker
  done
  for script in "${SERIAL_TAIL_SCRIPTS[@]+"${SERIAL_TAIL_SCRIPTS[@]}"}"; do
    run_one_serial "$script"
  done
fi

RUN_FINISHED_ISO=$(now_iso)
RUN_FINISHED_MS=$(now_ms)
RUN_DURATION=$((RUN_FINISHED_MS - RUN_STARTED_MS))
if [ "$RUN_DURATION" -lt 0 ]; then
  RUN_DURATION=0
fi

printf 'FM_TEST_SUMMARY total=%s failed=%s skipped_gate=%s duration_ms=%s\n' \
  "$TOTAL" "$FAILED" "$SKIPPED_GATE" "$RUN_DURATION"

if [ -s "$FAMILIES_TSV" ]; then
  sort -t$'\t' -k1,1 "$FAMILIES_TSV" | while IFS=$'\t' read -r name count duration failed_count; do
    printf 'FM_TEST_SUMMARY_FAMILY family=%s count=%s duration_ms=%s failed=%s\n' \
      "$name" "$count" "$duration" "$failed_count"
  done
fi

if [ -s "$RECORDS" ]; then
  rank=1
  sort -t$'\t' -k5,5nr "$RECORDS" | head -n 15 | while IFS=$'\t' read -r path _family _expected _rc duration _gate; do
    printf 'FM_TEST_SLOWEST rank=%s script=%s duration_ms=%s\n' \
      "$rank" "$path" "$duration"
    rank=$((rank + 1))
  done
fi

if [ -n "$JSON_PATH" ] || [ -n "$JUNIT_XML_PATH" ]; then
  [ -s "$FAMILIES_TSV" ] || : >"$FAMILIES_TSV"
  json_rc=0
  if [ -n "$JSON_PATH" ]; then
    set +e
    write_json_report "$JSON_PATH" "$RUN_ID" "$RUN_STARTED_ISO" "$RUN_FINISHED_ISO" \
      "$SELECTION_DESC" "$TOTAL" "$FAILED" "$SKIPPED_GATE" "$RUN_DURATION" \
      "$RECORDS" "$FAMILIES_TSV"
    json_rc=$?
    set -e
    if [ "$json_rc" -eq 0 ]; then
      log "wrote timing artifact: $JSON_PATH"
    else
      log "timing artifact finalization failed: $JSON_PATH"
      AGG_RC=1
    fi
  fi
  if [ -n "$JUNIT_XML_PATH" ]; then
    set +e
    write_junit_xml_report "$JUNIT_XML_PATH" "$SELECTION_DESC" "$TOTAL" "$FAILED" \
      "$SKIPPED_GATE" "$RUN_DURATION" "$RECORDS"
    junit_rc=$?
    set -e
    if [ "$junit_rc" -ne 0 ]; then
      log "timing artifact finalization failed: $JUNIT_XML_PATH"
      AGG_RC=1
    fi
  fi
fi

if [ -n "$MAX_WALL_MS" ]; then
  printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$RUN_DURATION"
  if [ "$RUN_DURATION" -gt "$MAX_WALL_MS" ]; then
    log "wall-clock budget exceeded: ${RUN_DURATION}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
    AGG_RC=1
  fi
fi

if declare -F fm_duration_record >/dev/null 2>&1; then
  fm_duration_record "test-suite.$SELECTION_DESC" "$RUN_DURATION" "$AGG_RC" '' 1 "$RUN_STARTED_LOAD" 0
fi
exit "$AGG_RC"
