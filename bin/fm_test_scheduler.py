#!/usr/bin/env python3
"""Data-driven test scheduler, dependency scanner, coverage validator, and lint partitioner."""

from __future__ import annotations

import sys

sys.dont_write_bytecode = True

import argparse
import ast
from dataclasses import dataclass
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
from typing import Literal, Sequence
import xml.etree.ElementTree as ET

QueryMode = Literal[
    "execute",
    "list",
    "list-lanes",
    "list-families",
    "list-scheduled",
    "list-proven-isolated",
    "list-concurrent-safe-families",
    "concurrent-safe-family-jobs-max",
]

PlanStatus = Literal[
    "ok",
    "empty",
    "unproven_serial_jobs",
    "unproven_script_jobs",
    "exceeds_family_jobs_max",
]

DEFAULT_SERIAL_WEIGHT = 45000
DEFAULT_FP_WEIGHT = 15000
DEFAULT_HERDR_WEIGHT = 30000
DEFAULT_LINT_WEIGHT = 1000
DEFAULT_MAX_MAKESPAN = 1200000
DEFAULT_MAX_SERIAL_WEIGHT = 1200000
DEFAULT_MAX_UNHINTED_PCT = 15
JOBS_HARD_CAP = 8


class SchedulerError(ValueError):
    """Raised when CLI arguments, manifest schema, or changed-path mappings are invalid."""


@dataclass(frozen=True)
class PlanRequest:
    lane: str | None = None
    shard: tuple[int, int] | None = None
    families: tuple[str, ...] = ()
    explicit_paths: tuple[str, ...] = ()
    changed: bool = False
    changed_paths: tuple[str, ...] | None = None
    changed_base: str | None = None
    requested_jobs: int | None = None
    query_mode: QueryMode = "execute"
    all_tests: bool = False
    proven_isolated_only: bool = False
    exclude_families: tuple[str, ...] = ()
    no_inherited: bool = False
    cpu_count: int | None = None


@dataclass(frozen=True)
class PlannedItem:
    path: str
    basename: str
    family: str
    weight_ms: int
    expected_gate_skip: str
    moved_case: str | None = None


@dataclass(frozen=True)
class PlannedBatch:
    phase: int
    family: str
    jobs: int
    items: tuple[PlannedItem, ...]


@dataclass(frozen=True)
class ExecutionPlan:
    status: PlanStatus
    refusal_detail: str | None
    effective_jobs: int
    modeled_makespan_ms: int
    batches: tuple[PlannedBatch, ...]
    listing_lines: tuple[str, ...]
    inherited_notes: tuple[str, ...] = ()
    auto_concurrency: bool = False


@dataclass(frozen=True)
class CoverageReport:
    ok: bool
    errors: tuple[str, ...]
    total: int
    parallel: int
    parallel_max_ms: int
    parallel_imbalance_ms: int
    parallel_unhinted: int
    parallel_jobs: int
    parallel_effective_jobs: int
    parallel_makespan_ms: int
    parallel_budget_ms: int
    family_parallel: int
    family_parallel_shards: int
    family_parallel_jobs: int
    serial: int
    serial_shards: int
    serial_unhinted: int
    serial_max_ms: int
    serial_budget_ms: int
    serial_indivisible_ms: int
    herdr: int
    herdr_shards: int
    retired_tests_checked: int = 0

    @property
    def total_tests(self) -> int:
        return self.total

    @property
    def parallel_count(self) -> int:
        return self.parallel

    def summary_line(self) -> str:
        return (
            f"FM_TEST_COVERAGE ok total={self.total} parallel={self.parallel} "
            f"parallel_max_ms={self.parallel_max_ms} parallel_imbalance_ms={self.parallel_imbalance_ms} "
            f"parallel_unhinted={self.parallel_unhinted} parallel_jobs={self.parallel_jobs} "
            f"parallel_effective_jobs={self.parallel_effective_jobs} parallel_makespan_ms={self.parallel_makespan_ms} "
            f"parallel_budget_ms={self.parallel_budget_ms} family_parallel={self.family_parallel} "
            f"family_parallel_shards={self.family_parallel_shards} family_parallel_jobs={self.family_parallel_jobs} "
            f"serial={self.serial} serial_shards={self.serial_shards} serial_unhinted={self.serial_unhinted} "
            f"serial_max_ms={self.serial_max_ms} serial_budget_ms={self.serial_budget_ms} "
            f"serial_indivisible_ms={self.serial_indivisible_ms} herdr={self.herdr} herdr_shards={self.herdr_shards}"
        )


@dataclass(frozen=True)
class LintPartition:
    shards: int
    selected_shard: int | None
    selected_paths: tuple[str, ...]
    shard_paths: tuple[tuple[str, ...], ...]
    shard_loads_ms: tuple[int, ...]

    @property
    def paths(self) -> tuple[str, ...]:
        return self.selected_paths


def _strip_dot_slash(path: str) -> str:
    return path[2:] if path.startswith("./") else path


def _compile_glob(pattern: str) -> re.Pattern[str]:
    norm = _strip_dot_slash(pattern.strip())
    parts: list[str] = ["^"]
    i = 0
    n = len(norm)
    while i < n:
        ch = norm[i]
        if ch == "*":
            if i + 1 < n and norm[i + 1] == "*":
                if i + 2 < n and norm[i + 2] == "/":
                    parts.append("(?:.+/)?")
                    i += 3
                    continue
                parts.append(".*")
                i += 2
                continue
            parts.append("[^/]*")
            i += 1
        elif ch == "?":
            parts.append("[^/]")
            i += 1
        else:
            parts.append(re.escape(ch))
            i += 1
    parts.append("$")
    return re.compile("".join(parts))


def _match_glob(pattern: str, rel_path: str) -> bool:
    return bool(_compile_glob(pattern).match(_strip_dot_slash(rel_path)))


def _default_manifest() -> dict[str, object]:
    return {
        "schema_version": 1,
        "lanes": {
            "portable_parallel": {
                "shards": 2,
                "jobs": 3,
                "effective_jobs": 3,
                "max_makespan_ms": DEFAULT_MAX_MAKESPAN,
            },
            "portable_serial": {
                "shards": 14,
                "default_weight_ms": DEFAULT_SERIAL_WEIGHT,
                "max_weight_ms": DEFAULT_MAX_SERIAL_WEIGHT,
                "max_unhinted_percent": DEFAULT_MAX_UNHINTED_PCT,
            },
            "portable_family_parallel": {
                "shards": 8,
                "jobs": 3,
                "default_weight_ms": DEFAULT_FP_WEIGHT,
            },
            "real_herdr": {
                "shards": 3,
                "default_weight_ms": DEFAULT_HERDR_WEIGHT,
            },
            "lint": {
                "default_weight_ms": DEFAULT_LINT_WEIGHT,
            },
        },
        "families": {
            "unclassified": {
                "concurrent_safe": False,
                "jobs_max": 1,
                "phase": 100,
                "expected_gate_skip": "none",
                "default_lane": "portable_serial",
            }
        },
        "moved_treehouse_cases": [],
        "moved_treehouse_scripts": {},
        "tests": {},
        "lint_weights": {},
        "path_rules": [],
    }


def _strict_no_duplicate_keys(pairs: list[tuple[str, object]]) -> dict[str, object]:
    out: dict[str, object] = {}
    for key, val in pairs:
        if key in out:
            raise SchedulerError(f"duplicate JSON key {key!r} in manifest")
        out[key] = val
    return out


def _is_strict_int(val: object) -> bool:
    return type(val) is int


def _normalize_manifest_tests(raw_tests: object, source: Path) -> dict[str, object]:
    if raw_tests is None:
        return {}
    if not isinstance(raw_tests, dict):
        raise SchedulerError(f"manifest tests must be a JSON object in {source}")
    normalized: dict[str, object] = {}
    for raw_key, val in raw_tests.items():
        if not isinstance(raw_key, str) or not raw_key:
            raise SchedulerError(f"invalid empty test key in {source}")
        base = raw_key[len("tests/") :] if raw_key.startswith("tests/") else raw_key
        if "/" in base or not re.fullmatch(r"[A-Za-z0-9._-]+\.test\.sh", base):
            raise SchedulerError(f"invalid manifest test key {raw_key!r} in {source}")
        if base in normalized:
            raise SchedulerError(f"duplicate manifest test key for {base} in {source}")
        normalized[base] = val
    return normalized


def _validate_manifest_schema(data: dict[str, object], source: Path) -> None:
    families = data.get("families")
    if families is not None:
        if not isinstance(families, dict):
            raise SchedulerError(f"manifest families must be a JSON object in {source}")
        for fam_name, spec in families.items():
            if not isinstance(fam_name, str) or not fam_name.strip():
                raise SchedulerError(f"invalid empty family key in {source}")
            if not isinstance(spec, dict):
                raise SchedulerError(f"manifest family {fam_name!r} must be a JSON object in {source}")
            if "concurrent_safe" in spec and not isinstance(spec["concurrent_safe"], bool):
                raise SchedulerError(
                    f"manifest family {fam_name!r} concurrent_safe must be a boolean, "
                    f"got {type(spec['concurrent_safe']).__name__} ({spec['concurrent_safe']!r}) in {source}"
                )
            if "jobs_max" in spec:
                if not _is_strict_int(spec["jobs_max"]) or int(spec["jobs_max"]) < 1:  # type: ignore[arg-type]
                    raise SchedulerError(
                        f"manifest family {fam_name!r} jobs_max must be a positive integer in {source}"
                    )
            if "phase" in spec and not _is_strict_int(spec["phase"]):
                raise SchedulerError(f"manifest family {fam_name!r} phase must be an integer in {source}")
            if "expected_gate_skip" in spec and spec["expected_gate_skip"] is not None:
                if not isinstance(spec["expected_gate_skip"], str):
                    raise SchedulerError(
                        f"manifest family {fam_name!r} expected_gate_skip must be a string in {source}"
                    )

    tests_map = data.get("tests")
    if isinstance(tests_map, dict):
        for base, entry in tests_map.items():
            if not isinstance(entry, dict):
                raise SchedulerError(f"manifest test entry {base!r} must be a JSON object in {source}")
            if "proven_isolated" in entry and not isinstance(entry["proven_isolated"], bool):
                raise SchedulerError(
                    f"manifest entry {base} proven_isolated must be a boolean, "
                    f"got {type(entry['proven_isolated']).__name__} ({entry['proven_isolated']!r}) in {source}"
                )
            sub = entry.get("portable_parallel_sublane")
            if sub is not None and (not _is_strict_int(sub) or sub not in (1, 2)):
                raise SchedulerError(
                    f"manifest entry {base} portable_parallel_sublane must be 1, 2, or null in {source}"
                )
            for wt_key in ("weight_ms", "lint_weight_ms"):
                wt_val = entry.get(wt_key)
                if wt_val is not None and (not _is_strict_int(wt_val) or int(wt_val) < 0):  # type: ignore[arg-type]
                    raise SchedulerError(
                        f"manifest entry {base} {wt_key} must be a nonnegative integer or null in {source}"
                    )
            fam = entry.get("family")
            if fam is not None and (not isinstance(fam, str) or not fam.strip()):
                raise SchedulerError(f"manifest entry {base} family must be a non-empty string in {source}")
            triggers = entry.get("extra_triggers")
            if triggers is not None and (
                not isinstance(triggers, list) or not all(isinstance(t, str) for t in triggers)
            ):
                raise SchedulerError(f"manifest entry {base} extra_triggers must be a list of strings in {source}")

    lanes = data.get("lanes")
    if lanes is not None:
        if not isinstance(lanes, dict):
            raise SchedulerError(f"manifest lanes must be a JSON object in {source}")
        for lane_name, cfg in lanes.items():
            if not isinstance(cfg, dict):
                raise SchedulerError(f"manifest lane {lane_name!r} must be a JSON object in {source}")
            for k, v in cfg.items():
                min_val = 1 if k in ("shards", "jobs", "effective_jobs") else 0
                if not _is_strict_int(v) or int(v) < min_val:  # type: ignore[arg-type]
                    bound = "positive" if min_val == 1 else "nonnegative"
                    raise SchedulerError(f"manifest lane {lane_name!r}.{k} must be a {bound} integer in {source}")

    lint_weights = data.get("lint_weights")
    if lint_weights is not None:
        if not isinstance(lint_weights, dict):
            raise SchedulerError(f"manifest lint_weights must be a JSON object in {source}")
        for lk, lv in lint_weights.items():
            if not isinstance(lk, str) or not lk.strip() or not _is_strict_int(lv) or int(lv) < 0:  # type: ignore[arg-type]
                raise SchedulerError(f"manifest lint_weights[{lk!r}] must be a nonnegative integer in {source}")

    path_rules = data.get("path_rules")
    if path_rules is not None:
        if not isinstance(path_rules, list):
            raise SchedulerError(f"manifest path_rules must be a JSON array in {source}")
        fam_keys = set(families.keys()) if isinstance(families, dict) else set()
        for idx, rule in enumerate(path_rules):
            if not isinstance(rule, dict):
                raise SchedulerError(f"invalid path rule #{idx} in {source}: expected object")
            glob_pat = rule.get("glob")
            action = rule.get("action")
            targets = rule.get("targets", [])
            if not isinstance(glob_pat, str) or not glob_pat.strip():
                raise SchedulerError(f"invalid path rule #{idx} in {source}: missing glob")
            if action not in ("ignore", "families", "tests", "escalate_portable"):
                raise SchedulerError(f"invalid path rule #{idx} in {source}: unknown action {action!r}")
            if not isinstance(targets, list) or not all(isinstance(t, str) and t.strip() for t in targets):
                raise SchedulerError(f"invalid path rule #{idx} in {source}: targets must be non-empty strings")
            if action == "families" and fam_keys:
                for tgt in targets:
                    if tgt not in fam_keys:
                        raise SchedulerError(
                            f"invalid path rule #{idx} in {source}: unknown family target {tgt!r}"
                        )
            elif action == "tests":
                for tgt in targets:
                    base = tgt[len("tests/") :] if tgt.startswith("tests/") else tgt
                    if "/" in base or not re.fullmatch(r"[A-Za-z0-9._-]+\.test\.sh", base):
                        raise SchedulerError(
                            f"invalid path rule #{idx} in {source}: invalid test target {tgt!r}"
                        )


def _load_manifest(
    repo_root: Path,
    manifest_path: Path | None,
    *,
    require_exists: bool = False,
) -> dict[str, object]:
    path = manifest_path if manifest_path is not None else (repo_root / "tests" / "manifest.json")
    if not path.is_file():
        if require_exists:
            raise SchedulerError(f"manifest not found: {path}")
        fallback = Path(__file__).resolve().parent.parent / "tests" / "manifest.json"
        if manifest_path is None and fallback.is_file():
            path = fallback
        else:
            return _default_manifest()
    try:
        data = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=_strict_no_duplicate_keys)
    except (OSError, json.JSONDecodeError) as exc:
        raise SchedulerError(f"invalid manifest {path}: {exc}") from exc
    if not isinstance(data, dict) or data.get("schema_version") != 1 or isinstance(data.get("schema_version"), bool):
        raise SchedulerError(f"unsupported manifest schema_version in {path}")
    data["tests"] = _normalize_manifest_tests(data.get("tests"), path)
    _validate_manifest_schema(data, path)
    return data


def _disk_tests(repo_root: Path) -> list[str]:
    tests_dir = repo_root / "tests"
    if not tests_dir.is_dir():
        return []
    return sorted(f"tests/{p.name}" for p in tests_dir.glob("*.test.sh") if p.is_file())


def _normalize_script_path(repo_root: Path, raw: str) -> str:
    if raw.startswith("/"):
        try:
            rel = Path(raw).resolve().relative_to(repo_root.resolve())
            s = rel.as_posix()
            if s.startswith("tests/"):
                return s
        except ValueError:
            pass
        return raw
    trimmed = raw[2:] if raw.startswith("./") else raw
    if trimmed.startswith("tests/"):
        return trimmed
    if trimmed.endswith(".test.sh") and (repo_root / "tests" / trimmed).is_file():
        return f"tests/{trimmed}"
    return trimmed


def _lpt_pack(
    weighted_paths: Sequence[tuple[int, str]],
    shards: int,
) -> list[list[tuple[int, str]]]:
    if shards < 1:
        shards = 1
    ordered = sorted(weighted_paths, key=lambda item: (-item[0], item[1]))
    bins: list[list[tuple[int, str]]] = [[] for _ in range(shards)]
    loads = [0] * shards
    counts = [0] * shards
    for weight, path in ordered:
        best = 0
        for idx in range(1, shards):
            if loads[idx] < loads[best] or (loads[idx] == loads[best] and counts[idx] < counts[best]):
                best = idx
        loads[best] += weight
        counts[best] += 1
        bins[best].append((weight, path))
    return bins


def _lpt_makespan(weights: Sequence[int], bins_count: int) -> int:
    if bins_count < 1:
        bins_count = 1
    loads = [0] * bins_count
    for w in sorted(weights, reverse=True):
        best = 0
        for idx in range(1, bins_count):
            if loads[idx] < loads[best]:
                best = idx
        loads[best] += w
    return max(loads, default=0)


def _family_pure_lpt_pack(
    items: Sequence[tuple[str, int, str]],
    shards: int,
) -> list[list[str]]:
    if shards < 1:
        shards = 1
    if not items:
        return [[] for _ in range(shards)]
    fam_sums: dict[str, int] = {}
    fam_counts: dict[str, int] = {}
    for fam, wt, _ in items:
        fam_sums[fam] = fam_sums.get(fam, 0) + wt
        fam_counts[fam] = fam_counts.get(fam, 0) + 1
    ordered_fams = sorted(fam_sums.keys(), key=lambda f: (-fam_sums[f], f))
    ordered_items = sorted(items, key=lambda row: (-row[1], row[2]))

    if shards >= len(ordered_fams):
        alloc = {f: 1 for f in ordered_fams}
        used = len(ordered_fams)
        while used < shards:
            best_fam = ""
            best_avg = -1.0
            for f in ordered_fams:
                if alloc[f] >= fam_counts[f]:
                    continue
                avg = fam_sums[f] / alloc[f]
                if not best_fam or avg > best_avg:
                    best_fam = f
                    best_avg = avg
            if not best_fam:
                break
            alloc[best_fam] += 1
            used += 1
        result: list[list[str]] = []
        for f in ordered_fams:
            k = alloc[f]
            fam_items = [(wt, path) for fam, wt, path in ordered_items if fam == f]
            packed = _lpt_pack(fam_items, k)
            for b in packed:
                result.append([p for _, p in b])
        while len(result) < shards:
            result.append([])
        return result

    loads = [0] * shards
    counts = [0] * shards
    fam_bin: dict[str, int] = {}
    for f in ordered_fams:
        best = 0
        for idx in range(1, shards):
            if loads[idx] < loads[best] or (loads[idx] == loads[best] and counts[idx] < counts[best]):
                best = idx
        fam_bin[f] = best
        loads[best] += fam_sums[f]
        counts[best] += fam_counts[f]
    bins: list[list[str]] = [[] for _ in range(shards)]
    for fam, _, path in ordered_items:
        bins[fam_bin[fam]].append(path)
    return bins


class _RepoDependencyScanner:
    """In-memory multi-language dependency and reference scanner for --changed."""

    _SHELL_SOURCE_RE = re.compile(r"^[ \t]*(?:\.|source)[ \t]+(.+)$", re.M)
    _SHELLCHECK_SOURCE_RE = re.compile(r"^[ \t]*#[ \t]*shellcheck[ \t]+source=([^\s#]+)", re.M)
    _SH_TOKEN_RE = re.compile(r"[A-Za-z0-9._-]+\.sh")
    _JS_IMPORT_RE = re.compile(
        r"""(?:(?:import|export)\s+(?:[^'"]*?\s+from\s+)?|require\s*\(\s*|import\s*\(\s*)['"]([^'"]+)['"]"""
    )
    _REPO_PATH_RE = re.compile(
        r"""(?<![A-Za-z0-9_./-])((?:bin|tests|\.agents/skills|skills|docs|\.pi|\.omp|\.claude|\.dsh)/[A-Za-z0-9_./-]+)"""
    )

    def __init__(self, repo_root: Path) -> None:
        self.repo_root = repo_root
        self.test_texts: dict[str, str] = {}
        self.helper_texts: dict[str, str] = {}
        self.helper_code_texts: dict[str, str] = {}
        self.test_source_edges: list[tuple[str, str]] = []
        self.base_libs: set[str] = set()
        self.bin_texts: dict[str, str] = {}
        self.other_texts: dict[str, str] = {}
        self.py_imports_by_file: dict[str, set[str]] = {}
        self.js_imports_by_file: dict[str, set[str]] = {}
        self.retired_tests: list[str] = []
        self._scan()

    def _read_text(self, path: Path) -> str | None:
        try:
            return path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return None

    def _scan(self) -> None:
        tests_dir = self.repo_root / "tests"
        if tests_dir.is_dir():
            for p in sorted(tests_dir.glob("*.sh")):
                if not p.is_file():
                    continue
                rel = f"tests/{p.name}"
                txt = self._read_text(p)
                if txt is None:
                    continue
                if p.name.endswith(".test.sh"):
                    self.test_texts[rel] = txt
                else:
                    self.helper_texts[rel] = txt
                    code_lines = [
                        ln for ln in txt.splitlines() if not ln.lstrip().startswith("#")
                    ]
                    self.helper_code_texts[rel] = "\n".join(code_lines)
                for match in self._SHELL_SOURCE_RE.finditer(txt):
                    sh_names = self._SH_TOKEN_RE.findall(match.group(1))
                    if sh_names:
                        self.test_source_edges.append((rel, f"tests/{sh_names[-1]}"))
                for match in self._SHELLCHECK_SOURCE_RE.finditer(txt):
                    target = _strip_dot_slash(match.group(1))
                    if target.startswith("tests/") and target.endswith(".sh"):
                        self.test_source_edges.append((rel, target))

            for ext in ("*.py", "*.mjs", "*.ts", "*.tsx", "*.mts", "*.cts", "*.js", "*.cjs"):
                for p in sorted(tests_dir.glob(ext)):
                    if not p.is_file():
                        continue
                    rel = f"tests/{p.name}"
                    txt = self._read_text(p)
                    if txt is not None:
                        self.other_texts[rel] = txt
                        if p.suffix == ".py":
                            self.py_imports_by_file[rel] = self._extract_py_deps(rel, txt)
                        else:
                            self.js_imports_by_file[rel] = self._extract_js_deps(rel, txt)

        self.base_libs = {"tests/lib.sh"}
        changed = True
        while changed:
            changed = False
            for src, dst in self.test_source_edges:
                if src in self.base_libs and dst not in self.base_libs:
                    self.base_libs.add(dst)
                    changed = True

        bin_dir = self.repo_root / "bin"
        if bin_dir.is_dir():
            for p in sorted(bin_dir.iterdir()):
                if p.is_file():
                    rel = f"bin/{p.name}"
                    txt = self._read_text(p)
                    if txt is not None:
                        self.bin_texts[rel] = txt
                        if p.suffix == ".py":
                            self.py_imports_by_file[rel] = self._extract_py_deps(rel, txt)
                        elif p.suffix in (".mjs", ".ts", ".tsx", ".mts", ".cts", ".js", ".cjs"):
                            self.js_imports_by_file[rel] = self._extract_js_deps(rel, txt)
            backends_dir = bin_dir / "backends"
            if backends_dir.is_dir():
                for p in sorted(backends_dir.iterdir()):
                    if p.is_file():
                        rel = f"bin/backends/{p.name}"
                        txt = self._read_text(p)
                        if txt is not None:
                            self.bin_texts[rel] = txt

        for sub in (".pi", ".omp", ".claude/mods", ".dsh"):
            d = self.repo_root / sub
            if d.is_dir():
                for p in sorted(d.rglob("*")):
                    if p.is_file() and p.suffix in (".ts", ".tsx", ".mts", ".cts", ".mjs", ".js", ".cjs", ".py"):
                        rel = p.relative_to(self.repo_root).as_posix()
                        txt = self._read_text(p)
                        if txt is not None:
                            self.other_texts[rel] = txt
                            if p.suffix == ".py":
                                self.py_imports_by_file[rel] = self._extract_py_deps(rel, txt)
                            else:
                                self.js_imports_by_file[rel] = self._extract_js_deps(rel, txt)

        retired_path = self.repo_root / "docs" / "guards" / "retired.json"
        if retired_path.is_file():
            try:
                rows = json.loads(retired_path.read_text(encoding="utf-8"))
                if isinstance(rows, list):
                    seen_rt: set[str] = set()
                    for row in rows:
                        if isinstance(row, dict):
                            rt = row.get("retirement_test")
                            if isinstance(rt, str) and rt and rt not in seen_rt:
                                seen_rt.add(rt)
                                self.retired_tests.append(rt)
            except (OSError, json.JSONDecodeError):
                pass

    def _extract_py_deps(self, rel_file: str, txt: str) -> set[str]:
        deps: set[str] = set()
        parent_dir = PurePosixPath(rel_file).parent
        try:
            tree = ast.parse(txt)
        except SyntaxError:
            tree = None
        if tree is not None:
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    for alias in node.names:
                        mod = alias.name.split(".")[0]
                        for cand in (f"bin/{mod}.py", f"tests/{mod}.py", f"{ (parent_dir / (mod + '.py')).as_posix() }"):
                            if (self.repo_root / cand).is_file():
                                deps.add(cand)
                elif isinstance(node, ast.ImportFrom) and node.module:
                    mod = node.module.split(".")[0]
                    for cand in (f"bin/{mod}.py", f"tests/{mod}.py", f"{ (parent_dir / (mod + '.py')).as_posix() }"):
                        if (self.repo_root / cand).is_file():
                            deps.add(cand)
                elif isinstance(node, ast.Call):
                    func_name = ""
                    if isinstance(node.func, ast.Name):
                        func_name = node.func.id
                    elif isinstance(node.func, ast.Attribute):
                        func_name = node.func.attr
                    if func_name in ("sibling", "run_path", "spec_from_file_location"):
                        for arg in node.args:
                            if isinstance(arg, ast.Constant) and isinstance(arg.value, str):
                                val = arg.value
                                for cand in (
                                    _strip_dot_slash(val),
                                    f"bin/{Path(val).name}",
                                    f"tests/{Path(val).name}",
                                ):
                                    if (self.repo_root / cand).is_file():
                                        deps.add(cand)
                elif isinstance(node, ast.Constant) and isinstance(node.value, str):
                    for m in self._REPO_PATH_RE.finditer(node.value):
                        cand = m.group(1)
                        if (self.repo_root / cand).exists():
                            deps.add(cand)
        return deps

    def _extract_js_deps(self, rel_file: str, txt: str) -> set[str]:
        deps: set[str] = set()
        parent = PurePosixPath(rel_file).parent
        for match in self._JS_IMPORT_RE.finditer(txt):
            spec = match.group(1)
            if spec.startswith("."):
                resolved = os.path.normpath((parent / spec).as_posix())
                base_stems = [resolved]
                for js_ext in (".js", ".mjs", ".cjs", ".jsx"):
                    if resolved.endswith(js_ext):
                        base_stems.append(resolved[: -len(js_ext)])
                        break
                for stem in base_stems:
                    for suffix in (
                        "",
                        ".ts",
                        ".tsx",
                        ".mts",
                        ".cts",
                        ".mjs",
                        ".js",
                        ".cjs",
                        "/index.ts",
                        "/index.tsx",
                        "/index.mts",
                        "/index.mjs",
                        "/index.js",
                    ):
                        cand = stem + suffix
                        if (self.repo_root / cand).is_file():
                            deps.add(cand)
            else:
                for m in self._REPO_PATH_RE.finditer(spec):
                    cand = m.group(1)
                    if (self.repo_root / cand).exists():
                        deps.add(cand)
        return deps

    def reverse_module_importers(self, rel_paths: Sequence[str]) -> list[str]:
        """Return every scanned JS/TS/Python file that directly or transitively imports any path in rel_paths."""
        seed = [p for p in rel_paths if p]
        if not seed:
            return []
        reached: set[str] = set(seed)
        importers: list[str] = []
        importers_seen: set[str] = set()
        all_graphs = (self.py_imports_by_file, self.js_imports_by_file)
        grown = True
        while grown:
            grown = False
            for graph in all_graphs:
                for importer, deps in graph.items():
                    if importer in importers_seen:
                        continue
                    if any(
                        n == d or (importer.startswith("tests/") and Path(d).name == n)
                        for n in reached
                        for d in deps
                    ):
                        importers_seen.add(importer)
                        importers.append(importer)
                        reached.add(importer)
                        if importer.startswith("tests/"):
                            reached.add(Path(importer).name)
                        grown = True
        return sorted(importers)

    def tests_naming(self, needles: Sequence[str]) -> list[str]:
        active = [n for n in needles if n]
        if not active:
            return []

        for importer in self.reverse_module_importers(active):
            if importer not in active:
                active.append(importer)
            if importer.startswith("tests/"):
                bname = Path(importer).name
                if bname not in active:
                    active.append(bname)

        seen_helpers: set[str] = set()
        grown = True
        while grown:
            grown = False
            for h_rel, h_txt in self.helper_texts.items():
                if not h_rel.endswith("-helpers.sh") or h_rel in self.base_libs or h_rel in seen_helpers:
                    continue
                if any(n in h_txt for n in active):
                    seen_helpers.add(h_rel)
                    active.append(Path(h_rel).name)
                    grown = True

        existing_sh = set(self.test_texts.keys()) | set(self.helper_texts.keys())
        named: set[str] = set()
        for t_rel, t_txt in self.test_texts.items():
            if any(n in t_txt for n in active):
                named.add(t_rel)
        for h_rel, h_code in self.helper_code_texts.items():
            if h_rel in self.base_libs:
                continue
            if any(n in h_code for n in active):
                named.add(h_rel)

        changed = True
        while changed:
            changed = False
            for src, dst in self.test_source_edges:
                if dst in existing_sh and dst not in self.base_libs and dst in named and src not in named:
                    named.add(src)
                    changed = True

        return sorted(p for p in named if p.endswith(".test.sh"))

    def bin_consumers_of(self, rel_path: str) -> list[str]:
        needle = Path(rel_path).name
        stem = Path(rel_path).stem
        consumers: set[str] = set()
        for b_rel, b_txt in self.bin_texts.items():
            if b_rel == rel_path or Path(b_rel).name == needle:
                continue
            if needle in b_txt:
                consumers.add(b_rel)
                continue
            if rel_path.endswith(".py") and b_rel in self.py_imports_by_file:
                if rel_path in self.py_imports_by_file[b_rel] or f"bin/{stem}.py" in self.py_imports_by_file[b_rel]:
                    consumers.add(b_rel)
            if rel_path.endswith((".ts", ".mjs", ".js")) and b_rel in self.js_imports_by_file:
                if rel_path in self.js_imports_by_file[b_rel]:
                    consumers.add(b_rel)
        return sorted(consumers)

    def retirement_tests_referencing(self, needle: str) -> list[str]:
        matched: list[str] = []
        for rt in self.retired_tests:
            txt = self.test_texts.get(rt)
            if txt is None and (self.repo_root / rt).is_file():
                txt = self._read_text(self.repo_root / rt)
            if txt and needle in txt:
                matched.append(Path(rt).name)
        return sorted(set(matched))


def _family_for_basename(manifest: dict[str, object], basename: str) -> str:
    tests_map = manifest.get("tests")
    if isinstance(tests_map, dict):
        entry = tests_map.get(basename)
        if isinstance(entry, dict):
            fam = entry.get("family")
            if isinstance(fam, str) and fam:
                return fam
    return "unclassified"


def _expected_skip_for_family(manifest: dict[str, object], family: str) -> str:
    families = manifest.get("families")
    if isinstance(families, dict):
        spec = families.get(family)
        if isinstance(spec, dict):
            val = spec.get("expected_gate_skip")
            if isinstance(val, str) and val:
                return val
    return "none"


def _test_entry(manifest: dict[str, object], basename: str) -> dict[str, object]:
    tests_map = manifest.get("tests")
    if isinstance(tests_map, dict):
        entry = tests_map.get(basename)
        if isinstance(entry, dict):
            iso = entry.get("proven_isolated")
            if iso is not None and not isinstance(iso, bool):
                raise SchedulerError(f"manifest entry {basename} proven_isolated must be a boolean, got {type(iso).__name__} ({iso!r})")
            return entry
    return {
        "family": "unclassified",
        "weight_ms": None,
        "lint_weight_ms": None,
        "proven_isolated": False,
        "portable_parallel_sublane": None,
        "extra_triggers": [],
    }


def _lane_default_weight(manifest: dict[str, object], lane_key: str, fallback: int) -> int:
    lanes = manifest.get("lanes")
    if isinstance(lanes, dict):
        cfg = lanes.get(lane_key)
        if isinstance(cfg, dict):
            val = cfg.get("default_weight_ms")
            if _is_strict_int(val) and int(val) >= 0:  # type: ignore[arg-type]
                return int(val)  # type: ignore[arg-type]
    return fallback


def _weight_for_script(
    manifest: dict[str, object],
    rel_path: str,
    *,
    lane_context: str | None = None,
) -> int:
    base = Path(rel_path).name
    entry = _test_entry(manifest, base)
    w = entry.get("weight_ms")
    if _is_strict_int(w) and int(w) >= 0:  # type: ignore[arg-type]
        return int(w)  # type: ignore[arg-type]
    if lane_context and lane_context.startswith("portable-family-parallel"):
        return _lane_default_weight(manifest, "portable_family_parallel", DEFAULT_FP_WEIGHT)
    if lane_context and lane_context.startswith("real-herdr"):
        return _lane_default_weight(manifest, "real_herdr", DEFAULT_HERDR_WEIGHT)
    return _lane_default_weight(manifest, "portable_serial", DEFAULT_SERIAL_WEIGHT)


def _known_lanes(manifest: dict[str, object]) -> list[str]:
    lanes_cfg = manifest.get("lanes") if isinstance(manifest.get("lanes"), dict) else {}
    fp_shards = int((lanes_cfg.get("portable_family_parallel") or {}).get("shards", 8))  # type: ignore[union-attr]
    serial_shards = int((lanes_cfg.get("portable_serial") or {}).get("shards", 14))  # type: ignore[union-attr]
    herdr_shards = int((lanes_cfg.get("real_herdr") or {}).get("shards", 3))  # type: ignore[union-attr]
    out = ["portable-parallel-1", "portable-parallel-2", "portable-family-parallel"]
    out.extend(f"portable-family-parallel-{i}of{fp_shards}" for i in range(1, fp_shards + 1))
    out.append("portable-serial")
    out.extend(f"portable-serial-{i}of{serial_shards}" for i in range(1, serial_shards + 1))
    out.append("real-herdr-gated")
    out.extend(f"real-herdr-gated-{i}of{herdr_shards}" for i in range(1, herdr_shards + 1))
    return out


def _concurrent_safe_families(manifest: dict[str, object]) -> list[str]:
    families = manifest.get("families")
    if not isinstance(families, dict):
        return []
    safe: list[tuple[int, str]] = []
    for name, spec in families.items():
        if not isinstance(spec, dict):
            continue
        cs = spec.get("concurrent_safe")
        if cs is not None and not isinstance(cs, bool):
            raise SchedulerError(
                f"manifest family {name!r} concurrent_safe must be a boolean, got {type(cs).__name__} ({cs!r})"
            )
        if cs is True:
            safe.append((int(spec.get("phase", 99)), name))
    safe.sort(key=lambda pair: (pair[0], pair[1]))
    return [name for _, name in safe]


def _resolve_lane_selection(
    manifest: dict[str, object],
    disk: Sequence[str],
    lane: str,
    shard: tuple[int, int] | None,
) -> tuple[list[str], str]:
    lanes_cfg = manifest.get("lanes") if isinstance(manifest.get("lanes"), dict) else {}
    pp_cfg = lanes_cfg.get("portable_parallel") if isinstance(lanes_cfg, dict) else {}
    ps_cfg = lanes_cfg.get("portable_serial") if isinstance(lanes_cfg, dict) else {}
    fp_cfg = lanes_cfg.get("portable_family_parallel") if isinstance(lanes_cfg, dict) else {}
    rh_cfg = lanes_cfg.get("real_herdr") if isinstance(lanes_cfg, dict) else {}

    pp_shards = int((pp_cfg or {}).get("shards", 2))  # type: ignore[union-attr]
    ps_shards = int((ps_cfg or {}).get("shards", 14))  # type: ignore[union-attr]
    fp_shards = int((fp_cfg or {}).get("shards", 8))  # type: ignore[union-attr]
    rh_shards = int((rh_cfg or {}).get("shards", 3))  # type: ignore[union-attr]

    norm = lane.replace("_", "-")
    parsed_shard = shard

    def parse_embedded(prefix: str, configured: int, label: str) -> int:
        spec = norm[len(prefix) :]
        if "of" not in spec:
            raise SchedulerError(f"unknown lane '{lane}' (see --list-lanes)")
        idx_s, cnt_s = spec.split("of", 1)
        if not idx_s.isdigit() or not cnt_s.isdigit():
            raise SchedulerError(f"unknown lane '{lane}' (see --list-lanes)")
        idx, cnt = int(idx_s), int(cnt_s)
        if cnt != configured:
            raise SchedulerError(
                f"lane '{lane}' asks for {cnt}{label} shards but this runner is configured for {configured} (see --list-lanes)"
            )
        if idx < 1 or idx > configured:
            raise SchedulerError(
                f"lane '{lane}' shard index is outside 1..{configured} (see --list-lanes)"
            )
        return idx

    def validate_tuple_shard(s: tuple[int, int], configured: int) -> int:
        idx, cnt = s
        if cnt != configured:
            raise SchedulerError(
                f"lane '{lane}' asks for {cnt} shards but this runner is configured for {configured} (see --list-lanes)"
            )
        if idx < 1 or idx > configured:
            raise SchedulerError(
                f"lane '{lane}' shard index is outside 1..{configured} (see --list-lanes)"
            )
        return idx

    disk_set = set(disk)
    safe_set = set(_concurrent_safe_families(manifest))

    if norm in ("portable-parallel-1", "portable-parallel-2") or (
        norm == "portable-parallel" and parsed_shard is not None
    ):
        if parsed_shard is not None and norm != "portable-parallel":
            raise SchedulerError(f"--shard cannot be combined with already-sharded lane '{lane}'")
        if parsed_shard is not None and norm == "portable-parallel":
            sub = validate_tuple_shard(parsed_shard, pp_shards)
        else:
            sub = 1 if norm.endswith("-1") else 2
        candidates = [
            p
            for p in disk
            if _test_entry(manifest, Path(p).name).get("proven_isolated") is True
            and _test_entry(manifest, Path(p).name).get("portable_parallel_sublane") == sub
        ]
        candidates.sort(
            key=lambda p: (-_weight_for_script(manifest, p, lane_context=f"portable-parallel-{sub}"), p)
        )
        if not candidates:
            raise SchedulerError(f"lane '{lane}' selected no tests")
        return candidates, f"portable-parallel-{sub}"

    if norm == "portable-family-parallel" or norm.startswith("portable-family-parallel-"):
        if parsed_shard is not None and norm != "portable-family-parallel":
            raise SchedulerError(f"--shard cannot be combined with already-sharded lane '{lane}'")
        fp_items: list[tuple[str, int, str]] = []
        fp_plain: list[str] = []
        for p in disk:
            entry = _test_entry(manifest, Path(p).name)
            fam = str(entry.get("family") or "unclassified")
            if fam == "real-herdr-gated" or entry.get("proven_isolated") is True or fam not in safe_set:
                continue
            fp_plain.append(p)
            fp_items.append((fam, _weight_for_script(manifest, p, lane_context="portable-family-parallel"), p))
        if norm == "portable-family-parallel" and parsed_shard is None:
            if not fp_plain:
                raise SchedulerError(f"lane '{lane}' selected no tests")
            return fp_plain, "portable-family-parallel"
        idx = (
            validate_tuple_shard(parsed_shard, fp_shards)
            if parsed_shard is not None and norm == "portable-family-parallel"
            else parse_embedded("portable-family-parallel-", fp_shards, "")
        )
        bins = _family_pure_lpt_pack(fp_items, fp_shards)
        chosen = [p for p in bins[idx - 1] if p in disk_set]
        if not chosen:
            raise SchedulerError(f"lane '{lane}' selected no tests")
        return chosen, f"portable-family-parallel-{idx}of{fp_shards}"

    if norm == "portable-serial" or norm.startswith("portable-serial-"):
        if parsed_shard is not None and norm != "portable-serial":
            raise SchedulerError(f"--shard cannot be combined with already-sharded lane '{lane}'")
        serial_plain: list[str] = []
        serial_weighted: list[tuple[int, str]] = []
        for p in disk:
            entry = _test_entry(manifest, Path(p).name)
            fam = str(entry.get("family") or "unclassified")
            if fam == "real-herdr-gated" or entry.get("proven_isolated") is True or fam in safe_set:
                continue
            serial_plain.append(p)
            serial_weighted.append((_weight_for_script(manifest, p, lane_context="portable-serial"), p))
        if norm == "portable-serial" and parsed_shard is None:
            if not serial_plain:
                raise SchedulerError(f"lane '{lane}' selected no tests")
            return serial_plain, "portable-serial"
        idx = (
            validate_tuple_shard(parsed_shard, ps_shards)
            if parsed_shard is not None and norm == "portable-serial"
            else parse_embedded("portable-serial-", ps_shards, " portable serial")
        )
        bins = _lpt_pack(serial_weighted, ps_shards)
        chosen = [p for _, p in bins[idx - 1] if p in disk_set]
        if not chosen:
            raise SchedulerError(f"lane '{lane}' selected no tests")
        return chosen, f"portable-serial-{idx}of{ps_shards}"

    if norm in ("real-herdr-gated", "real-herdr") or norm.startswith("real-herdr-gated-") or norm.startswith("real-herdr-"):
        if parsed_shard is not None and norm not in ("real-herdr-gated", "real-herdr"):
            raise SchedulerError(f"--shard cannot be combined with already-sharded lane '{lane}'")
        herdr_plain = [
            p for p in disk if _family_for_basename(manifest, Path(p).name) == "real-herdr-gated"
        ]
        if norm in ("real-herdr-gated", "real-herdr") and parsed_shard is None:
            if not herdr_plain:
                raise SchedulerError(f"lane '{lane}' selected no tests")
            return herdr_plain, "real-herdr-gated"
        if parsed_shard is not None and norm in ("real-herdr-gated", "real-herdr"):
            idx = validate_tuple_shard(parsed_shard, rh_shards)
        elif norm.startswith("real-herdr-gated-"):
            idx = parse_embedded("real-herdr-gated-", rh_shards, "")
        else:
            idx = parse_embedded("real-herdr-", rh_shards, "")
        weighted = [
            (_weight_for_script(manifest, p, lane_context="real-herdr-gated"), p)
            for p in herdr_plain
        ]
        bins = _lpt_pack(weighted, rh_shards)
        chosen = [p for _, p in bins[idx - 1] if p in disk_set]
        if not chosen:
            raise SchedulerError(f"lane '{lane}' selected no tests")
        return chosen, f"real-herdr-gated-{idx}of{rh_shards}"

    raise SchedulerError(f"unknown lane '{lane}' (see --list-lanes)")


def _git_merge_base(repo_root: Path, base_ref: str) -> str:
    verify = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "--verify", base_ref],
        capture_output=True,
        text=True,
        check=False,
    )
    if verify.returncode != 0:
        raise SchedulerError(f"changed-file base ref not found: {base_ref} (pass --base <ref>)")
    merged = subprocess.run(
        ["git", "-C", str(repo_root), "merge-base", base_ref, "HEAD"],
        capture_output=True,
        text=True,
        check=False,
    )
    commit = merged.stdout.strip()
    if merged.returncode != 0 or not commit:
        raise SchedulerError(f"no merge base between {base_ref} and HEAD (pass --base <ref>)")
    return commit


def _git_changed_paths(repo_root: Path, merge_base: str) -> list[str]:
    paths: list[str] = []
    seen: set[str] = set()
    for cmd in (
        ["git", "-C", str(repo_root), "diff", "--name-only", merge_base, "HEAD"],
        ["git", "-C", str(repo_root), "diff", "--name-only", "HEAD"],
        ["git", "-C", str(repo_root), "ls-files", "--others", "--exclude-standard"],
    ):
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        for raw in proc.stdout.splitlines():
            clean = raw.strip()
            if clean and clean not in seen:
                seen.add(clean)
                paths.append(clean)
    return paths


def _diff_manifest_against_base(
    repo_root: Path,
    base_ref: str | None,
    current_manifest: dict[str, object],
) -> tuple[set[str], set[str]]:
    """Return (wanted_families, wanted_script_basenames) for a tests/manifest.json change."""
    if not base_ref:
        return set(), {"fm-test-run.test.sh"}
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "show", f"{base_ref}:tests/manifest.json"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return {"pure-contract-unit"}, set()
    try:
        old_manifest = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return {"pure-contract-unit"}, set()
    if not isinstance(old_manifest, dict):
        return {"pure-contract-unit"}, set()

    wanted_fams: set[str] = set()
    wanted_scripts: set[str] = set()
    for top_key in ("schema_version", "lanes", "families", "moved_treehouse_cases", "moved_treehouse_scripts", "path_rules"):
        if old_manifest.get(top_key) != current_manifest.get(top_key):
            wanted_fams.add("pure-contract-unit")
            wanted_scripts.add("fm-test-manifests.test.sh")
            wanted_scripts.add("fm-ci-workflow.test.sh")
            break
    if old_manifest.get("lint_weights") != current_manifest.get("lint_weights"):
        wanted_scripts.add("fm-lint.test.sh")

    old_raw = old_manifest.get("tests") if isinstance(old_manifest.get("tests"), dict) else {}
    old_tests = {
        (str(k)[len("tests/") :] if str(k).startswith("tests/") else str(k)): v
        for k, v in old_raw.items()  # type: ignore[union-attr]
    }
    new_raw = current_manifest.get("tests") if isinstance(current_manifest.get("tests"), dict) else {}
    new_tests = {
        (str(k)[len("tests/") :] if str(k).startswith("tests/") else str(k)): v
        for k, v in new_raw.items()  # type: ignore[union-attr]
    }
    all_keys = set(old_tests.keys()) | set(new_tests.keys())
    for key in sorted(all_keys):
        if old_tests.get(key) != new_tests.get(key):
            wanted_scripts.add(str(key))
    return wanted_fams, wanted_scripts


def _resolve_changed_selection(
    repo_root: Path,
    manifest: dict[str, object],
    scanner: _RepoDependencyScanner,
    changed_paths: Sequence[str],
    changed_base: str | None,
) -> tuple[list[str], list[str], list[str]]:
    """Resolve changed paths into (wanted_families, wanted_script_basenames, direct_only_script_basenames)."""
    wanted_families: list[str] = []
    wanted_scripts: list[str] = []
    direct_only_scripts: list[str] = []

    def add_fam(f: str) -> None:
        if f and f not in wanted_families:
            wanted_families.append(f)

    def add_scr(s: str) -> None:
        b = Path(s).name
        if b and b not in wanted_scripts:
            wanted_scripts.append(b)

    def add_direct_scr(s: str) -> None:
        b = Path(s).name
        if b and b not in direct_only_scripts:
            direct_only_scripts.append(b)

    def add_test_or_fam(test_path: str) -> None:
        b = Path(test_path).name
        fam = _family_for_basename(manifest, b)
        if fam == "unclassified":
            add_scr(b)
        else:
            add_fam(fam)

    tests_cfg = manifest.get("tests") if isinstance(manifest.get("tests"), dict) else {}
    path_rules = manifest.get("path_rules") if isinstance(manifest.get("path_rules"), list) else []

    def resolve_single_path(rel_path: str, visited_bins: set[str] | None = None) -> bool:
        p = _strip_dot_slash(rel_path.strip())
        if not p:
            return True

        if p == "tests/manifest.json":
            mf_fams, mf_scripts = _diff_manifest_against_base(repo_root, changed_base, manifest)
            for f in sorted(mf_fams):
                add_fam(f)
            for s in sorted(mf_scripts):
                add_direct_scr(s)
            return True

        if p.startswith("tests/") and p.endswith(".test.sh") and "/" not in p[len("tests/") :]:
            if (repo_root / p).is_file():
                add_scr(Path(p).name)
            else:
                for ref_test in scanner.tests_naming([Path(p).name]):
                    add_test_or_fam(ref_test)
            return True

        matched_any = False

        # Extra triggers per TestEntry
        if isinstance(tests_cfg, dict):
            for test_base, entry in tests_cfg.items():
                if not isinstance(entry, dict):
                    continue
                triggers = entry.get("extra_triggers")
                if isinstance(triggers, list) and any(
                    isinstance(pat, str) and _match_glob(pat, p) for pat in triggers
                ):
                    add_scr(test_base)
                    matched_any = True

        # Guard retirement cross-check: docs/guards/** schedules retired.json retirement_tests
        if p.startswith("docs/guards/"):
            for rt in scanner.retired_tests:
                add_scr(Path(rt).name)
                matched_any = True
        elif p.startswith("bin/ten-levels/") and not (
            p.startswith("bin/ten-levels/src/core/")
            or p.startswith("bin/ten-levels/src/levels/level05/")
            or p == "bin/ten-levels/tests/level05.test.ts"
        ):
            for rt_name in scanner.retirement_tests_referencing("bin/ten-levels/"):
                add_scr(rt_name)
                matched_any = True
        else:
            for rt_name in scanner.retirement_tests_referencing(p):
                add_scr(rt_name)
                matched_any = True

        # Ordered path_rules
        rule_matched = False
        rule_ignored = False
        for rule in path_rules:
            if not isinstance(rule, dict):
                continue
            glob_pat = rule.get("glob")
            action = rule.get("action")
            targets = rule.get("targets")
            if not isinstance(glob_pat, str) or not _match_glob(glob_pat, p):
                continue
            rule_matched = True
            matched_any = True
            if action == "ignore":
                rule_ignored = True
                break
            if action == "families" and isinstance(targets, list):
                for t in targets:
                    if isinstance(t, str):
                        add_fam(t)
            elif action == "tests" and isinstance(targets, list):
                for t in targets:
                    if isinstance(t, str):
                        add_scr(t)
            elif action == "escalate_portable":
                for fam_name in (manifest.get("families") or {}):  # type: ignore[union-attr]
                    if fam_name != "real-herdr-gated":
                        add_fam(str(fam_name))
            break

        if rule_ignored:
            return True

        # For matched path_rules on extension/JS/TS modules, still trace transitive
        # reverse module importers so cross-tree extension dependencies (e.g. .pi lib imported
        # by .omp extension) are never hidden by a curated rule.
        if rule_matched:
            if p.startswith((".pi/", ".omp/", ".claude/mods/", ".dsh/")) or p.endswith(
                (".ts", ".tsx", ".mts", ".cts", ".mjs", ".js", ".cjs")
            ):
                importers = scanner.reverse_module_importers([p])
                for ref_test in scanner.tests_naming([p] + importers):
                    add_scr(Path(ref_test).name)
            if not (
                p.startswith(".omp/")
                or p.startswith("bin/fm-slack")
                or p.startswith("bin/fm_slack")
                or p.startswith("bin/fm_refuse.")
            ):
                return True

        exists_on_disk = (repo_root / p).exists()

        # Nested fixtures tests/fixtures/<dir>/**
        if p.startswith("tests/fixtures/"):
            rem = p[len("tests/fixtures/") :]
            if "/" in rem:
                fdir = rem.split("/", 1)[0]
                if not (repo_root / "tests" / "fixtures" / fdir).is_dir():
                    return True
                refs = scanner.tests_naming([f"fixtures/{fdir}"])
                if refs:
                    for rt in refs:
                        add_test_or_fam(rt)
                    return True
                if matched_any:
                    return True
                return False

        # Shared top-level shell test helpers
        if p == "tests/git-config-helpers.sh":
            refs = scanner.tests_naming(["git-config-helpers.sh", "lib.sh", "herdr-test-safety.sh"])
            for rt in refs:
                add_test_or_fam(rt)
            return bool(refs) or matched_any or not exists_on_disk

        if p == "tests/wake-helpers.sh":
            refs = scanner.tests_naming(
                ["wake-helpers.sh", "fm-supervision-host-helpers.sh", "fm-watch-triage-helpers.sh"]
            )
            for rt in refs:
                add_test_or_fam(rt)
            return bool(refs) or matched_any or not exists_on_disk

        if p == "tests/git-lock-helpers.sh":
            refs = scanner.tests_naming(["git-lock-helpers.sh", "fm-teardown-helpers.sh"])
            for rt in refs:
                add_test_or_fam(rt)
            return bool(refs) or matched_any or not exists_on_disk

        if p in ("tests/lib.sh", "tests/fixtures.sh") or (
            p.startswith("tests/")
            and "/" not in p[len("tests/") :]
            and (p.endswith("-helpers.sh") or p.endswith("-fixture.sh"))
        ):
            refs = scanner.tests_naming([Path(p).name])
            for rt in refs:
                add_test_or_fam(rt)
            return bool(refs) or matched_any or not exists_on_disk

        # Unmapped bin/* paths: direct test references stay per-script; bin consumers recurse to completion
        if p.startswith("bin/"):
            if not exists_on_disk:
                return True
            seen_bins = visited_bins if visited_bins is not None else set()
            if p in seen_bins:
                return matched_any
            seen_bins.add(p)
            needle = Path(p).name
            stem = Path(p).stem
            needles = [p, needle]
            if p.endswith(".py"):
                needles.append(stem)
            direct_tests = scanner.tests_naming(needles)
            for dt in direct_tests:
                add_scr(Path(dt).name)
                matched_any = True
            for consumer in scanner.bin_consumers_of(p):
                if consumer not in seen_bins and resolve_single_path(consumer, seen_bins):
                    matched_any = True
            return matched_any

        # General path reference scan (e.g. tests/*.py, .pi/**, .omp/**, skills/**)
        needles = [p]
        if p.startswith("tests/") and "/" not in p[len("tests/") :]:
            needles.append(Path(p).name)
            if p.endswith(".py"):
                needles.append(Path(p).stem)
        refs = scanner.tests_naming(needles)
        for rt in refs:
            add_test_or_fam(rt)
            matched_any = True

        if matched_any or not exists_on_disk:
            return True
        return False

    for raw_path in changed_paths:
        if not resolve_single_path(raw_path):
            raise SchedulerError(f"no changed-test mapping for source path: {raw_path}")

    return wanted_families, wanted_scripts, direct_only_scripts


def _detect_cpu_count(override: int | None) -> int:
    if override is not None and override >= 1:
        return override
    n = os.cpu_count() or 1
    return n if n >= 1 else 1


def build_plan(
    request: PlanRequest,
    *,
    repo_root: Path,
    manifest_path: Path | None = None,
) -> ExecutionPlan:
    manifest = _load_manifest(repo_root, manifest_path)
    families_cfg = manifest.get("families") if isinstance(manifest.get("families"), dict) else {}
    lanes_cfg = manifest.get("lanes") if isinstance(manifest.get("lanes"), dict) else {}

    if request.query_mode == "list-families":
        return ExecutionPlan(
            status="ok",
            refusal_detail=None,
            effective_jobs=1,
            modeled_makespan_ms=0,
            batches=(),
            listing_lines=tuple(str(k) for k in families_cfg.keys()),
        )

    if request.query_mode == "list-lanes":
        return ExecutionPlan(
            status="ok",
            refusal_detail=None,
            effective_jobs=1,
            modeled_makespan_ms=0,
            batches=(),
            listing_lines=tuple(_known_lanes(manifest)),
        )

    if request.query_mode == "list-concurrent-safe-families":
        return ExecutionPlan(
            status="ok",
            refusal_detail=None,
            effective_jobs=1,
            modeled_makespan_ms=0,
            batches=(),
            listing_lines=tuple(_concurrent_safe_families(manifest)),
        )

    if request.shard is not None and request.lane is None:
        raise SchedulerError("--shard requires --lane")

    if request.query_mode == "concurrent-safe-family-jobs-max":
        fam = request.families[0] if request.families else ""
        spec = families_cfg.get(fam) if isinstance(families_cfg, dict) else None
        jobs_max = (
            int(spec.get("jobs_max", 1))
            if isinstance(spec, dict) and spec.get("concurrent_safe") is True
            else 1
        )
        return ExecutionPlan(
            status="ok",
            refusal_detail=None,
            effective_jobs=jobs_max,
            modeled_makespan_ms=0,
            batches=(),
            listing_lines=(str(jobs_max),),
        )

    disk = _disk_tests(repo_root)
    disk_set = set(disk)
    moved_map = (
        manifest.get("moved_treehouse_scripts")
        if isinstance(manifest.get("moved_treehouse_scripts"), dict)
        else {}
    )

    def proven_isolated_candidates() -> list[str]:
        declared = sorted(
            f"tests/{base}"
            for base, entry in (manifest.get("tests") or {}).items()  # type: ignore[union-attr]
            if isinstance(entry, dict) and entry.get("proven_isolated") is True
        )
        missing = [cand for cand in declared if cand not in disk_set]
        if missing:
            raise SchedulerError(
                "manifest-declared proven-isolated candidates missing on disk: " + ", ".join(missing)
            )
        return declared

    if request.query_mode == "list-proven-isolated":
        iso = proven_isolated_candidates()
        return ExecutionPlan(
            status="ok" if iso else "empty",
            refusal_detail=None,
            effective_jobs=1,
            modeled_makespan_ms=0,
            batches=(),
            listing_lines=tuple(iso),
        )

    selected: list[str] = []
    inherited_only: set[str] = set()
    moved_origin: dict[str, str] = {}
    lane_context: str | None = None

    def add_direct(raw_p: str) -> None:
        p = _normalize_script_path(repo_root, raw_p)
        inherited_only.discard(p)
        if p not in selected:
            selected.append(p)

    def add_inherited(raw_p: str, origin: str | None = None) -> None:
        if request.no_inherited:
            return
        p = _normalize_script_path(repo_root, raw_p)
        if p in selected:
            return
        selected.append(p)
        inherited_only.add(p)
        if origin:
            moved_origin[p] = origin

    def add_with_moved(raw_p: str) -> None:
        add_direct(raw_p)
        base = Path(raw_p).name
        moved = moved_map.get(base) if isinstance(moved_map, dict) else None
        if isinstance(moved, str) and moved and f"tests/{moved}" in disk_set:
            add_inherited(f"tests/{moved}", origin=base)

    # Determine selection
    if request.lane is not None:
        lane_scripts, lane_context = _resolve_lane_selection(
            manifest, disk, request.lane, request.shard
        )
        for s in lane_scripts:
            add_direct(s)
    elif request.proven_isolated_only:
        for cand in proven_isolated_candidates():
            add_direct(cand)
    elif request.families:
        for want_fam in request.families:
            if not want_fam:
                raise SchedulerError("--family requires a name")
            found = False
            for s in disk:
                if _family_for_basename(manifest, Path(s).name) == want_fam:
                    add_with_moved(s)
                    found = True
            if not found:
                raise SchedulerError(f"no tests mapped to family '{want_fam}'")
    elif request.changed or request.changed_paths is not None:
        if request.changed_paths is not None:
            c_paths = list(request.changed_paths)
            manifest_base = (
                _git_merge_base(repo_root, request.changed_base) if request.changed_base else None
            )
        else:
            manifest_base = _git_merge_base(repo_root, request.changed_base or "origin/main")
            c_paths = _git_changed_paths(repo_root, manifest_base)
        scanner = _RepoDependencyScanner(repo_root)
        wanted_fams, wanted_scrs, direct_only_scrs = _resolve_changed_selection(
            repo_root, manifest, scanner, c_paths, manifest_base
        )
        for fam in wanted_fams:
            for s in disk:
                if _family_for_basename(manifest, Path(s).name) == fam:
                    if fam == "real-treehouse":
                        add_inherited(s, origin="real-treehouse")
                    else:
                        add_with_moved(s)
        for scr_base in wanted_scrs:
            cand = f"tests/{scr_base}"
            if cand in disk_set:
                add_with_moved(cand)
        for scr_base in direct_only_scrs:
            cand = f"tests/{scr_base}"
            if cand in disk_set:
                add_direct(cand)
    elif request.explicit_paths:
        for ep in request.explicit_paths:
            add_direct(ep)
    else:
        for s in disk:
            add_direct(s)

    if request.exclude_families:
        ex_set = set(request.exclude_families)
        selected = [
            s for s in selected if _family_for_basename(manifest, Path(s).name) not in ex_set
        ]
        inherited_only &= set(selected)

    safe_fams = _concurrent_safe_families(manifest)
    safe_fam_set = set(safe_fams)

    def is_proven_isolated(p: str) -> bool:
        return p in disk_set and _test_entry(manifest, Path(p).name).get("proven_isolated") is True

    def allows_concurrency(p: str) -> bool:
        if is_proven_isolated(p):
            return True
        if p not in disk_set:
            return False
        fam = _family_for_basename(manifest, Path(p).name)
        return fam in safe_fam_set

    # Compute modeled makespan (same algorithm as --modeled-lane-ms)
    pp_cfg = lanes_cfg.get("portable_parallel") if isinstance(lanes_cfg, dict) else {}
    eff_bins = min(JOBS_HARD_CAP, max(1, int((pp_cfg or {}).get("effective_jobs", 3))))  # type: ignore[union-attr]
    phase_groups: dict[str, list[int]] = {}
    serial_sum = 0
    for s in selected:
        if is_proven_isolated(s):
            phase_groups.setdefault("isolated", []).append(
                _weight_for_script(manifest, s, lane_context="portable-parallel-1")
            )
        elif allows_concurrency(s):
            fam = _family_for_basename(manifest, Path(s).name)
            phase_groups.setdefault(f"family:{fam}", []).append(
                _weight_for_script(manifest, s, lane_context="portable-family-parallel")
            )
        else:
            serial_sum += _weight_for_script(manifest, s, lane_context="portable-serial")
    modeled_makespan = serial_sum + sum(
        _lpt_makespan(weights, eff_bins) for weights in phase_groups.values()
    )

    # Listing modes
    if request.query_mode == "list":
        return ExecutionPlan(
            status="ok" if selected else "empty",
            refusal_detail=None,
            effective_jobs=1,
            modeled_makespan_ms=modeled_makespan,
            batches=(),
            listing_lines=tuple(selected),
        )

    if request.query_mode == "list-scheduled":
        sched_sorted = sorted(
            selected,
            key=lambda s: (-_weight_for_script(manifest, s, lane_context=lane_context), s),
        )
        return ExecutionPlan(
            status="ok" if sched_sorted else "empty",
            refusal_detail=None,
            effective_jobs=1,
            modeled_makespan_ms=modeled_makespan,
            batches=(),
            listing_lines=tuple(sched_sorted),
        )

    if not selected:
        return ExecutionPlan(
            status="empty",
            refusal_detail=None,
            effective_jobs=1,
            modeled_makespan_ms=0,
            batches=(),
            listing_lines=(),
        )

    # Determine effective jobs & admission checks
    auto_concurrency = False
    is_auto_eligible_mode = (
        request.lane is None
        and not request.families
        and not request.proven_isolated_only
        and (request.changed or request.changed_paths is not None or bool(request.explicit_paths))
    )

    if request.requested_jobs is None:
        effective_jobs = 1
        if is_auto_eligible_mode:
            admissible = sum(1 for s in selected if allows_concurrency(s))
            if admissible > 1:
                cpus = _detect_cpu_count(request.cpu_count)
                effective_jobs = min(4, max(1, cpus))
                if effective_jobs > 1:
                    auto_concurrency = True
    else:
        if request.requested_jobs < 1 or request.requested_jobs > JOBS_HARD_CAP:
            raise SchedulerError(f"--jobs must be between 1 and {JOBS_HARD_CAP}")
        effective_jobs = request.requested_jobs

    inherited_notes: list[str] = []
    if effective_jobs > 1 and not auto_concurrency:
        if lane_context and (
            lane_context == "portable-serial" or lane_context.startswith("portable-serial-")
        ):
            return ExecutionPlan(
                status="unproven_serial_jobs",
                refusal_detail=lane_context,
                effective_jobs=effective_jobs,
                modeled_makespan_ms=modeled_makespan,
                batches=(),
                listing_lines=(),
            )
        for s in selected:
            if not allows_concurrency(s) and s in inherited_only:
                inherited_notes.append(
                    f"{s} entered this selection only as the holder of cases moved out of a selected script "
                    "and has no concurrency proof, so it runs in the serial phase after every concurrent phase"
                )
                continue
            if not allows_concurrency(s):
                return ExecutionPlan(
                    status="unproven_script_jobs",
                    refusal_detail=s,
                    effective_jobs=effective_jobs,
                    modeled_makespan_ms=modeled_makespan,
                    batches=(),
                    listing_lines=(),
                )
            if not is_proven_isolated(s):
                fam = _family_for_basename(manifest, Path(s).name)
                spec = families_cfg.get(fam) if isinstance(families_cfg, dict) else None
                fam_max = int(spec.get("jobs_max", 1)) if isinstance(spec, dict) else 1
                if effective_jobs > fam_max:
                    return ExecutionPlan(
                        status="exceeds_family_jobs_max",
                        refusal_detail=f"{fam}:{fam_max}",
                        effective_jobs=effective_jobs,
                        modeled_makespan_ms=modeled_makespan,
                        batches=(),
                        listing_lines=(),
                    )

    def make_item(s: str) -> PlannedItem:
        base = Path(s).name
        fam = _family_for_basename(manifest, base)
        return PlannedItem(
            path=s,
            basename=base,
            family=fam,
            weight_ms=_weight_for_script(manifest, s, lane_context=lane_context),
            expected_gate_skip=_expected_skip_for_family(manifest, fam),
            moved_case=moved_origin.get(s),
        )

    if effective_jobs == 1:
        serial_batch = PlannedBatch(
            phase=100,
            family="serial",
            jobs=1,
            items=tuple(make_item(s) for s in selected),
        )
        return ExecutionPlan(
            status="ok",
            refusal_detail=None,
            effective_jobs=1,
            modeled_makespan_ms=modeled_makespan,
            batches=(serial_batch,),
            listing_lines=tuple(selected),
            inherited_notes=tuple(inherited_notes),
            auto_concurrency=False,
        )

    # Group into phase 0 (proven_isolated), phases 1..K (concurrent-safe families), and phase 100 (serial tail)
    concurrent_by_phase: dict[int, tuple[str, list[PlannedItem]]] = {}
    serial_tail: list[PlannedItem] = []
    for s in selected:
        item = make_item(s)
        if allows_concurrency(s):
            if is_proven_isolated(s):
                ph = 0
                ph_fam = "proven-isolated"
            else:
                ph = safe_fams.index(item.family) + 1
                ph_fam = item.family
            concurrent_by_phase.setdefault(ph, (ph_fam, []))[1].append(item)
        else:
            serial_tail.append(item)

    batches: list[PlannedBatch] = []
    for ph in sorted(concurrent_by_phase.keys()):
        ph_fam, ph_items = concurrent_by_phase[ph]
        ph_items.sort(key=lambda it: (-it.weight_ms, it.path))
        if ph == 0:
            batch_jobs = effective_jobs
        else:
            spec = families_cfg.get(ph_fam) if isinstance(families_cfg, dict) else None
            fam_max = int(spec.get("jobs_max", 4)) if isinstance(spec, dict) else 4
            batch_jobs = min(effective_jobs, fam_max) if auto_concurrency else effective_jobs
        batches.append(
            PlannedBatch(
                phase=ph,
                family=ph_fam,
                jobs=batch_jobs,
                items=tuple(ph_items),
            )
        )
    if serial_tail:
        batches.append(
            PlannedBatch(
                phase=100,
                family="serial",
                jobs=1,
                items=tuple(serial_tail),
            )
        )

    return ExecutionPlan(
        status="ok",
        refusal_detail=None,
        effective_jobs=effective_jobs,
        modeled_makespan_ms=modeled_makespan,
        batches=tuple(batches),
        listing_lines=tuple(selected),
        inherited_notes=tuple(inherited_notes),
        auto_concurrency=auto_concurrency,
    )


def validate_coverage(
    *,
    repo_root: Path,
    manifest_path: Path | None = None,
) -> CoverageReport:
    manifest = _load_manifest(repo_root, manifest_path, require_exists=True)
    errors: list[str] = []

    disk = _disk_tests(repo_root)
    disk_basenames = {Path(p).name for p in disk}
    tests_cfg = manifest.get("tests")
    if not isinstance(tests_cfg, dict):
        raise SchedulerError("manifest.tests must be an object")

    manifest_basenames = set(tests_cfg.keys())
    missing_in_manifest = sorted(disk_basenames - manifest_basenames)
    extra_in_manifest = sorted(manifest_basenames - disk_basenames)
    if missing_in_manifest:
        errors.append(
            "coverage guard: tests/*.test.sh missing from manifest.tests: "
            + ", ".join(missing_in_manifest)
        )
    if extra_in_manifest:
        errors.append(
            "coverage guard: manifest.tests entries missing on disk: "
            + ", ".join(extra_in_manifest)
        )

    families_cfg = manifest.get("families") if isinstance(manifest.get("families"), dict) else {}
    lanes_cfg = manifest.get("lanes") if isinstance(manifest.get("lanes"), dict) else {}

    pp_cfg = (lanes_cfg.get("portable_parallel") if isinstance(lanes_cfg, dict) else None) or {}
    ps_cfg = (lanes_cfg.get("portable_serial") if isinstance(lanes_cfg, dict) else None) or {}
    fp_cfg = (lanes_cfg.get("portable_family_parallel") if isinstance(lanes_cfg, dict) else None) or {}
    rh_cfg = (lanes_cfg.get("real_herdr") if isinstance(lanes_cfg, dict) else None) or {}

    pp_jobs = int(pp_cfg.get("jobs", 3))
    pp_eff_cfg = int(pp_cfg.get("effective_jobs", 3))
    pp_effective_jobs = max(1, min(pp_jobs, pp_eff_cfg))
    pp_budget = int(pp_cfg.get("max_makespan_ms", DEFAULT_MAX_MAKESPAN))

    ps_shards = int(ps_cfg.get("shards", 14))
    ps_default = int(ps_cfg.get("default_weight_ms", DEFAULT_SERIAL_WEIGHT))
    ps_budget = int(ps_cfg.get("max_weight_ms", DEFAULT_MAX_SERIAL_WEIGHT))
    ps_max_unhinted_pct = int(ps_cfg.get("max_unhinted_percent", DEFAULT_MAX_UNHINTED_PCT))

    fp_shards = int(fp_cfg.get("shards", 8))
    fp_jobs = int(fp_cfg.get("jobs", 3))
    rh_shards = int(rh_cfg.get("shards", 3))

    p1_paths: list[str] = []
    p2_paths: list[str] = []
    proven_paths: list[str] = []

    for base in sorted(disk_basenames & manifest_basenames):
        entry = tests_cfg[base]
        if not isinstance(entry, dict):
            errors.append(f"coverage guard: manifest.tests[{base}] must be an object")
            continue
        fam = entry.get("family")
        if not isinstance(fam, str) or fam not in families_cfg:
            errors.append(f"coverage guard: {base} has unknown family '{fam}'")
        if fam == "moved-treehouse" and base != "fm-test-run-moved-treehouse.test.sh":
            errors.append(
                f"coverage guard: family 'moved-treehouse' is reserved for fm-test-run-moved-treehouse.test.sh (found on {base})"
            )
        iso_raw = entry.get("proven_isolated")
        if iso_raw is not None and not isinstance(iso_raw, bool):
            errors.append(
                f"coverage guard: {base} proven_isolated must be a boolean, got {type(iso_raw).__name__} ({iso_raw!r})"
            )
            iso = False
        else:
            iso = iso_raw is True
        sub = entry.get("portable_parallel_sublane")
        rel = f"tests/{base}"
        if sub is not None and (not _is_strict_int(sub) or sub not in (1, 2)):
            errors.append(f"coverage guard: {base} has invalid portable_parallel_sublane={sub}")
        if sub in (1, 2) and not iso:
            errors.append(
                f"coverage guard: {base} sets portable_parallel_sublane={sub} without proven_isolated=true"
            )
        if iso and sub not in (1, 2):
            errors.append(
                f"coverage guard: {base} has proven_isolated=true without portable_parallel_sublane in (1, 2)"
            )
        if iso:
            proven_paths.append(rel)
        if sub == 1:
            p1_paths.append(rel)
        elif sub == 2:
            p2_paths.append(rel)

    path_rules = manifest.get("path_rules") if isinstance(manifest.get("path_rules"), list) else []
    for idx, rule in enumerate(path_rules):
        if not isinstance(rule, dict):
            continue
        if rule.get("action") == "tests":
            for tgt in rule.get("targets") or ():
                if isinstance(tgt, str):
                    t_base = tgt[len("tests/") :] if tgt.startswith("tests/") else tgt
                    if t_base not in disk_basenames:
                        errors.append(
                            f"coverage guard: path_rules[{idx}] targets missing test {tgt!r}"
                        )

    retired_checked = 0
    retired_file = repo_root / "docs" / "guards" / "retired.json"
    if retired_file.is_file():
        try:
            raw_retired = json.loads(retired_file.read_text(encoding="utf-8"))
            retired_rows = raw_retired.get("retired") if isinstance(raw_retired, dict) else raw_retired
            if isinstance(retired_rows, list):
                for row in retired_rows:
                    if not isinstance(row, dict):
                        continue
                    rt = row.get("retirement_test")
                    if not isinstance(rt, str) or not rt:
                        continue
                    retired_checked += 1
                    if not (repo_root / rt).is_file():
                        errors.append(f"coverage guard: retired guard test missing on disk: {rt}")
                    elif Path(rt).name not in tests_cfg:
                        errors.append(f"coverage guard: retired guard test missing from manifest: {rt}")
        except (OSError, json.JSONDecodeError) as exc:
            errors.append(f"coverage guard: unreadable docs/guards/retired.json: {exc}")

    safe_set = set(_concurrent_safe_families(manifest))
    fp_items: list[tuple[str, int, str]] = []
    fp_all: list[str] = []
    serial_all: list[str] = []
    serial_weighted: list[tuple[int, str]] = []
    serial_unhinted = 0
    herdr_all: list[str] = []
    herdr_weighted: list[tuple[int, str]] = []

    proven_set = set(proven_paths)
    for p in disk:
        base = Path(p).name
        entry = _test_entry(manifest, base)
        fam = str(entry.get("family") or "unclassified")
        w = entry.get("weight_ms")
        if fam == "real-herdr-gated":
            herdr_all.append(p)
            herdr_weighted.append((w if _is_strict_int(w) else _lane_default_weight(manifest, "real_herdr", DEFAULT_HERDR_WEIGHT), p))
        elif p in proven_set:
            continue
        elif fam in safe_set:
            fp_all.append(p)
            fp_items.append((fam, w if _is_strict_int(w) else _lane_default_weight(manifest, "portable_family_parallel", DEFAULT_FP_WEIGHT), p))
        else:
            serial_all.append(p)
            if not _is_strict_int(w):
                serial_unhinted += 1
                serial_weighted.append((ps_default, p))
            else:
                serial_weighted.append((w, p))

    # Family-parallel shard checks
    if fp_all or fp_shards > 0:
        fp_bins = _family_pure_lpt_pack(fp_items, fp_shards)
        for idx, b in enumerate(fp_bins, start=1):
            if not b and fp_all:
                errors.append(
                    f"coverage guard: portable family-parallel shard {idx} of {fp_shards} is empty"
                )

    # Serial shard checks
    serial_max_ms = 0
    serial_indivisible_ms = 0
    serial_over = ""
    serial_bins = _lpt_pack(serial_weighted, ps_shards)
    for idx, b in enumerate(serial_bins, start=1):
        if not b and serial_all:
            errors.append(f"coverage guard: portable serial shard {idx} of {ps_shards} is empty")
            continue
        shard_sum = sum(w for w, _ in b)
        shard_largest = max((w for w, _ in b), default=0)
        if shard_sum > serial_max_ms:
            serial_max_ms = shard_sum
        if shard_largest > serial_indivisible_ms:
            serial_indivisible_ms = shard_largest
        if not serial_over and shard_sum > ps_budget and shard_sum > shard_largest:
            serial_over = (
                f"shard {idx} of {ps_shards} packs {shard_sum}ms above the {ps_budget}ms target "
                f"and beyond its own largest script ({shard_largest}ms)"
            )

    # Herdr shard checks
    herdr_bins = _lpt_pack(herdr_weighted, rh_shards)
    for idx, b in enumerate(herdr_bins, start=1):
        if not b and herdr_all:
            errors.append(f"coverage guard: real-herdr-gated shard {idx} of {rh_shards} is empty")

    # Union disjointness check
    union_list = p1_paths + p2_paths + fp_all + serial_all + herdr_all
    if sorted(union_list) != disk:
        errors.append(
            "coverage guard: union of portable shards + portable family-parallel + portable serial + Herdr must equal tests/*.test.sh"
        )

    if len(serial_all) > 0 and (serial_unhinted * 100) > (len(serial_all) * ps_max_unhinted_pct):
        errors.append(
            f"coverage guard: {serial_unhinted} of {len(serial_all)} portable serial scripts "
            f"have no measured duration hint (max {ps_max_unhinted_pct}%)"
        )

    if serial_over:
        errors.append(f"coverage guard: portable serial {serial_over}, so the excess is packing")

    # Portable-parallel metrics & makespan budget
    def sublane_stats(paths: Sequence[str]) -> tuple[int, int, list[int]]:
        hinted_sum = 0
        unhinted_cnt = 0
        makespan_weights: list[int] = []
        for p in paths:
            w = _test_entry(manifest, Path(p).name).get("weight_ms")
            if _is_strict_int(w):
                hinted_sum += w
                makespan_weights.append(w)
            else:
                unhinted_cnt += 1
                makespan_weights.append(ps_default)
        return hinted_sum, unhinted_cnt, makespan_weights

    p1_ms, p1_unhinted, p1_weights = sublane_stats(p1_paths)
    p2_ms, p2_unhinted, p2_weights = sublane_stats(p2_paths)
    parallel_max_ms = max(p1_ms, p2_ms)
    parallel_imbalance_ms = abs(p1_ms - p2_ms)
    parallel_unhinted = p1_unhinted + p2_unhinted
    p1_makespan = _lpt_makespan(p1_weights, pp_effective_jobs)
    p2_makespan = _lpt_makespan(p2_weights, pp_effective_jobs)
    parallel_makespan_ms = max(p1_makespan, p2_makespan)

    if parallel_unhinted > 0:
        errors.append(
            f"coverage guard: {parallel_unhinted} portable parallel members have no portable-parallel hint, "
            "so the lanes are packed on a guess"
        )
    if parallel_max_ms > 0 and (parallel_imbalance_ms * 20) > parallel_max_ms:
        errors.append(
            f"coverage guard: portable parallel lanes differ by {parallel_imbalance_ms}ms "
            f"against a {parallel_max_ms}ms worst lane, more than 5%"
        )
    if parallel_makespan_ms > pp_budget:
        errors.append(
            f"coverage guard: portable parallel shard models a {parallel_makespan_ms}ms makespan "
            f"packed into {pp_effective_jobs} bins, above the {pp_budget}ms budget"
        )

    return CoverageReport(
        ok=not errors,
        errors=tuple(errors),
        total=len(disk),
        parallel=len(p1_paths) + len(p2_paths),
        parallel_max_ms=parallel_max_ms,
        parallel_imbalance_ms=parallel_imbalance_ms,
        parallel_unhinted=p1_unhinted + p2_unhinted,
        parallel_jobs=pp_jobs,
        parallel_effective_jobs=pp_effective_jobs,
        parallel_makespan_ms=parallel_makespan_ms,
        parallel_budget_ms=pp_budget,
        family_parallel=len(fp_all),
        family_parallel_shards=fp_shards,
        family_parallel_jobs=fp_jobs,
        serial=len(serial_all),
        serial_shards=ps_shards,
        serial_unhinted=serial_unhinted,
        serial_max_ms=serial_max_ms,
        serial_budget_ms=ps_budget,
        serial_indivisible_ms=serial_indivisible_ms,
        herdr=len(herdr_all),
        herdr_shards=rh_shards,
        retired_tests_checked=retired_checked,
    )


def partition_lint(
    paths: Sequence[str],
    *,
    shard: tuple[int, int] | None,
    repo_root: Path,
    manifest_path: Path | None = None,
) -> LintPartition:
    manifest = _load_manifest(repo_root, manifest_path)
    default_wt = _lane_default_weight(manifest, "lint", DEFAULT_LINT_WEIGHT)
    tests_cfg = manifest.get("tests") if isinstance(manifest.get("tests"), dict) else {}
    lint_weights = (
        manifest.get("lint_weights") if isinstance(manifest.get("lint_weights"), dict) else {}
    )

    if shard is not None:
        selected_idx, total_shards = shard
        if total_shards < 1 or selected_idx < 1 or selected_idx > total_shards:
            raise SchedulerError(f"invalid lint shard specification: {selected_idx}/{total_shards}")
    else:
        selected_idx = None
        total_shards = 3

    indexed_items: list[tuple[int, int, str]] = []
    for order_idx, raw in enumerate(paths):
        norm = raw[2:] if raw.startswith("./") else raw
        try:
            rel_key = Path(norm).resolve().relative_to(repo_root.resolve()).as_posix()
        except ValueError:
            rel_key = norm
        wt: int | None = None
        if rel_key.startswith("tests/") and rel_key.endswith(".test.sh"):
            entry = tests_cfg.get(Path(rel_key).name) if isinstance(tests_cfg, dict) else None
            if isinstance(entry, dict) and _is_strict_int(entry.get("lint_weight_ms")):
                wt = int(entry["lint_weight_ms"])
        if wt is None and isinstance(lint_weights, dict):
            cand = lint_weights.get(rel_key)
            if _is_strict_int(cand):
                wt = cand
        if wt is None:
            wt = default_wt
        indexed_items.append((wt, order_idx, raw))

    indexed_items.sort(key=lambda row: (-row[0], row[1]))
    loads = [0] * total_shards
    bins: list[list[tuple[int, str]]] = [[] for _ in range(total_shards)]
    for wt, order_idx, raw in indexed_items:
        best = 0
        for candidate in range(1, total_shards):
            if loads[candidate] < loads[best]:
                best = candidate
        loads[best] += wt
        bins[best].append((order_idx, raw))

    shard_paths_list: list[tuple[str, ...]] = []
    for b in bins:
        b.sort(key=lambda pair: pair[0])
        shard_paths_list.append(tuple(p for _, p in b))

    if selected_idx is not None:
        selected_paths = shard_paths_list[selected_idx - 1]
    else:
        selected_paths = tuple(paths)

    return LintPartition(
        shards=total_shards,
        selected_shard=selected_idx,
        selected_paths=selected_paths,
        shard_paths=tuple(shard_paths_list),
        shard_loads_ms=tuple(loads),
    )


def _parse_shard_arg(raw: str | None) -> tuple[int, int] | None:
    if not raw:
        return None
    sep = "of" if "of" in raw else ("/" if "/" in raw else "")
    if not sep:
        raise SchedulerError(f"invalid shard '{raw}' (expected KofN or K/N)")
    left, right = raw.split(sep, 1)
    if not left.isdigit() or not right.isdigit():
        raise SchedulerError(f"invalid shard '{raw}' (expected positive integers)")
    return int(left), int(right)


def _cmd_plan(args: argparse.Namespace) -> int:
    repo_root = Path(args.repo_root).resolve()
    manifest_path = Path(args.manifest).resolve() if args.manifest else None
    shard = _parse_shard_arg(args.shard)
    req = PlanRequest(
        lane=args.lane,
        shard=shard,
        families=tuple(args.family or ()),
        explicit_paths=tuple(args.paths or ()),
        changed=bool(args.changed),
        changed_paths=tuple(args.changed_path) if args.changed_path is not None else None,
        changed_base=args.base,
        requested_jobs=args.jobs,
        query_mode=args.query_mode,
        all_tests=bool(args.all),
        proven_isolated_only=bool(args.proven_isolated),
        exclude_families=tuple(args.exclude_family or ()),
        no_inherited=bool(args.no_inherited),
        cpu_count=args.cpu_count,
    )
    plan = build_plan(req, repo_root=repo_root, manifest_path=manifest_path)

    if args.modeled_lane_ms:
        print(plan.modeled_makespan_ms)
        return 0

    if args.query_mode != "execute":
        for line in plan.listing_lines:
            print(line)
        return 0

    print(
        f"STATUS\t{plan.status}\t{plan.effective_jobs}\t{plan.modeled_makespan_ms}\t"
        f"{1 if plan.auto_concurrency else 0}\t{plan.refusal_detail or ''}"
    )
    for note in plan.inherited_notes:
        print(f"NOTE\t{note}")
    for batch in plan.batches:
        print(f"BATCH\t{batch.phase}\t{batch.family}\t{batch.jobs}")
        for item in batch.items:
            print(
                f"ITEM\t{batch.phase}\t{item.path}\t{item.basename}\t{item.family}\t"
                f"{item.weight_ms}\t{item.expected_gate_skip}\t{item.moved_case or ''}"
            )
    return 0


def _cmd_check_coverage(args: argparse.Namespace) -> int:
    repo_root = Path(args.repo_root).resolve()
    manifest_path = Path(args.manifest).resolve() if args.manifest else None
    report = validate_coverage(repo_root=repo_root, manifest_path=manifest_path)
    if not report.ok:
        for err in report.errors:
            print(f"fm-test-run: {err}", file=sys.stderr)
        return 2
    print(report.summary_line())
    return 0


def _cmd_lint_partition(args: argparse.Namespace) -> int:
    repo_root = Path(args.repo_root).resolve()
    manifest_path = Path(args.manifest).resolve() if args.manifest else None
    shard = _parse_shard_arg(args.shard)
    if args.paths:
        paths = list(args.paths)
    else:
        paths = [ln.rstrip("\n") for ln in sys.stdin if ln.rstrip("\n")]
    part = partition_lint(
        paths,
        shard=shard,
        repo_root=repo_root,
        manifest_path=manifest_path,
    )
    for p in part.selected_paths:
        print(p)
    return 0


def _write_junit_xml(
    out_path: Path,
    selection: str,
    duration_ms: int,
    scripts: Sequence[dict[str, object]],
) -> None:
    total = len(scripts)
    failures = sum(1 for s in scripts if int(s.get("exit") or 0) != 0)
    skipped = sum(1 for s in scripts if bool(s.get("gate_skip")))
    suite = ET.Element(
        "testsuite",
        {
            "name": selection or "fm-test-run",
            "tests": str(total),
            "failures": str(failures),
            "skipped": str(skipped),
            "time": f"{duration_ms / 1000.0:.3f}",
        },
    )
    for row in scripts:
        tc = ET.SubElement(
            suite,
            "testcase",
            {
                "classname": str(row.get("family") or "unclassified"),
                "name": str(row.get("path") or ""),
                "time": f"{int(row.get('duration_ms') or 0) / 1000.0:.3f}",
            },
        )
        exit_code = int(row.get("exit") or 0)
        if exit_code != 0:
            fail_el = ET.SubElement(tc, "failure", {"message": f"exit {exit_code}"})
            fail_el.text = f"script exited with status {exit_code}"
        elif bool(row.get("gate_skip")):
            ET.SubElement(tc, "skipped", {"message": str(row.get("gate_skip_reason") or "gate skip")})
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tree = ET.ElementTree(suite)
    ET.indent(tree, space="  ")
    tree.write(out_path, encoding="utf-8", xml_declaration=True)


def _cmd_format_report(args: argparse.Namespace) -> int:
    if args.aggregate_json:
        out = Path(args.aggregate_json)
        inputs = [Path(p) for p in args.inputs]
        if not inputs:
            raise SchedulerError("--aggregate-json requires at least one input timing JSON")
        lanes: list[dict[str, object]] = []
        all_scripts: list[dict[str, object]] = []
        failed = 0
        skipped = 0
        total = 0
        wall_ms = 0
        for path in inputs:
            doc = json.loads(path.read_text(encoding="utf-8"))
            summary = doc.get("summary") or {}
            lanes.append(
                {
                    "path": str(path),
                    "run_id": doc.get("run_id"),
                    "selection": doc.get("selection"),
                    "started_at": doc.get("started_at"),
                    "finished_at": doc.get("finished_at"),
                    "summary": summary,
                }
            )
            total += int(summary.get("total") or 0)
            failed += int(summary.get("failed") or 0)
            skipped += int(summary.get("skipped_gate") or 0)
            wall_ms = max(wall_ms, int(summary.get("duration_ms") or 0))
            for s in doc.get("scripts") or []:
                row = dict(s)
                row["lane_selection"] = doc.get("selection")
                row["lane_run_id"] = doc.get("run_id")
                all_scripts.append(row)
        all_scripts.sort(key=lambda s: (-int(s.get("duration_ms") or 0), str(s.get("path") or "")))
        agg = {
            "kind": "aggregate",
            "lanes": lanes,
            "summary": {
                "lanes": len(lanes),
                "total": total,
                "failed": failed,
                "skipped_gate": skipped,
                "critical_path_duration_ms": wall_ms,
            },
            "scripts": all_scripts,
            "slowest": all_scripts[:15],
        }
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(agg, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        print(
            f"FM_TEST_AGGREGATE lanes={len(lanes)} total={total} failed={failed} "
            f"skipped_gate={skipped} critical_path_duration_ms={wall_ms}"
        )
        return 0

    scripts: list[dict[str, object]] = []
    if args.records_tsv and Path(args.records_tsv).is_file():
        for raw_line in Path(args.records_tsv).read_text(encoding="utf-8").splitlines():
            if not raw_line:
                continue
            path, family, expected, exit_s, dur_s, gate, reason, cpu_s = raw_line.split("\t")
            scripts.append(
                {
                    "path": path,
                    "family": family,
                    "expected_gate_skip": expected,
                    "duration_ms": int(dur_s),
                    "cpu_ms": int(cpu_s) if cpu_s else None,
                    "exit": int(exit_s),
                    "gate_skip": gate == "true",
                    "gate_skip_reason": reason,
                }
            )

    families: list[dict[str, object]] = []
    if args.families_tsv and Path(args.families_tsv).is_file():
        for raw_line in Path(args.families_tsv).read_text(encoding="utf-8").splitlines():
            if not raw_line:
                continue
            name, count_s, dur_s, failed_s = raw_line.split("\t")
            families.append(
                {
                    "name": name,
                    "count": int(count_s),
                    "duration_ms": int(dur_s),
                    "failed": int(failed_s),
                }
            )
    families.sort(key=lambda row: str(row["name"]))

    if args.json_out:
        out_json = Path(args.json_out)
        out_json.parent.mkdir(parents=True, exist_ok=True)
        doc = {
            "run_id": args.run_id or "",
            "started_at": args.started_at or "",
            "finished_at": args.finished_at or "",
            "selection": args.selection or "",
            "summary": {
                "total": int(args.total),
                "failed": int(args.failed),
                "skipped_gate": int(args.skipped_gate),
                "duration_ms": int(args.duration_ms),
            },
            "scripts": scripts,
            "families": families,
        }
        out_json.write_text(json.dumps(doc, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    if args.junit_xml:
        _write_junit_xml(
            Path(args.junit_xml),
            args.selection or "",
            int(args.duration_ms),
            scripts,
        )
    return 0


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="fm_test_scheduler.py")
    sub = parser.add_subparsers(dest="subcmd", required=True)

    p_plan = sub.add_parser("plan")
    p_plan.add_argument("--repo-root", default=".")
    p_plan.add_argument("--manifest", default=None)
    p_plan.add_argument("--lane", default=None)
    p_plan.add_argument("--shard", default=None)
    p_plan.add_argument("--family", action="append", default=[])
    p_plan.add_argument("--all", action="store_true")
    p_plan.add_argument("--proven-isolated", action="store_true")
    p_plan.add_argument("--changed", action="store_true")
    p_plan.add_argument("--base", default="origin/main")
    p_plan.add_argument("--changed-path", action="append", default=None)
    p_plan.add_argument("--jobs", type=int, default=None)
    p_plan.add_argument("--cpu-count", type=int, default=None)
    p_plan.add_argument("--exclude-family", action="append", default=[])
    p_plan.add_argument("--no-inherited", action="store_true")
    p_plan.add_argument("--modeled-lane-ms", action="store_true")
    p_plan.add_argument(
        "--query-mode",
        default="execute",
        choices=[
            "execute",
            "list",
            "list-lanes",
            "list-families",
            "list-scheduled",
            "list-proven-isolated",
            "list-concurrent-safe-families",
            "concurrent-safe-family-jobs-max",
        ],
    )
    p_plan.add_argument("paths", nargs="*")

    p_cov = sub.add_parser("check-coverage")
    p_cov.add_argument("--repo-root", default=".")
    p_cov.add_argument("--manifest", default=None)

    p_lint = sub.add_parser("lint-partition")
    p_lint.add_argument("--repo-root", default=".")
    p_lint.add_argument("--manifest", default=None)
    p_lint.add_argument("--shard", default=None)
    p_lint.add_argument("paths", nargs="*")

    p_rep = sub.add_parser("format-report")
    p_rep.add_argument("--json-out", default=None)
    p_rep.add_argument("--junit-xml", default=None)
    p_rep.add_argument("--aggregate-json", default=None)
    p_rep.add_argument("--started-at", default="")
    p_rep.add_argument("--finished-at", default="")
    p_rep.add_argument("--run-id", default="")
    p_rep.add_argument("--total", type=int, default=0)
    p_rep.add_argument("--failed", type=int, default=0)
    p_rep.add_argument("--skipped-gate", type=int, default=0)
    p_rep.add_argument("--duration-ms", type=int, default=0)
    p_rep.add_argument("--selection", default="")
    p_rep.add_argument("--records-tsv", default=None)
    p_rep.add_argument("--families-tsv", default=None)
    p_rep.add_argument("inputs", nargs="*")

    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = _build_arg_parser()
    args = parser.parse_args(argv)
    try:
        if args.subcmd == "plan":
            return _cmd_plan(args)
        if args.subcmd == "check-coverage":
            return _cmd_check_coverage(args)
        if args.subcmd == "lint-partition":
            return _cmd_lint_partition(args)
        if args.subcmd == "format-report":
            return _cmd_format_report(args)
    except SchedulerError as exc:
        print(f"fm-test-run: {exc}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    sys.exit(main())
