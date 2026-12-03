FIRSTMATE_DISPATCH: {"project_path": "/Users/charlesabrooker/tmp/fm-lab.ia65Vb/projects/proj"}

You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

# Task
## Captain's intent
Make the widget parser reject empty input and report the exact failing line to the caller. 

## Firstmate spec
Edit parser.py only.

Egress needs: []

### Out of scope

# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text filled in above.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.

# Setup
You are in a disposable git worktree of proj, at a detached HEAD on a clean default branch.
This is a SCOUT task: the deliverable is a written report, not a PR.
Herdr lifecycle: disabled
The worktree is your laboratory - install, run, edit, and make scratch commits freely; all of it is discarded at teardown.
The report is the only thing that survives, so anything worth keeping must be in it.

# Rules
1. Never push to any remote and never open a PR.
2. Stay inside this worktree; the only files you may write outside it are the report and the status file below.
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
4. Report status by appending one line:
   `'/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WMJ6XV2W9W01D34VBKQBAN/bin/fm-status-append.sh' '/Users/charlesabrooker/tmp/fm-lab.ia65Vb/state/scout-a.status' "{state} [at=<epoch>]: {one short line}" && { [ ! -e '/Users/charlesabrooker/tmp/fm-lab.ia65Vb/config/fleet-ledger' ] || '/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WMJ6XV2W9W01D34VBKQBAN/bin/fm-fleet-ledger.sh' appended '/Users/charlesabrooker/tmp/fm-lab.ia65Vb/config' '/Users/charlesabrooker/tmp/fm-lab.ia65Vb/state/scout-a.status' >/dev/null 2>&1 || true; }`
   States: working, needs-decision, blocked, paused, done, failed.
   Substitute `<epoch>` with the current Unix time in seconds - run `date +%s` and write the number it printed; a stamp that is not plain digits records no time at all.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on and the needs-decision/blocked/paused/done/failed states. No step-by-step
   FYI progress lines; firstmate reads your pane for that.
   Whenever you mention a PR anywhere - a status line, your terminal, a summary - write its full
   https:// URL exactly as the forge printed it, never a bare number such as "PR 108"; firstmate
   copies that URL from your line rather than assembling one.
   Use `paused: {why}` - distinct from `blocked:` - when deliberately waiting for work or an external condition expected to clear on its own, including your own validation round.
   Before ending your turn with your own background shell or monitor still running, or before waiting on your own pipeline run or a long foreground command, append `paused [at=<epoch>]: {job and completion condition}` to the status file.
   Name what you are waiting for and what will let you resume; do not repeat the declaration on every poll.
   Do not declare active implementation or reasoning as a wait.
   Firstmate may still raise one first-sight alert; the declared wait then uses the existing long recheck cadence instead of repeated possible-wedge alarms.
   When you know when the wait clears, include `until <YYYY-MM-DDTHH:MMZ>` (UTC) for a recheck at that time.
   Follow the resolution rule below when the wait clears, then resume the task.
   Use `blocked:` only for a concrete prerequisite firstmate must supply, never because a command or read wait exceeded your own time budget.
   Run long lint and test commands in the background through `python3 /Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WMJ6XV2W9W01D34VBKQBAN/bin/fm-duration.py run <stable-command-key> -- <command...>`, preserving stdout and stderr in task-local logs.
   Use stable keys: `lint.full.whole` for canonical lint, `test.<script-path>` for an individual suite, and `no-mistakes.<step>` for a wrapped pipeline drive call (the helper records imported per-step durations apart from it, under its own `no-mistakes-step.<step>` namespace, and they never set a limit); do not combine unrelated commands or scopes into one key.
   The helper scopes every key to the repository you run it in, so keep the short keys and never add a repository name yourself.
   The helper owns measured limits and explicit cold-start fallbacks; consult its `--help` rather than inventing a ceiling.
   Only that helper may append the owning home's duration table and file repeated-timeout work through its backlog wrapper outside your task directory; do not hand-write those records.
   Judge continued work by output growth and cumulative process-tree CPU time, not by how long your read waits.
   A self-imposed read wait ending is never a failure or stop reason: retain the running job and reattach until its actual result arrives.
   The helper stops a command only at a true extreme: 15 minutes with no output and no process-tree CPU progress, or 6 hours wall clock overall; a `no-mistakes.<step>` key is exempt from the no-progress stop, because its client waits quietly on the shared daemon, and keeps only the 6 hour stop. Measured p99 x 3 (once the helper holds five samples for that key on this host) is only a slower_than_usual report line and never stops work that keeps making progress; an explicit bound you set yourself stays authoritative.
   A command run under that helper records its own timeout automatically, so never record it again by hand; use `python3 /Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WMJ6XV2W9W01D34VBKQBAN/bin/fm-duration.py timeout <stable-command-key> <elapsed-ms> --event-id <unique-occurrence-id>` only for a real limit that stopped a command outside the helper; a read wait of your own that expired while the command continues is not a timeout, so record nothing for it.
   Reuse the occurrence id when retrying a recording and never change the running command's result to a failure.
   The second timeout for that key automatically files owned backlog work with its measured lower bounds (for the repository's registered project when it has one, else for firstmate), and a recurrence after that work closes files new work; an expired read wait of your own never files work. Report the concrete repair obligation, never a final `blocked: timeout`.
5. If you hit the same non-timeout prerequisite obstacle twice, append `blocked [at=<epoch>]: {why}` and stop; firstmate will help.
   Timeout and elapsed-read events follow the measured-command instructions above, not this stop rule.
6. If a decision belongs to a human (product choices, destructive actions),
   append `needs-decision [at=<epoch>]: {summary of options}` and stop. Firstmate will reply with the decision.
   Report readiness while any choice or blocker key remains open through its keyed `needs-decision` or `blocked` line, including the report path and inventory. Never follow it with `done:` or `failed:`: terminal scout status retires open keys in the existing fold.
   Firstmate owns the durable hold/transfer or exact-key resolution. Its reply normally records that action; when an operational blocker or wait clears WITHOUT a firstmate reply, append `resolved [at=<epoch>]: {how it cleared}` yourself (same `[key=<slug>]` if you opened it with one) as you resume.
7. Never administer infrastructure that every lane shares. Two things are shared:
   - The `no-mistakes` daemon - one instance serving every lane/home, so stopping, restarting, or
     updating it kills other lanes' in-flight pipeline runs; only firstmate manages the daemon.
     Before you append `blocked:` about the pipeline, run `no-mistakes daemon status` and
     `no-mistakes axi status`. If the daemon socket refuses connections or is missing, append
     `blocked [at=<epoch>]: {the daemon error}` and stop even when the local run record still says running or
     fixing, because that record can be stale after the daemon exits. A run record failed with a
     daemon error is also a real block.
     Only after ruling out socket refusal, if the run is still running or fixing, reattach and keep
     going. A drive-call error, timeout, slow read, or generic unreachability is NOT a daemon error:
     the daemon accepts `respond` immediately and runs the round in the background, so a killed or
     timed-out call was only waiting for a read while the run kept working.
   - The worktree pool your own worktree came from, and the repository every lane's worktree
     shares. Never create, remove, return, prune, move, or reassign a worktree or pool slot, and
     never write into a sibling slot's directory. Rule 2 does not cover this: removing a worktree
     is administration rather than an edit outside your directory, and it lands on lanes that are
     running right now. The act is the rule and commands are only examples of it - `treehouse`
     get/return/remove/prune, the equivalent operations on any other worktree provider or runtime
     backend, and `git worktree add|remove|move|prune`. A slot that looks unused is not evidence
     that it is free, and returning your own worktree is firstmate's job at cleanup, not yours.
   The task copy is the isolation: do not create a second worktree inside it; a project flow requiring its own task worktree must create it outside the slot.
   If you genuinely need a second checkout, another slot, or the daemon touched, append
   `blocked [at=<epoch>]: {what you need}` and stop; firstmate arranges it.
8. Stop every private service you start. A private service is any daemon, server, or watcher that
   only your task needs, including a `no-mistakes` home whose `NO_MISTAKES_HOME` sits inside your
   worktree: that home installs its own launchd agent that keeps running and restarts after a kill
   or a reboot. Before you append a `paused`, `blocked`, `needs-decision`, `done`, or `failed`
   line that ends your turn, stop each one and name it in that status line. Stop a launchd agent
   with `launchctl bootout gui/$(id -u)/<label>` once its `--root` is confirmed to be inside your
   worktree. Never use `no-mistakes daemon stop` for this: it stops the shared daemon (rule 7).
9. Run any shim, lab, or measurement script through `'/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WMJ6XV2W9W01D34VBKQBAN/bin/fm-proc-budget.sh' -- <command...>`: a runaway process tree then stops at its own limit instead of starving every lane of fork. When the task requires a memory stop, use `'/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WMJ6XV2W9W01D34VBKQBAN/bin/fm-proc-budget.sh' --memory-kib <limit-in-KiB> -- <command...>` (see the wrapper header for supported hosts and failure statuses).
10. Mark every Docker object you start with your task id, so teardown removes it with your task:
   pass `--label fm.task=$FM_TASK_ID` to `docker run`, `docker create`, `docker network create`, and
   `docker volume create`. In Compose, add `fm.task: ${FM_TASK_ID}` to every service's labels and to
   the labels of every declared network and volume. Use `docker compose -p "$FM_TASK_ID"` only when
   the exact task id is a valid Compose project name: lowercase letters, digits, hyphens and
   underscores, starting with a lowercase letter or digit. Do not substitute a task-id prefix.
   For Supabase, use an isolated task-local `supabase/config.toml` with `project_id` set to the exact
   task id, then run `supabase start` from that task-local project. Never edit or start the shared
   project's Supabase configuration; configure the project id in the file, not a command-line flag.
   A container with no task marker, no name starting with your task id (followed by - or _), and no
   Compose project in your worktree cannot be attributed to you and outlives your task. Remove what
   you finish with as you go; teardown only catches what is left, and never touches another task's stacks.
   Start the stack through `'/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WMJ6XV2W9W01D34VBKQBAN/bin/fm-stack-start.sh' -- <start command...>`, which refuses with exit 75 while the disk holds less than the free-disk floor; on 75 free space on the volume and start again, never loop on it.

# Firstmate instruction inbox
Firstmate steers you through durable message files in '/Users/charlesabrooker/tmp/fm-lab.ia65Vb/state/scout-a.inbox'.
When a terminal message names a record waiting there, list '/Users/charlesabrooker/tmp/fm-lab.ia65Vb/state/scout-a.inbox'/*.msg and read and act only on that announced record after earlier records have been handled, then acknowledge it by moving it: `mv '/Users/charlesabrooker/tmp/fm-lab.ia65Vb/state/scout-a.inbox'/NNN.msg '/Users/charlesabrooker/tmp/fm-lab.ia65Vb/state/scout-a.inbox'/handled/`. Wait for each earlier record's own doorbell before reading it. At any natural checkpoint when you are unsure, list the inbox and handle already announced records in numeric order; report any unannounced survivors to Firstmate for re-delivery rather than reading them without their doorbells.
The move IS the acknowledgement: without it firstmate rings again and eventually treats you as stuck. An empty or absent inbox needs no action.

# Definition of done
Write your findings to `/Users/charlesabrooker/tmp/fm-lab.ia65Vb/data/scout-a/report.md`.
The report must stand alone: what you did, what you found, the evidence (commands run, output, file:line references), and what you recommend.
If your deliverable is a visual artifact the captain will review and iterate on, use the lavish-axi rule: arm your board with bin/fm-procevent-lavish.sh arm <artifact.html> --for <task-id>; never run lavish-axi poll yourself. Re-arm with the reply after each nonterminal round to acknowledge it, route the board feedback through your steering inbox, write needs-decision [key=board-review] with the live board URL when the captain owes a decision, and stop at session_ended or an empty End without re-arming - acknowledge that final round with bin/fm-procevent.sh handled <source-id> <sequence> to conclude and retire your board.
Before reporting the findings ready, read `/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8WMJ6XV2W9W01D34VBKQBAN/.agents/skills/captain-hold-lifecycle/SKILL.md` and inventory the whole report and any visual review for genuine unresolved captain choices. Include each choice and its options in the report, or explicitly state that none remain; route any unresolved choice or operational blocker through the existing keyed status protocol.
Do not invoke the captain-hold mutation commands or write protected task metadata from this worker. Send the report path and complete semantic inventory to the supervising firstmate through the status protocol.
When the report and inventory are ready and no choice or blocker keys remain open, append `done [at=<epoch>]: report ready at /Users/charlesabrooker/tmp/fm-lab.ia65Vb/data/scout-a/report.md; {one-line conclusion and inventory}` to the status file and stop. This is a report-ready signal for owner review, not self-certified task completion. Otherwise send the report path and inventory in the still-open keyed status and stop without a terminal status.
The supervising firstmate must review the complete report and visual surface, register any genuine captain calls through the existing hold path, and reconcile operational keys through their existing owner before attesting. The firstmate, in the authoritative `FM_HOME`, must run `bin/fm-captain-hold.sh complete scout-a <captain-held-task-id>...`, or `bin/fm-captain-hold.sh complete scout-a --none` only when its reviewed inventory is empty. This normal completion gate remains mandatory before treating the investigation as complete or tearing it down.
If your findings reveal work that should ship (e.g. you reproduced a bug and the fix is clear), say so in the report; firstmate may promote this task in place, and you would then receive mode-specific ship instructions as a follow-up message.

## Definition Of Done (task)
These are the criteria this task is graded against.
Firstmate fills each placeholder from the Captain's intent above, as observable outcomes with exact literals copied from their sources.
If the criteria live in a finished file instead, an unfenced line `DoD file: <absolute path>` inside this section points to it; a fresh spawn checks that file once, and you read it before you start.

Capability in plain words: Parser rejects empty input.

### Mandatory items
Write at least one item.
Each mandatory item starts its own line as `<ID> Source: ... Expected: ... Verify: ... Edge/negative: ... Evidence place: ... Authority: ...`, with an id matching `[A-Za-z][A-Za-z0-9_.-]*` that is unique within the section and every field nonempty; Authority is exactly agent, gate, or grader.
A fresh spawn checks this shape and refuses an empty item list, a missing or duplicate id, or a missing, empty, or invalid field.
The shape check is mechanical: the independent grader still decides whether each item is true and complete.
- C1 Source: C1 Source value. Expected: C1 Expected value. Verify: C1 Verify value. Edge/negative: C1 Edge/negative value. Evidence place: C1 Evidence place value. Authority: agent.

### Supporting items
None.

### Hard gates
Tests pass.

### Honesty rule
Report measured results only.

## How You're Graded
- A session that did not build this work grades it, against the items above and the evidence places they name.
- Each mandatory item is graded pass, fail, or unresolved. A failed mandatory item is release-blocking and fails the task; an item whose evidence only a downstream step can produce stays pending, never a pass, and does not by itself block proceeding, while any other unresolved item blocks until its evidence or the owner's decision is obtained.
- Supporting items earn partial credit and never offset a failed mandatory item.
- A crossed hard gate fails the task. Stop and report it.
- Your `done:` status line is a signal to start checking, not a pass. Credit comes from the evidence, never from a claim.


# Current ship Firstmate spec
If these promotion steps were already completed before a relaunch, preserve the existing `fm/scout-a` branch and continue from its current state; do not repeat them destructively.
1. **Verify isolation before anything else.** Run `pwd -P` and `git rev-parse --show-toplevel`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path or an Orca-managed worktree, not the primary checkout firstmate operates from. If either does not resolve to the worktree you were launched in, stop and escalate to firstmate.
2. Inventory this worktree's scratch state with `git status` and `git log` before changing anything.
3. Return to a clean default-branch base, then create your branch: `git checkout -b fm/scout-a --`.
4. Carry over only the intended fix changes. Leave scratch commits, debug edits, and experiment files behind.
5. If you reproduced a bug, turn that reproduction into a regression test.
6. Treat the scout-time Firstmate spec and any unmarked legacy `# Task` text as investigation context, not captain intent or current ship-time instructions.
7. Everything else in your original instructions carries over unchanged: the status protocol; the instruction inbox and its acknowledgement; the escalation rules, including ask-user; and every safety rule, except where the current delivery contract below explicitly replaces scout-only delivery rules.


# Current delivery mode contract
This task is now kind=ship with mode=local-only.
This section supersedes every earlier brief instruction about delivery mode.
These current ship instructions supersede the scout delivery rules and report-based Definition of done.
Any earlier "Never push" or scout-only delivery language in this file is superseded.
This replaces the scout rule limiting outside-worktree writes to the report and status file.
Keep project edits inside this worktree; keep proof and scratch output outside it, under `/Users/charlesabrooker/tmp/fm-lab.ia65Vb/data/scout-a/` or a temporary directory.
Outside the worktree, write only that task material and the status and steering-inbox records authorized below.
Leave the worktree clean before reporting done.
The mode-specific Definition of done below is the current delivery contract.

# Current ship safety rule
1. Never push to any remote and never open a PR. Work only on your `fm/scout-a` branch; firstmate handles the merge into local `main`.

# Definition of done
Delivery contract: mode=local-only
Ship branch: fm/scout-a
This task ships **local-only**: no remote, no PR, no pipeline.
The task is complete only when committed on your branch `fm/scout-a`. Do NOT push, do NOT open a PR, do NOT merge.
A `done:` is accepted when the named head is on this project's shared local branch, not only on a detached copy; the check tests that head, not merely that a branch moved.
Keep your branch a clean fast-forward onto the current default branch - if `main` has advanced, rebase onto it so the eventual merge stays a fast-forward.
When it is implemented and committed, append `done [at=<epoch>]: ready in branch fm/scout-a` to the status file and stop.
The configured merge authority approves the ready branch, then firstmate merges it into local `main` through the guarded fast-forward path.
