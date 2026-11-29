Live validation of bin/fm-landing-loop.py and bin/fm-landing-loop-install.sh (fm/landing-loop-standalone @ d03b3ede4).
GitHub is a local git-backed shim (driver/fake-forge-gh.py): compare, PR view, GraphQL and
server-side update-branch are computed from a real local bare repo; nothing reached real GitHub.
no-mistakes and fm-duration are local shims in drive2. Homes were disposable /tmp dirs, now removed.
01 / 02  targeted suites tests/fm-landing-loop-train.test.sh and tests/fm-landing-loop.test.sh (all ok)
03       driver/drive.sh: serial direct-PR updates, conflict wake, failed-update wake + backoff, train
         without --worktree in a non-git home, --prs without --worktree exit 2, train --build, exit 1 on reuse
04       installer render + plutil lint + install/status/uninstall through the test seam (stub launchctl)
05       driver/drive2.sh: cumulative train exclusion, single-flight lock, no-mistakes merge-train rerun and
         completed-head dedup, real fm-pr-ready-reconcile.sh on an empty home
