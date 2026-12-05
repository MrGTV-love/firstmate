#!/usr/bin/env bash
# Drive the real runner and the real ci.yml pr-plan step against disposable commits.
S=/tmp/fm-eq.ShQxIa
cp -Rc $S/new $S/adv; R=$S/adv; cd $R || exit 1
base=$(git rev-parse HEAD)
reset() { git reset -q --hard $base; git clean -qfdx; }
sel() { bash bin/fm-test-run.sh --list --changed --base $base 2>&1; echo "  [exit=$?]"; }
P=tests/manifests/families/standalone.paths
bad() { reset; printf '%b\n' "$2" >> $P; git commit -qam row; c=$(git rev-parse HEAD); mkdir -p bin; printf 'x\n' > bin/fm-adv-probe.sh
  echo "== $1: row $(printf '%q' "$2")"; out=$(bash bin/fm-test-run.sh --list --changed --base $c 2>&1); rc=$?; printf '%s\n  [exit=%s]\n' "$out" $rc | sed "s#$R#ROOT#g"; }
bad "absent test selects nothing"      'bin/fm-adv-probe.sh\t__script__:fm-nope.test.sh'
cov=$(bash bin/fm-test-run.sh --check-coverage 2>&1); rc=$?; echo "-- --check-coverage on that row:"; printf '%s\n  [exit=%s]\n' "$cov" $rc | sed "s#$R#ROOT#g" | tail -4
bad "unknown family"                   'bin/fm-adv-probe.sh\tstandalon'
bad "absent non-test target"           'bin/fm-adv-probe.sh\t__script__:missing-helper.sh'
bad "existing non-test target"         'bin/fm-adv-probe.sh\t__script__:lib.sh'
bad "nested/traversal absent target"   'bin/fm-adv-probe.sh\t__script__:../nope.test.sh'
bad "extra tab"                        'bin/fm-adv-probe.sh\t__script__:fm-nope.test.sh\textra.test.sh'
bad "empty target"                     'bin/fm-adv-probe.sh\t'
bad "no tab"                           'bin/fm-adv-probe.sh'
bad "empty script name"                'bin/fm-adv-probe.sh\t__script__:'
bad "new valid row selects its test"   'bin/fm-adv-probe.sh\t__script__:fm-brief.test.sh'
reset; git rm -q tests/fm-tier1-reap.test.sh; echo '#x' >> bin/fm-tier1-reap.sh
echo "== delete the row's test and edit its source together (new runner)"; sel

plan() { # run the ci.yml "Compute PR gate scope" step verbatim on the HEAD commit
  python3 -c 'import yaml;print(next(s for s in yaml.safe_load(open(".github/workflows/ci.yml"))["jobs"]["pr-plan"]["steps"] if s.get("id")=="plan")["run"])' > $S/h/plan.sh
  HAS_FULL_CI_LABEL=false GITHUB_OUTPUT=$S/h/gh.out bash $S/h/plan.sh 2>&1 | tail -3; }
reset; printf 'bin/fm-adv-probe.sh\t__script__:fm-brief.test.sh\n' >> $P; git commit -qam manifest-only
echo "== ci pr-plan: commit adds one .paths row"; bash bin/fm-test-run.sh --list --changed --base HEAD^1; plan
reset; echo '# x' >> bin/fm-test-run.sh; git commit -qam runner
echo "== ci pr-plan: commit edits bin/fm-test-run.sh"; echo "selected: $(bash bin/fm-test-run.sh --list --changed --base HEAD^1 | wc -l)"; plan
