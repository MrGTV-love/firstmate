Round-2 live evidence (target 890bb8c48 vs base 6adf2475a) for the sidecar-less WAL run-store fix.
wal_store_driver.py copies bin/ at each commit into a disposable lab, replaces only fm-fleet-snapshot.sh and fm-peek.sh,
and runs the real bin/fm-open-loops.sh --json. Every state.sqlite is created by the real `no-mistakes axi status` CLI
(NM_HOME in the lab); after rows are inserted the real CLI is run again, which checkpoints and removes -wal/-shm,
so the store is in the exact state the round-1 failure (T1/test-2) hit.
drive-transcript.txt holds all scenario lines; <world>.<flavor>.json are the ledger outputs.
W1 is the round-1 failed scenario: target sweep2 now stays complete=True (round 1: complete=False, "unable to open database file").
W2a base reproduces the old unreadable-store coverage row; target reads it and clears the false stall.
W4 is adversarial: a live writer keeps run rows only in the -wal; an immutable read would see 0 runs, the ledger still reads them.
nm-activity-suite.log: tests/fm-open-loops-nm-activity.test.sh at HEAD.
The lab (/tmp/fmlab-r2) was deleted after the run.
