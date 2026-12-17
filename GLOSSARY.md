# Firstmate

Firstmate coordinates software delivery across multiple repositories by supervising isolated autonomous worker sessions, enforcing worktree custody and independent review gates, and escalating only owner-level decisions.

## Actors and Homes

**Home**:
An isolated operational directory holding private configuration, task records, supervision state, and project clones for one supervisor instance.
_Avoid_: Workspace, root, profile

**Firstmate**:
The primary supervisor agent operating in the main **Home** as the single point of contact with the human owner across all projects.
_Avoid_: Orchestrator, master, controller

**Secondmate**:
A persistent domain-scoped supervisor agent running in its own provisioned **Home** and acting only on work routed by **Firstmate**.
_Avoid_: Sub-orchestrator, child manager, worker home

**Crewmate**:
A disposable autonomous worker session spawned into an isolated **Task Copy** to deliver one **Ship** or **Scout** assignment without addressing the owner directly.
_Avoid_: Subagent, helper, bot

**Harness**:
An external coding-agent runtime (such as Claude Code, omp, DSH, Pi, Codex, or Antigravity) inside which a supervisor or **Crewmate** executes turns.
_Avoid_: Engine, client, model wrapper

**Runtime Backend**:
The terminal or session multiplexer (such as tmux, Herdr, Zellij, Orca, or cmux) that hosts live agent endpoints and captures screen state.
_Avoid_: Provider, terminal service, window manager

## Work and Supervision

**Ship**:
A **Crewmate** assignment that modifies a project inside an isolated **Task Copy** and delivers through the project's configured landing path.
_Avoid_: Build task, coding job, ticket

**Scout**:
A read-only or scratch **Crewmate** investigation that produces a durable report and open-decision inventory without publishing project changes.
_Avoid_: Research agent, spike, audit job

**Task Record**:
The durable per-assignment metadata binding a task identifier to its project, **Task Copy**, **Harness**, **Runtime Backend** endpoint, delivery mode, and pull request.
_Avoid_: Session file, state blob, job spec

**Status Event**:
An append-only declaration written by a **Crewmate** or **Secondmate** to report a phase change, open decision, blocker, declared wait, or terminal outcome.
_Avoid_: Log line, heartbeat ping, message

**Declared Wait**:
A **Status Event** or recorded hold stating the external dependency, owner decision, or timestamp that explains why an assigned lane is legitimately quiet.
_Avoid_: Sleep, idle state, timeout

**Wake**:
A durable, generation-bound notification requiring supervisor triage and explicit acknowledgement before supervision resumes waiting.
_Avoid_: Alert, interrupt, callback

**Supervision Store**:
The supervisor-owned state record within a **Home** that folds **Status Events**, tracks presentation progress, and serializes the **Wake** queue.
_Avoid_: Cursor cache, sidecar directory, status fold

**Captain Hold**:
A durable backlog hold transferring an unresolved product, spend, or boundary decision to the human owner while keeping the originating work accountable.
_Avoid_: Blocked ticket, pause flag, escalation note

## Custody and Landing

**Task Copy**:
An isolated git working tree leased to a single **Crewmate** assignment, distinct from the project's primary checkout.
_Avoid_: Clone, sandbox, scratch repo

**Workspace Custody**:
The invariant and governing module ensuring every **Task Copy** is isolated at launch and never reclaimed while unlanded commits or unique unarchived files remain.
_Avoid_: Pool cleanup, worktree manager, slot reaper

**Landed Work Proof**:
Positive verification that every commit in a **Task Copy** (and any nested copy) is reachable in the target branch, matched by an authenticated merged change, or held in an approved preservation bundle.
_Avoid_: Clean check, git status check, branch merged flag

**Copy Hygiene**:
The classification of untracked and ignored paths inside a **Task Copy** into disposable scratch, preservable evidence archived before release, or unique material that refuses reclamation.
_Avoid_: Ignore list, clean filter, gitclean rule

**Landing Gate**:
The pre-merge verification proving a **Ship** candidate satisfies its Definition of Done, independent cross-family review, required checks, and merge authority at the exact head.
_Avoid_: Merge script, PR checker, review pipeline
