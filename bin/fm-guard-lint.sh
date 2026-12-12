#!/usr/bin/env bash
# fm-guard-lint.sh - the single owner of the guard-registry lint.
#
# Validates docs/guards/registry/ (or legacy docs/guards/registry.json) against docs/guard-spec.md
# and enforces the ratchet: a violation that is not allowlisted fails, and an
# allowlisted violation that no longer occurs also fails, so
# docs/guards/lint-allowlist.json can only shrink.
#
# Usage:
#   fm-guard-lint.sh [--mode report|enforce|new-or-touched] [--base <git-ref>]
#                    [--root <dir>] [--registry <path>] [--allowlist <path>]
#                    [--retired <path>] [--json] [--counts] [-h|--help]
#
# --root points the lint at another checkout or at a fixture tree; every path in
# the registry is resolved against it. The default is this script's repository.
#
# Modes:
#   report          print every violation and exit 0 (the ratchet's first step)
#   enforce         exit 1 on any violation not allowlisted, and on any stale
#                   allowlisted entry whose violation is gone (the default)
#   new-or-touched  enforce only for guards added or edited since --base that carry
#                   a finding under their literal id, and for refusal-site
#                   violations the allowlist does not hold, so new work cannot add
#                   debt while the legacy population burns down
#
# Rules, each owned by docs/guard-spec.md:
#   R1 unique id, unique normalized invariant, unique owner+invariant pair
#   R2 no block without an executable remedy whose repository paths exist
#   R3 a proxy source carries proxy_reason
#   R4 the fail direction is declared closed or open
#   R5 the block budget is declared, 1 to 3, or carries budget_reason
#   R6 a post-write guard carries precheck_gap
#   R7 every owner file and test file resolves, and the test list names at least
#      one file (wiring itself is owned by bin/fm-guard-refcheck.sh)
#   R8 every instrumented guard names its telemetry target and calls the writer
#   R9 every exemption carries a derivation and a demotion candidate
# plus three rules over the refusal sites bin/fm-guard-sites.py discovers in the
# runtime code (docs/guard-spec.md "Refusal sites"):
#   S1 every refusal site maps to a registry entry through its sites markers
#   S2 a sites marker matches exactly the sites it declares, and no site is
#      mapped by two entries
#   S4 a typed unregistered_ids list in the registry has the computed length
# In new-or-touched mode a site on a changed line must map even when it is
# allowlisted, and the allowlist may not grow against --base (S5).
#
# Output:
#   VIOLATION <rule> <id>: <message>          one line per violation
#   INFO <id>: <message>                      non-failing observations
#   LINT_SUMMARY mode=<m> guards=<n> violations=<v> allowlisted=<a> stale=<s> shown=<k> sites=<r>
# With --json, one JSON object is written to stdout instead, carrying the same
# fields except sites, plus the complete violation and stale-entry lists.
#
# Exit: 0 clean or report mode; 1 violations, stale entries, or a malformed
# registry; 2 usage or environment error. A missing registry is a violation, not a skip,
# because a guard population with no registry is exactly the state this lint
# exists to make visible.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=bin/fm-guard-registry-lib.sh
. "$SCRIPT_DIR/fm-guard-registry-lib.sh"

MODE=enforce
BASE_REF=origin/main
ROOT_OVERRIDE=''
REGISTRY=''
ALLOWLIST=''
RETIRED=
SITES_JSON_IN=''
PARTIAL_SITES=0
JSON=0
COUNTS=0

usage() { sed -n '3,55p' "$0" | sed 's/^# \{0,1\}//'; }

die_usage() { echo "error: $*" >&2; echo "run with --help" >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --mode) [ $# -ge 2 ] || die_usage "--mode needs a value"; MODE=$2; shift 2 ;;
    --root) [ $# -ge 2 ] || die_usage "--root needs a value"; ROOT_OVERRIDE=$2; shift 2 ;;
    --base) [ $# -ge 2 ] || die_usage "--base needs a value"; BASE_REF=$2; shift 2 ;;
    --registry) [ $# -ge 2 ] || die_usage "--registry needs a value"; REGISTRY=$2; shift 2 ;;
    --allowlist) [ $# -ge 2 ] || die_usage "--allowlist needs a value"; ALLOWLIST=$2; shift 2 ;;
    --retired) [ $# -ge 2 ] || die_usage "--retired needs a value"; RETIRED=$2; shift 2 ;;
    --sites-json) [ $# -ge 2 ] || die_usage "--sites-json needs a value"; SITES_JSON_IN=$2; shift 2 ;;
    --partial-sites) PARTIAL_SITES=1; shift ;;
    --json) JSON=1; shift ;;
    --counts) COUNTS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "unknown argument '$1'" ;;
  esac
done

case "$MODE" in report|enforce|new-or-touched) ;; *) die_usage "unknown mode '$MODE'" ;; esac

if [ -n "$ROOT_OVERRIDE" ]; then
  [ -d "$ROOT_OVERRIDE" ] || die_usage "root is not a directory: $ROOT_OVERRIDE"
  ROOT=$(cd "$ROOT_OVERRIDE" && pwd -P)
fi
: "${REGISTRY:=}"
: "${ALLOWLIST:=$ROOT/docs/guards/lint-allowlist.json}"
: "${RETIRED:=$ROOT/docs/guards/retired.json}"

command -v jq >/dev/null 2>&1 || { echo "error: jq is required" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "error: python3 is required" >&2; exit 2; }

VIOLATIONS=$(mktemp "${TMPDIR:-/tmp}/fm-guard-lint.XXXXXX") || exit 2
RESOLVED_REGISTRY=$(mktemp "${TMPDIR:-/tmp}/fm-guard-reg.XXXXXX") || exit 2
trap 'rm -f "$VIOLATIONS" "$RESOLVED_REGISTRY"' EXIT

violation() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$VIOLATIONS"; }
info() { [ "$JSON" -eq 1 ] || printf 'INFO %s: %s\n' "$1" "$2"; }

reg_args=()
[ -z "$REGISTRY" ] || reg_args=(--registry "$REGISTRY")
if ! python3 "$SCRIPT_DIR/fm_guard_registry.py" dump --root "$ROOT" \
  ${reg_args[@]+"${reg_args[@]}"} --allow-monolith-duplicates >"$RESOLVED_REGISTRY"; then
  echo "error: registry not found or invalid (${REGISTRY:-$ROOT/docs/guards})" >&2
  exit 1
fi
jq -e '.guards | type == "array"' "$RESOLVED_REGISTRY" >/dev/null 2>&1 \
  || { echo "error: registry is not valid JSON with a guards array: ${REGISTRY:-$ROOT/docs/guards}" >&2; exit 1; }

# ------------------------------------------------------------ refusal sites
# The discovery and the mapping live in bin/fm-guard-sites.py; the verdicts and
# the ratchet stay here, so the lint cannot validate only the entries it was given.
SITES_HELPER="$SCRIPT_DIR/fm-guard-sites.py"
SITES_JSON=$(mktemp "${TMPDIR:-/tmp}/fm-guard-sites.XXXXXX") || exit 2
trap 'rm -f "$VIOLATIONS" "$RESOLVED_REGISTRY" "$SITES_JSON"' EXIT
if [ -n "$SITES_JSON_IN" ] && [ -r "$SITES_JSON_IN" ]; then
  cp "$SITES_JSON_IN" "$SITES_JSON"
  sites_rc=$?
elif [ "$MODE" = new-or-touched ]; then
  python3 "$SITES_HELPER" --root "$ROOT" ${reg_args[@]+"${reg_args[@]}"} --touched-since "$BASE_REF" >"$SITES_JSON"
  sites_rc=$?
else
  python3 "$SITES_HELPER" --root "$ROOT" ${reg_args[@]+"${reg_args[@]}"} >"$SITES_JSON"
  sites_rc=$?
fi
case $sites_rc in
  0) ;;
  *) echo "error: refusal site discovery failed (base ref '$BASE_REF' in new-or-touched mode)" >&2; exit 2 ;;
esac
if [ "$MODE" = new-or-touched ]; then
  s3_ids=$(mktemp "${TMPDIR:-/tmp}/fm-guard-s3ids.XXXXXX") || exit 2
  if git -C "$ROOT" rev-parse --verify "$BASE_REF" >/dev/null 2>&1; then
    python3 "$SCRIPT_DIR/fm_guard_registry.py" compare-touched \
      --root "$ROOT" --base "$BASE_REF" ${reg_args[@]+"${reg_args[@]}"} \
      --allow-monolith-duplicates >"$s3_ids" 2>/dev/null || : >"$s3_ids"
    if [ -s "$s3_ids" ]; then
      python3 "$SITES_HELPER" --root "$ROOT" ${reg_args[@]+"${reg_args[@]}"} --check-fragile-guards "$s3_ids" --fragile-only \
        | while IFS=$'\t' read -r rule id msg; do [ -n "$rule" ] && violation "$rule" "$id" "$msg"; done
    fi
  fi
  rm -f "$s3_ids"
fi
jq -r '.sites[] | select(.entry == null)
  | ["S1", .key, "\(.file):\(.line) [\(.sig)] \(.text[0:110]) maps to no registry entry: add a sites marker to the guard that owns it"] | @tsv' "$SITES_JSON" \
  | while IFS=$'\t' read -r rule id msg; do violation "$rule" "$id" "$msg"; done
jq -r '.errors[] | [.rule, .id, .message] | @tsv' "$SITES_JSON" \
  | while IFS=$'\t' read -r rule id msg; do violation "$rule" "$id" "$msg"; done
SITES_N=$(jq -r '.sites | length' "$SITES_JSON")
UNREGISTERED_N=$(jq -r '[.sites[] | select(.entry == null)] | length' "$SITES_JSON")
typed_unregistered=$(jq -r 'if (.unregistered_ids | type) == "array" then (.unregistered_ids | length) else "" end' "$RESOLVED_REGISTRY")
if [ -n "$typed_unregistered" ] && [ "$typed_unregistered" != "$UNREGISTERED_N" ]; then
  violation S4 inventory "the registry types unregistered_ids ($typed_unregistered) but the scan computes $UNREGISTERED_N; remove the typed list"
fi

# ---------------------------------------------------------------- R1 uniqueness
dup_ids=$(jq -r '.guards[].id' "$RESOLVED_REGISTRY" | sort | uniq -d)
if [ -n "$dup_ids" ]; then
  while IFS= read -r id; do
    [ -n "$id" ] && violation R1 "$id" "duplicate guard id"
  done <<EOF
$dup_ids
EOF
fi

# A shared invariant is one rule owned twice. Normalization strips case and
# punctuation so two spellings of one behavior still collide.
jq -r '.guards
  | group_by(.invariant | ascii_downcase | gsub("[^a-z0-9]+"; " ") | gsub("^ +| +$"; ""))
  | map(select(length > 1))
  | .[]
  | (map(.id) | sort) as $ids
  | range($ids | length) as $i
  | [$ids[$i], ($ids | del(.[$i]) | join(","))] | @tsv' "$RESOLVED_REGISTRY" 2>/dev/null \
  | while IFS=$'\t' read -r first rest; do
      [ -n "$first" ] || continue
      violation R1 "$first" "invariant shared with: $rest"
    done

# --------------------------------------------- per-guard and retired rules
# Single Python pass over resolved registry and retired.json avoids ~20 jq/grep
# forks per guard while keeping the exact R1-R9 verdicts and INFO output.
python3 -I - "$RESOLVED_REGISTRY" "$RETIRED" "$ROOT" "$VIOLATIONS" "$JSON" <<'PY'
import json
import os
import re
import sys

reg_path, retired_path, root, viol_path, json_flag = sys.argv[1:6]
json_mode = json_flag == "1"

VALID_LAYERS = {
    "impossible-by-construction",
    "machine-check",
    "runtime-block",
    "runtime-warn",
    "runtime-warn-after-write",
    "prose",
}
VALID_DECISIONS = {"deny", "warn", "allow"}
REMEDY_PATH_RE = re.compile(
    r"^(bin|scripts|tests|docs|config|state|\.claude|\.codex|\.github|\.pi|\.grok|\.omp|\.cursor|\.opencode|\.tac)/"
)
EXEC_PATTERNS = (
    re.compile(r'(^|[ \t"(])(bin|scripts|tests|docs|config|state|\.claude|\.codex|\.github|\.tac)/'),
    re.compile(r"`[^`\r\n]+`"),
    re.compile(r"(^|[ \t(])env -u "),
    re.compile(r"(^|[ \t(])git [a-z]"),
    re.compile(r"FM_[A-Z_]+="),
)
WRITER_RE = re.compile(r"fm_guard_event|fm-guard-event\.sh")
SPLIT_REMEDY_RE = re.compile(r'[\s()`",;]+')
INT_STR_RE = re.compile(r"^[0-9]+$")


def jq_str_raw(val):
    if val is None or val is False:
        return ""
    if val is True:
        return "true"
    if isinstance(val, str):
        return val
    return json.dumps(val, separators=(",", ":"))


def jq_str(val):
    # Matches shell $(jq -r ...) which strips trailing newlines.
    return jq_str_raw(val).rstrip("\n")


def has_exec_token(text):
    return any(p.search(line) for line in text.split("\n") for p in EXEC_PATTERNS)


def file_has_writer(rel, cache):
    if rel in cache:
        return cache[rel]
    full = f"{root}/{rel}"
    found = False
    if os.path.isfile(full):
        try:
            with open(full, "r", encoding="utf-8", errors="replace") as fh:
                found = bool(WRITER_RE.search(fh.read()))
        except OSError:
            found = False
    cache[rel] = found
    return found


with open(reg_path, "r", encoding="utf-8") as fh:
    reg = json.load(fh)
guards = reg.get("guards") if isinstance(reg, dict) else []
if not isinstance(guards, list):
    guards = []

out_lines = []
info_lines = []
writer_cache = {}
active_ids = set()


def add_v(rule, gid, msg):
    out_lines.append(f"{rule}\t{gid}\t{msg}\n")


for entry in guards:
    if not isinstance(entry, dict):
        continue
    gid = jq_str(entry.get("id"))
    if not gid:
        continue
    active_ids.add(gid)

    layer = jq_str(entry.get("layer"))
    owner = jq_str(entry.get("owner"))
    invariant = jq_str(entry.get("invariant"))
    source = jq_str(entry.get("source"))
    trigger = jq_str(entry.get("trigger"))
    remedy = jq_str(entry.get("remedy"))
    fail = jq_str(entry.get("fail_direction"))
    budget_raw = entry.get("budget")
    budget_reason = jq_str(entry.get("budget_reason"))
    telemetry = jq_str(entry.get("telemetry"))
    decision = jq_str(entry.get("decision"))
    precheck_gap = jq_str(entry.get("precheck_gap"))
    proxy = jq_str(entry.get("proxy")) == "true"
    proxy_reason = jq_str(entry.get("proxy_reason"))
    instrumented = jq_str(entry.get("instrumented")) == "true"
    raw_ex = entry.get("exemptions")
    if isinstance(raw_ex, dict):
        exemptions = list(raw_ex.values())
    elif isinstance(raw_ex, list):
        exemptions = raw_ex
    elif raw_ex:
        exemptions = [{}]
    else:
        exemptions = []

    if layer not in VALID_LAYERS:
        add_v("R4", gid, f"unknown layer '{layer}'")
    if not invariant:
        add_v("R1", gid, "invariant is empty")
    if not source:
        add_v("R3", gid, "source is empty")
    if not trigger:
        add_v("R3", gid, "trigger is empty")
    if decision not in VALID_DECISIONS:
        add_v("R4", gid, f"decision '{decision}' is not deny, warn, or allow")

    if not remedy:
        add_v("R2", gid, "remedy is empty")
    else:
        if not has_exec_token(remedy):
            add_v("R2", gid, f"remedy has no executable token: {remedy}")
        for tok in SPLIT_REMEDY_RE.split(remedy):
            if not tok or not REMEDY_PATH_RE.match(tok):
                continue
            tok = tok.rstrip(".,;:")
            if tok.startswith(("config/", "state/", "projects/")):
                continue
            if not os.path.exists(f"{root}/{tok}"):
                add_v("R2", gid, f"remedy names '{tok}', which does not exist")

    if proxy and not proxy_reason:
        add_v("R3", gid, "proxy source with no proxy_reason")

    if fail == "":
        add_v("R4", gid, "fail_direction is not declared")
    elif fail not in ("closed", "open"):
        add_v("R4", gid, f"fail_direction '{fail}' is not closed or open")

    if budget_raw is None or budget_raw == "":
        add_v("R5", gid, "budget is not declared")
    else:
        if isinstance(budget_raw, bool):
            bstr = "true" if budget_raw else "false"
        elif isinstance(budget_raw, int):
            bstr = str(budget_raw)
        elif isinstance(budget_raw, float):
            bstr = str(budget_raw)
        elif isinstance(budget_raw, str):
            bstr = budget_raw.rstrip("\n")
        else:
            bstr = json.dumps(budget_raw, separators=(",", ":"))
        if not INT_STR_RE.match(bstr):
            add_v("R5", gid, f"budget '{bstr}' is not a number")
        else:
            bnum = int(bstr)
            if bnum > 3 and not budget_reason:
                add_v("R5", gid, f"budget {bnum} exceeds 3 with no budget_reason")
            if bnum < 1:
                add_v("R5", gid, "budget must be at least 1")

    if layer == "runtime-warn-after-write" and not precheck_gap:
        add_v("R6", gid, "post-write guard with no precheck_gap")

    if not owner:
        add_v("R7", gid, "owner is empty")
    else:
        for part in re.split(r"[,+]", owner):
            f = part.replace(" ", "").replace("\t", "")
            if not f:
                continue
            if not os.path.exists(f"{root}/{f}"):
                add_v("R7", gid, f"nonexistent owner file {f}")

    # Mirrors bin/fm-guard-registry-lib.sh fm_guard_registry_test_items.
    raw_test = entry.get("test")
    tstr = jq_str_raw(raw_test)
    test_items = [p.strip(" \t") for p in tstr.split(",")]
    test_items = [p for p in test_items if p]
    if not test_items:
        add_v("R7", gid, "test is empty")
    else:
        for item in test_items:
            if any(ord(ch) < 32 or ord(ch) == 127 for ch in item):
                add_v("R7", gid, f"test path {json.dumps(item)} holds a control character")
            elif not os.path.exists(f"{root}/{item}"):
                add_v("R7", gid, f"nonexistent test file {item}")

    if not telemetry:
        add_v("R8", gid, "telemetry is empty")

    if instrumented:
        if not owner:
            add_v("R8", gid, "instrumented guard has no owner")
        else:
            raw_em = entry.get("emitters")
            emitters = []
            if isinstance(raw_em, list):
                for item in raw_em:
                    if isinstance(item, str) and item:
                        emitters.extend(item.split())
            candidates = [owner] + emitters
            if not any(file_has_writer(c, writer_cache) for c in candidates):
                suffix = " or its emitters" if emitters else ""
                add_v("R8", gid, f"instrumented guard never calls the guard event writer in {owner}{suffix}")

    if exemptions:
        for ex in exemptions:
            case_text = jq_str(ex.get("case")) if isinstance(ex, dict) else ""
            deriv = jq_str(ex.get("derivation")) if isinstance(ex, dict) else ""
            demot = jq_str(ex.get("demotion")) if isinstance(ex, dict) else ""
            if not case_text:
                add_v("R9", gid, "exemption has no case")
            if not deriv:
                add_v("R9", gid, f"exemption '{case_text}' has no derivation")
            if not demot:
                add_v("R9", gid, f"exemption '{case_text}' has no demotion candidate")
        if not json_mode:
            info_lines.append(f"INFO {gid}: exemptions={len(exemptions)}\n")

if retired_path and os.path.isfile(retired_path):
    try:
        with open(retired_path, "r", encoding="utf-8-sig") as fh:
            retired_rows = json.load(fh)
    except (OSError, ValueError) as exc:
        sys.stderr.write(f"error: retired guard registry is unreadable or invalid JSON ({retired_path}): {exc}\n")
        sys.exit(2)
    if isinstance(retired_rows, dict):
        retired_iter = list(retired_rows.values())
    elif isinstance(retired_rows, list):
        retired_iter = retired_rows
    else:
        sys.stderr.write(f"error: retired guard registry must be a JSON array or object ({retired_path})\n")
        sys.exit(2)
    seen_rids = set()
    for row in retired_iter:
        if not isinstance(row, dict):
            continue
        raw_id = row.get("id")
        if raw_id is None or raw_id is False or raw_id == "":
            continue
        rid = jq_str(raw_id)
        if not isinstance(raw_id, str):
            add_v("R1", rid, "retired id must be a string")
        if rid in seen_rids:
            add_v("R1", rid, "duplicate retired guard id")
        seen_rids.add(rid)
        # Match jq (.why // .reason // ""): only null/false fall through to .reason (0 stays "0").
        why_raw = row.get("why")
        reason = jq_str(why_raw) if (why_raw is not None and why_raw is not False) else jq_str(row.get("reason"))
        rtest = jq_str(row.get("retirement_test"))
        if not reason:
            add_v("R1", rid, "retired entry has no reason")
        if not rtest:
            add_v("R1", rid, "retired entry has no retirement test")
        if not os.path.exists(f"{root}/{rtest}"):
            add_v("R7", rid, f"retirement test {rtest} does not exist")
        if rid in active_ids:
            add_v("R1", rid, "retired guard is still registered")

with open(viol_path, "a", encoding="utf-8") as fh:
    fh.writelines(out_lines)
if info_lines:
    sys.stdout.writelines(info_lines)
PY
py_rc=$?
[ "$py_rc" -eq 0 ] || exit "$py_rc"

if [ "$COUNTS" -eq 1 ]; then
  audited=$(jq -r '.audited // 0' "$RESOLVED_REGISTRY")
  active=$(jq -r '.guards | length' "$RESOLVED_REGISTRY")
  retired_n=$(jq -r 'length' "$RETIRED" 2>/dev/null || echo 0)
  excluded_n=$(jq -r '(.excluded // []) | length' "$RESOLVED_REGISTRY")
  # An active guard added after the audit is named in beyond_audit_active, and
  # a retirement beyond the audit is listed in beyond_audit_retired; both stay
  # outside the audited population.
  beyond_n=$(jq -r '(.beyond_audit_retired // []) | length' "$RESOLVED_REGISTRY")
  beyond_active_n=$(jq -r '(.beyond_audit_active // []) | length' "$RESOLVED_REGISTRY")
  jq -r '(.guards | map(.id)) as $ids | (.beyond_audit_active // [])[] | select(. as $b | $ids | index($b) | not)' "$RESOLVED_REGISTRY" \
    | while IFS= read -r bid; do
        [ -n "$bid" ] && violation R1 "$bid" "beyond_audit_active names no registered guard"
      done
  # unregistered is computed from the scan of the runtime code: the refusal sites
  # that map to no registry entry. It is not part of the audited guard arithmetic.
  total=$((active - beyond_active_n + retired_n - beyond_n + excluded_n))
  [ "$total" -eq "$audited" ] \
    || violation R1 "inventory" "active($active, $beyond_active_n beyond the audit) + retired($retired_n, $beyond_n beyond the audit) + excluded($excluded_n) = $total, audited=$audited"
  info inventory "active=$active retired=$retired_n beyond_audit=$beyond_n excluded=$excluded_n unregistered=$UNREGISTERED_N audited=$audited beyond_audit_active=$beyond_active_n sites=$SITES_N mapped=$((SITES_N - UNREGISTERED_N))"
fi

# --------------------------------------------------------------- ratchet gate
ALLOWED_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-guard-allow.XXXXXX") || exit 2
SC=$(mktemp "${TMPDIR:-/tmp}/fm-guard-shown.XXXXXX") || exit 2
trap 'rm -f "$VIOLATIONS" "$RESOLVED_REGISTRY" "$SITES_JSON" "$ALLOWED_FILE" "$SC"' EXIT
if [ -f "$ALLOWLIST" ]; then
  jq -r '(.allowed // [])[] | [.id, .rule] | @tsv' "$ALLOWLIST" >"$ALLOWED_FILE" 2>/dev/null || : >"$ALLOWED_FILE"
else
  : >"$ALLOWED_FILE"
fi

is_allowed() {  # <id> <rule>
  awk -F'\t' -v id="$1" -v rule="$2" '$1 == id && $2 == rule {found = 1} END {exit !found}' "$ALLOWED_FILE"
}

# One awk pass per join: a refusal site population is hundreds of rows, and a
# process per row would make the lint the slowest step of the portable lane.
counts=$(awk -F'\t' -v af="$ALLOWED_FILE" -v sc="$SC" '
  FILENAME == af {allowed[$1 "\t" $2] = 1; next}
  ($2 "\t" $1) in allowed {en++; next}
  {shown++; print > sc}
  END {print en + 0, shown + 0}' "$ALLOWED_FILE" "$VIOLATIONS")
en=${counts% *}
shown=${counts#* }
[ "$JSON" -eq 1 ] || awk -F'\t' '{printf "VIOLATION %s %s: %s\n", $1, $2, $3}' "$SC"

stale=0
stale_lines=''
if [ "$PARTIAL_SITES" -eq 0 ]; then
  stale_lines=$(awk -F'\t' -v vf="$VIOLATIONS" '
    FILENAME == vf {seen[$1 "\t" $2] = 1; next}
    $1 != "" && !(($2 "\t" $1) in seen) {print $2 "\t" $1}' "$VIOLATIONS" "$ALLOWED_FILE")
fi
if [ -n "$stale_lines" ]; then
  stale=$(printf '%s\n' "$stale_lines" | wc -l | tr -d ' ')
  [ "$JSON" -eq 1 ] || printf '%s\n' "$stale_lines" \
    | awk -F'\t' '{printf "STALE %s %s: allowlisted violation no longer occurs; remove the entry\n", $1, $2}'
fi

guards_n=$(jq -r '.guards | length' "$RESOLVED_REGISTRY")
if [ "$JSON" -eq 1 ]; then
  jq -n --arg mode "$MODE" --argjson guards "$guards_n" --argjson violations "$shown" \
    --argjson allowlisted "$en" --argjson stale "$stale" --argjson total "$(wc -l <"$VIOLATIONS" | tr -d ' ')" \
    --rawfile lines "$SC" \
    '{mode:$mode, guards:$guards, violations:$total, unallowlisted:$violations, allowlisted:$allowlisted, stale:$stale,
      findings: ($lines | split("\n") | map(select(length > 0) | split("\t") | {rule: .[0], id: .[1], message: .[2]}))}'
else
  printf 'LINT_SUMMARY mode=%s guards=%s violations=%s allowlisted=%s stale=%s shown=%s sites=%s\n' \
    "$MODE" "$guards_n" "$(wc -l <"$VIOLATIONS" | tr -d ' ')" "$en" "$stale" "$shown" "$SITES_N"
fi

case "$MODE" in
  report) exit 0 ;;
  enforce) [ "$stale" -eq 0 ] && [ "$shown" -eq 0 ] && exit 0; exit 1 ;;
  new-or-touched)
    # Only guards added or edited since the base are in scope. An id is changed when
    # the normalized multiset of its complete rows differs between the base registry and this one.
    base_allow=$(mktemp "${TMPDIR:-/tmp}/fm-guard-base-allow.XXXXXX") || exit 2
    trap 'rm -f "$VIOLATIONS" "$RESOLVED_REGISTRY" "$SITES_JSON" "$ALLOWED_FILE" "$SC" "$base_allow"' EXIT
    if git -C "$ROOT" rev-parse --verify "$BASE_REF" >/dev/null 2>&1; then
      touched_status=0
      touched=$(python3 "$SCRIPT_DIR/fm_guard_registry.py" compare-touched \
        --root "$ROOT" --base "$BASE_REF" ${reg_args[@]+"${reg_args[@]}"} \
        --allow-monolith-duplicates 2>/dev/null) || touched_status=$?
      out=0
      while IFS= read -r gid; do
        [ -n "$gid" ] || continue
        # A nonnumeric prefix forces text comparison; ENVIRON preserves the literal ID.
        if FM_GUARD_LINT_ID="id:$gid" awk -F'\t' '("id:" $2) == ENVIRON["FM_GUARD_LINT_ID"] {found = 1} END {exit !found}' "$SC"; then
          out=1
        else
          match_status=$?
          [ "$match_status" -eq 1 ] || touched_status=$match_status
        fi
      done <<TOUCHED_GUARDS
$touched
TOUCHED_GUARDS
      # Record only this stage, before independent site and allowlist verdicts.
      # The shared writer resolves the explicit log or established home.
      touch_decision=allow touch_source_ok=true
      if [ "$touched_status" -ne 0 ]; then
        touch_decision=error touch_source_ok=false
      elif [ "$out" -ne 0 ]; then
        touch_decision=deny
      fi
      touch_event_args=(--source-ok "$touch_source_ok" --base "$BASE_REF")
      if [ "${FM_GUARD_LINT_EVENT_ACTOR:-}" = gate ]; then
        touch_event_args+=(--actor gate)
      fi
      "$SCRIPT_DIR/fm-guard-event.sh" guard-lint-touched-registry "$touch_decision" \
        "${touch_event_args[@]}" >/dev/null 2>&1 || true
      if [ "$touched_status" -ne 0 ]; then
        echo "error: touched-registry comparison against '$BASE_REF' failed (status $touched_status); no touched guard is cleared" >&2
        out=1
      fi
      # The allowlist holds every legacy refusal-site violation, so one it does not
      # hold is new, whichever guard or site it names.
      awk -F'\t' '$1 ~ /^S[0-9]+$/ {found = 1} END {exit !found}' "$SC" && out=1
      # A refusal site on a changed line must map to a guard now: the allowlist is
      # the burn-down list for sites nobody touched, so it never excuses a touched one.
      touched_sites=$(jq -r '.sites[] | select(.entry == null and .touched)
        | [.key, .file, (.line | tostring), .sig, .text[0:110]] | @tsv' "$SITES_JSON")
      while IFS=$'\t' read -r sid sfile sline ssig stext; do
        [ -n "$sid" ] || continue
        out=1
        # An unallowlisted site was already printed with the other violations.
        if is_allowed "$sid" S1; then
          printf 'VIOLATION S1 %s: %s:%s [%s] %s is on a changed line and maps to no registry entry; the allowlist does not excuse a touched site\n' \
            "$sid" "$sfile" "$sline" "$ssig" "$stext"
        fi
      done <<TOUCHED_SITES
$touched_sites
TOUCHED_SITES
      # Once the base allowlist carries the site burn-down list (schema 2), it may
      # only shrink: an entry the base does not hold is excused new debt.
      if git -C "$ROOT" show "$BASE_REF:docs/guards/lint-allowlist.json" >"$base_allow" 2>/dev/null \
        && [ "$(jq -r '.schema_version // 1' "$base_allow" 2>/dev/null)" -ge 2 ] 2>/dev/null; then
        if [ "$(jq -r '.schema_version // 1' "$ALLOWLIST" 2>/dev/null)" -lt 2 ] 2>/dev/null; then
          echo "VIOLATION S5 allowlist: schema_version dropped below 2, which would unseal the burn-down list"
          out=1
        fi
        grown=$(jq -r --slurpfile base "$base_allow" '(.allowed // [])[]
          | select(([.id, .rule] as $k | ($base[0].allowed // []) | any(.id == $k[0] and .rule == $k[1])) | not)
          | [.id, .rule] | @tsv' "$ALLOWLIST" 2>/dev/null)
        while IFS=$'\t' read -r gid grule; do
          [ -n "$gid" ] || continue
          printf 'VIOLATION S5 %s: allowlist entry %s is not in %s; the allowlist may only shrink\n' "$gid" "$grule" "$BASE_REF"
          out=1
        done <<GROWN
$grown
GROWN
      fi
      exit "$out"
    fi
    echo "error: cannot resolve base ref '$BASE_REF' for new-or-touched mode" >&2
    exit 2
    ;;
esac
