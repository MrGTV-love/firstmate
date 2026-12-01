#!/usr/bin/env python3
"""Disposable live driver: real fm-landing-loop.py step -> real fm-duration.py -> real fm-cpu-pass.py pipeline-start
-> fake no-mistakes client. Admission facts (run DB, memory, load, pool) come from the repository's own
tests/fm_cpu_pass_fixture.py world, so the operator's pool, DB and homes are never read or written.

Usage: driver.py REPO TMP PYTHON CASE   (CASE: wait | hung | busy | pending | wait-hung | ticks | ticks-threaded)
"""
import json
import re
import os
import subprocess
import sys
import time
from pathlib import Path

mode = sys.argv.pop(4)
sys.path.insert(0, str(Path(sys.argv[1]).resolve() / 'tests'))
for name in ('NO_MISTAKES_GATE', 'FM_GATE_REFUSE_BYPASS', 'FM_ROOT_OVERRIDE', 'FM_STATE_OVERRIDE', 'FM_DATA_OVERRIDE',
             'FM_CONFIG_OVERRIDE', 'FM_PROJECTS_OVERRIDE', 'NM_HOME', 'FM_HOME', 'FM_CPU_POOL_DIR', 'FM_TASK_ID',
             'FM_LANDING_LOOP_UPDATE_TIMEOUT', 'FM_DURATION_HOME'):
    os.environ.pop(name, None)
from fm_cpu_pass_fixture import *  # noqa: E402,F401,F403
from fm_cpu_pass_fixture import cleanup  # noqa: E402

LIMIT = {'wait': '5', 'pending': '5', 'hung': None, 'busy': '90', 'wait-hung': '5', 'ticks': '70', 'ticks-threaded': '70'}[mode]   # None = the true 240 s default
held = mode in ('wait', 'pending', 'wait-hung')
folder, db, env = case('live-' + mode, cores=3, running=1 if held else 0)
home = folder / 'fmhome'
for part in ('state', 'config', 'data'):
    (home / part).mkdir(exist_ok=True)
shimdir = folder / 'shim'
shimdir.mkdir()
setup = subprocess.run(['bash', '-c', '''
set -eu
. "$1/tests/fm-landing-loop-helpers.sh" >/dev/null
info=$(make_git_pair "$2/repo" fm/live-a t.txt main-t.txt 0)
read -r wt head tip <<< "$info"
url=https://github.com/example/repo/pull/108
fm_write_meta "$3/state/live-a.meta" kind=ship mode=no-mistakes branch=fm/live-a "worktree=$wt" "pr=$url"
cat > "$2/gh.json" <<JSON
{"prs": {"$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/live-a", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}},
 "compares": {"$head": {"base_commit": {"sha": "$tip"}, "behind_by": 1}}}
JSON
write_fake_gh "$4" "$2/gh.json"
''', 'bash', str(repo), str(folder), str(home), str(shimdir)], capture_output=True, text=True,
                       env={k: v for k, v in os.environ.items()})
assert setup.returncode == 0, setup.stderr

# The only fakes: the GitHub CLI above, and this no-mistakes client (the real one would touch the shared daemon).
(shimdir / 'no-mistakes').write_text('#!' + python + '\n' + r'''import os, pathlib, sqlite3, subprocess, sys, time
folder = pathlib.Path(os.environ['CASE_FOLDER']); args = sys.argv[1:]; mode = os.environ['LIVE_MODE']
if args[:2] == ['axi', 'status']:
    branch = subprocess.run(['git', 'rev-parse', '--abbrev-ref', 'HEAD'], capture_output=True, text=True).stdout.strip()
    print('status: completed\nbranch: ' + branch); sys.exit(0)
(folder / 'client.pid').write_text(str(os.getpid()) + '\n')
(folder / 'client.started').write_text(repr(time.time()) + '\n')
if mode in ('hung', 'wait-hung'):
    time.sleep(3600)
if mode.startswith('ticks'):
    # Unterminated stderr: the runner's progress record must still land on its own line.
    for _ in range(100):
        sys.stderr.write('tick'); sys.stderr.flush(); time.sleep(1)
if mode == 'busy':
    # Real work with no output: only the duration runner's own progress records can renew the window.
    end = time.monotonic() + float(os.environ['LIVE_BUSY_SECS'])
    while time.monotonic() < end:
        sum(range(20000))
print('Rerun started for fm/live-a 01LIVECHAIN0001', flush=True)
''')
(shimdir / 'no-mistakes').chmod(0o700)
# The loop starts its wrapper with its own interpreter; this pass-through only re-enters the fixture's python3
# proxy (CASE_DB / CASE_LOAD / CASE_CORES injection) in front of the real, unmodified bin/fm-duration.py.
passthrough = shimdir / 'duration-passthrough.py'
passthrough.write_text('import os, sys\nos.execv(%r, [%r, %r] + sys.argv[1:])\n' % (str(proxy), str(proxy), str(repo / 'bin/fm-duration.py')))

env.update(HOME=str(folder), FM_HOME=str(home), FM_FAKE_DF_AVAIL_KB=str(20 * 1048576), LIVE_MODE=mode, LIVE_BUSY_SECS='200',
           PATH=os.pathsep.join([str(shimdir), str(repo / 'tests/assets/fake-bin'), env['PATH']]),
           FM_TEST_SEAM='1', FM_LANDING_LOOP_DURATION_BIN=str(passthrough))
env.pop('FM_DURATION_FILE', None)
if mode == 'ticks-threaded':
    env['FM_DURATION_MAX_SILENT_SECS'] = '150'
if LIMIT is not None:
    env['FM_LANDING_LOOP_UPDATE_TIMEOUT'] = LIMIT
loop = [python, str(repo / 'bin/fm-landing-loop.py')]
t0 = time.time()


def say(text):
    print('[t+%6.1fs] %s' % (time.time() - t0, text), flush=True)


def step(label):
    done = subprocess.run(loop + ['step', '--no-reconcile'], env=env, capture_output=True, text=True, timeout=120)
    say('%s: fm-landing-loop.py step --no-reconcile -> exit %d %s' % (label, done.returncode, (done.stdout + done.stderr).strip()[-300:]))
    assert done.returncode == 0
    return json.loads((home / 'state/.landing-loop/state.json').read_text())


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


ok = True
try:
    say('sha=%s' % (subprocess.run(['git', '-C', str(repo), 'rev-parse', 'HEAD'], capture_output=True, text=True).stdout.strip() or os.environ.get('LIVE_SHA', 'unknown')))
    say('case=%s repo=%s FM_LANDING_LOOP_UPDATE_TIMEOUT=%s held_queue=%s' % (mode, repo, LIMIT or 'unset (default)', held))
    state = step('first step')
    run_dir = Path(state['inflight']['live-a']['run_dir'])
    result, log = run_dir / 'result.json', run_dir / 'output.log'
    say('in-flight run_dir=%s' % run_dir.name)

    def logtext():
        return log.read_text(errors='replace') if log.exists() else ''

    def wait_until(predicate, what, bound):
        began = time.time()
        while not predicate():
            if time.time() - began > bound:
                say('GAVE UP waiting for ' + what)
                return False
            time.sleep(0.2)
        return True

    if held:
        wait_until(lambda: 'pipeline-start waiting:' in logtext() or result.exists(), 'a real waiting line', 60)
        say('queue is held; sleeping 15 s (three times the 5 s limit) with the start still unadmitted')
        time.sleep(15)
        say('after 15 s in queue: result.json exists=%s, client started=%s, admitted line=%s, waiting lines=%d' % (
            result.exists(), (folder / 'client.pid').exists(), 'pipeline-start admitted:' in logtext(), logtext().count('pipeline-start waiting:')))
        ok &= not result.exists() and not (folder / 'client.pid').exists()
        if mode == 'pending':
            state = step('second step while queued')
            runs = [p.name for p in run_dir.parent.iterdir() if p.is_dir()]
            same = state['inflight'].get('live-a', {}).get('run_dir') == str(run_dir)
            say('in-flight record kept=%s action=%s backoff=%s run dirs=%d' % (same, state['tasks']['live-a']['action'], state.get('backoff'), len(runs)))
            ok &= same and len(runs) == 1 and state['tasks']['live-a']['action'] == 'inflight' and not state.get('backoff')
        change(db, "UPDATE runs SET status = 'completed', created_at = 1 WHERE id = 'baseline-0'")
        say('released the held queue slot (baseline run marked completed in the fixture DB)')
    bound = {'wait': 90, 'pending': 90, 'hung': 420, 'busy': 400, 'wait-hung': 90, 'ticks': 300, 'ticks-threaded': 300}[mode]
    ok &= wait_until(result.exists, 'result.json', bound)
    doc = json.loads(result.read_text()) if result.exists() else {}
    say('result.json: ' + json.dumps(doc))
    text = logtext()
    started = float((folder / 'client.started').read_text()) if (folder / 'client.started').exists() else None
    if started and doc.get('at'):
        say('client (post-admission) started at t+%.1fs; result written %.1f s after client start' % (started - t0, doc['at'] - started))
    lines = text.splitlines()
    say('output.log: %d lines; waiting=%d admitted=%d claimed=%d progress=%d' % (
        len(lines), text.count('pipeline-start waiting:'), sum(l.startswith('fm-cpu-pass: pipeline-start admitted: ') for l in lines),
        text.count('admitted by its enclosing start'), sum(l.startswith('progress: "fm-landing-update-live-a ') for l in lines)))
    print('----- output.log (real fm-cpu-pass.py / fm-duration.py / client output as the loop logged it) -----')
    print(text.rstrip())
    print('----- end output.log -----', flush=True)
    pid = int((folder / 'client.pid').read_text()) if (folder / 'client.pid').exists() else None
    if mode.startswith('ticks'):
        framed = bool(re.search(r'(?m)^(?:tick)+\nprogress: "fm-landing-update-live-a elapsed=', text))
        say('standalone progress after unterminated ticks=%s; glued tickprogress=%s; FM_DURATION_MAX_SILENT_SECS=%s' % (framed, 'tickprogress:' in text, env.get('FM_DURATION_MAX_SILENT_SECS', 'unset')))
        ok &= framed and 'tickprogress:' not in text
    if mode in ('wait', 'pending', 'busy', 'ticks', 'ticks-threaded'):
        ok &= doc.get('rc') == 0 and doc.get('detail') == 'no-mistakes rerun launched' and doc.get('run_id') == '01LIVECHAIN0001'
    else:
        time.sleep(1)
        say('client pid %s alive after stop: %s' % (pid, alive(pid) if pid else 'n/a'))
        ok &= doc.get('rc') == 124 and 'without progress post-admission' in doc.get('detail', '') and pid is not None and not alive(pid)
        state = step('reaping step')
        say('after reap: inflight=%s backoff keys=%s' % (state.get('inflight'), list((state.get('backoff') or {}).keys())))
    say('VERDICT %s: %s' % (mode, 'PASS' if ok else 'FAIL'))
finally:
    cleanup()
    subprocess.run(['pkill', '-f', str(folder)], check=False)
sys.exit(0 if ok else 1)
