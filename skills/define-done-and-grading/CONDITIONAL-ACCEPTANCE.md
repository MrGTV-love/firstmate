# Conditional acceptance

Apply only when `REQUEST` or `CONTEXT` depends on a longitudinal metric intervention or an uncontrolled post-delivery external event.

## Intervention or improvement

Before intervention, establish the baseline (or measurement plan at a design-only stage), comparison method, target threshold, population, operating conditions, evaluation horizon/persistence, and guardrail limits inside existing `Expected`, `Verify`, and `Edge/negative` fields. Trace thresholds to `REQUEST` or obtain explicit owner agreement; route unsettled thresholds under `Missing facts` (`Acceptance decision`).

When ongoing operational use of an accepted intervention is authorized, name the monitoring owner, evidence source, agreed regression thresholds, and reconsideration triggers within that authorization. Planning monitoring grants neither access nor operational authority. Record later design changes as amendments, never as pre-registered evidence.

## Future external event

When the requested outcome genuinely depends on an uncontrolled future event, specify in the criterion:
- Qualifying event.
- Observation owner and primary evidence source.
- Agreed observation window and review date.
- Disposition if no event occurs within the window.

Window expiry ends observation, not acceptance: report the criterion `Unverified` (fixture checks do not silently substitute for the live event unless an approved amendment says so). An uncontrolled future event is `mandatory` only with an explicit `REQUEST` basis or owner agreement.
