## A. Routine covered PR: cross-family in-gate cert (reader openai-codex/gpt-6.1-terra, author claude-sonnet-5-5), protected_class=no, green CI
  step -> state=[merged https://github.com/example/repo/pull/9] reads=0 reviews=0 merges=1
  RESULT A: runner_calls=0 review_rows=0 merges=1 state=[merged https://github.com/example/repo/pull/9]
## B. protected_class=yes at exact head
  step -> state=[held: protected class is yes in no-mistakes run run-cal at 887195e00d92dec48d251f2e54828a0b194c8a95; Main/captain merge authority required] reads=0 reviews=0 merges=0
  step -> state=[held: protected class is yes in no-mistakes run run-cal at 887195e00d92dec48d251f2e54828a0b194c8a95; Main/captain merge authority required] reads=0 reviews=0 merges=0
  RESULT B: runner_calls=0 review_rows=0 merges=0 state=[held: protected class is yes in no-mistakes run run-cal at 887195e00d92dec48d251f2e54828a0b194c8a95; Main/captain merge authority required]
## C. Round-4 R2: FAILED run certified protected_class=yes at R, base moves, PR merges base cleanly (H), ZERO review rows
  step -> state=[held: protected class is yes in no-mistakes run run-cal at 83b52e7afc979aa2554997ea435889ec1d3f1b16; Main/captain merge authority required] reads=0 reviews=0 merges=0
  RESULT C@R: runner_calls=0 review_rows=0 merges=0 state=[held: protected class is yes in no-mistakes run run-cal at 83b52e7afc979aa2554997ea435889ec1d3f1b16; Main/captain merge authority required]
  R=83b52e7afc97 H=1b1a34c6ac1f tree(R)!=tree(H): yes
  step -> state=[held: protected class is yes in no-mistakes run run-cal at 83b52e7afc979aa2554997ea435889ec1d3f1b16; Main/captain merge authority required] reads=0 reviews=0 merges=0
  step -> state=[held: protected class is yes in no-mistakes run run-cal at 83b52e7afc979aa2554997ea435889ec1d3f1b16; Main/captain merge authority required] reads=0 reviews=0 merges=0
  RESULT C@H: runner_calls=0 review_rows=0 merges=0 state=[held: protected class is yes in no-mistakes run run-cal at 83b52e7afc979aa2554997ea435889ec1d3f1b16; Main/captain merge authority required]
