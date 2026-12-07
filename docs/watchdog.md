# Keeper and out-of-session watchdog

The keeper is one OS-scheduled job per Firstmate home: a launchd user agent on macOS, or a systemd user timer on Linux.
It owns the open-work clock from outside every session.
It exists because a clock driven by the session stops with the session.
When Main dies, waits at a prompt, or is held in a long turn, the watcher stops polling, no ledger refresh runs, and nothing inside the session can notice.
The scheduler runs the keeper anyway, and the job survives Firstmate session death and runs again after the user logs in following a reboot.

The keeper adds no second supervisor.
Each tick refreshes the open-work ledger, checks the home's supervision from its existing evidence, and runs one landing step when landing is enabled.
It alarms through the existing [wedge alarm](wedge-alarm.md) channels when supervision stays down.

## Components

| Component | Owner |
| --- | --- |
| One tick: its order, lock, and log | `bin/fm-keeper.sh` header |
| Installing, converging, inspecting, and removing the job, both backends, and the opt-out | `bin/fm-keeper-install.sh` header |
| The launchd job definition | [`examples/fm-keeper.plist`](examples/fm-keeper.plist) |
| The supervision check, its verdicts, recovery order, and tunables | `bin/fm-watchdog-check.sh` header |
| The open-work ledger and its wakes | [`configuration.md`](configuration.md) "Open-work ledger" |
| Alert channels | [`wedge-alarm.md`](wedge-alarm.md) |

## What one tick does

A tick runs about every `FM_KEEPER_INTERVAL_SECS` seconds, 120 by default, under the home's keeper lock.
The scheduler may count that interval from the end of the previous tick, so a slow tick, such as one that waits out a recovery attempt, stretches the gap before the next one.
It runs three steps in order, and a failing step never skips the next:

1. `bin/fm-watchdog-check.sh` checks the home's supervision.
2. `bin/fm-landing-loop.py step` runs one landing pass when the first line of `config/landing-loop` is `on`.
3. `bin/fm-open-loops.sh --heartbeat` publishes `state/open-loops.json`, under its own lock.

Steps 1 and 2 hold `state/.keeper.flock` and release it before step 3.
The refresh is its own process: it holds `state/.keeper-refresh.flock`, a kernel lock on an open file taken before the tick releases its own, so the lock lives as long as the collector or anything it started; `state/.keeper.flock` works the same way for the tick and its steps.
The installed job sets `FM_KEEPER_DETACH_REFRESH=1`, so the scheduled tick exits as soon as the refresh is started and later ticks keep supervising while a slow refresh runs; a tick that finds the refresh lock held skips the refresh instead of overlapping it.
Run directly, `bin/fm-keeper.sh` waits for the refresh.
A TERM to the keeper stops it before its next step, and uninstall waits for both locks, asking each holder to finish first.

`FM_KEEPER_STEP_SECS` (default 600) bounds the watchdog and landing steps.
The ledger refresh has no outer deadline: the collector degrades a source that makes no progress for 900 seconds and publishes the rest, which a fixed deadline would preempt.

A tick that finds another live tick holding the lock runs nothing, so overlapping ticks never refresh twice.
The watcher no longer refreshes the ledger; it only surfaces it.
Each scheduled tick stamps `state/.keeper-beat` with its interval (a direct run without `FM_KEEPER_INTERVAL_SECS` leaves the stamp alone), and a ledger older than three of those intervals raises the watcher's `check: open-loop-ledger-stale` wake.
That wake means the keeper has not published the ledger for three intervals: it is stopped, or a tick is stalled or failing its refresh step.
With no ledger yet, the same limit runs from the watcher's first pass that finds none, so a keeper that never ticked raises it too.

## Install, opt out, and remove

Every home runs the keeper by default, except a lab home and any second mate home seeded under one.
At each locked session start, `bin/fm-bootstrap.sh` runs `bin/fm-keeper-install.sh ensure`, which installs the job when it is missing, unloaded, or different from what it would render now.
A read-only session only checks and prints a `KEEPER:` line.
Installing also unloads and deletes this home's legacy watchdog and landing-loop agents, which the keeper replaces.
When the legacy landing agent existed, installing writes `on` to `config/landing-loop` if that file is absent, so landing continues.
Tearing down a second mate removes its home's keeper job before closing anything of that home, and a failed teardown that leaves the home in place restores the job.

An opted-out home has no open-work clock, so once its last published ledger ages out, its watcher raises the stale wake on that wake's own cooldown.
To opt a home out, write `off` as the first line of `config/keeper` and remove the job:

```sh
bin/fm-keeper-install.sh install --print   # render the job, change nothing
bin/fm-keeper-install.sh install           # write and load the job
bin/fm-keeper-install.sh ensure --check    # off, current, stale, or missing
bin/fm-keeper-install.sh status
bin/fm-keeper-install.sh uninstall
```

The `bin/fm-keeper-install.sh` header owns the job's identity, scheduling, backends, and path resolution.
The job bakes in the installing shell's `PATH` and, when set, its `TMUX_TMPDIR`, because the scheduler starts jobs with a minimal environment.
Without `TMUX_TMPDIR`, the tmux probe cannot find a server outside the default socket directory and reports live workers as missing.
The tick logs to `state/.keeper.log`, and launchd logs the job's own errors to `state/.keeper.launchd.log`.

## What one supervision check does

Each run reads `state/.last-watcher-beat`, the session lock, and the Claude auto-arm ledger `state/.claude-autoarm-epoch` through the helpers in `bin/fm-wake-lib.sh`.
It reaches one verdict: `idle`, `healthy`, `session-missing`, `dead-arm-owner`, or `stale-watcher`.
The keeper runs outside every harness, so the check derives the supervision model from the ledger: a Claude primary when the ledger exists, a persistent watcher otherwise.
`FM_SUPERVISION_MODEL` pins the model when that guess is wrong.
Pi and omp homes use the extension model and are not covered by the derivation.

The ordinary stale threshold defaults to 900 seconds (`FM_WATCHDOG_STALE_SECS`).
Without a verified live watcher, the shared supervision verdict must also accept the home under its own grace (`FM_GUARD_GRACE`, else the grace derived from `FM_POLL`), which this threshold never widens.
For a live identity-matched watcher, this is a no-progress interval, not permission to stop it merely because its beacon is old.
The check preserves a first or uncertain observation and any watcher whose process-tree CPU or beacon advances; automatic stopping requires repeated valid observations with neither form of progress, with the evidence and identity recorded in the log.
The arm rechecks the same identity and progress evidence before signalling so a replacement or resumed watcher is retained.
When no verified live watcher exists, or the verified watcher has proven no progress, a live session with a rewake ledger bound to its session lock and current recovery generation has a separate fixed limit of 3600 seconds for a legitimate handling turn.
The bound ledger must be at least as new as the beacon and have no exhausted-failure marker.
At or beyond that limit, the watchdog reports `stale-watcher` even when `FM_WATCHDOG_STALE_SECS` is larger.

The check logs to `state/.watchdog.log`, and an open episode is recorded in `state/.watchdog-episode`.

## Recovery

The singleton records its PID and process start identity before publishing the lock.
A live PID suppresses another check only when `fm_pid_identity` matches the recorded identity; missing or mismatched identity is stale and reclaimed without signalling that PID.

The `bin/fm-watchdog-check.sh` header owns recovery ordering, retry timing, alarm escalation, and episode clearing.

### The resume command

This repository has no supported route that relaunches a dead main session, so the captain's own launch command is that route.
`config/watchdog-resume` is local and gitignored.
Its first non-empty, non-comment line is run through `sh -c` with `FM_HOME` and `FM_ROOT` identifying the home and checkout, and `FM_WATCHDOG_REASON` set to the verdict.
The command must be safe to run when the session is already alive and busy, and must do nothing then.
It must start the session the way the captain starts it and let that session's own start-up reconcile durable state.
It must start the session in the background and return, because it runs under the check's step bound (`FM_WATCHDOG_STEP_SECS`), which kills the command's process group on expiry.
An absent file makes the resume step a logged no-op, so the check can then only stop a hung watcher and alarm.

A session the command starts outlives the tick on both backends.
On systemd the keeper service sets `KillMode=process`; without it, systemd kills every process the tick started when the tick exits, detached or not, so each tick relaunched the session and the next found it missing again.
On launchd the job sets `AbandonProcessGroup`, so launchd does not kill what the tick leaves in the job's process group; the step bound already runs the command in a process group of its own, which launchd's reaping does not reach.
On launchd the job also sets `ProcessType` to `Interactive`, because a tick and a session it relaunches inherit the job's priority.
On a loaded Mac, `Background` or an absent `ProcessType` throttled the ledger refresh far past the keeper interval.
On systemd the relaunched session stays in the keeper unit's control group: while it lives, each tick logs one `Found left-over process` journal line per surviving process, and after `uninstall` the unit stays listed as not-found until those processes exit and the user manager next reloads.

## Limits

- A launchd agent runs only while its user is logged in.
- A systemd user timer runs only while the user's service manager runs; `loginctl enable-linger` keeps it running after logout.
- The job's `PATH` and `TMUX_TMPDIR` are the installing session's; `ensure` reinstalls the job when they change.
- The job carries neither `FM_POLL` nor `FM_GUARD_GRACE`, so the check judges the beacon with the 300-second default grace even in a home that sets `FM_POLL` above 240 or overrides `FM_GUARD_GRACE`, and `ensure` reverts a hand edit to the installed job's environment.
- The check cannot tell a long handling turn from a lapse beyond the stale threshold.
- It reads the session lock's holder, so a live process that holds the lock without being the session reads as a live session.
- The supervision check does not cover Pi or omp extension supervision or the away-mode daemon's injection path.
- One home's check does not inspect its secondmate homes' supervision; each secondmate home's own keeper does that.
- The root cause of any particular death is out of scope here.

`tests/fm-keeper.test.sh` covers both rendered backends, install, status, and removal, legacy-agent retirement, `ensure` and the opt-out, the per-tick ledger refresh with no watcher, the single refresh under concurrent ticks, the landing step, and a session the resume command starts outliving the tick under each scheduler's end-of-job reaping, all against temporary homes.
`tests/fm-watchdog-check.test.sh` covers the fresh, idle, stale-watcher, dead-arm-owner, and missing-session verdicts, the home-scoped stop, the retry interval, the failed-recovery and no-op attempt wording, and the alarm threshold, title, and rate limit.
`tests/fm-work-progress.test.sh` proves that an old beacon cannot stop a productive watcher, while a genuinely inactive holder is stopped with its evidence logged and a superseded stop proof cannot signal a replacement.
