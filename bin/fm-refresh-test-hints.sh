#!/usr/bin/env bash
# fm-refresh-test-hints.sh - Regenerate tests/manifests/weight-hints.tsv from green CI timing JSON artifacts.
#
# Usage:
#   bin/fm-refresh-test-hints.sh --input-dir <dir>
#   bin/fm-refresh-test-hints.sh --from-github [--repo <owner/repo>] [--runs 3]
#
# Behavior:
#   - Scans timing JSON artifacts (individual lane files or aggregate files) emitted by bin/fm-test-run.sh --json.
#   - Maps each script record to its hint lane (portable-parallel, portable-serial, portable-family-parallel, real-herdr)
#     from the lane named by the artifact's selection/lane_selection field (selection "lane=<lane>[;...]").
#     Parallel-table samples count only when recorded at the modeled jobs=3; other lanes only when serial.
#   - Retains only successful (exit == 0), non-gate-skipped records with positive integer duration_ms, taking the
#     slowest (max) sample per (lane, script) across all input artifacts.
#   - --from-github reads green push CI runs on main, fails when any selected run's download fails or yields no
#     usable record, and prints the repository, branch, and run IDs it aggregated.
#   - Merges into tests/manifests/weight-hints.tsv: measured scripts update to their new max; unmeasured scripts
#     retain their existing hint; scripts deleted from tests/ are pruned.
#   - Keeps a portable-parallel, portable-family-parallel, or real-herdr row only while bin/fm-test-run.sh
#     --list --lane still places the script in that lane, since no other lane can refresh it.
#     Portable-serial rows stay for every existing script, because every selection falls back to them.
#   - Writes the hints file atomically in deterministic sorted order (lane, script), prints
#     "fm-refresh-test-hints: candidate_written=true", then verifies bin/fm-test-run.sh --check-coverage.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die() {
  echo "fm-refresh-test-hints: $*" >&2
  exit 2
}

INPUT_DIR=""
FROM_GITHUB=0
GH_REPO=""
GH_RUNS=3
HINTS_FILE="$ROOT/tests/manifests/weight-hints.tsv"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --input-dir)
      [ "$#" -ge 2 ] || die "--input-dir requires a path"
      INPUT_DIR=$2
      shift 2
      ;;
    --from-github)
      FROM_GITHUB=1
      shift
      ;;
    --repo)
      [ "$#" -ge 2 ] || die "--repo requires owner/repo"
      GH_REPO=$2
      shift 2
      ;;
    --runs)
      [ "$#" -ge 2 ] || die "--runs requires a positive integer"
      GH_RUNS=$2
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

if [ "$FROM_GITHUB" -eq 1 ] && [ -n "$INPUT_DIR" ]; then
  die "pass either --input-dir or --from-github, not both"
fi
if [ "$FROM_GITHUB" -eq 0 ] && [ -z "$INPUT_DIR" ]; then
  die "missing --input-dir <dir> or --from-github"
fi
case "$GH_RUNS" in
  ''|*[!0-9]*|0) die "--runs must be a positive integer" ;;
esac
command -v python3 >/dev/null 2>&1 || die "python3 is required"

TMP_DL=""
LANE_MEMBERS=""
cleanup() {
  if [ -n "$TMP_DL" ] && [ -d "$TMP_DL" ]; then
    rm -rf "$TMP_DL"
  fi
  if [ -n "$LANE_MEMBERS" ]; then
    rm -f "$LANE_MEMBERS"
  fi
}
trap cleanup EXIT

if [ "$FROM_GITHUB" -eq 1 ]; then
  command -v gh >/dev/null 2>&1 || die "--from-github requires gh CLI"
  TMP_DL=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints.XXXXXX")
  repo_args=()
  if [ -n "$GH_REPO" ]; then
    repo_args=(--repo "$GH_REPO")
  fi
  run_ids=$(gh run list ${repo_args[@]+"${repo_args[@]}"} \
    --workflow ci.yml \
    --branch main \
    --event push \
    --status success \
    --limit "$GH_RUNS" \
    --json databaseId \
    --jq '.[].databaseId')
  [ -n "$run_ids" ] || die "no green push CI runs found on branch main"
  while IFS= read -r rid; do
    [ -n "$rid" ] || continue
    mkdir -p "$TMP_DL/$rid"
    gh run download "$rid" ${repo_args[@]+"${repo_args[@]}"} \
      --pattern 'fm-test-timing-*' \
      --dir "$TMP_DL/$rid" >/dev/null \
      || die "failed to download timing artifacts for run $rid"
  done <<<"$run_ids"
  echo "fm-refresh-test-hints: source repo=${GH_REPO:-<gh default>} branch=main runs=$(printf '%s' "$run_ids" | tr '\n' ' ')"
  INPUT_DIR="$TMP_DL"
fi

[ -d "$INPUT_DIR" ] || die "input directory not found: $INPUT_DIR"

LANE_MEMBERS=$(mktemp "${TMPDIR:-/tmp}/fm-refresh-lane-members.XXXXXX")
lanes=$(bash "$ROOT/bin/fm-test-run.sh" --list-lanes) || die "bin/fm-test-run.sh --list-lanes failed"
while IFS= read -r lane; do
  case "$lane" in
    portable-parallel-[0-9]*) hint_lane=portable-parallel ;;
    portable-family-parallel) hint_lane=portable-family-parallel ;;
    real-herdr-gated) hint_lane=real-herdr ;;
    *) continue ;;
  esac
  members=$(bash "$ROOT/bin/fm-test-run.sh" --list --lane "$lane") \
    || die "bin/fm-test-run.sh --list --lane $lane failed"
  printf '%s\n' "$members" | awk -v lane="$hint_lane" 'NF { print lane "\t" $0 }' >>"$LANE_MEMBERS"
done <<<"$lanes"
for hint_lane in portable-parallel portable-family-parallel real-herdr; do
  grep -q "^$hint_lane$(printf '\t')" "$LANE_MEMBERS" || die "bin/fm-test-run.sh lists no $hint_lane member"
done

python3 - "$ROOT" "$INPUT_DIR" "$HINTS_FILE" "$FROM_GITHUB" "$LANE_MEMBERS" <<'PY'
import json
import os
import re
import sys
import tempfile
from pathlib import Path

root = Path(sys.argv[1])
input_dir = Path(sys.argv[2])
hints_file = Path(sys.argv[3])
require_each_run = sys.argv[4] == "1"
lane_members = {
    tuple(line.split("\t", 1))
    for line in Path(sys.argv[5]).read_text(encoding="utf-8").splitlines()
    if line
}

VALID_LANES = (
    "portable-parallel",
    "portable-serial",
    "portable-family-parallel",
    "real-herdr",
)


LANE_SELECTION = re.compile(
    r"lane=(portable-parallel|portable-family-parallel|portable-serial|real-herdr-gated)(?:-[0-9]+(?:of[0-9]+)?)?"
)
LANE_JOBS = {
    "portable-parallel": "3",
    "portable-family-parallel": "3",
    "portable-serial": "1",
    "real-herdr": "1",
}


def lane_from_selection(selection):
    if not isinstance(selection, str):
        return None
    segments = selection.split(";")
    match = LANE_SELECTION.fullmatch(segments[0])
    if match is None:
        return None
    lane = "real-herdr" if match.group(1) == "real-herdr-gated" else match.group(1)
    jobs = "1"
    for segment in segments[1:]:
        if segment.startswith("jobs="):
            jobs = segment[len("jobs="):]
    return lane if jobs == LANE_JOBS[lane] else None


existing = {}
if hints_file.is_file():
    for raw in hints_file.read_text(encoding="utf-8").split("\n"):
        line = raw.rstrip("\r\n")
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) != 3:
            raise SystemExit(f"fm-refresh-test-hints: malformed row in {hints_file}: {raw!r}")
        lane, script, ms_s = parts[0], parts[1], parts[2]
        if (
            lane not in VALID_LANES
            or re.fullmatch(r"tests/[A-Za-z0-9._-]+\.test\.sh", script) is None
            or re.fullmatch(r"[0-9]+", ms_s) is None
        ):
            raise SystemExit(f"fm-refresh-test-hints: invalid row in {hints_file}: {raw!r}")
        if (lane, script) in existing:
            raise SystemExit(f"fm-refresh-test-hints: duplicate lane/script row in {hints_file}: {raw!r}")
        existing[(lane, script)] = int(ms_s)

measured = {}
files_seen = 0
records_used = 0
records_skipped = 0
runs_used = set()

for path in sorted(input_dir.rglob("*.json")):
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        continue
    if not isinstance(doc, dict) or not isinstance(doc.get("scripts"), list):
        continue
    files_seen += 1
    doc_sel = doc.get("selection") or ""
    for rec in doc["scripts"]:
        if not isinstance(rec, dict):
            continue
        if rec.get("exit") != 0 or rec.get("gate_skip") is not False:
            records_skipped += 1
            continue
        dur = rec.get("duration_ms")
        script = rec.get("path")
        if not isinstance(dur, int) or dur <= 0 or not isinstance(script, str) or not script.startswith("tests/"):
            records_skipped += 1
            continue
        lane = lane_from_selection(rec.get("lane_selection") or doc_sel)
        if lane is None:
            records_skipped += 1
            continue
        key = (lane, script)
        prev = measured.get(key)
        if prev is None or dur > prev:
            measured[key] = dur
        records_used += 1
        runs_used.add(path.relative_to(input_dir).parts[0])

if files_seen == 0 or records_used == 0:
    raise SystemExit(
        f"fm-refresh-test-hints: no usable successful timing records found under {input_dir} "
        f"(files={files_seen}, used={records_used}, skipped={records_skipped})"
    )

if require_each_run:
    missing_runs = sorted(d.name for d in input_dir.iterdir() if d.is_dir() and d.name not in runs_used)
    if missing_runs:
        raise SystemExit(
            "fm-refresh-test-hints: no usable successful timing records for run(s): " + " ".join(missing_runs)
        )

merged = dict(existing)
updated = 0
added = 0
for key, ms in measured.items():
    if key not in merged:
        added += 1
    elif merged[key] != ms:
        updated += 1
    merged[key] = ms

pruned = 0
for key in list(merged.keys()):
    if not (root / key[1]).is_file() or (key[0] != "portable-serial" and key not in lane_members):
        del merged[key]
        pruned += 1

lane_order = {lane: i for i, lane in enumerate(VALID_LANES)}
rows = sorted(merged.items(), key=lambda kv: (lane_order[kv[0][0]], kv[0][1]))
out_lines = [
    "# Managed test weight hints (lane<TAB>script<TAB>duration_ms).",
    "# Generated and refreshed by bin/fm-refresh-test-hints.sh from green main CI timing artifacts.",
    "# Feature PRs should not hand-edit this file; new tests inherit the default weight until the nightly refresh.",
]
for (lane, script), ms in rows:
    out_lines.append(f"{lane}\t{script}\t{ms}")
payload = "\n".join(out_lines) + "\n"

print(
    f"fm-refresh-test-hints: files={files_seen} used={records_used} skipped={records_skipped} "
    f"total={len(rows)} added={added} updated={updated} pruned={pruned}"
)

hints_file.parent.mkdir(parents=True, exist_ok=True)
fd, tmp_path = tempfile.mkstemp(prefix=".weight-hints.", dir=str(hints_file.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(payload)
    os.replace(tmp_path, hints_file)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PY

echo "fm-refresh-test-hints: candidate_written=true"
bash "$ROOT/bin/fm-test-run.sh" --check-coverage
