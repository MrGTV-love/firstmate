# Live drive: fm-review-record.py against real no-mistakes schema (no-mistakes version 96fa643a (96fa643a) 2026-12-01T09:21:22Z)

### S1 cross-family in-gate cert (ship+writer anthropic, served openai) -> verify passes, 0 review rows
$ verify
exit=0
{
 "schema": "fm-review-verification.v1",
 "ok": true,
 "basis": "independent-review",
 "pr": "https://github.com/example/repo/pull/9",
 "head": "9a28d97930e0b74dd8082dd21d2264d508fa0c9d",
 "at": 1700000100,
 "source": "no-mistakes",
 "reader_model": "gpt-5.4",
 "reader_family": "openai",
 "author_groups": {
  "ship": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ],
  "no-mistakes:anthropic": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ]
 },
 "report": "no-mistakes:run-1",
 "protected_class": "no"
}

### S1b plan from same cert
$ plan
exit=0
{
 "schema": "fm-review-plan.v1",
 "ok": true,
 "pr": "https://github.com/example/repo/pull/9",
 "head": "9a28d97930e0b74dd8082dd21d2264d508fa0c9d",
 "groups": {
  "ship": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ],
  "no-mistakes:anthropic": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ]
 },
 "uncovered": []
}

### S1c verify --review-only
$ verify --review-only
exit=0
{
 "schema": "fm-review-verification.v1",
 "ok": true,
 "basis": "independent-review",
 "pr": "https://github.com/example/repo/pull/9",
 "head": "9a28d97930e0b74dd8082dd21d2264d508fa0c9d",
 "at": 1700000100,
 "source": "no-mistakes",
 "reader_model": "gpt-5.4",
 "reader_family": "openai",
 "author_groups": {
  "ship": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ],
  "no-mistakes:anthropic": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ]
 },
 "report": "no-mistakes:run-1",
 "protected_class": "no"
}
review-records rows: 0

### S2 protected_class=yes -> not-qualified/protected_class
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "protected class is yes in no-mistakes run run-1 at 04e8f9ac0a26e55f549cad8fafa31a997c0c3cdd; Main/captain merge authority required",
  "code": "protected_class"
 }
}

### S3 widens_guard=yes -> refused
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "widens_guard is yes in no-mistakes run run-1 at c16ba09950333d800e7db13af204bfc9b8c7d13c; requires independent review of a cited harm-model reassessment or captain-word"
 }
}

### S4 same-family served_model -> refused
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "uncovered commit group no-mistakes:anthropic, family anthropic; each author family needs an exact-head PASS reading this group whose reader_family is known and different from it (see --help for unknown-pipeline coverage); obtain the named read, set its actual trigger answers and local report, then record it with: FM_HOME=/tmp/fmdrive.ONlZ/s4-samefam/home FM_STATE_OVERRIDE=/tmp/fmdrive.ONlZ/s4-samefam/home/state /Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8RHKY9BN7DXH74CR3BHXGWD/bin/fm-review-record.py review --pr https://github.com/example/repo/pull/9 --head c16ba09950333d800e7db13af204bfc9b8c7d13c --verdict PASS --reader-model OUTSIDE_FAMILY_MODEL --author-groups '{\"ship\":[\"claude-opus-4-6\"],\"no-mistakes:anthropic\":[\"claude-opus-4-6\"]}' --covered-groups '[\"no-mistakes:anthropic\"]' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report LOCAL_READER_REPORT"
 }
}

### S5 unknown served_model -> refused
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "served model mystery-model-9 has unknown reader family in no-mistakes run run-1 at e3d2d62f96819a3faba932955e01901af9080c54; obtain an independent known-family review"
 }
}

### S6 review step override_reason set -> not credited
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"
 }
}

### S7 symlinked state.sqlite -> fail closed
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"
 }
}

### S8 multi-link state.sqlite -> fail closed
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"
 }
}

### S9 codex writer with no model/provider (no-mistakes:unknown) + openai in-gate cert -> refused
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "uncovered commit group no-mistakes:unknown, family unknown; model family unknown needs one exact-head PASS of this group from a known reader family outside every ship family (anthropic), or exact-head PASS reads of this group from two different known reader families; obtain the reads one of those rules needs, set each read's actual trigger answers and local report, then record each with: FM_HOME=/tmp/fmdrive.ONlZ/s9-unknown-writer/home FM_STATE_OVERRIDE=/tmp/fmdrive.ONlZ/s9-unknown-writer/home/state /Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8RHKY9BN7DXH74CR3BHXGWD/bin/fm-review-record.py review --pr https://github.com/example/repo/pull/9 --head a691f01f14194373e5057fc89fdf21554d5829d4 --verdict PASS --reader-model OUTSIDE_SHIP_FAMILY_MODEL --author-groups '{\"ship\":[\"claude-opus-4-6\"],\"no-mistakes:unknown\":[\"unknown\"]}' --covered-groups '[\"no-mistakes:unknown\"]' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report LOCAL_READER_REPORT; or repair the author evidence so every author model has a known family, or obtain a fresh explicit captain merge instruction for this PR at this exact head and record the captain's actual words (never fabricated ones) in place of FRESH_CAPTAIN_WORDS with: FM_HOME=/tmp/fmdrive.ONlZ/s9-unknown-writer/home FM_STATE_OVERRIDE=/tmp/fmdrive.ONlZ/s9-unknown-writer/home/state /Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8RHKY9BN7DXH74CR3BHXGWD/bin/fm-review-record.py captain-word --pr https://github.com/example/repo/pull/9 --head a691f01f14194373e5057fc89fdf21554d5829d4 --words FRESH_CAPTAIN_WORDS"
 }
}

### S9b plan names reader_outside
$ plan
exit=0
{
 "schema": "fm-review-plan.v1",
 "ok": true,
 "pr": "https://github.com/example/repo/pull/9",
 "head": "a691f01f14194373e5057fc89fdf21554d5829d4",
 "groups": {
  "ship": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ],
  "no-mistakes:unknown": [
   {
    "model": "unknown",
    "family": "unknown"
   }
  ]
 },
 "uncovered": [
  {
   "group": "no-mistakes:unknown",
   "families": [
    "unknown"
   ],
   "reader_outside": [
    "openai"
   ]
  }
 ]
}
recorded: review

### S9c after a google external PASS of no-mistakes:unknown -> verify passes
$ verify
exit=0
{
 "schema": "fm-review-verification.v1",
 "ok": true,
 "basis": "independent-review",
 "pr": "https://github.com/example/repo/pull/9",
 "head": "a691f01f14194373e5057fc89fdf21554d5829d4",
 "at": 1796126811,
 "source": "no-mistakes",
 "reader_model": "gpt-5.4",
 "reader_family": "openai",
 "author_groups": {
  "ship": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ],
  "no-mistakes:unknown": [
   {
    "model": "unknown",
    "family": "unknown"
   }
  ]
 },
 "report": "no-mistakes:run-1",
 "protected_class": "no"
}

### S10 standing external FAIL + in-gate cert -> refused
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "verdict is FAIL at live head 45e16ebbf142a3806d328d2f73dd90109da2d6dc (reader gemini-2.5-pro, report /tmp/fmdrive.ONlZ/s10-extfail/r.md); no later exact-head PASS covers group ship, family anthropic, that this FAIL read; record later exact-head PASS reads of that group from readers outside each of its families with: FM_HOME=/tmp/fmdrive.ONlZ/s10-extfail/home FM_STATE_OVERRIDE=/tmp/fmdrive.ONlZ/s10-extfail/home/state /Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8RHKY9BN7DXH74CR3BHXGWD/bin/fm-review-record.py review --pr https://github.com/example/repo/pull/9 --head 45e16ebbf142a3806d328d2f73dd90109da2d6dc --verdict PASS --reader-model OUTSIDE_FAMILY_MODEL --author-groups '{\"ship\":[\"claude-opus-4-6\"],\"no-mistakes:anthropic\":[\"claude-opus-4-6\"]}' --covered-groups '[\"ship\"]' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report LOCAL_READER_REPORT; or obtain a fresh explicit captain merge instruction for this PR at this exact head and record the captain's actual words (never fabricated ones) in place of FRESH_CAPTAIN_WORDS with: FM_HOME=/tmp/fmdrive.ONlZ/s10-extfail/home FM_STATE_OVERRIDE=/tmp/fmdrive.ONlZ/s10-extfail/home/state /Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8RHKY9BN7DXH74CR3BHXGWD/bin/fm-review-record.py captain-word --pr https://github.com/example/repo/pull/9 --head 45e16ebbf142a3806d328d2f73dd90109da2d6dc --words FRESH_CAPTAIN_WORDS"
 }
}

### S11 cert at R, live head = clean merge of base -> verify passes (carried)
$ verify
exit=0
{
 "schema": "fm-review-verification.v1",
 "ok": true,
 "basis": "independent-review",
 "pr": "https://github.com/example/repo/pull/9",
 "head": "f749e5bab923db9128dd036c76166fa49732d79c",
 "at": 1700000100,
 "source": "no-mistakes",
 "reader_model": "gpt-5.4",
 "reader_family": "openai",
 "author_groups": {
  "ship": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ],
  "no-mistakes:anthropic": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ]
 },
 "report": "no-mistakes:run-1",
 "protected_class": "no",
 "carried_from": "45e16ebbf142a3806d328d2f73dd90109da2d6dc",
 "facts": [
  "review carried from 45e16ebbf142a3806d328d2f73dd90109da2d6dc: the live head is that reviewed change merged cleanly with its base"
 ]
}

### S11b adversarial: unreviewed commit after merge -> refused
$ verify
exit=1
{
 "schema": "fm-review-verification.v1",
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"
 }
}
review-records rows (live-head PASS then delayed ancestor row): 2

### S12 external PASS at live head, later ancestor row, no NM DB -> verify still passes
$ verify
exit=0
{
 "schema": "fm-review-verification.v1",
 "ok": true,
 "basis": "independent-review",
 "pr": "https://github.com/example/repo/pull/9",
 "head": "c0b127cbff2d2fccd6bb343d762ae74df3cbb079",
 "at": 1796126814,
 "reader_model": "gpt-5.4",
 "reader_family": "openai",
 "author_groups": {
  "ship": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ]
 },
 "report": "/tmp/fmdrive.ONlZ/s12-ancestor/r.md",
 "report_sha256": "42cfa4a371cbf449cc6a171ecb7f49cb60ab161ab52c9e1b0170a5a0a927c845"
}

### S12b same with --review-only
$ verify --review-only
exit=0
{
 "schema": "fm-review-verification.v1",
 "ok": true,
 "basis": "independent-review",
 "pr": "https://github.com/example/repo/pull/9",
 "head": "c0b127cbff2d2fccd6bb343d762ae74df3cbb079",
 "at": 1796126814,
 "reader_model": "gpt-5.4",
 "reader_family": "openai",
 "author_groups": {
  "ship": [
   {
    "model": "claude-opus-4-6",
    "family": "anthropic"
   }
  ]
 },
 "report": "/tmp/fmdrive.ONlZ/s12-ancestor/r.md",
 "report_sha256": "42cfa4a371cbf449cc6a171ecb7f49cb60ab161ab52c9e1b0170a5a0a927c845"
}
