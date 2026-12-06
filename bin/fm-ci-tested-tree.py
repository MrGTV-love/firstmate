#!/usr/bin/env python3
"""Record, and look up, a tree that a fully green full-route CI run tested.

Usage:
  fm-ci-tested-tree.py record --repo <owner/repo> --event <event> --head-repo <owner/repo>
                              --gate <result> --run-full <true|false> --out <file>
  fm-ci-tested-tree.py lookup --repo <owner/repo> --commit <sha>

The record is an Actions artifact of the CI run, named
  fm-ci-tested-tree-<tree>-wf-<blob>
for the merge tree the run tested and the blob of .github/workflows/ci.yml in
it. Its file holds one line naming the tree, the blob, and the first parent.

record runs in CI's non-required `Record tested tree` job, which starts only
after `CI gate` passed, in a checkout of the run's merge commit that holds its
first parent. It names a record only when the event is a pull_request from
<repo> itself, the gate passed, the planner chose the full route, and ci.yml is
the same blob as in the first parent (main): a fork can change the workflow
that judges it, and a changed ci.yml has not run its push path. It then writes
<file> and prints `name=<artifact name>` for $GITHUB_OUTPUT; otherwise it
prints why on stderr and nothing on stdout. Exit 1 means a git read failed.

lookup needs <commit> and its first parent in the current repository. It
refuses a commit that changes ci.yml, then reads the artifacts named for the
commit's tree and ci.yml blob through the read-only Actions API and prints the
run id of the first one whose run is this repository's own CI workflow on a
pull_request from this repository, and whose `CI gate` job passed in the run's
current attempt. Exit 1 means no such record or GitHub could not be read;
either way the caller runs the full route. GitHub is read only through gh.
"""
import argparse
import json
import subprocess
import sys

WORKFLOW = '.github/workflows/ci.yml'
GATE_JOB = 'CI gate'


class Unavailable(Exception):
    pass


def run(*args, reason):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False)
    if result.returncode:
        raise Unavailable(reason)
    return result.stdout.strip()


def git(*args):
    return run('git', *args, reason=f'git {" ".join(args)} failed')


def gh(endpoint):
    return json.loads(run('gh', 'api', endpoint, reason=f'gh could not read {endpoint}'))


def gh_list(endpoint, key):
    # --slurp keeps page boundaries, so a short read cannot pass as complete.
    pages = json.loads(run('gh', 'api', '--paginate', '--slurp', endpoint, reason=f'gh could not read {endpoint}'))
    rows = [row for page in pages for row in page[key]]
    if {page['total_count'] for page in pages} != {len(rows)}:
        raise Unavailable(f'the list at {endpoint} was incomplete')
    return rows


def artifact_name(tree, workflow):
    return f'fm-ci-tested-tree-{tree}-wf-{workflow}'


def record_refusal(args, workflow, base_workflow):
    if args.event != 'pull_request':
        return f'the event is {args.event}, not pull_request'
    if args.head_repo != args.repo:
        return f'the pull request comes from {args.head_repo}, not {args.repo}'
    if args.gate != 'success':
        return f'CI gate finished {args.gate}'
    if args.run_full != 'true':
        return 'the run took the changed-file route, not the full route'
    if workflow != base_workflow:
        return f'the pull request changes {WORKFLOW}'
    return None


def record(args):
    tree = git('rev-parse', 'HEAD^{tree}')
    workflow = git('rev-parse', f'HEAD:{WORKFLOW}')
    base = git('rev-parse', 'HEAD^1')
    reason = record_refusal(args, workflow, git('rev-parse', f'{base}:{WORKFLOW}'))
    if reason:
        print(f'no tested-tree record: {reason}', file=sys.stderr)
        return 0
    with open(args.out, 'w', encoding='ascii') as handle:
        handle.write(f'tree={tree} workflow={workflow} base={base}\n')
    print(f'name={artifact_name(tree, workflow)}')
    return 0


def run_refusal(repo, artifact):
    if artifact['expired']:
        return 'the artifact expired'
    ci = gh(f'repos/{repo}/actions/runs/{artifact["workflow_run"]["id"]}')
    if (ci['path'] != WORKFLOW or ci['event'] != 'pull_request'
            or ci['repository']['full_name'] != repo
            or (ci.get('head_repository') or {}).get('full_name') != repo):
        return 'the run is not this repository\'s own pull_request CI run'
    attempt = ci['run_attempt']
    gates = [job for job in gh_list(f'repos/{repo}/actions/runs/{ci["id"]}/attempts/{attempt}/jobs?per_page=100', 'jobs')
             if job['name'] == GATE_JOB and job['run_attempt'] == attempt]
    if not gates or any(job['conclusion'] != 'success' for job in gates):
        return f'{GATE_JOB} did not pass in attempt {attempt}'
    return None


def lookup(args):
    tree = git('rev-parse', f'{args.commit}^{{tree}}')
    workflow = git('rev-parse', f'{args.commit}:{WORKFLOW}')
    if git('rev-parse', f'{args.commit}^1:{WORKFLOW}') != workflow:
        print(f'no tested-tree record: {args.commit} changes {WORKFLOW}', file=sys.stderr)
        return 1
    name = artifact_name(tree, workflow)
    reasons = []
    for artifact in gh_list(f'repos/{args.repo}/actions/artifacts?name={name}&per_page=100', 'artifacts'):
        reason = 'the artifact name differs' if artifact['name'] != name else run_refusal(args.repo, artifact)
        if reason is None:
            print(artifact['workflow_run']['id'])
            return 0
        reasons.append(f'run {artifact["workflow_run"]["id"]}: {reason}')
    print(f'no tested-tree record named {name}' + ''.join(f'; {r}' for r in reasons), file=sys.stderr)
    return 1


def main(argv):
    parser = argparse.ArgumentParser(prog='fm-ci-tested-tree.py', description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True)
    rec = commands.add_parser('record')
    for flag in ('--repo', '--event', '--head-repo', '--gate', '--run-full', '--out'):
        rec.add_argument(flag, required=True)
    look = commands.add_parser('lookup')
    look.add_argument('--repo', required=True)
    look.add_argument('--commit', required=True)
    args = parser.parse_args(argv)
    try:
        return record(args) if args.command == 'record' else lookup(args)
    except Unavailable as error:
        print(f'error: {error}', file=sys.stderr)
        return 1
    except (KeyError, TypeError, ValueError) as error:
        print(f'error: a GitHub response was malformed ({error!r})', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
