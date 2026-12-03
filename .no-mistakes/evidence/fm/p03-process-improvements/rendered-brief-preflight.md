Before starting a new no-mistakes run, complete two fast local preflights so push-gate parks and unwired seams do not burn full pipeline rounds:
1. Run `bash /Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8YJ1MBT58BA4ZFTQG2790H9/bin/fm-prepush-check.sh` in this worktree to run any configured local `pre-push` hooks against `merge-base..HEAD`, and fix any failures locally before starting the run.
2. If your implementation spanned multiple layers or parallel subagent tracks, run a caller-wiring and boundary seam audit: verify every new writer, RPC or handler, schema field, and scope filter has a live production caller and an end-to-end boundary test exercising the seam, not just per-track unit tests.
Then build the separate verification plan from the current durable task brief:
`bash /Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8YJ1MBT58BA4ZFTQG2790H9/bin/fm-dod-lib.sh --verification-plan /tmp/fmpp.viwKxu/hm/data/nm/brief.md > /tmp/fmpp.viwKxu/hm/data/nm/verification-plan.md`
If plan construction fails, stop and report the error to firstmate; do not start a run with a partial plan.
Pass BOTH `--intent "<captain-intent>"` and `--verification-plan /tmp/fmpp.viwKxu/hm/data/nm/verification-plan.md` when starting the run.
