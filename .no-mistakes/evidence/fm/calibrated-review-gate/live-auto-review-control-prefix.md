# CONTROL: same case C with bin/fm-review-record.py from cfdc56b67 (before the round-4 R2 fix)
## C. Round-4 R2: FAILED run certified protected_class=yes at R, base moves, PR merges base cleanly (H), ZERO review rows
  step -> state=[held: protected class is yes in no-mistakes run run-cal at 697aec07750f87a99e73c46042e39dcd601ecaf1; Main/captain merge authority required] reads=0 reviews=0 merges=0
  RESULT C@R: runner_calls=0 review_rows=0 merges=0 state=[held: protected class is yes in no-mistakes run run-cal at 697aec07750f87a99e73c46042e39dcd601ecaf1; Main/captain merge authority required]
  R=697aec07750f H=7d810a85085f tree(R)!=tree(H): yes
  step -> state=[reading 7d810a85085f by openai-codex/gpt-6.1-terra] reads=1 reviews=0 merges=0
  step -> state=[merged https://github.com/example/repo/pull/9] reads=1 reviews=1 merges=1
  RESULT C@H: runner_calls=1 review_rows=1 merges=1 state=[merged https://github.com/example/repo/pull/9]
