## Definition Of Done (task)

### User Outcome Achieved

- **U1** The command reports a successful result.
  *(mandatory)*
  - Basis: The request requires the result.
  - Expected: The command prints READY.
  - Verify: Run the command and inspect the output.
    - **Setup:** Create the input.
    - **Run:** Execute the command.
    ```text
    - **FAKE** A fenced example is not a criterion. *(mandatory)*
    ```
  - Edge/negative: ERROR does not pass.
  - Evidence: first result record.
  - Authority: grader

### Further outcome

- **S1** Supporting output is readable. *(supporting)*
  - Basis: The request values readability.
  - Expected: Output is legible.
  - Verify: Inspect the output.
  - Edge/negative: Unreadable output is not complete.
  - Evidence: supporting record.
  - Authority: agent

### Verification Complete

- **V1** Required results are current. *(mandatory)*
  - Basis: Current evidence is necessary.
  - Expected: U1 has a current disposition.
  - Verify: Inspect the result record for the reviewed revision.
  - Edge/negative: Missing results are unverified.
  - Evidence: later result record.
  - Authority: gate

## How You're Graded
All mandatory items must pass, and S1 cannot offset a failure.

## Contract Review
- Revision: fixture-r1
- Exit and basis: hypothetical fixture only, not a real review.
