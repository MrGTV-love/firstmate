# Live CLI transcript: calibrated no-mistakes review gate (bin/fm-review-record.py)
# Author (ship) model = claude-opus-4-6 (anthropic) unless noted. No external review rows unless noted.

### S1 routine cross-family cert (reader gpt-5.4, protected=no, widens=no): verify credits no-mistakes
$ verify 97fba791360a822be8c2447c01fa1f7466e28f76
{"schema":"fm-review-verification.v1","ok":true,"basis":"independent-review","pr":"https://github.com/example/repo/pull/9","head":"97fba791360a822be8c2447c01fa1f7466e28f76","at":1700000100,"source":"no-mistakes","reader_model":"gpt-5.4","reader_family":"openai","author_groups":{"ship":[{"model":"claude-opus-4-6","family":"anthropic"}]},"report":"no-mistakes:run-live","protected_class":"no"}
[exit 0]

### S1 plan reports zero uncovered families
$ plan 97fba791360a822be8c2447c01fa1f7466e28f76
{"schema":"fm-review-plan.v1","ok":true,"pr":"https://github.com/example/repo/pull/9","head":"97fba791360a822be8c2447c01fa1f7466e28f76","groups":{"ship":[{"model":"claude-opus-4-6","family":"anthropic"}]},"uncovered":[]}
[exit 0]

### S2 protected_class=yes at exact head: hold with not-qualified/protected_class
$ verify 40767f4fc14bb894d397ffdebe044cadfe086137
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"protected class is yes in no-mistakes run run-live at 40767f4fc14bb894d397ffdebe044cadfe086137; Main/captain merge authority required","code":"protected_class"}}
[exit 1]

### S3 widens_guard=yes: refuse credit
$ verify 0d8b1e136bce2094da8a4841761901a599e145f4
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"widens_guard is yes in no-mistakes run run-live at 0d8b1e136bce2094da8a4841761901a599e145f4; requires independent review of a cited harm-model reassessment or captain-word"}}
[exit 1]

### S4 same-family reader (claude reviewing claude): writer family not covered, refuse
$ verify 12dd8bb87b0eda89a8f50f857b028a11c7b3e68e
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"uncovered commit group ship, family anthropic; each author family needs an exact-head PASS reading this group whose reader_family is known and different from it (see --help for unknown-pipeline coverage); obtain the named read, set its actual trigger answers and local report, then record it with: FM_HOME=$LAB/s4-samefam/home FM_STATE_OVERRIDE=$LAB/s4-samefam/home/state $ROOT/bin/fm-review-record.py review --pr https://github.com/example/repo/pull/9 --head 12dd8bb87b0eda89a8f50f857b028a11c7b3e68e --verdict PASS --reader-model OUTSIDE_FAMILY_MODEL --author-groups '{\"ship\":[\"claude-opus-4-6\"]}' --covered-groups '[\"ship\"]' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report LOCAL_READER_REPORT"}}
[exit 1]

### S5 unknown served_model family: refuse
$ verify f9fd86832f92b30da9a085322f429d2ab887ccc3
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"served model mystery-model-1 has unknown reader family in no-mistakes run run-live at f9fd86832f92b30da9a085322f429d2ab887ccc3; obtain an independent known-family review"}}
[exit 1]

### S6 symlinked state.sqlite: fail closed
$ verify 3a50a2edc73448dd6af37c234ad041b9832ab691
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"}}
[exit 1]

### S7 absent state.sqlite: no credit
$ verify a01b5d0b78274716fc86c9de46adec2bb5fbaf2f
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"}}
[exit 1]

### S8 multi-link (hard-linked) state.sqlite: fail closed
$ verify 47c8654df1192de520e1de09966ece40cbf0a408
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"}}
[exit 1]

### S9 routine cert at R, clean base merge to live head: credit carries
$ verify 1d78da19ace131cd40c859638543a971fed95d02 8bc237a012686dc7da17a4c478492ae0307eab8e
{"schema":"fm-review-verification.v1","ok":true,"basis":"independent-review","pr":"https://github.com/example/repo/pull/9","head":"1d78da19ace131cd40c859638543a971fed95d02","at":1700000100,"source":"no-mistakes","reader_model":"gpt-5.4","reader_family":"openai","author_groups":{"ship":[{"model":"claude-opus-4-6","family":"anthropic"}]},"report":"no-mistakes:run-live","protected_class":"no","carried_from":"47c8654df1192de520e1de09966ece40cbf0a408","facts":["review carried from 47c8654df1192de520e1de09966ece40cbf0a408: the live head is that reviewed change merged cleanly with its base"]}
[exit 0]

### S10a failed protected_class=yes run at R, live head R: hold
$ verify e24755f5d9e4a3c57dd316fe0f0d02dd866b544b 113263ff43e60250322e34e62e4b658efe7741e3
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"protected class is yes in no-mistakes run run-live at e24755f5d9e4a3c57dd316fe0f0d02dd866b544b; Main/captain merge authority required","code":"protected_class"}}
[exit 1]

### S10b (round-4 R2) same run, clean base merge, ZERO review rows: still hold
$ verify 9b54f2b3b5f34c3c73677f95989c5432b7e7fd3e 113263ff43e60250322e34e62e4b658efe7741e3
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"protected class is yes in no-mistakes run run-live at e24755f5d9e4a3c57dd316fe0f0d02dd866b544b; Main/captain merge authority required","code":"protected_class"}}
[exit 1]

### S11 record external PASS at R answering Protected class: no
$ env FM_HOME=$LAB/s11-r1/home $ROOT/bin/fm-review-record.py review --pr https://github.com/example/repo/pull/9 --head 72ff02310f579c0c6c74f7b355594a40d9fac195 --verdict PASS --reader-model gpt-5.4 --author-groups {"ship":["claude-opus-4-6"]} --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report $LAB/s11-r1/report.md
recorded: review
[exit 0]

### S11 (round-2 R1) carried external 'no' at R after clean base merge: earlier yes still holds
$ verify 10ba0b2743f3102e61f1fac6598fe269d1947b6f 19cb8e667647dca354e4b207693b2f11a421a666
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"protected class is yes in no-mistakes run run-live at 72ff02310f579c0c6c74f7b355594a40d9fac195; Main/captain merge authority required","code":"protected_class"}}
[exit 1]

### S12 standing external FAIL at H beside a routine cert: refuse
$ verify 06ca6201a7539686691f886400ab9d33e2a48a1d
{"schema":"fm-review-verification.v1","ok":false,"error":{"kind":"not-qualified","message":"verdict is FAIL at live head 06ca6201a7539686691f886400ab9d33e2a48a1d (reader gpt-5.4, report $LAB/s12-fail/report.md); no later exact-head PASS covers group ship, family anthropic, that this FAIL read; record later exact-head PASS reads of that group from readers outside each of its families with: FM_HOME=$LAB/s12-fail/home FM_STATE_OVERRIDE=$LAB/s12-fail/home/state $ROOT/bin/fm-review-record.py review --pr https://github.com/example/repo/pull/9 --head 06ca6201a7539686691f886400ab9d33e2a48a1d --verdict PASS --reader-model OUTSIDE_FAMILY_MODEL --author-groups '{\"ship\":[\"claude-opus-4-6\"]}' --covered-groups '[\"ship\"]' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --report LOCAL_READER_REPORT; or obtain a fresh explicit captain merge instruction for this PR at this exact head and record the captain's actual words (never fabricated ones) in place of FRESH_CAPTAIN_WORDS with: FM_HOME=$LAB/s12-fail/home FM_STATE_OVERRIDE=$LAB/s12-fail/home/state $ROOT/bin/fm-review-record.py captain-word --pr https://github.com/example/repo/pull/9 --head 06ca6201a7539686691f886400ab9d33e2a48a1d --words FRESH_CAPTAIN_WORDS"}}
[exit 1]
