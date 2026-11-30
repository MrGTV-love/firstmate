Live scenario evidence for fm-open-loops-stall-reads-declaration-age.
Each lab copied bin/ at base 6adf2475a and target 7c1d3145f into a disposable dir outside the worktree.
Only bin/fm-fleet-snapshot.sh (reads $FM_HOME/snapshot.json) and bin/fm-peek.sh (prints "waiting on pipeline run") were replaced.
Real parts: bin/fm-open-loops.sh, bin/fm_open_loops.py, fm-status-event-lib.sh, git worktrees, and a no-mistakes state.sqlite.
The state.sqlite used the real repos/runs/step_results DDL (INTEGER epoch-second timestamps), read only from the installed store's schema.
drive-transcript.txt / live-scenarios-summary.txt: scenarios S1-S9; <scenario>.<flavor>.json/.txt hold the ledger outputs.
S1 base rows show the original false stalled_worker. In that fixture the repo is registered at the linked task worktree, and the base code never matched that root.
S7 uses an all-zero (unresolvable) run head_sha. Suite section 2f covers a resolvable but unrelated head.
axi_two_pass_driver.py + axi-two-pass-base-vs-target.txt: a branchless run-step ship, an empty NM_HOME, and the real no-mistakes CLI.
The lab dirs were deleted after the run. drive.py is not kept; drive-transcript.txt holds its output.
