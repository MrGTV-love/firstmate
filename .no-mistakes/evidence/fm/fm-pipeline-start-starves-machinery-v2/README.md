# Test-phase evidence for fm-pipeline-start-starves-machinery (head dfd6e4a39, base 51bb88aec)

Every `live-*.txt` transcript is the shipped `bin/fm-cpu-pass.sh` (and `bin/fm-duration.py`, `bin/fm-mem-guard.sh`) run unproxied in a disposable sandbox.
The sandbox sets `HOME` (so `~/.no-mistakes/state.sqlite` is a fixture run database), `FM_HOME` (calibration and readings records), `FM_CPU_POOL_DIR` and `FM_MEMORY_FIXTURE_DIR` (fm-mem-guard's own native-facts fixture boundary).
The driver scripts are in `drivers/`; each takes `CHECKOUT LABEL OUTFILE` (gate.py and symlink.py take `CHECKOUT OUTFILE`).
The base transcript ran the same driver against `git archive 51bb88aec bin tests/assets`.

- `live-pipeline-start-head.txt` / `live-pipeline-start-base.txt`: P1(a) Main's live case, P1(b) the 12-run 20.1 GiB record, P1(c) the control, pressure-2 hold and self-release, class order, unreadable database (125).
  The P1 worlds carry a gate activation record. Without one, head waits on P1(a) as base does (see `live-activation-and-false-release-head.txt` case a1).
- `live-activation-and-false-release-head.txt`: a1 no activation record (waits), a2 never stricter than base, a3 real `activate` then P1(a) admits, plus the false-release pairs (CI waiter with no agent vs live agent pid, just-registered, other step).
- `live-guards-head.txt`: start lock counts an admitted start at full R (no double-spend), unreadable memory fact holds and self-releases, SIGINT while waiting (130, COMMAND not run, a later start admitted).
- `live-start-routes-head.txt`: fresh starts through fm-duration.py and fm-mem-guard.sh queue; reattach, respond, status and other commands run at once.
- `live-launch-gate-head.txt`: unmapped / ambiguous / unreadable-database refusals, non-CI pass-through, CI admit, pressure-2 hold with durable wake lines, hold bound 0 refusal, SIGTERM forwarding, gate-only SIGKILL leaves no agent.
- `live-launch-gate-symlinked-worktree.txt`: EXPECTED FAIL-CLOSED EDGE, not a failure. A run whose recorded worktree_dir has a symlinked parent (/tmp vs /private/tmp) is refused visibly as `unmapped worktree` (exit 75), never passed through. A read-only query of the real run database found 0 of 400 recent recorded worktree paths symlinked.
- `admission-tests.txt`, `gate-tests.txt`, `attribution-tests.txt`: the repository's own executable suites (they use the test-only observation proxy), each `rc=0`.
- `fm-duration-test.txt`, `fm-test-run-test.txt`: the two modified bash suites.
