Evidence for the test phase, head f5e7e0e81, base 6b981106a.
Every file prints "### commit: f5e7e0e8..." because every run used the head checkout's bin/ tools.
The "### file:" line names the test file that ran:
  tests/fm-cpu-pass-concurrency.py = the head file, unchanged.
  head-inject.py  = head file + environment-switched sampler faults (FMT_STALL, FMT_ONE_STALL, FMT_NOLOOK, FMT_EXIT, FMT_START_DELAY).
  base-inject.py  = base (6b981106a) file + the same faults. It carries the old fixed 50 ms rule.
  head-hang.py    = head file + FMT_HANG: the second and later workers of a run never end.
  mutant-lax.py   = head file, gap check always true.
  mutant-tight.py = head file, lifetime capped at 50 ms.
  mutant-nopeak.py= head file, logged overlap not merged into the sampled peak.
build-injected-copies.py lists every changed line. run.sh is the launcher (CI settings, private pool).
The copies lived in a scratch folder outside the worktree. The scratch folder is deleted.
