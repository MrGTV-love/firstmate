---
name: agent-skill-trigger-index
description: Load only when auditing or maintaining the complete agent-only skill trigger index.
user-invocable: false
metadata:
  internal: true
---

# Agent-only reference skills

These skills are not captain-invocable; load them only at their precise triggers.
The machine-readable deterministic wake trigger companion compiled by `bin/fm-skill-index.mjs` lives in `triggers.json` beside this file.

- `operational-home-layout` - load when locating, interpreting, or changing Firstmate home, config, data, state, project, or generated runtime paths.
- `session-start-recovery` - load when the session-start digest reports unfinished checks, actionable diagnostics, recovery inputs, or output requiring interpretation.
- `bootstrap-diagnostics` - load whenever the session-start digest's bootstrap or network-checks section prints an actionable diagnostic line (`MISSING:`, `MISSING_MANUAL:`, `PATH_MISSING:`, `PRESENTATION_UNAVAILABLE:`, `BACKEND_INVALID:`, `NEEDS_GH_AUTH`, `TANGLE:`, `STARTUP_MEMORY_BUDGET:`, `CREW_DISPATCH: invalid`, `MODEL_FRESHNESS:`, `REVIEW_RUNNER:`, `FLEET_SYNC:`, `NETWORK_CHECKS:`, `HOME_SUMMARY:`, `BACKLOG_RECONCILE:`, `SECONDMATE_SYNC:`, `SECONDMATE_LIVENESS:`, `SECONDMATE_HANDOFF:`, `NUDGE_SECONDMATES:`, or `FMX:`), or when `BOOTSTRAP_INFO:` says an interrupted backlog cleanup may have left an endpoint or local copy, or on a `check: home-summary-refresh` wake; silence and other `BOOTSTRAP_INFO:` facts need no load.
- `diagnostic-reasoning` - load before scoping a reported bug and before acting on a diagnostic report, when the captain asks what agents keep getting wrong or for a repeat-mistake sweep, and when a second instance of an already-seen mistake class surfaces.
- `ask-user-authority` - load before deciding any ask-user finding.
- `validation-supervision` - see the [authoritative load triggers](../validation-supervision/SKILL.md) in the skill's description.
- `ship-landing` - load when a ship reports a PR or ready branch, when deciding or monitoring landing, and before task cleanup.
- `scout-completion` - load when a scout reports completion, presents a visual artifact for iteration, or is being considered for promotion to implementation.
- `quota-array-dispatch` - load before choosing among a matched crew-dispatch profile array from current quota-axi default TOON.
- `harness-adapters` - load before spawning or recovering a crewmate or secondmate, handling a trust dialog, sending a harness-specific skill invocation, interrupting or exiting an agent, resuming an exited agent, or verifying a new harness adapter.
- `firstmate-orca` - load before switching to Orca, spawning or supervising Orca-backed work, smoke-testing Orca backend behavior, debugging Orca task state, or reconciling Orca-backed task metadata.
- `verify-task-lifecycle` - load before changing how a task's phase is derived, how the open-loops clock pings or hails the captain, where that clock runs or how a hail is delivered to the captain, how a captain answer resets a task, how a grading verdict moves a task, or what a merge checks before it lands; before changing any path that removes a task copy, resets or returns a pool slot, deletes a branch or ref, or closes a backlog row; and when an assigned task went silent, never reached the captain, lost a worker's commit, or merged on evidence that did not cover what landed.
- `verify-wake-queue` - load before changing how `fm_wake_append` numbers or writes wake rows, or how `bin/fm-wake-drain.sh` claims, presents, cuts off, or consumes them, and when a wake seems to have vanished without being shown.
- `project-management` - load before adding, creating, removing, or initializing a project.
  Cloning or registering a project is add intake and uses the same trigger.
- `stuck-crewmate-recovery` - load on every `stale:` wake before any verdict, especially repeated escalation or `demand-deep-inspection`, even for finished, deliberately paused, or idle workers; also for dead/missing endpoints, looping or unresponsive workers, repeated confusion, brief-answered questions, failed steering, moved-copy reconciliation, or live-worker pipeline-dead/timeout claims.
- `secondmate-provisioning` - load before creating, seeding, validating, launching, handing backlog to, recovering, pushing inherited local material into, or retiring a secondmate home, and before editing `data/secondmates.md`.
- `captain-hold-lifecycle` - load before treating an investigation or visual review as complete, before ending a visual review that exposed a captain decision, when recording or routing the captain's answer, and on any `RECORD DIVERGENCE` line from the wake drain.
- `away-quiet-supervision` - load whenever /afk or /quiet is invoked, an away or quiet record exists, or a marked away-supervisor message arrives.
- `process-event-sources` - load before arming a long-polling source, before registering a deterministic condition->action watch (do X as soon as Y is true), on any `procevent <adapter> <source-id> <sequence>` check wake, and on any `process-event source stranded` or `process-event source failed to start` check wake.
  Never run a registered source's blocking command yourself in a conversational turn.
- `fmx-respond` - load on an `x-mention <request_id>` `check:` wake to handle the mention, on an `x-mode-error ...` `check:` wake to report the Relay configuration blocker, on a `public-followup ...` `check:` wake or a startup-surfaced public commitment, and on any milestone or terminal wake for a Relay-linked task before posting its completion follow-up; relevant only when Relay is on.
- `firstmate-codexapp` - load before coordinating a visible Codex Desktop thread, evaluating a Codex App backend request, or reconciling Codex Desktop host-tool smoke evidence for Firstmate work.
- `firstmate-coding-guidelines` - load before changing firstmate's shared, tracked material, as defined by section 1's list, whether editing directly or briefing a crewmate for a firstmate-repo task.
- `backlog-maintenance` - load before filing, holding, updating, archiving, or handing off backlog items or task notes, and on escalated open-work receipts whose output names no captain hold.
- `captain-facing-wording` - load before translating worker or supervision evidence into captain-facing chat, including PR review or merge replies.
- `check-result-handling` - load on any `check:` wake before acting on its named result.
- `crew-brief-authoring` - load before creating or changing a ship, scout, or secondmate brief, and before spawning or promoting work from one.
- `dispatch-profile-intake` - load at every crewmate or scout intake before resolving dispatch profiles, and before a request that hands model choices to a program's own model calls.
- `knowledge-routing` - load before recording durable knowledge, captain preferences, learnings, or project memory.
- `task-delivery` - load before selecting, executing, supervising, or reviewing a task's delivery path.
- `worker-steering` - load before steering a worker or secondmate, answering a keyed worker decision, retrying an unconfirmed steer, or relaying a changed task request.
