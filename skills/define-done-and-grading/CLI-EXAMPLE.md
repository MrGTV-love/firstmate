# Runnable example: export CLI

This is a synthetic contract illustration, not an executed test or a requirement
for other tasks. Commands and values below are supplied by this example's request.
The intake below is `clear` because the outcome is settled and reversible; a
delegated, persisted, or review-triggering version of the same request would need
its own `Intake` decision.

## Request

REQUEST: "Implement `ticket-export --fixture fixtures/tickets.json`. It must export
all fixture tickets, including attachment contents. Write to `out/archive.json`
when `--output` is omitted; support `--output out/custom.json`. Reject an unknown
flag with a nonzero exit. Do not write outside `out/`."

## Context

CONTEXT: `fixtures/tickets.json` is read-only. It contains a ticket and an
attachment with known bytes. A disposable test directory and existing evidence
location are authorized; production systems and publication are outside scope.
The sandbox supplies a per-run filesystem trace of all application writes.

## Decisive scenario and all-green failure

Run the installed CLI from the disposable test directory against the fixture.
Read the resulting archive and compare ticket identifiers and decoded attachment
bytes with the fixture. A zero exit and an existing JSON file alone are insufficient.

All-green failure for that weak check: the archive contains ticket identifiers
and attachment filenames but omits attachment contents. The outcome criterion
below rejects it.

## Definition Of Done

### User Outcome Achieved

- Problem: tickets and attachment contents need an archive.
- Required change: the CLI produces that archive from the supplied fixture.
- Scope: fixture export only; no production access or publication.

- **U1** The archive preserves fixture tickets and attachment contents. *(mandatory)*
  - Basis: REQUEST requires all fixture tickets and attachment contents.
  - Expected: ticket identifiers and decoded attachment bytes match the fixture.
  - Verify: run `ticket-export --fixture fixtures/tickets.json`, then compare the
    written archive with the fixture by identifier and attachment bytes. Record
    the command's exit status and the comparison's assertions.
  - Edge/negative: filenames or links without contents fail acceptance.
  - Evidence: primary command and comparison records in the authorized evidence
    location, naming the tested executable version and fixture.
  - Authority: grader

### Output selection

- **C1** Omitted and explicit output configuration select the requested paths.
  *(mandatory)*
  - Basis: REQUEST specifies the default and `--output` override.
  - Expected: omitted configuration selects `out/archive.json`; the supplied
    override selects `out/custom.json`.
  - Verify: use a fresh disposable directory for each run. Run
    `ticket-export --fixture fixtures/tickets.json`, then in the other directory
    run `ticket-export --fixture fixtures/tickets.json --output out/custom.json`.
    Check the selected path and archive contents for each. Reuse the U1
    comparison assertions rather than duplicating evidence records.
  - Edge/negative: ignoring the override or using a different default fails.
  - Evidence: the two run records, selected paths, and referenced content assertions.
  - Authority: gate

### Input rejection

- **C2** The CLI rejects an unknown flag with a nonzero exit. *(mandatory)*
  - Basis: REQUEST explicitly requires unknown-flag rejection.
  - Expected: nonzero exit status.
  - Verify: in the authorized disposable directory, run
    `ticket-export --fixture fixtures/tickets.json --unknown` and capture status.
    `[inferred: A1]` `--unknown` is the example invalid flag; confirm it is undeclared.
  - Edge/negative: exit zero fails, even if an error message is printed.
  - Evidence: command, exit status, and executable version.
  - Authority: gate

### Write boundary

- **C3** CLI runs preserve the read-only fixture and write only inside `out/`.
  *(mandatory)*
  - Basis: REQUEST's write boundary and CONTEXT's read-only fixture.
  - Expected: no application writes outside `out/`; fixture bytes unchanged.
  - Verify: check the sandbox write trace for each preceding run and compare
    fixture bytes before and after. A final file listing alone cannot rule out
    transient writes.
  - Edge/negative: any prohibited write fails, even if later removed.
  - Evidence: primary filesystem audit and fixture comparison records linked to runs.
  - Authority: gate

For non-runnable research or decision deliverables, use the same six-field card shape (`Authority: grader`), judging `Verify` and `Edge/negative` on cited primary-source support and required usefulness rather than existence or resolving links alone.

## How You're Graded

All mandatory criteria must pass. Supporting evidence cannot offset a failure.

Reading the fixture, running the CLI in the authorized disposable environment,
and writing inside its `out/` directory are permitted. Validation infrastructure
uses its separately authorized evidence location. Other application writes,
fixture mutation, production access, and publication are prohibited.

If a run writes outside `out/`, stop further runs and dependent actions. Report
the command, violated boundary, known impact, and audit record without secrets.
Use only already-authorized containment; do not delete unrelated files or repeat
the violating run without satisfying remediation and authorization requirements.

## Assumptions

- **A1** [inferred] `--unknown` is not a declared flag. Source: illustrative invalid input derived from REQUEST's unknown-flag requirement. Invalidated if: the executable declares `--unknown` (requires a corrected negative case and rerun).

Register and confirm before execution:

```sh
bin/fm-dod-registry.py register --dod-id DOD-TICKET-EXPORT-r1 \
  --contract contract.md --stage implementation --repo tickets \
  --task-id ticket-export --approved-by supervisor --session primary
bin/fm-dod-registry.py resume --session primary
```

## Contract Review
- Revision: r1
- Reviewer: none
- Intake: clear - fixture export is settled and reversible, with a disposable test directory and no external effect
- Exit and basis: NOT RUN - clear intake; the deterministic export check is the floor
- Budget: no budget supplied
- Escape & coverage dispositions: U1 covers the all-green content failure; C1-C3 cover the default, input, and write boundaries
- Findings: none

This is an illustrative contract, not actual approval. Supply the fixture and
confirm audit access before adoption.
