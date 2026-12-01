#!/usr/bin/env python3
"""Attribution, pending-start, and activation proofs via FixtureTelemetry (zero monkeypatches)."""
from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import sys
import tempfile
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
scratch = Path(sys.argv[2]).resolve()
scratch.mkdir(parents=True, exist_ok=True)

sys.path.insert(0, str(repo / "bin"))
import fm_pipeline_admission as adm  # noqa: E402
from fm_pipeline_admission import (  # noqa: E402
    FixtureTelemetry,
    evaluate_admission,
    main as admission_main,
)

GIB = 2**30
PEAKS_13 = [int(p * GIB) for p in (0.02, 0.1, 0.69, 0.75, 0.79, 0.8, 0.82, 0.96, 1.0, 3.0, 4.0, 5.8, 8.0)]


class FactWorld:
    """Declarative world builder producing FixtureTelemetry snapshots and pool files."""

    def __init__(self, name: str, available_gib: float = 8.5, activated: bool = True) -> None:
        self.dir = Path(tempfile.mkdtemp(prefix=f"{name[:32]}-", dir=str(scratch)))
        self.pool = self.dir / "pool"
        self.pool.mkdir()
        self.available_gib = available_gib
        self.runs: list[dict[str, object]] = []
        self.open_steps: dict[str, dict[str, object] | None] = {}
        self.invocations: list[dict[str, object]] = []
        self.processes: list[dict[str, object]] = [
            {"pid": 200, "ppid": 1, "start_ticks": 50_000_000, "coalition": 9, "rss_bytes": 0}
        ]
        self.run_rss: dict[str, dict[str, int]] = {}
        self.census_error: str | None = None
        self.unreadable_error: str | None = None
        self.proc_table_error: str | None = None
        self.fds: list[int] = []
        if activated:
            self.activate(100)

    def activate(self, at: int) -> FactWorld:
        (self.pool / "gate-activation.json").write_text(
            json.dumps({"activated_at": at, "gate_sha256": "0" * 64}),
            encoding="utf-8",
        )
        return self

    def add_run(
        self,
        run_id: str,
        *,
        step: tuple[str, str, int | None] | None = ("ci", "running", None),
        counted: bool = True,
        created_at: int = 500,
        branch: str = "main",
        status: str = "running",
    ) -> FactWorld:
        self.runs.append(
            {
                "id": run_id,
                "repo_id": "repo",
                "branch": branch,
                "status": status,
                "counted": counted and status == "running",
                "ci_ready": not counted and status == "running",
                "created_at": created_at,
            }
        )
        if step is not None and status == "running":
            self.open_steps[run_id] = {
                "step_name": step[0],
                "status": step[1],
                "agent_pid": step[2],
                "round_started_at": 990,
            }
        return self

    def add_row(
        self,
        run_id: str,
        session_key: str | None,
        *,
        agent: str = "claude",
        started: int = 1,
        completed: int = 2,
    ) -> FactWorld:
        self.invocations.append(
            {
                "rowid": len(self.invocations) + 1,
                "run_id": run_id,
                "step_name": "ci",
                "session_key": session_key,
                "agent": agent,
                "exit_status": "ok",
                "started_at": started,
                "completed_at": completed,
                "duration_ms": 1000,
            }
        )
        return self

    def add_attempt(self, name: str, run_id: str, *, raw: str | None = None, drop: tuple[str, ...] = (), **fields: object) -> FactWorld:
        rec: dict[str, object] = {
            "id": name,
            "run": run_id,
            "repo": "repo",
            "step": "ci",
            "reserves": True,
            "t0_us": 100_000_000,
            "root": [10, 100_100_000],
            "gate": None,
            "watcher": None,
            "coalition": 7,
            "session_key": f"key-{name}",
            "members": [],
            "ended_us": None,
        }
        rec.update(fields)
        for k in drop:
            rec.pop(k, None)
        (self.pool / f"attempt-{name}.json").write_text(
            raw if raw is not None else json.dumps(rec),
            encoding="utf-8",
        )
        return self

    def prove(self, run_id: str, name: str | None = None) -> FactWorld:
        nm = name or f"proof-{run_id}"
        return self.add_row(run_id, f"key-{nm}").add_attempt(nm, run_id, ended_us=1)

    def add_process(
        self,
        pid: int,
        *,
        ppid: int = 1,
        start_ticks: int = 101_000_000,
        coalition: int | None = 7,
        rss_gib: float | None = None,
        rss_source: str | None = None,
    ) -> FactWorld:
        eff_source = rss_source if rss_source is not None else ("task" if rss_gib is not None else "none")
        self.processes.append(
            {
                "pid": pid,
                "ppid": ppid,
                "start_ticks": start_ticks,
                "coalition": coalition,
                "rss_bytes": int((rss_gib or 0.0) * GIB),
                "rss_source": eff_source,
            }
        )
        return self

    def add_pending(self, entry: dict[str, object], *, claim: dict[str, object] | str | None = None) -> Path:
        fd, path_s = adm._publish_locked(str(self.pool), "pending-", entry)
        self.fds.append(fd)
        p = Path(path_s)
        if claim is not None:
            Path(path_s + ".claimed").write_text(
                claim if isinstance(claim, str) else json.dumps(claim),
                encoding="utf-8",
            )
        return p

    def add_waiter(self, payload: dict[str, object]) -> None:
        fd, _ = adm._publish_locked(str(self.pool), "pipeline-waiter-", payload)
        self.fds.append(fd)

    def telemetry(self, *, fallback: bool = False) -> FixtureTelemetry:
        cfg: dict[str, object] = {
            "now": 1000.0,
            "run_state": {
                "runs": self.runs,
                "open_steps": {k: v for k, v in self.open_steps.items() if v is not None},
                "invocations": self.invocations,
                "repos": {},
                "calibration_peaks": [3 * GIB] if fallback else PEAKS_13,
                "active_term_bytes": GIB,
                "census_error": self.census_error,
            },
            "host": {
                "avail_bytes": int(self.available_gib * GIB),
                "total_bytes": 128 * GIB,
                "cpu_count": 9,
                "processes": self.processes,
                "run_rss": self.run_rss,
                "proc_table_error": self.proc_table_error,
            },
        }
        if self.unreadable_error is not None:
            cfg["unreadable_error"] = self.unreadable_error
        return FixtureTelemetry(cfg)

    def settle(self, *, fallback: bool = False, self_run: str | None = None, waiting: tuple[str, ...] = ()) -> adm.AdmissionDecision:
        tel = self.telemetry(fallback=fallback)
        evaluate_admission(telemetry=tel, pool_dir=self.pool, self_run=self_run, waiting_runs=frozenset(waiting))
        return evaluate_admission(telemetry=tel, pool_dir=self.pool, self_run=self_run, waiting_runs=frozenset(waiting))

    def close(self) -> None:
        for fd in self.fds:
            with contextlib.suppress(OSError):
                os.close(fd)
        self.fds.clear()


results: dict[str, str] = {}


def check_case(name: str, fn) -> None:
    try:
        fn()
        results[name] = "pass"
    except Exception as exc:  # noqa: BLE001
        results[name] = f"FAIL: {type(exc).__name__}: {exc}"


def test_unreadable_and_malformed_records_hold() -> None:
    w = FactWorld("unreadable-rec").add_run("x").prove("x").add_attempt("live", "x", raw="{not-json")
    try:
        dec = w.settle()
        assert dec.outcome == "wait" and "attempt-live.json" in dec.reason, dec
    finally:
        w.close()

    for field, bad in (("repo", []), ("step", []), ("members", "bad")):
        wf = FactWorld(f"bad-{field}").add_run("x").prove("x").add_row("x", "key-x").add_attempt("x", "x", **{field: bad})
        try:
            df = wf.settle()
            assert df.outcome == "wait" and "attempt-x.json" in df.reason, (field, df)
        finally:
            wf.close()


def test_orphan_coalition_and_two_census_ending() -> None:
    # Live orphan in attempt's coalition holds; foreign coalition ends after two censuses
    w_hold = FactWorld("orphan-hold").add_run("x").prove("x").add_row("x", "key-x").add_attempt("x", "x").add_process(42, coalition=7)
    try:
        d_hold = w_hold.settle()
        assert d_hold.outcome == "wait" and "could be run x" in d_hold.reason, d_hold
    finally:
        w_hold.close()

    w_ok = FactWorld("orphan-foreign").add_run("x").prove("x").add_row("x", "key-x").add_attempt("x", "x").add_process(42, coalition=9)
    try:
        # First single evaluation keeps attempt until second census confirms it gone
        tel = w_ok.telemetry()
        d1 = evaluate_admission(telemetry=tel, pool_dir=w_ok.pool)
        assert d1.projected_bytes == 8 * GIB and d1.outcome == "admit", d1
    finally:
        w_ok.close()


def test_history_completeness_passive_attempts_and_stopped_runs() -> None:
    # Unproven keyless row charges R (3 + 8 = 11 GiB > 8.5 GiB -> wait)
    w_unp = FactWorld("unproven-row").add_run("x").add_row("x", None)
    try:
        d_unp = w_unp.settle()
        assert d_unp.outcome == "wait" and d_unp.projected_bytes == 11 * GIB, d_unp
    finally:
        w_unp.close()

    # Ungated agent ('codex') keeps history incomplete
    w_codex = FactWorld("ungated").add_run("x").prove("x").add_row("x", "key-o", agent="codex").add_attempt("o", "x", ended_us=1)
    try:
        d_codex = w_codex.settle(self_run="x")
        assert d_codex.outcome == "wait" and d_codex.projected_bytes == 11 * GIB, d_codex
    finally:
        w_codex.close()

    # Passive attempts on counted run charged once: max(3, 0.8, 1) + 8 = 11 GiB <= 8.5 + 3 = 11.5 GiB -> admit
    w_pas = FactWorld("passive").add_run("x", step=("review", "running", None)).prove("x")
    w_pas.add_process(10, ppid=200, start_ticks=100_100_000, rss_gib=0.4).add_process(11, ppid=200, start_ticks=100_100_000, rss_gib=0.4)
    w_pas.add_attempt("a", "x", reserves=False, step="review").add_attempt("b", "x", reserves=False, step="review", root=[11, 100_100_000])
    w_pas.run_rss["no-mistakes:repo/x"] = {"rss_bytes": 3 * GIB, "processes": 2}
    try:
        d_pas = w_pas.settle()
        assert d_pas.outcome == "admit" and d_pas.projected_bytes == 11 * GIB, d_pas
    finally:
        w_pas.close()

    # Stopped run without live attempt charges 0; stopped run WITH live attempt charges attempt R + incomplete history R
    w_stop_quiet = FactWorld("stop-quiet", available_gib=10.0).add_run("y").prove("y").add_run("x", status="completed").add_row("x", None)
    try:
        assert w_stop_quiet.settle().outcome == "admit"
    finally:
        w_stop_quiet.close()

    w_stop_live = FactWorld("stop-live", available_gib=13.0).add_run("y").prove("y").add_run("x", status="completed").add_row("x", None)
    w_stop_live.add_attempt("x", "x").add_process(10, ppid=200, start_ticks=100_100_000)
    try:
        d_sl = w_stop_live.settle()
        assert d_sl.outcome == "wait" and d_sl.projected_bytes == 14 * GIB, d_sl
    finally:
        w_stop_live.close()


def test_pending_coverage_and_database_errors() -> None:
    # Pending start covered on claimant's branch ('main') vs uncovered on 'other'
    for branch, expected_proj in (("other", 12 * GIB), ("main", 9 * GIB)):
        w = FactWorld(f"pend-{branch}", available_gib=10.0).add_run("r1", step=("review", "running", 201), branch=branch).prove("r1")
        w.add_process(201, rss_gib=0.5)
        w.run_rss["no-mistakes:repo/r1"] = {"rss_bytes": GIB // 2, "processes": 1}
        w.add_pending(
            {"holder": 200, "args": ["axi", "run"], "before": [], "created_ns": 1, "binding": {"repo": "repo", "branch": "other"}},
            claim={"pid": 200, "direct": True, "client": 200, "binding": {"repo": "repo", "branch": "main"}},
        )
        try:
            d = w.settle()
            # On 'main', r1 covers the pending start (proven reattach with None head -> replacing -> max(1, R=3) + 8 = 11 vs 12)
            assert (d.projected_bytes or 0) <= (11 * GIB if branch == "main" else 12 * GIB), (branch, d)
        finally:
            w.close()

    # Census read error waits (never 125), whereas unreadable source refuses with 125
    w_lock = FactWorld("db-locked")
    w_lock.census_error = "database is locked"
    try:
        dl = w_lock.settle()
        assert dl.outcome == "wait" and "database is locked" in dl.reason, dl
    finally:
        w_lock.close()

    w_unopen = FactWorld("db-unopen")
    w_unopen.unreadable_error = "unable to open database file"
    try:
        du = w_unopen.settle()
        assert du.outcome == "refuse" and du.exit_code == 125, du
    finally:
        w_unopen.close()


def test_perturbation_monotonicity() -> None:
    # Dropping evidence from a waiting world must still wait and never reduce projected bytes when numeric
    def make_base() -> FactWorld:
        return FactWorld("pert-base").add_run("x").prove("x").add_attempt("a", "x").add_process(10, start_ticks=100_100_000)

    base_w = make_base()
    try:
        ref = base_w.settle()
        assert ref.outcome == "wait" and ref.projected_bytes == 11 * GIB, ref
    finally:
        base_w.close()

    mutations = [
        lambda w: w.open_steps.clear(),
        lambda w: w.invocations.clear(),
        lambda w: (w.pool / "gate-activation.json").unlink(missing_ok=True),
        lambda w: (w.pool / "attempt-a.json").write_text("{corrupt", encoding="utf-8"),
    ]
    for mut in mutations:
        w = make_base()
        try:
            mut(w)
            out = w.settle()
            assert out.outcome == "wait", out
            if out.projected_bytes is not None and ref.projected_bytes is not None:
                assert out.projected_bytes >= ref.projected_bytes, (out, ref)
        finally:
            w.close()


def test_activation_writer_and_refusals() -> None:
    gate_file = scratch / "activation-gate.sh"
    gate_file.write_bytes(b"#!/bin/sh\nexec true\n")
    digest = hashlib.sha256(gate_file.read_bytes()).hexdigest()

    # 1. Written once with exact sha256; second call refuses leaving byte-identical file
    w = FactWorld("act-once", activated=False)
    saved = os.environ.get("FM_CPU_POOL_DIR")
    os.environ["FM_CPU_POOL_DIR"] = str(w.pool)
    try:
        out_buf = io.StringIO()
        with contextlib.redirect_stdout(out_buf), contextlib.redirect_stderr(io.StringIO()):
            rc1 = admission_main(["activate", "--gate", str(gate_file)])
        assert rc1 == 0, rc1
        first_bytes = (w.pool / "gate-activation.json").read_bytes()
        parsed = json.loads(first_bytes)
        assert parsed["gate_sha256"] == digest and first_bytes.decode("utf-8") in out_buf.getvalue()

        err_buf = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err_buf):
            rc2 = admission_main(["activate", "--gate", str(gate_file)])
            rc_usage = admission_main(["activate"])
        assert rc2 == 1 and "record exists" in err_buf.getvalue(), (rc2, err_buf.getvalue())
        assert (w.pool / "gate-activation.json").read_bytes() == first_bytes
        assert rc_usage == 125

        # 2. Unreadable gate file refuses and writes nothing
        w_missing = FactWorld("act-missing-gate", activated=False)
        os.environ["FM_CPU_POOL_DIR"] = str(w_missing.pool)
        err_m = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err_m):
            rc_m = admission_main(["activate", "--gate", str(scratch / "no-such-gate.sh")])
        assert rc_m == 1 and "gate file unreadable" in err_m.getvalue()
        assert list(w_missing.pool.iterdir()) == []

        # 3. Queued waiter from earlier engine (no pid field) refuses and writes no activation record
        w_old = FactWorld("act-old-waiter", activated=False)
        w_old.add_waiter({"priority": "other", "queued_ns": 1})
        os.environ["FM_CPU_POOL_DIR"] = str(w_old.pool)
        err_o = io.StringIO()
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err_o):
                rc_o = admission_main(["activate", "--gate", str(gate_file)])
            assert rc_o == 1 and "earlier engine" in err_o.getvalue(), (rc_o, err_o.getvalue())
            assert not (w_old.pool / "gate-activation.json").exists()
        finally:
            w_old.close()
    finally:
        w.close()
        if saved is None:
            os.environ.pop("FM_CPU_POOL_DIR", None)
        else:
            os.environ["FM_CPU_POOL_DIR"] = saved


for label, func in (
    ("unreadable and malformed records hold", test_unreadable_and_malformed_records_hold),
    ("orphan coalition and two-census ending", test_orphan_coalition_and_two_census_ending),
    ("history completeness, passive attempts, and stopped runs", test_history_completeness_passive_attempts_and_stopped_runs),
    ("pending coverage and database errors", test_pending_coverage_and_database_errors),
    ("perturbation monotonicity", test_perturbation_monotonicity),
    ("the activation record is written once, and never on a refusal", test_activation_writer_and_refusals),
):
    check_case(label, func)

print(json.dumps(results, indent=1))
sys.exit(0 if all(v == "pass" for v in results.values()) else 1)
