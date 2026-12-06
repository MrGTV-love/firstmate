#!/usr/bin/env python3
"""Record, and look up, a tree that a fully green full-route CI run tested.

Usage:
  fm-ci-tested-tree.py record --repo <owner/repo> --event <event> --head-repo <owner/repo>
                              --head-sha <sha> --run-id <id> --gate <outcome> --run-full <true|false>
  fm-ci-tested-tree.py lookup --repo <owner/repo> --commit <sha>

The record is one commit status on the pull request head:
  context      ci/tested-tree (not a required check; it is only ever success)
  description  tree=<HEAD^{tree}> workflow=<HEAD:.github/workflows/ci.yml blob> route=full run=<run id>
  target_url   https://github.com/<repo>/actions/runs/<run id>

record runs last in CI's `CI gate` job, in a checkout of the run's merge commit
holding its first parent. CI runs the first parent's (main's) copy of this file,
piped from git, so a pull request's edits to it cannot change the rule. It posts the record only when the event is a
pull_request from <repo> itself, the gate step succeeded, the planner chose the
full route, and ci.yml is the same blob as in the first parent (main). A fork
can change the workflow that judges it, and a changed ci.yml has not run its
push path, so neither earns a record. Otherwise it prints why and exits 0;
exit 1 means a git read or the status write failed.

lookup reads <commit>'s tree and ci.yml blob from the current repository, asks
GitHub for the pull requests associated with <commit>, and prints the run id of
the newest record on one of their heads that github-actions[bot] posted for the
same tree and blob. Exit 1 means no such record or GitHub could not be read;
either way the caller runs the full route. GitHub is read and written only
through gh.
"""
import argparse
import json
import re
import subprocess
import sys

CONTEXT = 'ci/tested-tree'
WORKFLOW = '.github/workflows/ci.yml'
WRITER = 'github-actions[bot]'
RECORD = re.compile(r'tree=([0-9a-f]{40}) workflow=([0-9a-f]{40}) route=full run=([0-9]+)')


class Unavailable(Exception):
    pass


def run(*args, reason):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False)
    if result.returncode:
        raise Unavailable(reason)
    return result.stdout.strip()


def git(*args):
    return run('git', *args, reason=f'git {" ".join(args)} failed')


def gh_list(endpoint):
    pages = json.loads(run('gh', 'api', '--paginate', '--slurp', endpoint, reason=f'gh could not read {endpoint}'))
    return [row for page in pages for row in page]


def refusal(args, workflow, base_workflow):
    if args.event != 'pull_request':
        return f'the event is {args.event}, not pull_request'
    if args.head_repo != args.repo:
        return f'the pull request comes from {args.head_repo}, not {args.repo}'
    if args.gate != 'success':
        return f'the gate step finished {args.gate}'
    if args.run_full != 'true':
        return 'the run took the changed-file route, not the full route'
    if workflow != base_workflow:
        return f'the pull request changes {WORKFLOW}'
    return None


def record(args):
    tree = git('rev-parse', 'HEAD^{tree}')
    workflow = git('rev-parse', f'HEAD:{WORKFLOW}')
    base_workflow = git('rev-parse', f'HEAD^1:{WORKFLOW}')
    reason = refusal(args, workflow, base_workflow)
    if reason:
        print(f'no tested-tree record: {reason}')
        return 0
    description = f'tree={tree} workflow={workflow} route=full run={args.run_id}'
    run('gh', 'api', '--method', 'POST', f'repos/{args.repo}/statuses/{args.head_sha}',
        '-f', 'state=success', '-f', f'context={CONTEXT}', '-f', f'description={description}',
        '-f', f'target_url=https://github.com/{args.repo}/actions/runs/{args.run_id}',
        reason=f'the {CONTEXT} status could not be written')
    print(f'recorded {CONTEXT} on {args.head_sha}: {description}')
    return 0


def lookup(args):
    wanted = git('rev-parse', f'{args.commit}^{{tree}}'), git('rev-parse', f'{args.commit}:{WORKFLOW}')
    for pull in gh_list(f'repos/{args.repo}/commits/{args.commit}/pulls?per_page=100'):
        head = pull['head']['sha']
        for status in gh_list(f'repos/{args.repo}/commits/{head}/statuses?per_page=100'):
            match = RECORD.fullmatch(status.get('description') or '')
            if (status['context'] == CONTEXT and status['state'] == 'success'
                    and (status.get('creator') or {}).get('login') == WRITER
                    and match and match.group(1, 2) == wanted):
                print(match.group(3))
                return 0
    print(f'no tested-tree record for tree {wanted[0]} with {WORKFLOW} {wanted[1]}', file=sys.stderr)
    return 1


def main(argv):
    parser = argparse.ArgumentParser(prog='fm-ci-tested-tree.py', description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True)
    rec = commands.add_parser('record')
    for flag in ('--repo', '--event', '--head-repo', '--head-sha', '--run-id', '--gate', '--run-full'):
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
