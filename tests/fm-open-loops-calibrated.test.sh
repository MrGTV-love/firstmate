#!/usr/bin/env bash
# Open-loops collector behavior against in-gate no-mistakes review certification in state.sqlite.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-open-loops-calibrated)
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
import datetime as dt
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import time

root, world = map(Path, sys.argv[1:])
code, home, fake = world / 'code', world / 'home', world / 'fakebin'
shutil.copytree(root / 'bin', code / 'bin')
for name in ('state', 'data', 'config', 'projects', 'tmp'):
    (home / name).mkdir(parents=True)
fake.mkdir()
now = int(time.time())
hours = lambda n: now - n * 3600
iso = lambda t: dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
env = dict(os.environ, FM_HOME=str(home), NM_HOME=str(world / 'nm'), FM_OPEN_LOOPS_NOW=str(now),
           TMPDIR=str(home / 'tmp'), FM_DURATION_FILE='off', PYTHONDONTWRITEBYTECODE='1',
           PATH=f'{fake}:{os.environ["PATH"]}', GH_DOUBLE=str(world / 'gh.json'))
env['GIT_AUTHOR_DATE'] = env['GIT_COMMITTER_DATE'] = f'{now} +0000'
for key in ('FM_ROOT_OVERRIDE', 'FM_STATE_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_PROJECTS_OVERRIDE'):
    env.pop(key, None)

def run(args):
    return subprocess.run([str(a) for a in args], env=env, text=True, capture_output=True, timeout=120)

def out(args):
    done = run(args)
    assert done.returncode == 0, (args, done.stderr, done.stdout)
    return done.stdout.strip()

def git(path, *args):
    return out(['git', '-C', path, *args])

def script(path, text):
    path.write_text(text)
    path.chmod(0o755)

def ledger():
    return json.loads(out([code / 'bin/fm-open-loops.sh', '--json']))

def rows(report, category=None):
    return {r['subject']: r for r in report['rows'] if category in (None, r['category'])}

script(code / 'bin/fm-peek.sh', '#!/usr/bin/env bash\nprintf "working\\n"\n')
script(code / 'bin/fm-fleet-snapshot.sh', '#!/usr/bin/env bash\n[ "$1" = --home-input ] || exit 2\ncat "$FM_HOME/snapshot.json"\n')
script(fake / 'gh', r'''#!/usr/bin/env python3
import hashlib, json, os, re, sys, time
args = sys.argv[1:]
assert args[:2] == ['api', '-i'], args
double = json.load(open(os.environ['GH_DOUBLE']))
path = '/' + args[-1].lstrip('/')
if '/check-runs' in path:
    value = {'check_runs': double['checks'].get(path.split('/commits/')[1].split('/')[0], [])}
elif '/statuses' in path:
    value = double.get('statuses', {}).get(path.split('/commits/')[1].split('/')[0], [])
elif re.search(r'/pulls\?', path):
    value = double['pulls']
elif '/rules/branches/' in path:
    value = double.get('rules', [])
elif '/branches/' in path:
    value = double.get('protection', {'protected': False})
else:
    value = double['single'][path.rsplit('/', 1)[1]]
body = json.dumps(value)
etag = '"' + hashlib.sha1(body.encode()).hexdigest()[:16] + '"'
rate = f"X-Ratelimit-Limit: 5000\r\nX-Ratelimit-Remaining: 4000\r\nX-Ratelimit-Reset: {int(time.time()) + 3600}\r\nX-Ratelimit-Resource: core\r\n"
sys.stdout.write('HTTP/2.0 200 OK\r\nEtag: ' + etag + '\r\n' + rate + '\r\n' + body)
''')

origin = world / 'origin.git'
out(['git', 'init', '-q', '--bare', origin])
git(origin, 'symbolic-ref', 'HEAD', 'refs/heads/main')
seed = world / 'seed'
out(['git', 'init', '-q', '-b', 'main', seed])
(seed / 'base').write_text('base\n')
git(seed, 'add', 'base')
git(seed, 'commit', '-q', '-m', 'baseline')
git(seed, 'remote', 'add', 'origin', 'https://github.com/test/project.git')
env['GIT_CONFIG_COUNT'] = '1'
env['GIT_CONFIG_KEY_0'] = f'url.{origin}.insteadOf'
env['GIT_CONFIG_VALUE_0'] = 'https://github.com/test/project.git'
git(seed, 'push', '-q', 'origin', 'main')
shutil.copytree(seed, home / 'projects/project')

review_author = world / 'review-author'
out(['git', 'clone', '-q', origin, review_author])
git(review_author, 'checkout', '-q', '-b', 'fm/review-author')
review_base = git(review_author, 'rev-parse', 'HEAD')
review_tree = git(review_author, 'rev-parse', 'HEAD^{tree}')
review_head = git(review_author, 'commit-tree', review_tree, '-p', review_base, '-m', 'review work')

PR_URL = 'https://github.com/test/project/pull/'
review_url = PR_URL + '9'
(home / 'state/review-author.meta').write_text(
    f'model=anthropic/claude-sonnet-5\nspawn_gen=s{now - 7200}.1.1\nworktree={review_author}\nmode=direct-PR\n'
)
(home / 'config/open-loops.json').write_text(json.dumps(dict(
    review_lanes={'test/project': ['review-lane']},
    age_limits_seconds={'review_pass_not_merged': 600},
)))
tasks = [dict(
    id='review-author', kind='ship', project=str(home / 'projects/project'), branch='fm/review-author',
    backend='tmux', current_state=dict(state='working', source='pane'),
    endpoint=dict(exists=True, agent_alive='alive', target='review-author'),
    pr=dict(url=review_url), paths=dict(worktree=dict(path=str(review_author))), hints={},
)]
backlog = [dict(id='route-9', structured=True, state='done', links=[review_url], pr_url=review_url)]
(home / 'snapshot.json').write_text(json.dumps(dict(
    schema='fm-fleet-home-input.v1', tasks=tasks, backlog=dict(present=True, records=backlog),
)))
double = dict(
    pulls=[dict(number=9, html_url=review_url, base=dict(ref='main', sha=review_base),
                head=dict(sha=review_head), state='open', draft=False, updated_at=iso(hours(1)))],
    checks={review_head: [dict(id=4, name='unit', app=dict(id=3), status='completed',
                               conclusion='success', completed_at=iso(now - 700))]},
    single={},
)
(world / 'gh.json').write_text(json.dumps(double))

# 1. Control without state.sqlite or review-records.jsonl leaves PR in open_pr.
absent_ledger = ledger()
assert absent_ledger['complete'] is True and 'ledger degraded' not in rows(absent_ledger, 'coverage'), absent_ledger
assert not rows(absent_ledger, 'review_pass_not_merged') and review_url in rows(absent_ledger, 'open_pr'), absent_ledger

# 2. Certified in-gate cross-family review in state.sqlite qualifies without degrading coverage.
nm_dir = world / 'nm'
nm_dir.mkdir()
nm_db = nm_dir / 'state.sqlite'
with sqlite3.connect(nm_db) as db:
    db.executescript('''
        CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
        CREATE TABLE runs (
            id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT,
            status TEXT, created_at INTEGER,
            reviewed_head TEXT, review_approved_head_sha TEXT, reviewed_tree TEXT,
            served_model TEXT, served_model_provider TEXT,
            loosens_deny_allow_list TEXT, widens_guard TEXT,
            customer_data_billing_spend TEXT, protected_class TEXT,
            review_certified_at INTEGER
        );
        CREATE TABLE agent_invocations (
            run_id TEXT, step_name TEXT, agent TEXT, model TEXT, model_provider TEXT, status TEXT, role TEXT
        );
        CREATE TABLE step_results (
            run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT,
            started_at INTEGER, completed_at INTEGER
        );
    ''')
    db.execute('INSERT INTO repos VALUES (?, ?)', ('r1', str(review_author)))
    db.execute(
        'INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        ('nm-open-1', 'r1', 'fm/review-author', review_url, 'running', now - 700,
         review_head, review_head, review_tree, 'openai-codex/gpt-6.1-sol', 'openai',
         'no', 'no', 'no', 'no', now - 700),
    )
    db.execute(
        'INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)',
        ('nm-open-1', 'review', 'codex', 'openai-codex/gpt-6.1-sol', 'openai', 'completed', 'reader'),
    )
    db.execute('INSERT INTO step_results VALUES (?, ?, ?, ?, ?, ?)',
               ('nm-open-1', 'review', 'completed', None, now - 710, now - 700))

nm_ledger = ledger()
assert nm_ledger['complete'] is True and 'ledger degraded' not in rows(nm_ledger, 'coverage'), nm_ledger
assert rows(nm_ledger, 'review_pass_not_merged')[review_url]['overdue'], nm_ledger
assert review_url not in rows(nm_ledger, 'open_pr'), nm_ledger

# 3. protected_class=yes returns not-qualified without degrading coverage.
with sqlite3.connect(nm_db) as db:
    db.execute("UPDATE runs SET protected_class = 'yes' WHERE id = 'nm-open-1'")
    db.commit()
prot_ledger = ledger()
assert prot_ledger['complete'] is True and 'ledger degraded' not in rows(prot_ledger, 'coverage'), prot_ledger
assert not rows(prot_ledger, 'review_pass_not_merged') and review_url in rows(prot_ledger, 'open_pr'), prot_ledger
print('PASS: in-gate state.sqlite review certification and protected_class non-degraded handling', flush=True)
PY
pass "open-loops calibrated gate review certification"
