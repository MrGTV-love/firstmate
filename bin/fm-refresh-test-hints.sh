#!/usr/bin/env bash
# fm-refresh-test-hints.sh - Refresh weight_ms entries in tests/manifest.json from green CI timing JSON artifacts.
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
#   - Merges into tests/manifest.json: measured scripts matching their manifest lane update weight_ms to their
#     new max; unmeasured scripts retain their existing weight_ms; entries deleted from tests/ are pruned.
#   - Writes tests/manifest.json atomically in deterministic sorted test-key order, prints
#     "fm-refresh-test-hints: candidate_written=true", then verifies bin/fm-test-run.sh --check-coverage.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die() {
  echo "fm-refresh-test-hints: $*" >&2
  exit 2
}

INPUT_DIR=""
FROM_GITHUB=0
GH_REPO=""
GH_RUNS=3
MANIFEST_FILE="$ROOT/tests/manifest.json"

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
cleanup() {
  if [ -n "$TMP_DL" ] && [ -d "$TMP_DL" ]; then
    rm -rf "$TMP_DL"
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

python3 - "$ROOT" "$INPUT_DIR" "$MANIFEST_FILE" "$FROM_GITHUB" <<'PY'
import json
import os
import re
import sys
import tempfile
from pathlib import Path

root = Path(sys.argv[1])
input_dir = Path(sys.argv[2])
manifest_file = Path(sys.argv[3])
require_each_run = sys.argv[4] == "1"

LANE_SELECTION = re.compile(
    r"lane=(portable-parallel|portable-family-parallel|portable-serial|real-herdr-gated)(?:-[0-9]+(?:of[0-9]+)?)?"
)
LANE_JOBS = {
    "portable-parallel": "3",
    "portable-family-parallel": "3",
    "portable-serial": "1",
    "real-herdr": "1",
}


def no_duplicate_keys(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise SystemExit(f"fm-refresh-test-hints: duplicate JSON key {k!r} in {manifest_file}")
        out[k] = v
    return out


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


if not manifest_file.is_file():
    raise SystemExit(f"fm-refresh-test-hints: manifest not found: {manifest_file}")

try:
    manifest = json.loads(manifest_file.read_text(encoding="utf-8"), object_pairs_hook=no_duplicate_keys)
except (OSError, ValueError) as exc:
    raise SystemExit(f"fm-refresh-test-hints: invalid manifest {manifest_file}: {exc}") from exc

if not isinstance(manifest, dict) or manifest.get("schema_version") != 1 or isinstance(manifest.get("schema_version"), bool):
    raise SystemExit(f"fm-refresh-test-hints: unsupported manifest schema_version in {manifest_file}")

tests_map = manifest.get("tests")
if not isinstance(tests_map, dict):
    raise SystemExit(f"fm-refresh-test-hints: manifest tests must be an object in {manifest_file}")

families_map = manifest.get("families") if isinstance(manifest.get("families"), dict) else {}
safe_families = set()
for fam_name, spec in families_map.items():
    if isinstance(spec, dict):
        cs = spec.get("concurrent_safe")
        if cs is not None and not isinstance(cs, bool):
            raise SystemExit(
                f"fm-refresh-test-hints: invalid concurrent_safe on family {fam_name!r} in {manifest_file}"
            )
        if cs is True:
            safe_families.add(fam_name)

canonical_tests = {}
for raw_key, entry in tests_map.items():
    if not isinstance(raw_key, str) or not isinstance(entry, dict):
        raise SystemExit(f"fm-refresh-test-hints: malformed test entry {raw_key!r} in {manifest_file}")
    base = raw_key[len("tests/"):] if raw_key.startswith("tests/") else raw_key
    if "/" in base or re.fullmatch(r"[A-Za-z0-9._-]+\.test\.sh", base) is None:
        raise SystemExit(f"fm-refresh-test-hints: invalid test key {raw_key!r} in {manifest_file}")
    rel_key = f"tests/{base}"
    if rel_key in canonical_tests:
        raise SystemExit(f"fm-refresh-test-hints: duplicate test entry {rel_key} in {manifest_file}")
    iso = entry.get("proven_isolated")
    if iso is not None and not isinstance(iso, bool):
        raise SystemExit(
            f"fm-refresh-test-hints: invalid proven_isolated on {rel_key} in {manifest_file}"
        )
    wt = entry.get("weight_ms")
    if wt is not None and (type(wt) is not int or wt < 0):
        raise SystemExit(
            f"fm-refresh-test-hints: invalid weight_ms on {rel_key} in {manifest_file}"
        )
    canonical_tests[rel_key] = dict(entry)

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
        if type(dur) is not int or dur <= 0 or not isinstance(script, str) or not script.startswith("tests/"):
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


def manifest_lane_for(entry):
    fam = entry.get("family") or "unclassified"
    if fam == "real-herdr-gated":
        return "real-herdr"
    if entry.get("proven_isolated") is True:
        return "portable-parallel"
    if fam in safe_families:
        return "portable-family-parallel"
    return "portable-serial"


updated = 0
added = 0
pruned = 0
out_tests = {}
for rel_key in sorted(canonical_tests.keys()):
    if not (root / rel_key).is_file():
        pruned += 1
        continue
    entry = canonical_tests[rel_key]
    own_lane = manifest_lane_for(entry)
    ms = measured.get((own_lane, rel_key))
    if ms is not None:
        prev_wt = entry.get("weight_ms")
        if prev_wt is None:
            added += 1
        elif prev_wt != ms:
            updated += 1
        entry["weight_ms"] = ms
    out_tests[rel_key] = entry

manifest["tests"] = out_tests
payload = json.dumps(manifest, indent=2) + "\n"

print(
    f"fm-refresh-test-hints: files={files_seen} used={records_used} skipped={records_skipped} "
    f"total={len(out_tests)} added={added} updated={updated} pruned={pruned}"
)

manifest_file.parent.mkdir(parents=True, exist_ok=True)
fd, tmp_path = tempfile.mkstemp(prefix=".manifest.", dir=str(manifest_file.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(payload)
    os.replace(tmp_path, manifest_file)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PY

echo "fm-refresh-test-hints: candidate_written=true"
bash "$ROOT/bin/fm-test-run.sh" --check-coverage
